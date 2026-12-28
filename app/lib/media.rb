# frozen_string_literal: true

require 'open3'
require_relative 'auth'
require_relative 'library'
require_relative 'log'
require_relative 'sandbox'
require_relative 'video_input'

module NVR
  class Media
    TYPES = { 'mp4' => 'video/mp4', 'm4v' => 'video/mp4', 'webm' => 'video/webm',
              'mkv' => 'video/x-matroska', 'mov' => 'video/quicktime', 'ts' => 'video/mp2t',
              'avi' => 'video/x-msvideo', 'h264' => 'video/h264', 'hevc' => 'video/h265' }.freeze

    def self.range(header, size)
      return [0, size] if header.empty?
      match = /\Abytes=(\d{0,19})-(\d{0,19})\z/.match(header)
      return unless match
      left, right = match.captures
      start = left.empty? ? [size - right.to_i, 0].max : left.to_i
      last = left.empty? || right.empty? ? size - 1 : [size - 1, right.to_i].min
      [start, last - start + 1] if start <= last
    end

    def initialize(_library)
      @slots = SizedQueue.new(4)
      @encoder = SizedQueue.new(1)
    end

    def idle?
      @slots.empty?
    end

    def stream(response, reply, params, &access)
      camera, file = access.call
      meta = metadata(file, params)
      return reply.json(meta) if meta[:status] == 416

      response.chunked = true
      body(response, camera, file, meta, access, reply)
    end

    def native(response, params, &access)
      camera, file = access.call
      meta = metadata(file, params)
      response.status = meta[:status]
      response['Cache-Control'] = 'no-store'
      response['X-Content-Type-Options'] = 'nosniff'
      response['Content-Type'] = meta.fetch(:mime, 'application/octet-stream')
      response['Accept-Ranges'] = params['mode'] == 'convert' ? 'none' : 'bytes'
      if response.status == 416
        response['Content-Range'] = "bytes */#{file.size}"
        response['Content-Length'] = '0'
        return response.body = ''
      end
      if params['mode'] == 'download' || meta[:mime] == 'application/octet-stream'
        response['Content-Disposition'] = attachment(file)
      end
      if meta[:length]
        response['Content-Length'] = meta[:length].to_s
        if response.status == 206
          last = meta[:start] + meta[:length] - 1
          response['Content-Range'] = "bytes #{meta[:start]}-#{last}/#{file.size}"
        end
      else
        response.chunked = true
      end
      response.body = body(response, camera, file, meta, access)
    end

    private

    def metadata(file, params)
      return { status: 200, mime: 'video/mp4' } if params['mode'] == 'convert'

      range = params['range'].to_s
      start, length = Media.range(range, file.size)
      return { status: 416, size: file.size } unless start

      { status: range.empty? ? 200 : 206, start: start, length: length,
        size: file.size, ext: file.ext, mime: TYPES.fetch(file.ext, 'application/octet-stream') }
    end

    def attachment(file)
      ext = Filename::EXTENSIONS.include?(file.ext) ? file.ext : 'bin'
      name = File.basename(file.path).b.gsub(/[^a-zA-Z0-9._~-]/) { |byte| format('%%%02X', byte.ord) }
      "attachment; filename=\"recording.#{ext}\"; filename*=UTF-8''#{name}"
    end

    def body(response, camera, file, meta, access, reply = nil)
      transcode = !meta.key?(:length)
      lambda do |out|
        limit(@slots) do
          LOG.debug(transcode ? :conversion_started : :media_started)
          out.write(reply.json(meta)) if reply
          sent = 0
          send_bytes = lambda do |bytes|
            access.call # Recheck the session and camera grant for each outgoing chunk.
            sent += bytes.bytesize
            raise IOError if !transcode && sent > meta[:length]
            out.write(reply ? reply.frame(bytes) : bytes)
          end
          if transcode
            limit(@encoder) { convert(camera, file, &send_bytes) }
          else
            Storage.open(camera) { |source| source.read(file.path, meta[:start], meta[:length], &send_bytes) }
          end
          raise IOError unless (transcode ? sent.positive? : sent == meta[:length])
          out.write(reply.frame('')) if reply
          LOG.debug(:media_completed)
        end
      rescue ThreadError, Invalid, SystemCallError, IOError, Auth::Error => e
        response.keep_alive = false
        case e
        when ThreadError then LOG.warn(:media_busy)
        when Errno::EPIPE, Errno::ECONNRESET then LOG.debug(:media_closed)
        when Storage::Error then LOG.warn(:media_read_failed, e)
        when Auth::Error, Invalid then LOG.debug(:media_unavailable)
        else LOG.warn(transcode ? :conversion_failed : :media_failed, e)
        end
        # Do not let WEBrick finish a truncated HTTP chunked response.
        raise IOError, 'Media transfer interrupted.'
      end
    end

    def limit(pool)
      pool.push(true, true)
      begin
        yield
      ensure
        pool.pop
      end
    end

    COMMAND = %w[/usr/bin/timeout --foreground --signal=KILL 3600 /usr/bin/ffmpeg -v error -nostdin
                 -protocol_whitelist pipe -format_whitelist mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,avi,h264,hevc
                 -max_pixels 16777216 -max_alloc 134217728 -max_streams 32 -filter_threads 1 -threads 2
                 -i pipe:0 -map 0:V:0 -map 0:a:0? -map_metadata -1 -map_chapters -1
                 -c:v libx264 -preset veryfast -pix_fmt yuv420p -g 48 -threads 2 -c:a aac
                 -movflags frag_keyframe+empty_moov+default_base_moof -f mp4 pipe:1].freeze

    def convert(camera, file)
      # Read and write concurrently. A slow client fills the pipes and throttles
      # the source without creating an intermediate copy of the recording.
      Open3.popen2(*Sandbox.command('media', *COMMAND), pgroup: true, unsetenv_others: true,
                   err: File::NULL, rlimit_core: 0, rlimit_as: 2 * 1024**3) do |input, output, worker|
        input.binmode
        output.binmode
        feeder = Thread.new do
          VideoInput.each_chunk(camera, file) { |bytes| input.write(bytes) }
          nil
        rescue StandardError => e
          e
        ensure
          input.close
        end
        loop do
          begin
            bytes = output.readpartial(65_536)
          rescue EOFError
            break
          end
          yield bytes
        end
        status = worker.value
        raise IOError unless feeder.join(1)
        error = feeder.value
        raise error if error
        raise IOError unless status.success?
      ensure
        begin
          Process.kill('KILL', -worker.pid) if worker.alive?
        rescue Errno::ESRCH
          # The timeout process exited while the browser disconnected.
        end
        feeder&.kill&.join
      end
    end
  end
end
