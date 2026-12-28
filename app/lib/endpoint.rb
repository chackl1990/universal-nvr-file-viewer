# frozen_string_literal: true

require 'uri'

module NVR
  # The public origin also configures the Caddy site label. Only accept a
  # literal HTTPS origin with the published port, never arbitrary Caddy syntax.
  class Endpoint
    attr_reader :host, :port, :origin

    def initialize(env = ENV)
      @port = Integer(env.fetch('NVR_PORT', '3000'), 10)
      raw = env.fetch('NVR_ORIGIN', "https://10.0.0.10:#{@port}").delete_suffix('/')
      uri = URI.parse(raw)
      @host = uri.hostname
      unless uri.is_a?(URI::HTTPS) && @host && uri.port == @port && (1..65_535).cover?(@port) &&
             @port != 3100 && raw.match?(%r{\Ahttps://(?:[a-zA-Z0-9.-]+|\[[a-fA-F0-9:]+\])(?::\d+)?\z})
        raise ArgumentError, 'Set NVR_ORIGIN to an HTTPS origin matching NVR_PORT. Port 3100 is reserved.'
      end
      @origin = "https://#{uri.host.downcase}" + (@port == 443 ? '' : ":#{@port}")
    end
  end
end
