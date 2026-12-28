# frozen_string_literal: true

require 'date'
require 'tempfile'
require 'zlib'

module NVR
  # The Ruby service is the only writer. All paths stay relative to the
  # verified directory handle, even if its mount point is replaced.
  class LogFiles
    DAILY = /\A(?:nvr-)?(\d{4}-\d{2}-\d{2})\.log(\.gz)?\z/

    def initialize(directory, retention)
      @directory = directory
      @retention = retention
    end

    def append(now, line)
      directory do |root|
        path = "#{root}/#{now.to_date}.log"
        flags = File::WRONLY | File::CREAT | File::APPEND | File::NOFOLLOW | File::NONBLOCK
        File.open(path, flags, 0o600) do |io|
          raise IOError unless private_file?(io.stat)
          io.write(line)
        end
      end
    end

    def rotate(now)
      today = now.to_date
      return if @rotated == today

      @rotated = today
      directory do |root|
        Dir.each_child(root) do |name|
          match = DAILY.match(name)
          next unless match
          date = Date.iso8601(match[1])
          next if date >= today

          path = "#{root}/#{name}"
          next unless private_file?(File.lstat(path))
          if today - date >= @retention
            File.unlink(path)
          elsif !match[2]
            compress(path, root)
          end
        rescue Date::Error, Errno::ENOENT
          next
        end
      end
    end

    private

    def directory
      File.open(@directory, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |dir|
        stat = dir.stat
        raise IOError unless stat.directory? && stat.uid == Process.euid && stat.mode & 0o7777 == 0o700
        yield "/proc/self/fd/#{dir.fileno}"
      end
    end

    def private_file?(stat)
      stat.file? && stat.nlink == 1 && stat.uid == Process.euid && stat.mode & 0o7777 == 0o600
    end

    def compress(path, root)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |input|
        return unless private_file?(input.stat)
        Tempfile.create('.rotate-', root) do |tmp|
          gzip = Zlib::GzipWriter.new(tmp)
          IO.copy_stream(input, gzip)
          gzip.finish
          tmp.fsync
          # Never replace an existing archive or discard an incomplete source.
          File.link(tmp.path, "#{path}.gz")
        end
        File.unlink(path) if File.identical?(input, path)
      end
    rescue Errno::EEXIST
      # Preserve both files if an archive already exists.
      nil
    end
  end
end
