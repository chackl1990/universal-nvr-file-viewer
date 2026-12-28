# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/store'
require_relative '../lib/web'

class ClientIPTest < Minitest::Test
  ClientIP = NVR::ClientIP
  PROXIES = ' 192.0.2.10 , 192.0.2.32/28, 2001:db8:de::/48 '
  Request = Struct.new(:path, :peeraddr, :headers, :request_method, :body) do
    def [](name)
      headers[name]
    end

    def cookies
      []
    end
  end

  def setup
    @clients = ClientIP.new('NVR_TRUSTED_PROXIES' => PROXIES)
  end

  def test_backend_accepts_only_local_caddy_and_requires_peer_header
    assert_raises(ClientIP::Rejected) { resolve(nil) }
    assert_raises(ClientIP::Rejected) { resolve('10.0.0.1', socket: '10.0.0.5') }
    assert_equal '192.0.2.1', resolve('::ffff:192.0.2.1', socket: '::1')
    assert_equal '192.0.2.1', resolve('192.0.2.1', socket: '::ffff:127.0.0.1')
    assert_nil @clients.resolve(request('/ready', nil))
    assert_raises(ClientIP::Rejected) { @clients.resolve(request('/ready', nil, socket: '10.0.0.5')) }
  end

  def test_untrusted_peer_cannot_choose_its_identity
    assert_equal '192.0.2.31', resolve('192.0.2.31', '127.0.0.1', '10.0.0.1')
    assert_equal '192.0.2.48', resolve('192.0.2.48', 'bad input', '10.0.0.1')
    assert_equal '2001:db8:df::1', resolve('2001:db8:df::1', '::1')
    @clients = ClientIP.new({})
    assert_equal '192.0.2.10', resolve('192.0.2.10', '::1', '127.0.0.1')
  end

  def test_rightmost_untrusted_address_wins_over_spoofed_prefix_and_real_ip
    forwarded = '127.0.0.1, ::ffff:203.0.113.8, 2001:db8:de::10, 192.0.2.47'
    assert_equal '203.0.113.8', resolve('::ffff:192.0.2.10', forwarded, '10.0.0.8')
    assert_equal 'fd00::7', resolve('192.0.2.32', nil, 'fd00::7')
    assert_equal '10.0.0.9', resolve('2001:db8:de::1', '', '::ffff:10.0.0.9')
    assert_equal '2001:db8::8', resolve('192.0.2.10', '2001:db8::8')
  end

  def test_legacy_setting_and_mapped_network
    @clients = ClientIP.new('NVR_TRUSTED_PROXY' => '::ffff:192.0.2.0/120')
    assert_equal '10.1.1.1', resolve('192.0.2.10', '10.1.1.1')
    @clients = ClientIP.new('NVR_TRUSTED_PROXY' => '192.0.2.10', 'NVR_TRUSTED_PROXIES' => '192.0.2.20')
    assert_equal '192.0.2.10', resolve('192.0.2.10', '10.1.1.1')
  end

  def test_direct_lan_access_after_clearing_proxy_list
    Dir.mktmpdir do |dir|
      store = NVR::Store.new(data: dir, config: dir, keys: dir, create: true)
      auth = NVR::Auth.new(store)
      peer = '10.0.0.42'
      legacy = { 'NVR_TRUSTED_PROXY' => '10.0.0.0/24' }
      @clients = ClientIP.new(legacy)
      web = build_web(store, auth)
      _, log = capture_io do
        %w[/ /setup].each do |path|
          denied = send_request(web, request(path, peer, '', ''))
          assert_equal 403, denied.status
          assert_includes denied.body, 'trusted proxy list'
          refute_includes denied.body, peer
        end
      end
      assert_includes log, 'NVR_TRUSTED_PROXIES'
      refute_includes log, peer

      @clients = ClientIP.new(legacy.merge('NVR_TRUSTED_PROXIES' => ''))
      web = build_web(store, auth)
      assert_equal peer, resolve(peer, '127.0.0.1')
      assert_equal 200, send_request(web, request('/', peer)).status
      assert_equal 200, send_request(web, request('/setup', peer)).status
      assert_equal 403, send_request(web, request('/setup', '203.0.113.8', peer)).status
    ensure
      store&.close
    end
  end

  def test_invalid_forwarded_addresses_never_return_a_blank_page_or_echo_headers
    web = build_web(nil, nil)
    _, err = capture_io do
      ['invalid-value', '192.0.2.10'].each do |chain|
        denied = send_request(web, request('/', '192.0.2.10', chain))
        assert_equal 403, denied.status
        assert_includes denied.body, 'NVR_TRUSTED_PROXIES'
        refute_includes denied.body, chain
      end
    end
    assert_includes err, 'Invalid client address'
    refute_includes err, 'invalid-value'
  end

  def test_invalid_network_or_chain_fails_closed
    %w[example.org 192.0.2.1:80 10.1.1.0/33 ::/129 0.0.0.0/0 ::/0 10.0.0.1, ::ffff:192.0.2.0/96].each do |bad|
      assert_raises(ArgumentError) { ClientIP.new('NVR_TRUSTED_PROXIES' => bad) }
    end
    assert_raises(ClientIP::MissingClientAddress) { resolve('192.0.2.10') }
    ['192.0.2.32', '192.0.2.10,2001:db8:de::1', '10.0.0.1,', '127.0.0.1,,192.0.2.10',
     'unknown, 10.0.0.1', '10.0.0.0/8', '[::1]', 'fe80::1%lo', '10.0.0.5:443'].each do |bad|
      assert_raises(ClientIP::Rejected) { resolve('192.0.2.10', bad) }
    end
    assert_raises(ClientIP::Rejected) { resolve('192.0.2.10', 'invalid', '10.0.0.1') }
    assert_raises(ClientIP::Rejected) { resolve('192.0.2.10', nil, '10.0.0.1, 10.0.0.2') }
  end

  def test_private_setup_boundaries
    %w[127.1.1.1 10.0.0.1 172.16.0.1 172.31.255.255 192.168.3.4 ::1 fc00::1 fdff::1 ::ffff:10.5.0.4].each do |ip|
      assert @clients.setup_allowed?(ip), ip
    end
    %w[0.0.0.0 100.64.0.1 172.15.255.255 172.32.0.1 169.254.1.1 :: fe80::1 2001:db8::1 ::ffff:192.0.2.1].each do |ip|
      refute @clients.setup_allowed?(ip), ip
    end
  end

  def test_encrypted_posts_work_on_each_matching_https_host
    logouts = 0
    auth = Object.new
    auth.define_singleton_method(:logout) { |_ticket| logouts += 1 }
    web = build_web(nil, auth)
    %w[viewer.example.test archive.example.test:8443].each do |host|
      response = post(web, '203.0.113.8', 'logout', {}, host: host)
      assert_equal 200, response.status
      assert_includes response['set-cookie'], 'Max-Age=0'
    end
    direct = post(web, nil, 'logout', {}, host: '192.168.10.22:3000', peer: '192.168.10.31')
    assert_equal 200, direct.status
    assert_equal 3, logouts
  end

  def test_foreign_origins_never_reach_actions_or_websocket_upgrades
    web = build_web(nil, nil)
    host = 'viewer.example.test'
    foreign = 'other.example.test'
    forwarded = '203.0.113.8'
    socket = request('/live', '192.0.2.10', forwarded)
    socket.headers.merge!('host' => host, 'origin' => "https://#{host}", 'upgrade' => 'websocket',
                          'connection' => 'Upgrade', 'sec-websocket-version' => '13',
                          'sec-websocket-key' => Base64.strict_encode64(SecureRandom.random_bytes(16)))
    assert_equal 101, send_request(web, socket).status
    [nil, "http://#{host}", "https://#{host}:8443", "https://#{foreign}"].each do |origin|
      response = post(web, forwarded, 'logout', {}, host: host, origin: origin, forwarded_host: foreign)
      assert_equal 403, response.status
      socket.headers.merge!('origin' => origin, 'x-forwarded-host' => foreign)
      assert_equal 403, send_request(web, socket).status
    end
  end

  def test_public_setup_cannot_consume_a_valid_token_or_change_installation
    Dir.mktmpdir do |dir|
      store = NVR::Store.new(data: dir, config: dir, keys: dir, create: true)
      auth = NVR::Auth.new(store)
      socket = File.join(dir, 'control.sock')
      auth.start(socket)
      token = UNIXSocket.open(socket) { |s| s.gets.chomp }
      web = build_web(store, auth)
      password = SecureRandom.hex(16)
      params = { name: 'Owner', password: password, confirm: password, timezone: 'UTC', token: token }
      public_chain = '10.2.3.4, 203.0.113.8, 192.0.2.32'
      private_chain = 'fd00::9, 192.0.2.32'
      assert_equal 403, get_setup(web, public_chain).status
      assert_equal 403, post(web, public_chain, 'setup', params).status
      refute store.read { |s| s['installed'] }
      assert_empty store.read { |s| s['users'] }
      assert_equal 200, get_setup(web, private_chain).status
      assert_equal 200, post(web, private_chain, 'setup', params).status
      assert store.read { |s| s['installed'] }
      assert_equal 404, get_setup(web, private_chain).status

      login = post(web, public_chain, 'login', params.slice(:name, :password))
      assert_equal 200, login.status
      assert_includes login['set-cookie'], 'Secure'
    ensure
      auth&.stop
      store&.close
    end
  end

  private

  def build_web(store, auth)
    ClientIP.stub(:new, @clients) { NVR::Web.new(store, auth, nil) }
  end

  def request(path, peer, forwarded = nil, real = nil, socket: '127.0.0.1')
    headers = { 'host' => 'viewer.example.test', 'x-nvr-peer' => peer,
                'x-nvr-forwarded' => forwarded, 'x-nvr-real' => real }
    Request.new(path, [nil, nil, nil, socket], headers, 'GET')
  end

  def resolve(peer, forwarded = nil, real = nil, socket: '127.0.0.1')
    @clients.resolve(request('/', peer, forwarded, real, socket: socket))
  end

  def send_request(web, req)
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
    web.call(req, response)
    response
  end

  def get_setup(web, forwarded)
    send_request(web, request('/setup', '192.0.2.10', forwarded))
  end

  def post(web, forwarded, action, params, host: 'viewer.example.test', origin: "https://#{host}",
           peer: '192.0.2.10', forwarded_host: nil)
    req = request('/challenge', peer, forwarded)
    req.headers['host'] = host
    req.headers['x-forwarded-host'] = forwarded_host if forwarded_host
    req.headers['x-request'] = '1'
    challenge = JSON.parse(send_request(web, req).body)
    key = RbNaCl::PrivateKey.generate
    box = RbNaCl::Box.new(Base64.strict_decode64(challenge.fetch('key')), key)
    nonce = SecureRandom.random_bytes(24)
    request_body = JSON.generate(type: 'request', action: action, params: params, id: challenge.fetch('id'))
    req.path = '/request'
    req.request_method = 'POST'
    req.body = key.public_key.to_bytes + nonce + box.encrypt(nonce, request_body)
    req.headers.merge!('origin' => origin, 'content-type' => 'application/octet-stream',
                       'content-length' => req.body.bytesize.to_s)
    send_request(web, req)
  end
end
