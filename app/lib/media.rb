# frozen_string_literal: true

require_relative 'library'
require_relative 'sandbox'

module NVR
  class Media
    TYPES = { 'mp4' => 'video/mp4', 'm4v' => 'video/mp4', 'webm' => 'video/webm',
              'mkv' => 'video/x-matroska', 'mov' => 'video/quicktime', 'ts' => 'video/mp2t' }.freeze

    def self.range(header, size)
      return [0, size] if header.empty?
      match = /\Abytes=(\d{0,19})-(\d{0,19})\z/.match(header)
      return unless match
      left, right = match.captures
      start = left.empty? ? [size - right.to_i, 0].max : left.to_i
      last = left.empty? || right.empty? ? size - 1 : [size - 1, right.to_i].min
      [start, last - start + 1] if start <= last
    end

    def initialize(library)
      @library = library
      @slots = SizedQueue.new(4)
      @encoder = SizedQueue.new(1)
    end

    def stream(response, reply, params, &access)
      camera, file = access.call
      transcode = params['mode'] == 'convert'
      range = transcode ? '' : params['range'].to_s
      start, length = Media.range(range, file.size)
      return reply.json(status: 416, size: file.size) unless start
      metadata = { status: range.empty? ? 200 : 206, start: start, length: length,
                   size: file.size, ext: file.ext, mime: TYPES.fetch(file.ext, 'application/octet-stream') }
      metadata = { status: 200, mime: 'video/mp4' } if transcode
      response.chunked = true
      lambda do |out|
        limit(@slots) do
          out.write(reply.json(metadata))
          send_bytes = lambda do |bytes|
            access.call # revocation also applies to an open connection
            out.write(reply.frame(bytes))
          end
          if transcode
            limit(@encoder) do
              @library.with_video(camera, file) { |path, _| convert(path, &send_bytes) }
            end
          else
            Storage.open(camera) { |source| source.read(file.path, start, length, &send_bytes) }
          end
          out.write(reply.frame(''))
        end
      rescue ThreadError, Invalid, SystemCallError, IOError, Auth::Error
        # A truncated stream is rejected at the browser. No plaintext fallback.
        response.keep_alive = false
      end
    end

    private

    def limit(pool)
      pool.push(true, true)
      begin
        yield
      ensure
        pool.pop
      end
    end

    def convert(path)
      args = %w[/usr/bin/timeout --signal=KILL 3600 /usr/bin/ffmpeg -v error -nostdin
                -protocol_whitelist fd -format_whitelist mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,avi,h264,hevc
                -max_pixels 16777216 -threads 2 -fd 0 -i fd: -map 0:V:0 -map 0:a:0?
                -c:v libx264 -preset veryfast -pix_fmt yuv420p -g 48 -threads 2
                -c:a aac -movflags frag_keyframe+empty_moov+default_base_moof -f mp4 pipe:1]
      File.open(path, 'rb') do |source|
        IO.popen(Sandbox.command('media', *args), 'rb', in: source, err: File::NULL, unsetenv_others: true, pgroup: true) do |pipe|
          while (bytes = pipe.read(65_536))
            yield bytes
          end
        ensure
          Process.kill('TERM', -pipe.pid) unless pipe.eof?
        end
        raise IOError unless $?.success?
      end
    end
  end
end
