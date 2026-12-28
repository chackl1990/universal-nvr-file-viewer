# frozen_string_literal: true

module NVR
  class Operations
    def initialize
      @started = Time.now.to_i
      @ffmpeg = IO.popen(['/usr/bin/ffmpeg', '-version'], &:read).lines.first.split.take(3).join(' ')
      @day = Date.today
      @baseline = 0
      @budget = Integer(ENV.fetch('NVR_DAILY_WRITE_MIB', '1024')) * 1_048_576
    end

    def snapshot(library)
      writes = File.read('/proc/self/io')[/^write_bytes: (\d+)/, 1].to_i
      if @day != Date.today
        @day = Date.today
        @baseline = writes
      end
      { ruby: RUBY_VERSION, ffmpeg: @ffmpeg, started: @started,
        generated: library.generated, limit: Library::MAX_TEMP,
        writes: writes, warning: writes - @baseline >= @budget,
        rss: File.read('/proc/self/status')[/^VmRSS:\s+(\d+)/, 1].to_i * 1024 }
    end
  end
end
