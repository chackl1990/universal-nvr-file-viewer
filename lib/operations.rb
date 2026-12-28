# frozen_string_literal: true

require_relative 'sandbox'

module NVR
  class Operations
    def initialize
      @started = Time.now.to_i
      version = IO.popen(Sandbox.command('media', '/usr/bin/ffmpeg', '-version'), unsetenv_others: true, &:read)
      raise 'FFmpeg failed to start under the media profile.' unless $?.success? && !version.empty?

      @ffmpeg = version.lines.first.split.take(3).join(' ')
      @landlock = Integer(ENV.fetch('NVR_LANDLOCK_ABI', '0'))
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
      { ruby: RUBY_VERSION, ffmpeg: @ffmpeg, landlock: @landlock, started: @started,
        generated: library.generated, limit: Library::MAX_TEMP,
        writes: writes, warning: writes - @baseline >= @budget,
        rss: File.read('/proc/self/status')[/^VmRSS:\s+(\d+)/, 1].to_i * 1024 }
    end
  end
end
