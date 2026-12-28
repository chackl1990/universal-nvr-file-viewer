# frozen_string_literal: true

require 'minitest/autorun'
require 'puma'
require 'socket'
require 'timeout'
require_relative '../lib/live'

class LiveTest < Minitest::Test
  class Fixture
    attr_accessor :version, :preview_version, :valid

    def initialize
      @version = 1
      @preview_version = 0
      @valid = true
    end

    def session_id(ticket, _ip)
      ticket if valid
    end

    def authorize!(_state, ticket, _ip)
      raise NVR::Auth::Error unless ticket && valid
    end

    def read
      yield 'cameras' => { '1' => { 'rev' => 3 } }
    end
  end

  def setup
    @fixture = Fixture.new
    @live = NVR::Live.new(@fixture, @fixture, @fixture)
    @ip = '127.0.0.1'
    @params = { 'id' => '1', 'kind' => 'camera', 'rev' => '3' }
  end

  def test_exclusive_edit_and_stale_disconnect
    first = @live.send(:register, 'session', @ip)
    other = @live.send(:register, 'session', @ip)
    params = @params.merge('connection' => first.id)
    assert_raises(NVR::Auth::Error) { @live.reserve('foreign', @ip, params) }
    assert_raises(NVR::Auth::Error) { @live.reserve('session', @ip, params.merge('rev' => '2')) }
    lease = @live.reserve('session', @ip, params)
    second = @params.merge('connection' => other.id)
    assert_raises(NVR::Auth::Error) { @live.reserve('session', @ip, second) }
    assert_raises(NVR::Auth::Error) { @live.check!('foreign', params.merge(lease), 'camera') }
    assert_raises(NVR::Auth::Error) { @live.check!('session', params.merge(lease), 'user') }
    @live.check!('session', params.merge(lease), 'camera')
    @live.send(:disconnect, first)
    current = @live.reserve('session', @ip, second)
    @live.send(:disconnect, first)
    assert_raises(NVR::Auth::Error) { @live.check!('session', params.merge(lease), 'camera') }
    @live.check!('session', second.merge(current), 'camera')
  end

  def test_only_new_editor_confirmation_renews_a_lock
    now = 0
    @live.define_singleton_method(:clock) { now }
    tab = @live.send(:register, 'session', @ip)
    lease = @live.reserve('session', @ip, @params.merge('connection' => tab.id))
    now = 15
    probe = @live.send(:probe, tab)
    answer = { 'v' => 1, 'type' => 'confirm', 'generation' => lease['generation'], 'id' => probe[:id] }
    @live.send(:receive, tab, answer)
    now = 37
    @live.check!('session', @params.merge(lease), 'camera')
    @live.send(:receive, tab, answer)
    now = 45
    assert_raises(NVR::Auth::Error) { @live.check!('session', @params.merge(lease), 'camera') }
  end

  def test_change_notifications_coalesce_per_ping_and_require_a_session
    tab = @live.send(:register, 'session', @ip)
    guest = @live.send(:register, nil, @ip)
    versions = [@fixture.version, @fixture.preview_version]
    events = []
    poll = -> { versions = @live.send(:notify, tab, *versions) { |event| events << event } }
    @fixture.preview_version += 200
    poll.call
    poll.call
    assert_equal [{ type: 'previews' }], events
    @fixture.version += 1
    @fixture.preview_version += 50
    poll.call
    poll.call
    assert_equal [{ type: 'previews' }, { type: 'change' }], events
    @live.send(:notify, guest, 0, 0) { flunk 'Unexpected guest notification' }
  end

  def test_real_upgrade_binary_message_and_ping
    with_server do |port|
      TCPSocket.open(@ip, port) do |io|
        key = SecureRandom.base64(16)
        headers = upgrade(io, key)
        assert_includes headers, '101 Switching Protocols'
        assert_includes headers, "Sec-WebSocket-Accept: #{WebSocket::Driver::Hybi.generate_accept(key)}"
        type, hello = frame(io)
        assert_equal 2, type
        data = JSON.parse(hello)
        assert data['active']
        type, ping = frame(io)
        assert_equal 9, type
        io.write([0x8a, ping.bytesize | 128, 0].pack('CCN') + ping)
        sleep 0.01 until @live.online?('session')
        lease = @live.reserve('session', @ip, @params.merge('connection' => data['connection']))
        msg = JSON.generate(v: 1, type: 'release', generation: lease['generation'])
        io.write([0x82, msg.bytesize | 128, 0].pack('CCN') + msg)
        loop do
          @live.check!('session', @params.merge(lease), 'camera')
          sleep 0.01
        rescue NVR::Auth::Error
          break
        end
        assert @live.online?('session')
      end
      sleep 0.01 while @live.online?('session')
    end
  end

  def test_invalid_key_and_session_limit_rejected_before_upgrade
    with_server do |port|
      TCPSocket.open(@ip, port) do |io|
        assert_includes upgrade(io, 'invalid'), '400 Bad Request'
      end
      assert @live.idle?
      8.times { @live.send(:register, 'session', @ip) }
      TCPSocket.open(@ip, port) do |io|
        assert_includes upgrade(io), '503 Service Unavailable'
      end
    end
  end

  def test_shutdown_wakes_idle_stream_and_releases_edit_lock
    with_server do |port|
      TCPSocket.open(@ip, port) do |io|
        assert_includes upgrade(io), '101 Switching Protocols'
        data = JSON.parse(frame(io).last)
        assert_equal 9, frame(io).first
        lease = @live.reserve('session', @ip, @params.merge('connection' => data['connection']))
        @live.shutdown
        assert io.wait_readable(2), 'Shutdown blocked until the next ping'
        assert_nil io.read(1)
        sleep 0.01 until @live.idle?
        assert_raises(NVR::Auth::Error) { @live.check!('session', @params.merge(lease), 'camera') }
      end
    end
  end

  private

  def with_server
    server = Puma::Server.new(->(env) { @live.connect(env, 'session', @ip) })
    server.add_tcp_listener(@ip, 0)
    server.run
    Timeout.timeout(8) { yield server.connected_ports.first }
  ensure
    @live.shutdown
    server&.stop(true)
  end

  def upgrade(io, key = SecureRandom.base64(16))
    io.write("GET /live HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\n" \
             "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: #{key}\r\n\r\n")
    io.gets("\r\n\r\n")
  end

  def frame(io)
    op, size = io.read(2).unpack('CC')
    [op & 15, io.read(size)]
  end
end
