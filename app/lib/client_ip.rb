# frozen_string_literal: true

require 'ipaddr'

module NVR
  # Puma supplies the TCP peer. Only explicit proxy addresses can report
  # another client or tell the viewer that the browser used HTTPS.
  class ClientIP
    class Rejected < StandardError; end
    class MissingClientAddress < Rejected; end

    PRIVATE_NETWORKS = %w[10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7].map { |cidr| IPAddr.new(cidr) }.freeze

    def initialize(env = ENV)
      # An explicitly empty list selects direct access even on upgrades.
      list = env.fetch('NVR_TRUSTED_PROXIES') { env['NVR_TRUSTED_PROXY'] }.to_s.strip
      @trusted = list.split(',', -1).map { |item| network(item.strip) }
    rescue Rejected
      raise ArgumentError, 'Invalid trusted proxy configuration. Use comma-separated IP addresses or CIDR networks narrower than /0.'
    end

    def local?(env)
      address(env['REMOTE_ADDR']).loopback?
    end

    def secure?(env)
      env['HTTP_X_FORWARDED_PROTO'].to_s.casecmp?('https') && trusted?(address(env['REMOTE_ADDR']))
    end

    def resolve(env)
      peer = address(env['REMOTE_ADDR'])
      return peer.to_s unless trusted?(peer)

      # A chain of trusted proxies alone cannot identify the client. Never
      # fall back to a second identity header when a supplied chain is invalid.
      forwarded = env['HTTP_X_FORWARDED_FOR'].to_s
      real = env['HTTP_X_REAL_IP'].to_s
      raise MissingClientAddress if forwarded.empty? && real.empty?

      hops = forwarded.empty? ? [real] : forwarded.split(',', -1)
      client = hops.map { |hop| address(hop) }.reverse_each.find { |ip| !trusted?(ip) }
      raise Rejected unless client

      client.to_s
    end

    def setup_allowed?(client)
      ip = address(client)
      ip.loopback? || PRIVATE_NETWORKS.any? { |network| network.include?(ip) }
    end

    private

    def trusted?(ip)
      @trusted.any? { |network| network.include?(ip) }
    end

    def literal(value)
      # Reject subnet masks, ports, brackets, scope IDs and host names in
      # address headers. Only HTTP optional whitespace may surround an IP.
      raise Rejected unless /\A[ \t]*[a-fA-F0-9:.]+[ \t]*\z/.match?(value.to_s)
      IPAddr.new(value.strip)
    rescue IPAddr::Error
      raise Rejected
    end

    def address(value)
      ip = literal(value)
      ip.ipv4_mapped? ? ip.native : ip
    end

    def network(value)
      host, prefix = value.split('/', 2)
      ip = literal(host)
      return ip.ipv4_mapped? ? ip.native : ip unless prefix

      raise Rejected unless /\A[1-9][0-9]{0,2}\z/.match?(prefix)
      bits = prefix.to_i
      if ip.ipv4_mapped?
        ip = ip.native
        bits -= 96
      end
      raise Rejected unless bits.between?(1, ip.ipv4? ? 32 : 128)
      ip.mask(bits)
    end
  end
end
