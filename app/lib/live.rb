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
    Tab = Struct.new(:id, :session, :owner, :ip, :confirmed)
    Lease = Struct.new(:tab, :rev, :token, :generation, :until_at, :challenge)
    STALE = 'Your editing session has expired. Reopen the record and review the changes.'

    def initialize(auth, store, library)
      @auth, @store, @library = auth, store, library
      @lock = Mutex.new
      @tabs = {}
      @leases = {}
    end

    # Web#call verifies exact Origin, proxy and method before dispatch.
    def connect(req, res, ticket, ip)
      key = req['sec-websocket-key'].to_s
      unless req['upgrade'].to_s.downcase == 'websocket' &&
             req['connection'].to_s.downcase.split(/\s*,\s*/).include?('upgrade') &&
             req['sec-websocket-version'] == '13' && /\A[A-Za-z0-9+\/]{22}==\z/.match?(key)
        res.status = 400
        res.body = ''
        return
      end
      res.status = 101
      res.upgrade!('websocket')
      res['sec-websocket-accept'] = WebSocket::Driver::Hybi.generate_accept(key)
      res.body = proc do |socket|
        begin
          tab = register(ticket, ip)
          stream(socket, key, tab, ticket) if tab
        rescue IOError, SystemCallError, JSON::ParserError, WebSocket::Driver::ProtocolError
          # Never attempt an HTTP error response after a protocol upgrade.
        ensure
          disconnect(tab) if tab
          res.keep_alive = false
        end
      end
    end

    # Called from a signal trap. Let each stream release its own locks before
    # WEBrick joins the request threads on shutdown.
    def shutdown
      @stopping = true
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

    def register(ticket, ip)
      session = @auth.session_id(ticket, ip)
      @lock.synchronize do
        if session
          return if @tabs.values.count(&:session) >= 24 || @tabs.values.count { |t| t.session == session } >= 8
        else
          return if @tabs.values.count { |t| !t.session } >= 8
        end
        id = SecureRandom.hex(16)
        @tabs[id] = Tab.new(id, session, fingerprint(ticket), ip, false)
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

    # WEBrick writes the HTTP handshake. Discard the driver's equivalent
    # response before connecting it to the upgraded, non-blocking socket.
    class Wire
      attr_accessor :output
      attr_reader :env

      def initialize(key)
        @env = { 'HTTP_SEC_WEBSOCKET_VERSION' => '13', 'HTTP_SEC_WEBSOCKET_KEY' => key }
      end

      def write(bytes)
        return unless @output
        raise IOError unless @output.write_nonblock(bytes, exception: false) == bytes.bytesize
      end
    end

    def stream(socket, key, tab, ticket)
      wire = Wire.new(key)
      driver = WebSocket::Driver.rack(wire, max_length: 512)
      driver.on(:message) do |event|
        raise IOError unless event.data.is_a?(Array)
        receive(tab, JSON.parse(event.data.pack('C*'), max_nesting: 2))
      end
      driver.start
      wire.output = socket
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
