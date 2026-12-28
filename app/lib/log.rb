# frozen_string_literal: true

require 'logger'

module NVR
  # Adapted from the supplied Log class. Use an allowlist instead of attempting
  # to redact arbitrary HTTP bodies, NAS errors, exception messages or paths.
  class Log
    include Logger::Severity
    LEVELS = %w[DEBUG INFO WARN ERROR FATAL UNKNOWN].freeze
    MESSAGES = {
      invalid_level: 'Invalid NVR_LOG_LEVEL. Using INFO.',
      file_disabled: 'Cannot write the private daily log. Continuing with console output only.',
      starting: 'Starting the viewer service.',
      ready: 'Viewer service is listening.',
      stopped: 'Viewer service stopped.',
      service_failed: 'Viewer service failed. Check the installation, configuration and permissions.',
      http_failure: 'HTTP server failure.',
      missing_client: 'HTTP 403. Missing forwarded client address. Check NVR_TRUSTED_PROXIES and the legacy NVR_TRUSTED_PROXY setting.',
      invalid_client: 'HTTP 403. Invalid client address or no untrusted client in the proxy chain.',
      request_failed: 'Request failed.',
      scan_failed: 'Camera scan incomplete. Check the camera status in the administration panel.',
      cleanup_failed: 'Could not clean up the thumbnail cache.',
      worker_failed: 'Background processing stopped.',
      media_started: 'Streaming an original recording.',
      conversion_started: 'Starting compatibility playback.',
      media_completed: 'Media transfer completed.',
      media_busy: 'Media transfer or encoder limit reached.',
      media_closed: 'Media connection closed early.',
      media_unavailable: 'Media access expired or the recording became unavailable.',
      media_read_failed: 'Could not read the recording from storage.',
      conversion_failed: 'Compatibility playback failed. Check the source and codec.',
      media_failed: 'Media transfer interrupted.'
    }.freeze

    attr_reader :level

    def initialize(level: ENV.fetch('NVR_LOG_LEVEL', 'info'), file: ENV.fetch('NVR_LOG_FILE', 'false'),
                   directory: '/data/logs', clock: -> { Time.now.utc })
      @mutex = Mutex.new
      @clock = clock
      @directory = directory if file.to_s.downcase == 'true'
      @level = LEVELS.first(5).index(level.to_s.strip.upcase)
      unless @level
        @level = INFO
        warn(:invalid_level)
      end
    end

    LEVELS.each_with_index do |label, severity|
      define_method(label.downcase) do |event, error = nil|
        add(severity, event, error)
      end
      define_method("#{label.downcase}?") { severity >= @level }
    end
    alias puts info

    def add(severity, event, error = nil)
      return if severity < @level

      script = caller_locations(1, 3).find { |location| location.path != __FILE__ }
      script = File.basename(script&.path || 'log.rb')
      message = MESSAGES.fetch(event, 'Diagnostic details withheld.')
      message = "#{message} (#{error.class.name})" if error.is_a?(Exception)
      @mutex.synchronize do
        now = @clock.call
        line = format_line(now, severity, script, message)
        console(severity, line)
        append(now, line) if @directory
      end
    end
    alias log add

    # WEBrick writes arbitrary strings via <<, including raw exception details.
    def <<(_line)
      fatal(:http_failure)
    end
    alias write <<

    private

    def format_line(time, severity, script, message)
      label = "[#{LEVELS.fetch(severity)}]".ljust(7)
      "#{time.strftime('%Y-%m-%d %H:%M:%S')} UTC #{label} [#{script}] - #{message}\n"
    end

    def console(severity, line)
      stream = severity >= WARN ? $stderr : $stdout
      stream.write(line)
      stream.flush
    rescue SystemCallError, IOError
      nil
    end

    def append(now, line)
      File.open(@directory, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |dir|
        stat = dir.stat
        raise IOError unless stat.directory? && stat.uid == Process.euid && stat.mode & 0o7777 == 0o700

        path = "/proc/self/fd/#{dir.fileno}/nvr-#{now.strftime('%Y-%m-%d')}.log"
        flags = File::WRONLY | File::CREAT | File::APPEND | File::NOFOLLOW | File::NONBLOCK
        File.open(path, flags, 0o600) do |io|
          stat = io.stat
          raise IOError unless stat.file? && stat.nlink == 1 && stat.uid == Process.euid && stat.mode & 0o7777 == 0o600

          io.write(line)
        end
      end
    rescue SystemCallError, IOError
      @directory = nil
      console(ERROR, format_line(now, ERROR, 'log.rb', MESSAGES.fetch(:file_disabled)))
    end
  end

  LOG = Log.new
end
