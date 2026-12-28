# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/web'

class StreamLinksTest < Minitest::Test
  IP = '192.0.2.1'
  PARAMS = { 'id' => 'a' * 64, 'camera' => 'b' * 24, 'mode' => 'play' }.freeze

  Request = Struct.new(:path, :headers, :ticket) do
    def [](name)
      headers[name]
    end

    def request_method
      'GET'
    end

    def cookies
      [WEBrick::Cookie.new('session', ticket)]
    end

    def peeraddr
      [nil, nil, nil, '127.0.0.1']
    end
  end

  def setup
    @links = NVR::StreamLinks.new
    @web = NVR::Web.allocate
    @web.instance_variable_set(:@links, @links)
    @web.instance_variable_set(:@clients, NVR::ClientIP.new({}))
    @web.instance_variable_set(:@media, NVR::Media.new(nil))
    @user = { 'download' => true, 'cameras' => [PARAMS['camera']] }
    user = @user
    auth = Object.new
    auth.define_singleton_method(:current) { |_ticket, _ip| user unless user.empty? }
    @web.instance_variable_set(:@auth, auth)
    library = Object.new
    library.define_singleton_method(:lookup) do |u, camera, id|
      raise NVR::Invalid unless u['cameras'].include?(camera) && id == PARAMS['id']
      [{}, NVR::Recording.new(path: 'private.mp4', ext: 'mp4', size: 120)]
    end
    @web.instance_variable_set(:@library, library)
  end

  def issue(mode = 'play')
    @web.send(:dispatch, 'stream_link', PARAMS.merge('mode' => mode), 'session', IP, nil, nil).fetch(:url)
  end

  def get(path, headers = {}, ticket = 'session')
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
    defaults = { 'host' => 'viewer.test', 'x-nvr-peer' => IP, 'sec-fetch-site' => 'same-origin' }
    @web.call(Request.new(path, defaults.merge(headers), ticket), response)
    response
  end

  def test_stream_origin_is_optional_but_must_match_the_actual_https_host_when_supplied
    path = issue
    assert_equal 200, get(path).status
    %w[viewer.test archive.example.test:8443 192.168.10.22:3000].each do |host|
      assert_equal 200, get(path, 'host' => host, 'origin' => "https://#{host}").status
    end
    assert_equal 200, get(path, 'host' => 'VIEWER.test:443', 'origin' => 'https://viewer.test').status
    assert_equal 200, get(path, 'host' => '[fd11::2]:8443', 'origin' => 'https://[fd11::2]:8443').status
    assert_equal 403, get(path, 'origin' => 'http://viewer.test').status
    assert_equal 403, get(path, 'origin' => 'https://viewer.test:8443').status
    assert_equal 403, get(path, 'host' => nil, 'origin' => 'https://viewer.test').status
    assert_equal 403, get(path, 'host' => 'viewer.test, other.test', 'origin' => 'https://viewer.test, other.test').status
    assert_equal 403, get(path, 'x-forwarded-host' => 'other.test', 'origin' => 'https://other.test').status
  end

  def test_links_are_opaque_and_bound_to_the_same_session_and_client
    path = issue
    assert_match(%r{\A/stream/[0-9a-f]{48}\z}, path)
    refute_equal path, issue
    assert_equal 403, get(path, {}, 'other').status
    assert_equal 403, get(path, 'x-nvr-peer' => '192.0.2.2').status
    assert_equal 403, get(path, 'sec-fetch-site' => 'cross-site').status
    assert_equal 403, get(path, 'origin' => 'https://other.invalid').status
    assert_equal 403, get(path + '/private.mp4').status
    assert_equal 404, get('/media/download/private.mp4').status
    response = get(path, 'range' => 'bytes=10-19')
    assert_equal 206, response.status
    assert_equal 'bytes 10-19/120', response['content-range']
    assert_equal 'no-store', response['cache-control']
    @user.clear
    assert_equal 403, get(path).status
  end

  def test_download_permissions_and_camera_access_apply_at_issue_and_use
    assert_raises(NVR::Invalid) { issue('unknown') }
    download = issue('download')
    assert_includes get(download)['content-disposition'], 'attachment'
    @user['download'] = false
    assert_raises(NVR::Auth::Error) { issue('download') }
    assert_equal 403, get(download).status
    play = issue
    assert_equal 200, get(play).status
    @user['cameras'].clear
    assert_equal 403, get(play).status
    assert_raises(NVR::Invalid) { issue }
  end

  def test_expiry_and_bounded_storage
    now = 100
    @links.stub(:clock, -> { now }) do
      play, download = issue, issue('download')
      now += 90
      assert_equal 403, get(download).status
      assert_equal 200, get(play).status
      now += 3600
      assert_equal 403, get(play).status
      first = issue
      NVR::StreamLinks::CAPACITY.times { issue }
      assert_equal 403, get(first).status
    end
  end
end
