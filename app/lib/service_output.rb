# frozen_string_literal: true

require 'json'
require 'logger'

module NVR
  # Never copy raw Caddy entries or process diagnostics into Docker logs.
  # They can contain request headers, cookies, client addresses and paths.
  module ServiceOutput
    include Logger::Severity

    CADDY_MESSAGES = {
      'admin endpoint disabled' => :admin_disabled,
      'failed to set GOMAXPROCS' => :cpu_detection,
      'enabling HTTP/3 listener' => :http3_listener,
      'server running' => :proxy_ready,
      'serving initial configuration' => :proxy_configured,
      'enabling automatic TLS certificate management' => :certificate_management,
      'certificate obtained successfully' => :certificate_ready,
      'shutdown complete' => :proxy_stopped,
      'could not get certificate from issuer' => :certificate_failed,
      'will retry' => :certificate_retry
    }.freeze
    CADDY_LEVELS = { 'debug' => DEBUG, 'info' => INFO, 'warn' => WARN, 'error' => ERROR,
                     'fatal' => FATAL, 'panic' => FATAL, 'dpanic' => FATAL, 'critical' => FATAL }.freeze

    def follow(io, source)
      Thread.new do
        # Bound memory even on malformed or unterminated diagnostics.
        while (line = io.gets("\n", 65_536))
          unless line.end_with?("\n")
            line = io.gets("\n", 65_536) until !line || line.end_with?("\n")
            report(ERROR, source, :diagnostic)
            next
          end
          ingest(line, source)
        end
      ensure
        io.close
      end
    end

    def ingest(line, source)
      if line.start_with?('Landlock')
        auto = line.include?('WARNING: auto mode is running without Landlock.')
        return report(auto ? WARN : FATAL, 'landlock', auto ? :landlock_off : :landlock_failed)
      end

      entry = JSON.parse(line, max_nesting: 12)
      if source == 'caddy' && entry.is_a?(Hash)
        severity = CADDY_LEVELS.fetch(entry['level'], ERROR)
        message = entry['msg'].to_s
        event = CADDY_MESSAGES[message]
        event ||= :proxy_stopping if message.start_with?('exiting; byeee')
        event ||= :quic_buffer if message.start_with?('failed to sufficiently increase')
        event ||= :upstream_failed if entry['logger'] == 'http.log.error'
        event ||= :tls_failed if severity >= WARN && entry['logger'].to_s.start_with?('tls')
        return if !event && severity < WARN

        report(severity, source, event || :proxy_diagnostic)
      elsif source == 'ruby' && entry.is_a?(Array) && entry.length == 4
        severity, script, event, exception = entry
        unless severity.is_a?(Integer) && severity.between?(DEBUG, FATAL) &&
               /\A[a-z_]{1,48}(?:\.rb)?\z/.match?(script.to_s) && event.is_a?(String) && event.size <= 64
          return report(ERROR, source, :diagnostic)
        end
        report(severity, script, event.to_sym, exception.to_s)
      else
        report(ERROR, source, :diagnostic)
      end
    rescue JSON::ParserError, EncodingError, ArgumentError
      report(ERROR, source, source == 'caddy' ? :proxy_failed : :diagnostic)
    end
  end
end
