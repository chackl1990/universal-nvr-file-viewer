# frozen_string_literal: true

require 'open3'
require_relative 'sandbox'

module NVR
  # The viewer needs only recursive discovery and exact byte ranges. No
  # adapter exposes delete, rename, write or a remote URL to the browser.
  module Storage
    class Error < IOError; end
    class IncompleteRead < Error; end

    MAX_OFFSET = (1 << 63) - 1
    CHUNK = 128 * 1024
    HOST = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i

    def self.valid_path?(path)
      return false unless path.valid_encoding? && path.bytesize.between?(1, 3500)
      # Reject empty, "." and ".." components without allocating a list of
      # strings for every entry. Only long paths need per-component lengths.
      return false if path.match?(%r{[\\\x00-\x1f\x7f]|(?:\A|/)\.{0,2}(?:/|\z)})

      path.bytesize <= 255 || path.split('/').none? { |part| part.bytesize > 255 }
    end

    def self.validate!(camera)
      folder = camera['folder'].to_s
      unless folder.empty? || valid_path?(folder)
        raise ArgumentError, 'Enter a relative path for the camera folder without “..” segments.'
      end
      if camera['protocol'] == 'local'
        root = ENV['NVR_LOCAL_ROOT'].to_s
        unless root.start_with?('/') && valid_path?(root.delete_prefix('/').delete_suffix('/'))
          raise ArgumentError, 'Local storage is disabled.'
        end
        return true
      end

      host = camera['host'].to_s
      unless host.bytesize.between?(1, 253) && host.split('.', -1).all? { |label| HOST.match?(label) }
        raise ArgumentError, 'Enter a DNS name or IPv4 address for the server.'
      end
      share = camera['share'].to_s
      case camera['protocol']
      when 'smb'
        unless valid_path?(share) && !share.match?(%r{[/:*?]}) && !folder.match?(/[:*?]/)
          raise ArgumentError, 'Enter the SMB share name and subfolder separately.'
        end
        %w[domain username password].each do |key|
          value = camera[key].to_s
          if value.include?("\0") || value.bytesize > 255
            raise ArgumentError, 'Invalid SMB credentials. Each field can contain up to 255 bytes.'
          end
        end
        if camera['username'].to_s.empty? && !camera['password'].to_s.empty?
          raise ArgumentError, 'Enter an SMB username.'
        end
      when 'nfs'
        unless share == '/' || (share.start_with?('/') && valid_path?(share.delete_prefix('/')))
          raise ArgumentError, 'Enter an absolute path for the NFS export, such as /volume1/videos.'
        end
        raise ArgumentError, 'Select NFS version 3 or 4.' unless ['', '3', '4'].include?(camera['nfs_version'].to_s)

        %w[uid gid].each do |key|
          value = camera[key].to_s
          next if value.empty? || (value.match?(/\A\d{1,10}\z/) && value.to_i <= 2_147_483_647)
          raise ArgumentError, 'UID and GID must be nonnegative integers.'
        end
      else
        raise ArgumentError, 'Unknown storage protocol.'
      end
      true
    end

    def self.open(camera)
      validate!(camera)
      yield(camera['protocol'] == 'local' ? Local.new(camera) : Remote.new(camera))
    end

    class Source
      def initialize(camera)
        @camera = camera
        @folder = camera['folder'].to_s
      end

      def read(path, offset, length, &block)
        return enum_for(__method__, path, offset, length) unless block
        unless Storage.valid_path?(path) && offset.is_a?(Integer) && length.is_a?(Integer) &&
               offset >= 0 && length >= 0 && offset + length <= MAX_OFFSET
          raise ArgumentError, 'Invalid file path or byte range.'
        end
        stream(path, offset, length, &block) if length.positive?
      end

      private

      def deliver(io, left)
        until left.zero?
          bytes = io.read([CHUNK, left].min)
          raise IncompleteRead, 'The recording is incomplete or no longer available.' unless bytes
          left -= bytes.bytesize
          yield bytes
        end
      end
    end

    class Remote < Source
      READER = File.expand_path('storage/reader', __dir__)
      # Fixed exit codes from storage/reader.c. Do not copy NAS errors, paths
      # or credentials into the camera status shared with viewers.
      NFS_ERRORS = {
        10 => 'Could not open the NFS export. Check the NAS address, NFS version and firewall.',
        11 => 'The NAS rejected the NFS export. Check the export path and the allowed client IP.',
        12 => 'NFS export not found. Check the export path for the selected NFS version.',
        13 => 'NFS connected, but the folder could not be inspected or listed.',
        14 => 'NFS connected, but folder access was denied. Check NAS user mapping and permissions to traverse and list folders.',
        15 => 'NFS connected, but the camera folder was not found. Check the relative path and capitalization.',
        16 => 'The NFS camera path must contain only directories. Symbolic links are not allowed.',
        17 => 'Partial NFS scan. The NAS denied access to one or more subfolders.',
        18 => 'NFS could not read the recording. Refresh the archive and check the file.',
        19 => 'NFS can list the folder but denied access to the recording. Check file read permissions.',
        20 => 'The NFS recording is no longer available. Refresh the archive.',
        21 => 'NFS recordings must be regular files with a single link.'
      }.freeze

      def each_file
        return enum_for(__method__) unless block_given?
        run('list') do |out|
          out.each_line("\0", 4200) do |line|
            raise Error, 'The file listing is incomplete.' unless line.chomp!("\0")
            size, mtime, name = line.split("\t", 3)
            next unless name && Storage.valid_path?(name.force_encoding('UTF-8'))
            unless size.match?(/\A\d+\z/) && mtime.match?(/\A-?\d+\z/) && (bytes = size.to_i) <= MAX_OFFSET
              raise Error, 'Invalid file metadata.'
            end
            yield name, bytes, mtime.to_i
          end
        end
      end

      private

      def stream(path, offset, length, &block)
        if @camera['protocol'] == 'smb' && path.match?(/[:*?]/)
          raise ArgumentError, 'Invalid SMB filename.'
        end
        run('read', path, offset, length) { |out| deliver(out, length, &block) }
      end

      def configuration
        fields = @camera.values_at('protocol', 'host', 'share') + [@folder]
        if @camera['protocol'] == 'smb'
          fields.concat(@camera.values_at('domain', 'username', 'password'))
        else
          { 'nfs_version' => 3, 'uid' => 65534, 'gid' => 65534 }.each do |key, default|
            fields << (@camera[key].to_s.empty? ? default : @camera[key])
          end
        end
        fields
      end

      def run(operation, *args)
        # Keep child credentials out of argv, the environment, and logs.
        Open3.popen2(*Sandbox.command('reader', READER, operation),
                     unsetenv_others: true, rlimit_core: 0, err: File::NULL) do |input, output, worker|
          input.binmode.write((configuration + args).join("\0") + "\0")
          input.close
          # A failed open closes stdout without sending any bytes. Check the
          # reader's status before reporting a short recording in that case.
          incomplete = nil
          begin
            yield output.binmode
          rescue IncompleteRead => e
            incomplete = e
          end
          status = worker.value
          if status.termsig == Signal.list['ALRM']
            raise Error, 'The read operation on the share timed out.'
          end
          if @camera['protocol'] == 'nfs' && (message = NFS_ERRORS[status.exitstatus])
            raise Error, message
          end
          raise incomplete if incomplete
          return if status.success?
          raise Error, 'Cannot read the share. Check the server, path, and permissions.'
        ensure
          # Never leave a blocked helper behind when the client disconnects.
          begin
            Process.kill('TERM', worker.pid) if worker.alive?
          rescue Errno::ESRCH
            # Child exited concurrently.
          end
        end
      rescue Errno::ENOENT
        raise Error, 'Storage reader is missing. Rebuild the Docker image.'
      rescue Errno::EPIPE
        raise Error, 'Lost connection to the share.'
      end
    end

    # Optional test source. Anchor each open to a directory descriptor and
    # reject symlinks even when a file is replaced between lookup and read.
    class Local < Source
      def each_file(&block)
        return enum_for(__method__) unless block
        with_path(@folder) { |dir| walk(dir, '', 0, &block) }
      rescue SystemCallError
        raise Error, 'Cannot read the local camera folder.'
      end

      private

      def stream(path, offset, length, &block)
        with_path([@folder, path].reject(&:empty?).join('/')) do |file|
          raise Error, 'The recording must be a regular file with a single link.' unless file.stat.file? && file.stat.nlink == 1
          file.binmode.seek(offset)
          deliver(file, length, &block)
        end
      rescue SystemCallError
        raise Error, 'Cannot read the local recording.'
      end

      def child(dir, name, &block)
        File.open("/proc/self/fd/#{dir.fileno}/#{name}", File::RDONLY | File::NOFOLLOW | File::NONBLOCK, &block)
      end

      def with_path(path)
        root = ENV.fetch('NVR_LOCAL_ROOT').delete_suffix('/')
        raise Error, 'Invalid local test root.' unless File.realpath(root) == root
        file = File.open(root, File::RDONLY | File::NOFOLLOW)
        path.split('/').each do |name|
          parent = file
          file = child(parent, name)
          parent.close
        end
        yield file
      ensure
        file&.close
      end

      def walk(dir, prefix, depth, &block)
        raise Error, 'The directory tree is too deep.' if depth > 32
        Dir.each_child("/proc/self/fd/#{dir.fileno}") do |name|
          path = prefix + name
          next unless Storage.valid_path?(path)
          child(dir, name) do |file|
            stat = file.stat
            yield path, stat.size, stat.mtime.to_i if stat.file? && stat.nlink == 1
            walk(file, path + '/', depth + 1, &block) if stat.directory?
          end
        rescue Errno::ELOOP, Errno::ENOENT
          next
        end
      end
    end
  end
end
