# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'open3'
require_relative '../lib/endpoint'

class EndpointTest < Minitest::Test
  def test_private_https_endpoint
    endpoint = NVR::Endpoint.new({})
    assert_equal 'https://10.0.0.10:3000', endpoint.origin
    assert_equal '10.0.0.10', endpoint.host
    assert_equal 3000, endpoint.port
    assert_equal endpoint.origin, endpoint.listener
  end

  def test_alternate_browser_origin
    assert_equal 'https://camera.home.arpa', NVR::Endpoint.new(
      'NVR_ORIGIN' => 'https://camera.home.arpa:443/', 'NVR_PORT' => '443'
    ).origin
    assert_equal 'fd11::2', NVR::Endpoint.new('NVR_ORIGIN' => 'https://[fd11::2]:3000').host
  end

  def test_optional_url_does_not_change_the_listener_port
    endpoint = NVR::Endpoint.new('NVR_ORIGIN' => 'https://Viewer.home.arpa:443/')
    assert_equal 'https://viewer.home.arpa', endpoint.origin
    assert_equal 'viewer.home.arpa', endpoint.host
    assert_equal 'https://viewer.home.arpa:3000', endpoint.listener
    assert_equal 3000, endpoint.port

    alt = NVR::Endpoint.new('NVR_ORIGIN' => 'https://[fd11::2]:8443', 'NVR_PORT' => '4000')
    assert_equal 'https://[fd11::2]:8443', alt.origin
    assert_equal 'https://[fd11::2]:4000', alt.listener
  end

  def test_caddy_provisions_only_local_certificates_without_restricting_http_hosts
    endpoint = NVR::Endpoint.new({})
    env = { 'NVR_LISTENER' => endpoint.listener, 'NVR_TLS_NAME' => endpoint.host, 'NVR_PORT' => endpoint.port.to_s }
    out, err, status = Open3.capture3(env, '/usr/bin/caddy', 'adapt', '--config', '/app/Caddyfile', '--adapter', 'caddyfile')
    assert status.success?, err
    apps = JSON.parse(out).fetch('apps')
    server, = apps.dig('http', 'servers').values
    assert_equal [':3000'], server.fetch('listen')
    refute_match(/"host":/, server.fetch('routes').to_json)
    assert_equal %w[10.0.0.10 nvr.internal], apps.dig('tls', 'certificates', 'automate').sort
  end

  def test_invalid_or_insecure_configuration
    %w[http://localhost:3000 https://localhost:0 https://localhost:65536 https://localhost:3000/path
       https://user@localhost:3000 https://localhost:3000?x=1 https://localhost:3000#frag
       https://*:3000].each do |origin|
      assert_raises(ArgumentError, URI::InvalidURIError) { NVR::Endpoint.new('NVR_ORIGIN' => origin) }
    end
    %w[0 3100 65536].each do |port|
      assert_raises(ArgumentError) { NVR::Endpoint.new('NVR_PORT' => port) }
    end
  end
end
