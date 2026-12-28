# frozen_string_literal: true

require 'websocket/driver'
require 'json'
require 'securerandom'
require_relative 'auth'

module NVR
  # Only control messages and opaque connection identifiers go over WebSocket.
  # Data, object details and write capabilities use the encrypted request path.
  class Live
    PING = 5
    CHECK = 10
    TTL = 30
    Tab = Struct.new(:id, :session, :owner, :ip, :confirmed, :socket)
    Lease = Struct.new(:tab, :rev, :token, :generation, :until_at, :challenge)
    STALE = 'Your editing session has expired. Reopen the record and review the changes.'

    def initialize(auth, store, library)
      @auth, @store, @library = auth, store, library
      @lock = Mutex.new
      @tabs = {}
      @leases = {}
    end

    # Web#call verifies exact Origin, proxy and method before dispatch.
    def connect(env, ticket, ip)
      key = env['HTTP_SEC_WEBSOCKET_KEY'].to_s
      unless env['rack.hijack'].respond_to?(:call) && WebSocket::Driver.websocket?(env) &&
             env['SERVER_PROTOCOL'] == 'HTTP/1.1' && !env['HTTP_TRANSFER_ENCODING'] && env['CONTENT_LENGTH'].to_i.zero? &&
             env['HTTP_SEC_WEBSOCKET_VERSION'] == '13' && /\A[A-Za-z0-9+\/]{22}==\z/.match?(key)
        return [400, {}, []]
      end

      # Claim a slot before upgrading. Each stream uses one Puma request thread.
      tab = register(ticket, ip, env['rack.hijack'])
      return [503, {}, []] unless tab

      begin
        stream(tab.socket, key, tab, ticket)
      rescue IOError, SystemCallError, JSON::ParserError, WebSocket::Driver::ProtocolError
        # Never attempt an HTTP error response after a protocol upgrade.
      ensure
        disconnect(tab)
        tab.socket.close
      end
      [-1, {}, []]
    end

    # Wake idle streams so their Puma threads release edit locks before exiting.
    def shutdown
      sockets = @lock.synchronize do
        @stopping = true
        @tabs.values.filter_map(&:socket)
      end
      sockets.each do |socket|
        socket.shutdown
      rescue IOError, SystemCallError
        # The browser may have disconnected in the meantime.
      end
    end

    def online?(session_id)
      @lock.synchronize do
        session_id && @tabs.values.any? { |tab| tab.confirmed && tab.session == session_id }
      end
    end

    def idle?
      @lock.synchronize { @tabs.empty? }
    end

    def reserve(ticket, ip, params)
      key = [params['kind'], params['id']]
      collection = { 'user' => 'users', 'camera' => 'cameras' }[key.first]
      @store.read do |state|
        @auth.authorize!(state, ticket, ip)
        item = collection && state.fetch(collection)[key.last]
        raise Auth::Error, STALE unless item && item['rev'].to_s == params['rev'].to_s
        @lock.synchronize do
          tab = @tabs[params['connection']]
          raise Auth::Error, STALE unless tab && tab.session && tab.owner == fingerprint(ticket) && tab.ip == ip
          expire
          if @leases.key?(key) || @leases.values.any? { |entry| entry.tab == tab }
            raise Auth::Error, 'This record is already being edited.'
          end
          lease = Lease.new(tab, item['rev'].to_s, SecureRandom.hex(24), SecureRandom.hex(12), clock + TTL)
          @leases[key] = lease
          { 'lease' => lease.token, 'generation' => lease.generation }
        end
      end
    end

    # Called under the Store writer lock. The editor must keep its lease
    # until the mutation succeeds, or explicitly cancel and release it.
    def check!(ticket, params, kind)
      return if params['id'].to_s.empty?

      @lock.synchronize do
        expire
        lease = @leases[[kind, params['id']]]
        unless lease && lease.tab.owner == fingerprint(ticket) &&
               lease.token == params['lease'] && lease.rev == params['rev'].to_s
          raise Auth::Error, STALE
        end
      end
    end

    private

    def fingerprint(ticket)
      Digest::SHA256.hexdigest(ticket.to_s)
    end

    def register(ticket, ip, hijack = nil)
      session = @auth.session_id(ticket, ip)
      @lock.synchronize do
        return if @stopping

        if session
          return if @tabs.values.count(&:session) >= 24 || @tabs.values.count { |t| t.session == session } >= 8
        else
          return if @tabs.values.count { |t| !t.session } >= 8
        end
        id = SecureRandom.hex(16)
        @tabs[id] = Tab.new(id, session, fingerprint(ticket), ip, false, hijack&.call)
      end
    end

    def disconnect(tab)
      @lock.synchronize do
        @tabs.delete(tab.id)
        @leases.delete_if { |_, l| l.tab == tab }
      end
    end

    def expire
      now = clock
      @leases.delete_if { |_, lease| lease.until_at <= now }
    end

    def probe(tab)
      @lock.synchronize do
        expire
        lease = @leases.values.find { |l| l.tab == tab }
        next unless lease

        lease.challenge = SecureRandom.hex(12)
        { type: 'check', id: lease.challenge, generation: lease.generation }
      end
    end

    def receive(tab, message)
      raise IOError unless message.is_a?(Hash) && message['v'] == 1 && tab.session

      @lock.synchronize do
        expire
        key, lease = @leases.find { |_, l| l.tab == tab && l.generation == message['generation'] }
        next unless lease

        if message['type'] == 'release'
          @leases.delete(key)
        elsif message['type'] == 'confirm' && lease.challenge && lease.challenge == message['id']
          lease.challenge = nil
          lease.until_at = clock + TTL
        end
      end
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Sample once per ping. A full listing refresh also covers new previews.
    def notify(tab, version, previews)
      current = @library.version
      rendered = @library.preview_version
      if tab.session && current != version
        yield type: 'change'
      elsif tab.session && rendered != previews
        yield type: 'previews'
      end
      [current, rendered]
    end

    # The driver writes both the HTTP handshake and subsequent WebSocket frames.
    class Wire
      attr_reader :env

      def initialize(socket, key)
        @socket = socket
        @env = { 'HTTP_SEC_WEBSOCKET_VERSION' => '13', 'HTTP_SEC_WEBSOCKET_KEY' => key }
      end

      def write(bytes)
        raise IOError unless @socket.write_nonblock(bytes, exception: false) == bytes.bytesize
      end
    end

    def stream(socket, key, tab, ticket)
      wire = Wire.new(socket, key)
      driver = WebSocket::Driver.rack(wire, max_length: 512)
      driver.on(:message) do |event|
        raise IOError unless event.data.is_a?(Array)
        receive(tab, JSON.parse(event.data.pack('C*'), max_nesting: 2))
      end
      driver.start
      send_event = ->(data) { driver.binary(JSON.generate(data.merge(v: 1))) }
      version = @library.version
      previews = @library.preview_version
      send_event.call(type: 'hello', connection: tab.id, active: !!tab.session)
      deadline = clock
      next_check = deadline + CHECK
      pongs = 0
      while driver.state == :open && !@stopping
        if clock >= deadline
          if tab.session && @auth.session_id(ticket, tab.ip) != tab.session
            driver.close('expired', 4001)
            break
          end
          break if pongs >= 2

          pongs += 1
          driver.ping(SecureRandom.hex(8)) do
            pongs = 0
            @lock.synchronize { tab.confirmed = true }
          end
          version, previews = notify(tab, version, previews, &send_event)
          if tab.session && clock >= next_check
            message = probe(tab)
            send_event.call(message) if message
            next_check = clock + CHECK
          end
          deadline = clock + PING
        end
        if IO.select([socket], nil, nil, [deadline - clock, 0].max)
          chunk = socket.read_nonblock(2048, exception: false)
          break if chunk.nil?
          driver.parse(chunk) if chunk.is_a?(String)
        end
      end
    end
  end
end
