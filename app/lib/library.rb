# frozen_string_literal: true

require 'timeout'
require 'json'
require_relative 'cameras'
require_relative 'log'
require_relative 'thumbnail'
require_relative 'video_input'

module NVR
  Recording = Struct.new(:id, :camera, :name, :rev, :path, :size, :ext, :timestamp, keyword_init: true)
  Index = Struct.new(:rev, :files, :updated, :error, :fingerprint, keyword_init: true)

  class Library
    INTERVAL = 1800
    MAX_FILES = Integer(ENV.fetch('NVR_MAX_FILES', '50000'))

    attr_reader :version, :preview_version, :generated

    def initialize(store)
      @version = @preview_version = @generated = 0
      @store = store
      @cache = ENV.fetch('NVR_CAM_ROOT') { File.join(store.data, 'cams') }
      FileUtils.mkdir_p(@cache, mode: 0o700)
      raise 'Unsafe cache directory.' if File.symlink?(@cache)
      @indexes = {}
      @mutex = Mutex.new
      @scan = ConditionVariable.new
      @render = ConditionVariable.new
      @requests = {}
      @due = {}
      @last_scan = {}
      @batches = {}
      @priority = {}
      @failed = {}
    end

    def start
      @threads = [worker { scan_loop }, worker { render_loop }]
      refresh
    end

    def stop
      @mutex.synchronize do
        @stop = true
        @scan.broadcast
        @render.broadcast
      end
      @threads&.each { |thread| thread.join(3) }
    end

    def remove_previews(name)
      prune(name, Index.new(files: {}))
    end

    def healthy?
      @threads&.all?(&:alive?)
    end

    def refresh(id = nil, force: false)
      cameras = @store.read { |s| s['cameras'] }
      @mutex.synchronize do
        removed = @indexes.reject! { |key, _| !cameras.key?(key) }
        @version += 1 if removed || (force && id && !cameras.key?(id))
        [@requests, @due, @last_scan, @batches, @failed].each do |hash|
          hash.delete_if { |key, _| !cameras.key?(key) }
        end
        cameras.each_key do |key|
          next if id && id != key
          next if !force && @last_scan[key] && clock - @last_scan[key] < 30
          @requests[key] = true
        end
        @scan.signal
      end
    end

    # A probe never adds to the index and cannot write to the source.
    def sample(camera)
      parser = Filename.new(camera)
      Timeout.timeout(30) do
        Storage.open(camera) do |source|
          source.each_file do |path, size, _mtime|
            next if size <= 0 || hidden?(path)
            ext, time = parser.parse(path)
            next unless ext
            source.read(path, 0, 1) { |bytes| raise IOError unless bytes.bytesize == 1 }
            return { path: path, timestamp: time }
          end
        end
      end
      {}
    rescue Timeout::Error
      raise Invalid, 'The connection test timed out.'
    rescue Storage::Error => error
      raise Invalid, error.message
    end

    def list(user, params)
      cameras = @store.read { |s| s['cameras'].values.select { |c| Cameras.visible?(user, c) } }
      indexes = @mutex.synchronize { @indexes.dup }
      zone = TZInfo::Timezone.get(user.fetch('timezone'))
      date = params['date'].to_s
      if !date.empty?
        day = Date.iso8601(date)
        from, to = [day, day + 1].map { |d| zone.local_time(d.year, d.month, d.day).to_i }
      end
      query = params['search'].to_s.downcase[0, 100]
      selected = params['camera'].to_s
      ext = params['ext'].to_s
      versions = []
      sources = []
      status = cameras.map do |camera|
        id = camera['id']
        index = indexes[id]
        index = nil unless index&.rev == camera['rev']
        versions << [id, camera['rev'], index&.fingerprint]
        sources << index if index && (selected.empty? || selected == id)
        info = user['role'] == 'admin' ? camera.except('password') : camera.slice('id', 'name', 'playback')
        info.merge('count' => index&.files&.size, 'updated' => index&.updated,
                   'error' => index&.error, 'failed' => @mutex.synchronize { @failed[id]&.size || 0 })
      end
      scope = [versions.sort, user['role'], user['download'], user['timezone'], selected, query, ext, date]
      snapshot = Digest::SHA256.hexdigest(JSON.generate(scope))
      rows = sorted_rows(snapshot, sources, query, ext, from, to)
      page_size = 24
      pages = [(rows.size + page_size - 1) / page_size, 1].max
      page = params['page'].to_i.clamp(1, pages)
      page = 1 if params.key?('snapshot') && params['snapshot'] != snapshot
      items = rows.slice((page - 1) * page_size, page_size).map do |file|
        { id: file.id, camera: file.camera, size: file.size, ext: file.ext,
          timestamp: file.timestamp, name: File.basename(file.path) }
      end
      { cameras: status, total: rows.size, pages: pages, page: page, items: items, snapshot: snapshot }
    rescue Date::Error, TZInfo::PeriodNotFound, TZInfo::AmbiguousTime
      raise Invalid, 'Invalid date.'
    end

    def lookup(user, camera_id, id)
      camera = @store.read { |s| s['cameras'][camera_id] }
      file = @mutex.synchronize { @indexes[camera_id]&.files&.fetch(id, nil) }
      raise Invalid, 'Recording unavailable.' unless file && Cameras.visible?(user, camera) && camera['rev'] == file.rev
      [camera, file]
    end

    def preview(file)
      path = cache_path(file)
      if Thumbnail.cached?(path)
        return File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
          raise Invalid, 'Cannot read the thumbnail.' unless f.stat.file? && f.stat.nlink == 1
          f.binmode.read(Thumbnail::MAX_BYTES)
        end
      end
      enqueue(file)
    rescue Errno::ENOENT
      enqueue(file)
    end

    def enqueue(file)
      @mutex.synchronize do
        return :failed if @failed.dig(file.camera, file.id)
        @priority[file.id] = file if @priority.size < 96
        @render.signal
      end
      nil
    end

    private

    def worker
      Thread.new do
        yield
      rescue StandardError => e
        LOG.fatal(:worker_failed, e)
      end
    end

    def sorted_rows(snapshot, sources, query, ext, from, to)
      # Use only the server-computed scope as a key. Never trust a client snapshot for access.
      cached = @mutex.synchronize { @lists&.fetch(snapshot, nil) }
      return cached if cached

      rows = []
      sources.each do |index|
        index.files.each_value do |file|
          next if !ext.empty? && file.ext != ext
          next if from && !(file.timestamp && file.timestamp >= from && file.timestamp < to)
          next unless query.empty? || file.path.downcase.include?(query) || file.name.downcase.include?(query)
          rows << file
        end
      end
      rows.sort_by! { |f| [f.timestamp ? -f.timestamp : Float::INFINITY, f.id] }
      @mutex.synchronize do
        @lists ||= {}
        @lists[snapshot] = rows.freeze
        @lists.shift if @lists.size > 4
      end
      rows
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def cache_path(file)
      File.join(preview_dir(file.name), file.id + '.jpg')
    end

    def preview_dir(name)
      dir = File.join(@cache, name)
      path = File.join(dir, 'previews')
      raise Invalid, 'Unsafe thumbnail directory.' if File.symlink?(dir) || File.symlink?(path)
      path
    end

    def scan_loop
      loop do
        id = @mutex.synchronize do
          loop do
            return if @stop
            @due.each { |key, at| @requests[key] = true if at <= clock }
            break @requests.shift.first unless @requests.empty?
            @scan.wait(@mutex, @due.values.min&.then { |t| [t - clock, 0].max })
          end
        end
        camera = @store.read { |s| s['cameras'][id] }
        unless camera
          @mutex.synchronize { @due.delete(id) }
          next
        end
        # A browser refresh must not postpone the periodic retry, or turn
        # an unreadable recording into a new FFmpeg job on every page load.
        scheduled = @mutex.synchronize do
          now = @last_scan[id] = clock
          next false if @due[id] && @due[id] > now

          @due[id] = now + INTERVAL
          true
        end
        index = discover(camera)
        LOG.warn(:scan_failed) if index.error
        missing = missing_previews(index)
        next unless @store.read { |s| s['cameras'].dig(id, 'rev') == camera['rev'] }
        @mutex.synchronize do
          @version += 1
          @indexes[id] = index
          failures = @failed[id] ||= {}
          failures.keep_if { |key, _| !scheduled && missing.key?(key) }
          missing.delete_if { |key, _| failures.key?(key) }
          # Keep the existing queue order even if the previous sweep is
          # still running. Retry failed entries after outstanding jobs.
          pending = @batches.fetch(id, {})
          pending.keep_if { |key, _| missing.key?(key) }
          pending.update(missing)
          @batches[id] = pending
          @priority.delete_if { |key, file| file.camera == id && !missing.key?(key) }
          @render.signal
        end
        LOG.info(:scan_complete)
        prune(camera['name'], index) unless index.error
      end
    end

    def missing_previews(index)
      index.files.reject do |_, file|
        return {} if @stop
        Thumbnail.cached?(cache_path(file))
      rescue SystemCallError, Invalid
        false
      end
    end

    def hidden?(path)
      path.split('/').any? { |part| part.start_with?('.') || part == '@eaDir' }
    end

    def discover(camera)
      files = {}
      parser = Filename.new(camera)
      Storage.open(camera) do |source|
        source.each_file do |path, size, mtime|
          next if size <= 0 || hidden?(path)
          ext, timestamp = parser.parse(path)
          next unless ext
          raise Invalid, 'File limit reached. Select a smaller camera folder or increase NVR_MAX_FILES.' if files.size >= MAX_FILES
          id = Digest::SHA256.hexdigest([camera['id'], camera.fetch('source_rev', camera['rev']), path, size, mtime].join("\0"))
          files[id] = Recording.new(id: id, camera: camera['id'], name: camera['name'], rev: camera['rev'], path: path,
                                    size: size, ext: ext, timestamp: timestamp)
        end
      end
      build_index(camera, files)
    rescue Storage::Error, Invalid, ArgumentError => e
      build_index(camera, files, e.message)
    end

    def build_index(camera, files, error = nil)
      # Directory order and scan time can change without altering a single recording.
      digest = Digest::SHA256.new
      files.keys.sort.each { |id| digest.update(id) }
      Index.new(rev: camera['rev'], files: files, fingerprint: digest.hexdigest,
                updated: error ? nil : Time.now.to_i, error: error)
    end

    def prune(name, index)
      path = preview_dir(name)
      return unless Dir.exist?(path)
      Dir.each_child(path) { |key| FileUtils.rm_f(File.join(path, key)) if /\A[0-9a-f]{64}\.jpg\z/.match?(key) && !index.files.key?(key[0, 64]) }
    rescue SystemCallError, Invalid
      LOG.warn(:cleanup_failed)
    end

    def next_file
      @mutex.synchronize do
        loop do
          return if @stop
          return @priority.shift.last unless @priority.empty?
          if @batches.empty?
            @render.wait(@mutex)
            next
          end
          id, batch = @batches.shift
          _key, file = batch.shift
          @batches[id] = batch unless batch.empty?
          return file if file
        end
      end
    end

    def render_loop
      while (file = next_file)
        skip = @mutex.synchronize do
          @failed.dig(file.camera, file.id) || !@indexes[file.camera]&.files&.key?(file.id)
        end
        next if skip

        begin
          path = cache_path(file)
          next if Thumbnail.cached?(path)
          camera = @store.read { |s| s['cameras'][file.camera] }
          next unless camera && camera['rev'] == file.rev
          success = render(camera, file, path)
        rescue SystemCallError, IOError, Invalid, ArgumentError
          success = false
        end
        LOG.debug(:preview_failed) unless success
        @mutex.synchronize do
          @preview_version += 1
          @generated += 1 if success
          @failed[file.camera][file.id] = true if !success && @indexes[file.camera]&.files&.key?(file.id)
        end
      end
    end

    def render(camera, file, path)
      success = Thumbnail.from_stream(path) do |sink|
        VideoInput.each_chunk(camera, file, &sink)
      end
      return false unless success
      current = @store.read { |s| s['cameras'].dig(file.camera, 'rev') == file.rev }
      indexed = @mutex.synchronize { @indexes[file.camera]&.files&.key?(file.id) }
      FileUtils.rm_f(path) unless current && indexed
      current && indexed
    end
  end
end
