# frozen_string_literal: true

require 'minitest/autorun'
require 'rack/mock_request'
require_relative '../lib/web'

class StreamLinksTest < Minitest::Test
  IP = '192.0.2.1'
  PARAMS = { 'id' => 'a' * 64, 'camera' => 'b' * 24, 'mode' => 'play' }.freeze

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
    defaults = { 'HTTP_HOST' => 'viewer.test', 'REMOTE_ADDR' => IP, 'HTTP_COOKIE' => "nvr_session=#{ticket}",
                 'HTTP_SEC_FETCH_SITE' => 'same-origin' }
    @web.call(Rack::MockRequest.env_for("http://viewer.test#{path}", defaults.merge(headers).compact))
  end

  def test_stream_origin_is_optional_but_must_match_the_actual_http_host_when_supplied
    path = issue
    assert_equal 200, get(path).first
    # LAN HTTP requests can omit both Origin and Fetch Metadata.
    assert_equal 200, get(path, 'HTTP_SEC_FETCH_SITE' => nil).first
    %w[viewer.test archive.example.test:8080 192.168.10.22:3000].each do |host|
      assert_equal 200, get(path, 'HTTP_HOST' => host, 'HTTP_ORIGIN' => "http://#{host}").first
    end
    assert_equal 200, get(path, 'HTTP_HOST' => 'VIEWER.test:80', 'HTTP_ORIGIN' => 'http://viewer.test').first
    assert_equal 200, get(path, 'HTTP_HOST' => '[fd11::2]:3000', 'HTTP_ORIGIN' => 'http://[fd11::2]:3000').first
    assert_equal 403, get(path, 'HTTP_ORIGIN' => 'https://viewer.test').first
    assert_equal 403, get(path, 'HTTP_X_FORWARDED_PROTO' => 'https', 'HTTP_ORIGIN' => 'https://viewer.test').first
    assert_equal 403, get(path, 'HTTP_ORIGIN' => 'http://viewer.test:8080').first
    assert_equal 403, get(path, 'HTTP_HOST' => nil, 'HTTP_ORIGIN' => 'http://viewer.test').first
    assert_equal 403, get(path, 'HTTP_HOST' => 'viewer.test, other.test', 'HTTP_ORIGIN' => 'http://viewer.test, other.test').first
    assert_equal 403, get(path, 'HTTP_X_FORWARDED_HOST' => 'other.test', 'HTTP_ORIGIN' => 'http://other.test').first
  end

  def test_https_stream_via_trusted_proxy_requires_its_secure_cookie
    proxy = '192.0.2.10'
    @web.instance_variable_set(:@clients, NVR::ClientIP.new('NVR_TRUSTED_PROXIES' => proxy))
    path = issue
    headers = { 'REMOTE_ADDR' => proxy, 'HTTP_X_FORWARDED_FOR' => IP, 'HTTP_X_FORWARDED_PROTO' => 'https',
                'HTTP_HOST' => 'viewer.test:443', 'HTTP_ORIGIN' => 'https://viewer.test' }
    assert_equal 403, get(path, headers).first
    headers['HTTP_COOKIE'] = '__Host-nvr_session=session'
    assert_equal 200, get(path, headers).first
    assert_equal 403, get(path, headers.merge('HTTP_ORIGIN' => 'http://viewer.test')).first
  end

  def test_links_are_opaque_and_bound_to_the_same_session_and_client
    path = issue
    assert_match(%r{\A/stream/[0-9a-f]{48}\z}, path)
    refute_equal path, issue
    assert_equal 403, get(path, {}, 'other').first
    assert_equal 403, get(path, 'REMOTE_ADDR' => '192.0.2.2').first
    assert_equal 403, get(path, 'HTTP_SEC_FETCH_SITE' => 'cross-site').first
    assert_equal 403, get(path, 'HTTP_ORIGIN' => 'http://other.invalid').first
    assert_equal 403, get(path + '/private.mp4').first
    assert_equal 404, get('/media/download/private.mp4').first
    status, headers, = get(path, 'HTTP_RANGE' => 'bytes=10-19')
    assert_equal 206, status
    assert_equal 'bytes 10-19/120', headers['content-range']
    assert_equal 'no-store', headers['cache-control']
    @user.clear
    assert_equal 403, get(path).first
  end

  def test_download_permissions_and_camera_access_apply_at_issue_and_use
    assert_raises(NVR::Invalid) { issue('unknown') }
    download = issue('download')
    assert_includes get(download)[1]['content-disposition'], 'attachment'
    @user['download'] = false
    assert_raises(NVR::Auth::Error) { issue('download') }
    assert_equal 403, get(download).first
    play = issue
    assert_equal 200, get(play).first
    @user['cameras'].clear
    assert_equal 403, get(play).first
    assert_raises(NVR::Invalid) { issue }
  end

  def test_expiry_and_bounded_storage
    now = 100
    @links.stub(:clock, -> { now }) do
      play, download = issue, issue('download')
      now += 90
      assert_equal 403, get(download).first
      assert_equal 200, get(play).first
      now += 3600
      assert_equal 403, get(play).first
      first = issue
      NVR::StreamLinks::CAPACITY.times { issue }
      assert_equal 403, get(first).first
    end
  end
end
