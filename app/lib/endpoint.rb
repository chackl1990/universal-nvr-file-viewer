# frozen_string_literal: true

require 'uri'

module NVR
  # This URL supplies the installation link and local certificate name.
  # A proxy can forward other browser names and ports to the same listener.
  class Endpoint
    attr_reader :host, :port, :origin, :listener

    def initialize(env = ENV)
      @port = Integer(env.fetch('NVR_PORT', '3000'), 10)
      raw = env.fetch('NVR_ORIGIN', "https://10.0.0.10:#{@port}").delete_suffix('/')
      uri = URI.parse(raw)
      unless uri.is_a?(URI::HTTPS) && uri.hostname && (1..65_535).cover?(uri.port) &&
             (1..65_535).cover?(@port) && @port != 3100 &&
             raw.match?(%r{\Ahttps://(?:[a-zA-Z0-9.-]+|\[[a-fA-F0-9:]+\])(?::\d+)?\z})
        raise ArgumentError, 'Use an HTTPS URL without a path for NVR_ORIGIN or leave it unset. NVR_PORT must be 1–65535 except 3100.'
      end
      @host = uri.hostname.downcase
      @origin = "https://#{uri.host.downcase}" + (uri.port == 443 ? '' : ":#{uri.port}")
      @listener = "https://#{uri.host.downcase}:#{@port}"
    end
  end
end
