# frozen_string_literal: true

require 'tmpdir'
require 'timeout'
require_relative 'cameras'
require_relative 'thumbnail'

module NVR
  Recording = Struct.new(:id, :camera, :name, :rev, :path, :size, :ext, :timestamp, keyword_init: true)
  Index = Struct.new(:rev, :files, :updated, :error, keyword_init: true)

  class Library
    INTERVAL = 1800
    MAX_FILES = Integer(ENV.fetch('NVR_MAX_FILES', '50000'))
    MAX_TEMP = Integer(ENV.fetch('NVR_TEMP_BYTES', '536870912'))

    attr_reader :version, :generated

    def initialize(store)
      @version = @generated = 0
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
      @batches = {}
      @priority = {}
      @failed = {}
    end

    def start
      @threads = [Thread.new { scan_loop }, Thread.new { render_loop }]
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
        [@indexes, @requests, @due, @batches, @failed].each do |hash|
          hash.delete_if { |key, _| !cameras.key?(key) }
        end
        cameras.each_key do |key|
          next if id && id != key
          next if !force && @due.fetch(key, 0) > clock + INTERVAL - 30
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
      rows = []
      status = cameras.map do |camera|
        id = camera['id']
        index = indexes[id]
        index = nil unless index&.rev == camera['rev']
        if index && (selected.empty? || selected == id)
          index.files.each_value do |file|
            next if !ext.empty? && file.ext != ext
            next if from && !(file.timestamp && file.timestamp >= from && file.timestamp < to)
            next unless query.empty? || file.path.downcase.include?(query) || camera['name'].downcase.include?(query)
            rows << file
          end
        end
        info = user['role'] == 'admin' ? camera.except('password') : camera.slice('id', 'name')
        info.merge('count' => index&.files&.size, 'updated' => index&.updated,
                   'error' => index&.error, 'failed' => @mutex.synchronize { @failed[id]&.size || 0 })
      end
      rows.sort_by! { |f| [-(f.timestamp || -1), f.id] }
      page_size = 24
      pages = [(rows.size + page_size - 1) / page_size, 1].max
      page = params['page'].to_i.clamp(1, pages)
      items = rows.slice((page - 1) * page_size, page_size).map do |file|
        { id: file.id, camera: file.camera, size: file.size, ext: file.ext,
          timestamp: file.timestamp, name: File.basename(file.path) }
      end
      { cameras: status, total: rows.size, pages: pages, page: page, items: items }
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

    def with_video(camera, file)
      raise Invalid, 'The recording exceeds the temporary storage limit.' if file.size > MAX_TEMP
      Dir.mktmpdir('clip-') do |dir|
        path = File.join(dir, 'video')
        File.open(path, 'wb', 0o600) do |out|
          Storage.open(camera) { |s| s.read(file.path, 0, file.size) { |chunk| out.write(chunk) } }
        end
        yield path, dir
      end
    end

    private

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
        next unless camera
        @mutex.synchronize { @due[id] = clock + INTERVAL }
        index = discover(camera)
        next unless @store.read { |s| s['cameras'].dig(id, 'rev') == camera['rev'] }
        @mutex.synchronize do
          @version += 1
          @indexes[id] = index
          @failed[id] = {}
          @batches[id] = index.files.each_value
          @render.signal
        end
        prune(camera['name'], index) unless index.error
      end
    end

    def hidden?(path)
      path.split('/').any? { |part| part.start_with?('.') || part == '@eaDir' }
    end

    def discover(camera)
      parser = Filename.new(camera)
      files = {}
      Storage.open(camera) do |source|
        source.each_file do |path, size, mtime|
          next if size <= 0 || hidden?(path)
          ext, timestamp = parser.parse(path)
          next unless ext
          raise Invalid, 'File limit reached. Select a smaller camera folder or increase NVR_MAX_FILES.' if files.size >= MAX_FILES
          id = Digest::SHA256.hexdigest([camera['id'], camera['rev'], path, size, mtime].join("\0"))
          files[id] = Recording.new(id: id, camera: camera['id'], name: camera['name'], rev: camera['rev'], path: path,
                                    size: size, ext: ext, timestamp: timestamp)
        end
      end
      Index.new(rev: camera['rev'], files: files, updated: Time.now.to_i)
    rescue Storage::Error, Invalid, ArgumentError => e
      Index.new(rev: camera['rev'], files: files, error: e.message)
    end

    def prune(name, index)
      path = preview_dir(name)
      return unless Dir.exist?(path)
      Dir.each_child(path) { |key| FileUtils.rm_f(File.join(path, key)) if /\A[0-9a-f]{64}\.jpg\z/.match?(key) && !index.files.key?(key[0, 64]) }
    rescue SystemCallError, Invalid
      warn 'Could not clean up the thumbnail cache.'
    end

    def next_file
      @mutex.synchronize do
        loop do
          return if @stop
          return @priority.shift.last unless @priority.empty?
          if @batches.empty?
            @render.wait(@mutex)
          else
            id, batch = @batches.shift
            begin
              file = batch.next
              @batches[id] = batch
              return file
            rescue StopIteration
              next
            end
          end
        end
      end
    end

    def render_loop
      while (file = next_file)
        next if @mutex.synchronize { @failed.dig(file.camera, file.id) }
        begin
          path = cache_path(file)
          next if Thumbnail.cached?(path)
          camera = @store.read { |s| s['cameras'][file.camera] }
          next unless camera && camera['rev'] == file.rev
          success = render(camera, file, path)
        rescue SystemCallError, IOError, Invalid, ArgumentError
          success = false
        end
        @mutex.synchronize do
          @version += 1
          @generated += 1 if success
          @failed[file.camera][file.id] = true if !success && @failed[file.camera]
        end
      end
    end

    def render(camera, file, path)
      success = if file.size > [4 * 1024**2, MAX_TEMP].min
                  Thumbnail.from_stream(path) do |sink|
                    Storage.open(camera) { |s| s.read(file.path, 0, file.size, &sink) }
                  end
                end
      # MP4 with a trailing moov atom requires a seekable descriptor.
      if !success && file.size <= MAX_TEMP
        success = with_video(camera, file) { |input, _dir| Thumbnail.generate(input, path) }
      end
      return false unless success
      current = @store.read { |s| s['cameras'].dig(file.camera, 'rev') == file.rev }
      indexed = @mutex.synchronize { @indexes[file.camera]&.files&.key?(file.id) }
      FileUtils.rm_f(path) unless current && indexed
      current && indexed
    end
  end
end
