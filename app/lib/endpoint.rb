# frozen_string_literal: true

require 'ipaddr'

module NVR
  # Docker publishes the port on the host address. Puma listens on the
  # container network so the same port also works for the loopback probe.
  class Endpoint
    attr_reader :port, :origin

    def initialize(env = ENV)
      raw = env.fetch('NVR_PORT', '3000')
      unless /\A[1-9][0-9]{0,4}\z/.match?(raw) && raw.to_i <= 65_535
        raise ArgumentError, 'NVR_PORT must be a port number from 1 to 65535.'
      end
      @port = raw.to_i
      host = env.fetch('NVR_BIND', '10.0.0.10')
      raise ArgumentError, 'NVR_BIND must be a single IP address.' if host.include?('/')
      ip = IPAddr.new(host)
      @origin = "http://#{ip.ipv6? ? "[#{ip}]" : ip}" + (port == 80 ? '' : ":#{port}")
    end
  end
end
