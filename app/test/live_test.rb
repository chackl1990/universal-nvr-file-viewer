# frozen_string_literal: true

require 'minitest/autorun'
require 'webrick'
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
    server = WEBrick::HTTPServer.new(BindAddress: @ip, Port: 0, AccessLog: [], Logger: WEBrick::Log.new($stderr, WEBrick::Log::FATAL))
    server.mount_proc('/live') { |req, res| @live.connect(req, res, 'session', @ip) }
    thread = Thread.new { server.start }
    Timeout.timeout(8) do
      TCPSocket.open(@ip, server.config[:Port]) do |io|
        io.write("GET /live HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" \
                 "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: #{SecureRandom.base64(16)}\r\n\r\n")
        assert_includes io.gets("\r\n\r\n"), '101 Switching Protocols'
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
  ensure
    server&.shutdown
    thread&.join
  end

  def frame(io)
    op, size = io.read(2).unpack('CC')
    [op & 15, io.read(size)]
  end
end
