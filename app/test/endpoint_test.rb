# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require_relative '../lib/endpoint'

class EndpointTest < Minitest::Test
  def test_host_port_and_installation_link
    endpoint = NVR::Endpoint.new({})
    assert_equal 'http://10.0.0.10:3000', endpoint.origin
    assert_equal 3000, endpoint.port
    assert_equal 'http://192.168.1.50', NVR::Endpoint.new('NVR_BIND' => '192.168.1.50', 'NVR_PORT' => '80').origin
    assert_equal 'http://[fd11::2]:4000', NVR::Endpoint.new('NVR_BIND' => 'fd11::2', 'NVR_PORT' => '4000').origin
  end

  def test_invalid_configuration
    %w[example.org 192.0.2.0/24 127.0.0.1:8080].each do |ip|
      assert_raises(ArgumentError) { NVR::Endpoint.new('NVR_BIND' => ip) }
    end
    %w[0 65536 -1 3_000 08000].each do |port|
      assert_raises(ArgumentError) { NVR::Endpoint.new('NVR_PORT' => port) }
    end
  end

  def test_probe_connects_to_puma_loopback_on_the_configured_port
    probe = File.expand_path('../bin/probe', __dir__)
    script = <<~'SH'
      curl() {
        for arg do last=$arg; done
        [ "$last" = 'http://127.0.0.1:4000/ready' ] || return 1
        printf '%s' "$BODY"
        return "$STATUS"
      }
      . "$1"
    SH
    run = lambda do |body, status = 0|
      env = { 'NVR_PORT' => '4000', 'BODY' => body, 'STATUS' => status.to_s }
      Open3.capture3(env, 'sh', '-c', script, 'test', probe).last.success?
    end
    assert run.call('OK|200')
    refute run.call('OK|200', 28)
    refute run.call('Unavailable|503')
    refute run.call('OK|302')
    refute run.call('Unexpected|200')
  end
end
