# frozen_string_literal: true

require 'logger'
require_relative 'service_output'

module NVR
  # Adapted from the supplied Log class. Use an allowlist instead of attempting
  # to redact arbitrary HTTP bodies, NAS errors, exception messages or paths.
  class Log
    include Logger::Severity
    include ServiceOutput
    LEVELS = %w[DEBUG INFO WARN ERROR CRITICAL UNKNOWN].freeze
    MESSAGES = {
      invalid_level: 'Invalid NVR_LOG_LEVEL. Using WARN.',
      invalid_retention: 'Invalid NVR_LOG_RETENTION_DAYS. Using 30 days.',
      rotation_failed: 'Could not rotate private log files. Check permissions and free space.',
      diagnostic: 'Service diagnostic details withheld.',
      landlock_off: 'Landlock ABI 3 or newer unavailable. Running in auto mode without isolation.',
      landlock_failed: 'Landlock setup failed. Check the kernel ABI, permissions and NVR_LANDLOCK.',
      admin_disabled: 'Caddy admin endpoint disabled.',
      cpu_detection: 'Could not detect the container CPU limit.',
      quic_buffer: 'Could not increase the QUIC UDP buffer to the requested size.',
      http3_listener: 'Enabling the HTTP/3 listener.',
      proxy_ready: 'HTTPS server running.',
      proxy_configured: 'Serving the initial configuration.',
      proxy_stopping: 'HTTPS server received a shutdown signal.',
      proxy_stopped: 'HTTPS server stopped.',
      certificate_management: 'Automatic TLS certificate management enabled.',
      certificate_ready: 'Obtained a TLS certificate.',
      certificate_failed: 'Could not obtain a TLS certificate.',
      certificate_retry: 'Retrying certificate management.',
      tls_failed: 'TLS operation failed. Check the certificate and storage.',
      proxy_diagnostic: 'HTTPS server diagnostic details withheld.',
      proxy_failed: 'HTTPS server failure. Check the listener, configuration and TLS storage.',
      upstream_failed: 'HTTPS upstream request failed.',
      child_failed: 'A viewer process exited unexpectedly.',
      invalid_endpoint: 'Check the HTTPS URL in NVR_ORIGIN and the listener port in NVR_PORT.',
      scan_complete: 'Checked the camera index for missing previews.',
      preview_failed: 'Could not generate a preview. The next scheduled scan will retry.',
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

    def initialize(level: ENV.fetch('NVR_LOG_LEVEL', 'warn'), file: ENV.fetch('NVR_LOG_FILE', 'false'),
                   retention: ENV.fetch('NVR_LOG_RETENTION_DAYS', '30'), directory: '/data/logs',
                   clock: -> { Time.now.utc }, relay: nil)
      @mutex = Mutex.new
      @clock = clock
      @relay = relay
      name = level.to_s.strip.upcase
      @level = name == 'FATAL' ? FATAL : LEVELS.first(5).index(name)
      unless @level
        @level = WARN
        warn(:invalid_level)
      end
      return if @relay || file.to_s.downcase != 'true'

      days = Integer(retention.to_s, 10, exception: false)
      unless days&.positive?
        warn(:invalid_retention)
        days = 30
      end
      require_relative 'log_files'
      @files = LogFiles.new(directory, days)
    end

    LEVELS.each_with_index do |label, severity|
      define_method(label.downcase) do |event, error = nil|
        add(severity, event, error)
      end
      define_method("#{label.downcase}?") { severity >= @level }
    end
    alias puts info
    alias fatal critical
    alias fatal? critical?

    def add(severity, event, error = nil)
      severity = FATAL if severity == UNKNOWN
      return if severity < @level

      location = caller_locations(1, 3).find { |item| item.path != __FILE__ }
      script = File.basename(location&.path || 'log.rb')
      event = :diagnostic unless MESSAGES.key?(event)
      exception = error.class.name if error.is_a?(Exception)
      return report(severity, script, event, exception) unless @relay

      @mutex.synchronize do
        @relay.write(JSON.generate([severity, script, event, exception]) + "\n")
        @relay.flush
      end
    end
    alias log add

    # Process old files at startup and after midnight even on a quiet server.
    def maintain
      return unless @files
      @mutex.synchronize { rotate(@clock.call) }
    end

    def file?
      !!@files
    end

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

    def console(line)
      $stderr.write(line)
      $stderr.flush
    rescue SystemCallError, IOError
      nil
    end

    def report(severity, script, event, exception = nil)
      return if severity < @level
      return if severity < WARN && !@files

      message = MESSAGES.fetch(event, MESSAGES[:diagnostic])
      message = "#{message} (#{exception})" if /\A[A-Z][a-zA-Z0-9_:]{0,80}\z/.match?(exception.to_s)
      @mutex.synchronize do
        now = @clock.call
        line = format_line(now, severity, script, message)
        console(line) if severity >= WARN
        next unless @files

        rotate(now)
        @files.append(now, line)
      rescue SystemCallError, IOError
        @files = nil
        console(format_line(now, ERROR, 'log.rb', MESSAGES[:file_disabled]))
      end
    end

    def rotate(now)
      @files.rotate(now)
    rescue SystemCallError, IOError, Zlib::Error
      console(format_line(now, ERROR, 'log.rb', MESSAGES[:rotation_failed]))
    end
  end

  LOG = Log.new(relay: ENV['NVR_LOG_RELAY'] == '1' ? $stdout : nil)
end
