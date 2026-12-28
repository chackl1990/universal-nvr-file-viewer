# frozen_string_literal: true

require 'fileutils'
require 'tempfile'
require_relative 'sandbox'

module NVR
  module Thumbnail
    MAX_BYTES = 512 * 1024
    TIMEOUT = Integer(ENV.fetch('NVR_THUMBNAIL_TIMEOUT', '300')).clamp(1, 3600)

    # Select the first decoded frame in each half second. Unlike an fps
    # conversion, this never duplicates frames or drops a very short clip.
    FILTER = [
      'setpts=PTS-STARTPTS',
      "select='isnan(prev_selected_t)+gt(floor(t*2),floor(prev_selected_t*2))'",
      "scale='min(iw,640)':'min(ih,640)':force_original_aspect_ratio=decrease:force_divisible_by=2",
      'format=yuv420p',
      'blackframe=amount=0:threshold=32',
      'metadata=mode=select:key=lavfi.blackframe.pblack:value=98:function=less'
    ].join(',').freeze

    # fd: is seekable even for MP4 with its index at EOF. No file or
    # network URLs, playlists, user arguments or application secrets.
    COMMAND = [
      '/usr/bin/timeout', '--foreground', '--signal=KILL', "#{TIMEOUT}s",
      '/usr/bin/ffmpeg', '-nostdin', '-v', 'error', '-filter_threads', '1',
      '-max_alloc', '134217728', '-max_pixels', '16777216', '-max_streams', '32',
      '-protocol_whitelist', 'fd',
      '-format_whitelist', 'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,avi,m4v,h264,hevc',
      '-codec_whitelist', 'h264,hevc,mpeg4,mpeg2video,mjpeg,vp8,vp9,av1,libdav1d',
      '-fflags', '+discardcorrupt', '-err_detect', 'crccheck+bitstream+buffer+explode',
      '-ec', '0', '-max_error_rate', '1', '-threads', '1', '-fd', '0', '-i', 'fd:',
      '-map', '0:V:0', '-vf', FILTER, '-frames:v', '1', '-fps_mode', 'passthrough',
      '-threads', '1', '-c:v', 'mjpeg', '-q:v', '3', '-f', 'image2pipe', 'pipe:1'
    ].freeze

    def self.cached?(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        file.stat.file? && file.stat.nlink == 1 && file.size.between?(128, MAX_BYTES) &&
          file.pread(3, 0) == "\xff\xd8\xff".b && file.pread(2, file.size - 2) == "\xff\xd9".b
      end
    rescue Errno::ENOENT, Errno::ELOOP, EOFError
      false
    end

    LIMITS = { err: File::NULL, close_others: true, unsetenv_others: true,
               rlimit_as: 1024**3, rlimit_fsize: MAX_BYTES, rlimit_core: 0 }.freeze

    # Read large recordings incrementally. A good early frame closes
    # FFmpeg's input, which unwinds the remote read without downloading the tail.
    def self.from_stream(output_path)
      publish(output_path) do |output|
        IO.popen(Sandbox.command('media', *COMMAND), 'wb', out: output, **LIMITS) do |input|
          catch(:complete) do
            yield lambda { |chunk|
              begin
                input.write(chunk)
              rescue Errno::EPIPE
                throw :complete
              end
            }
          end
        end
        $?.success?
      end
    end

    # The caller supplies a private cache path keyed by recording version.
    def self.generate(input_path, output_path)
      publish(output_path) do |output|
        File.open(input_path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |source|
          next false unless source.stat.file? && source.size.positive?
          system(*Sandbox.command('media', *COMMAND), in: source, out: output, **LIMITS)
        end
      end
    end

    def self.publish(output_path)
      return true if cached?(output_path)
      dir = File.dirname(output_path)
      FileUtils.mkdir_p(dir, mode: 0o700)
      Tempfile.create('.preview-', dir) do |output|
        return false unless yield(output) && cached?(output.path)
        File.rename(output.path, output_path)
        true
      end
    end
  end
end
