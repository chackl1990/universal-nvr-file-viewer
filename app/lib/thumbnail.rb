# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tempfile'
require_relative 'sandbox'

module NVR
  module Thumbnail
    MAX_BYTES = 512 * 1024
    TIMEOUT = Integer(ENV.fetch('NVR_THUMBNAIL_TIMEOUT', '300')).clamp(1, 3600)
    JPEG_START = "\xff\xd8\xff".b.freeze
    JPEG_END = "\xff\xd9".b.freeze
    BRIGHT = "\x20-\xff".b.freeze
    Frame = Struct.new(:dimensions, :pixels, :black_point)

    # Select the first decoded frame in each half second. Unlike an fps
    # conversion, this never duplicates frames or drops a very short clip.
    FILTER = [
      'setpts=PTS-STARTPTS',
      "select='isnan(prev_selected_t)+gt(floor(t*2),floor(prev_selected_t*2))'",
      "scale='min(iw,640)':'min(ih,640)':force_original_aspect_ratio=decrease:force_divisible_by=2",
      'format=yuv420p'
    ].join(',').freeze

    FFMPEG = [
      '/usr/bin/timeout', '--foreground', '--signal=KILL', "#{TIMEOUT}s",
      '/usr/bin/ffmpeg', '-nostdin', '-v', 'error', '-filter_threads', '1',
      '-max_alloc', '134217728', '-max_pixels', '16777216', '-max_streams', '32'
    ].freeze
    # fd: is seekable even for MP4 with its index at EOF. No file or
    # network URLs, playlists, user arguments or application secrets.
    DECODE = (FFMPEG + [
      '-protocol_whitelist', 'fd',
      '-format_whitelist', 'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,avi,m4v,h264,hevc',
      '-codec_whitelist', 'h264,hevc,mpeg4,mpeg2video,mjpeg,vp8,vp9,av1,libdav1d',
      '-fflags', '+discardcorrupt', '-err_detect', 'crccheck+bitstream+buffer+explode',
      '-ec', '0', '-max_error_rate', '1', '-threads', '1', '-fd', '0', '-i', 'fd:',
      '-map', '0:V:0', '-vf', FILTER, '-fps_mode', 'passthrough',
      '-threads', '1', '-flush_packets', '1', '-f', 'yuv4mpegpipe', 'pipe:1'
    ]).freeze

    def self.open_cache(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        return unless stat.file? && stat.nlink == 1 && stat.size.between?(128, MAX_BYTES)
        yield file, stat.size
      end
    rescue Errno::ENOENT, Errno::ELOOP, EOFError
      nil
    end
    private_class_method :open_cache

    # Background sweeps only need the JPEG markers. For a browser request,
    # check the exact bytes being served without reopening the same file.
    def self.cached?(path)
      open_cache(path) do |file, size|
        file.pread(3, 0) == JPEG_START && file.pread(2, size - 2) == JPEG_END
      end || false
    end

    def self.read_cached(path)
      open_cache(path) do |file, size|
        data = file.binmode.read(size)
        data if data&.bytesize == size && data.start_with?(JPEG_START) && data.end_with?(JPEG_END)
      end
    end

    LIMITS = { err: File::NULL, close_others: true, unsetenv_others: true,
               rlimit_as: 1024**3, rlimit_fsize: MAX_BYTES, rlimit_core: 0 }.freeze

    # YUV4MPEG carries exact dimensions and a fixed-size luma plane. Keep
    # only the current sample and the brightest dark candidate in memory.
    def self.choose(frames)
      header = frames.gets("\n", 256)
      match = /\AYUV4MPEG2 W(\d{1,3}) H(\d{1,3}) .* C420\w*\b/.match(header)
      return unless match
      width, height = match.captures.map(&:to_i)
      return unless [width, height].all? { |n| n.even? && n.between?(2, 640) }

      dimensions = "#{width}x#{height}"
      area = width * height
      center = area / 2 + width / 2
      # Reuse the plane buffers across samples of a dark recording, keeping
      # the winning sample intact until a brighter one replaces it.
      luma = String.new(capacity: area * 3 / 2)
      chroma = String.new(capacity: area / 2)
      best = nil
      score = 0
      while (marker = frames.gets("\n", 64))
        return unless marker == "FRAME\n"
        return unless frames.read(area, luma)&.bytesize == area
        return unless frames.read(area / 2, chroma)&.bytesize == area / 2

        first = luma.getbyte(0)
        next if first <= 16 && luma.count(first.chr) == area

        # A small central strip can already prove that more than 2% of the
        # whole frame is lit. Inconclusive samples still get the full check.
        lit = luma.getbyte(center) >= 32 && luma.byteslice(area / 2, area / 16).count(BRIGHT) * 50 > area
        if lit || luma.count(BRIGHT) * 50 > area
          return Frame.new(dimensions, luma << chroma, nil)
        end

        brightness = luma.sum(32)
        next unless brightness > score

        score = brightness
        previous = best&.pixels
        best = Frame.new(dimensions, luma << chroma, [brightness / area, 16].min)
        luma = previous || String.new(capacity: area * 3 / 2)
      end
      best
    end

    def self.encode(frame, output)
      args = FFMPEG + ['-protocol_whitelist', 'pipe', '-f', 'rawvideo', '-pix_fmt', 'yuv420p',
                       '-video_size', frame.dimensions, '-threads', '1', '-i', 'pipe:0']
      if (black = frame.black_point)
        # Some cameras report limited range while storing detail below 16.
        # Lift the shadows in the fallback JPEG only.
        args += ['-vf', "lutyuv=y='16+219*pow(clip((val-#{black})/(255-#{black}),0,1),0.45)'"]
      end
      args += ['-frames:v', '1', '-threads', '1', '-c:v', 'mjpeg', '-q:v', '3', '-f', 'image2pipe', 'pipe:1']
      IO.popen(Sandbox.command('media', *args), 'wb', out: output, **LIMITS) { |io| io.write(frame.pixels) }
      $?.success?
    rescue Errno::EPIPE
      false
    end

    # Read the NAS once. Drain decoded samples concurrently so neither
    # pipe can fill while the other side is waiting for input.
    def self.from_stream(output_path)
      publish(output_path) do |output|
        Open3.popen2(*Sandbox.command('media', *DECODE), **LIMITS) do |input, frames, worker|
          reader = Thread.new do
            choose(frames.binmode)
          ensure
            frames.close
          end
          begin
            catch(:complete) do
              yield lambda { |chunk|
                throw :complete unless reader.alive?
                begin
                  input.write(chunk)
                rescue Errno::EPIPE
                  throw :complete
                end
              }
            end
          ensure
            input.close
            reader.join
          end
          frame = reader.value
          status = worker.value
          # Early selection closes the decoder pipe. A dark fallback needs
          # a clean end of input, never a partial transfer or a timeout.
          frame && (!frame.black_point || status.success?) && encode(frame, output)
        end
      end
    end

    def self.generate(input_path, output_path)
      publish(output_path) do |output|
        File.open(input_path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |source|
          next false unless source.stat.file? && source.size.positive?
          frame = IO.popen(Sandbox.command('media', *DECODE), 'rb', in: source, **LIMITS) { |io| choose(io) }
          frame && (!frame.black_point || $?.success?) && encode(frame, output)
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
