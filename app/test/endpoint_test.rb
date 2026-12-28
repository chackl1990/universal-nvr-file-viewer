# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/endpoint'

class EndpointTest < Minitest::Test
  def test_private_https_endpoint
    endpoint = NVR::Endpoint.new({})
    assert_equal 'https://10.0.0.10:3000', endpoint.origin
    assert_equal '10.0.0.10', endpoint.host
    assert_equal 3000, endpoint.port
  end

  def test_alternate_browser_origin
    assert_equal 'https://camera.home.arpa', NVR::Endpoint.new(
      'NVR_ORIGIN' => 'https://camera.home.arpa:443/', 'NVR_PORT' => '443'
    ).origin
    assert_equal 'fd11::2', NVR::Endpoint.new('NVR_ORIGIN' => 'https://[fd11::2]:3000').host
  end

  def test_invalid_or_insecure_configuration
    %w[http://localhost:3000 https://localhost https://localhost:3000/path
       https://user@localhost:3000 https://localhost:3000?x=1 https://localhost:3000#frag
       https://*:3000].each do |origin|
      assert_raises(ArgumentError, URI::InvalidURIError) { NVR::Endpoint.new('NVR_ORIGIN' => origin) }
    end
    %w[0 3100 65536].each do |port|
      assert_raises(ArgumentError) { NVR::Endpoint.new('NVR_PORT' => port) }
    end
  end
end
