# frozen_string_literal: true

require 'base64'
require 'digest'
require 'fileutils'
require 'openssl'
require 'rotp'
require 'socket'
require 'tzinfo'
require_relative 'auth/password'

module NVR
  class Auth
    class Error < StandardError; end
    class Denied < Error; end

    class SecondFactor < Error
      attr_reader :challenge

      def initialize(challenge)
        @challenge = challenge
        super('Enter your verification code.')
      end
    end

    LOGIN_FAILED = 'Sign-in failed.'
    SESSION_EXPIRED = 'Sign in again.'
    FORBIDDEN = 'You do not have permission to perform this action.'
    SESSION_SECONDS = 12 * 60 * 60

    def initialize(store)
      @store = store
      @limits = Limits.new
      # Access via Store's synchronization, including in-memory state.
      @sessions = {}
      @challenges = {}
      @enrollments = {}
      sample = SecureRandom.hex(16)
      @dummy = Password.create(sample, sample)
    end

    def start(socket_path)
      return if @store.read { |s| s.fetch('installed') }

      dir = File.dirname(socket_path)
      FileUtils.mkdir_p(dir, mode: 0o700)
      stat = File.lstat(dir)
      unless stat.directory? && stat.owned? && (stat.mode & 0o077).zero?
        raise Error, 'The socket directory must be private.'
      end
      File.unlink(socket_path) if File.socket?(socket_path)
      @listener = UNIXServer.new(socket_path)
      @socket_path = socket_path
      File.chmod(0o600, socket_path)
      @thread = Thread.new do
        loop do
          client = @listener.accept
          begin
            token = @store.read do |state|
              next if state.fetch('installed') || !state.fetch('users').empty?
              SecureRandom.urlsafe_base64(32).tap do |value|
                @initial = [digest(value), clock + 600]
              end
            end
            client.puts(token) if token
          rescue Errno::EPIPE, Errno::ECONNRESET
            # A disconnected helper has no usable token.
          ensure
            client.close
          end
        end
      rescue IOError, Errno::EBADF
        raise unless @listener.closed?
      end
    end

    def stop
      return unless @listener

      @listener.close
      @thread.join
      File.unlink(@socket_path) if File.socket?(@socket_path)
      @listener = @initial = nil
    end

    def setup(params, ip)
      @limits.check(:setup, ip, :initial) do
        valid = @store.read { |s| !rule_kind(s, ip) && initial_valid?(s, params['token']) }
        raise Denied, 'Setup failed.' unless valid

        verifier = Password.create(params['password'], params['confirm'])
        @store.update do |state|
          raise Denied, 'Setup failed.' unless initial_valid?(state, params['token'])

          data = params.slice('name', 'timezone').merge('role' => 'admin', 'active' => '1')
          user = save_user(state, data, verifier, nil)
          state['installed'] = true
          @initial = nil
          @store.record(state, 'setup', user['id'])
        end
      end
      stop
      true
    end

    def login(params, ip, device)
      if params['challenge'].to_s.empty?
        name = normalize(params['name']).downcase[0, 65]
        user = @limits.check(:login, ip, name) do
          account = @store.read do |state|
            next if rule_kind(state, ip)
            state.fetch('users').values.find { |u| u['name'].downcase == name }
          end
          match = Password.valid?(account&.fetch('verifier') || @dummy, params['password'])
          fail_login(ip) unless match && account && account['active']

          account
        end
        if user['totp'] && params['code'].to_s.empty?
          challenge = SecureRandom.urlsafe_base64(32)
          @store.read do
            @challenges.shift while @challenges.size >= 256
            @challenges[digest(challenge)] = [ip, user['id'], user['rev'], clock + 300]
          end
          raise SecondFactor.new(challenge)
        end
      else
        user = @store.read do |state|
          origin, id, revision, deadline = @challenges.delete(digest(params['challenge']))
          next unless origin == ip && deadline > clock
          account = state['users'][id]
          account if account && account['rev'] == revision && account['totp']
        end
        raise Denied, LOGIN_FAILED unless user
      end

      if user['totp']
        @limits.check(:otp, ip, user['id']) { complete(user, params['code'], ip, device) }
      else
        complete(user, nil, ip, device)
      end
    end

    def current(ticket, ip = nil, touch: true)
      @store.read do |state|
        user = lookup(state, ticket, ip, touch: touch)
        public_user(user) if user
      end
    end

    def session_id(ticket, ip)
      @store.read do |state|
        @sessions[ticket_key(ticket)]['id'] if lookup(state, ticket, ip, touch: false)
      end
    end

    def logout(ticket)
      id = @store.read do
        key = ticket_key(ticket)
        @enrollments.delete(key)
        @sessions.delete(key)&.fetch('user_id')
      end
      @store.audit('logout', id) if id
    end

    def overview(ticket)
      @store.read do |state|
        user = lookup(state, ticket, nil) or raise Error, SESSION_EXPIRED
        admin = user['role'] == 'admin'
        prune
        selected = ticket_key(ticket)
        devices = @sessions.filter_map do |key, session|
          next unless admin || session['user_id'] == user['id']
          session.except('deadline').merge('current' => key == selected)
        end
        users = admin ? state['users'].values : [user]
        { 'users' => users.map { |u| public_user(u) }, 'sessions' => devices,
          'rules' => admin ? state.fetch('rules', []) : [] }
      end
    end

    def confirm(ticket, password, ip)
      actor = reauthenticate(ticket, password, ip)
      raise Error, FORBIDDEN unless actor['role'] == 'admin'
      public_user(actor)
    end

    # Invoke again inside the same Store update that mutates camera config.
    def authorize!(state, ticket, ip)
      actor = lookup(state, ticket, ip)
      raise Error, FORBIDDEN unless actor && actor['role'] == 'admin'
      public_user(actor)
    end

    private

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def digest(value)
      Digest::SHA256.hexdigest(value.to_s)
    end

    # The cookie authenticates the installation and the random identifier.
    # An unexpired RAM entry is still required on every protected operation.
    def ticket_key(ticket)
      return unless /\A[A-Za-z0-9_-]{80}\z/.match?(ticket.to_s)
      digest(@store.unseal(Base64.urlsafe_decode64(ticket), 'nvr/session/v1'))
    rescue ArgumentError, OpenSSL::Cipher::CipherError
      nil
    end

    def initial_valid?(state, token)
      !state.fetch('installed') && state.fetch('users').empty? && @initial && clock < @initial.last &&
        OpenSSL.fixed_length_secure_compare(@initial.first, digest(token))
    end

    def public_user(user)
      user.slice('id', 'name', 'role', 'cameras', 'timezone', 'download', 'active', 'rev')
          .merge('totp' => !!user['totp'])
    end

    def lookup(state, ticket, ip, touch: true)
      session = @sessions[ticket_key(ticket)]
      return unless session && session['deadline'] > clock
      return if rule_kind(state, ip || session['ip']) == 'hard'

      user = state['users'][session['user_id']]
      return unless user && user['active']

      session['last'] = Time.now.to_i if touch
      session['ip'] = ip if ip
      user
    end

    def prune
      now = clock
      @sessions.delete_if { |_, session| session['deadline'] <= now }
      @enrollments.delete_if { |key, (_, deadline)| deadline <= now || !@sessions.key?(key) }
    end

    def complete(user, code, ip, device)
      identifier = SecureRandom.random_bytes(32)
      ticket = Base64.urlsafe_encode64(@store.seal(identifier, 'nvr/session/v1'), padding: false)
      @store.update do |state|
        account = state['users'][user['id']]
        raise Denied, LOGIN_FAILED unless account && account['active'] && account['rev'] == user['rev'] && !rule_kind(state, ip)
        raise Denied, LOGIN_FAILED if account['totp'] && !accept_code(account, code)

        state['failures']&.delete(ip)
        @store.record(state, 'login', user['id'])
        prune
        @sessions.shift while @sessions.size >= 1024
        now = Time.now.to_i
        @sessions[digest(identifier)] = {
          'id' => SecureRandom.hex(16), 'user_id' => user['id'], 'ip' => ip,
          'device' => device.to_s.dup.force_encoding('UTF-8').scrub[0, 144], 'last' => now, 'expires' => now + SESSION_SECONDS,
          'deadline' => clock + SESSION_SECONDS
        }
      end
      ticket
    rescue Denied
      fail_login(ip)
    end

    def accept_code(user, code)
      factor = user.fetch('totp')
      if code.to_s.match?(/\A\d{6}\z/)
        step = ROTP::TOTP.new(factor['secret']).verify(code.to_s, drift_behind: 30, drift_ahead: 30, after: factor['step'])
        return factor['step'] = step if step
      end
      factor.fetch('recovery').delete(digest(code))
    end

    def fail_login(ip)
      @store.update do |state|
        @store.record(state, 'login_failed', nil)
        next if rule_kind(state, ip, include_allow: true)

        failures = state['failures'] ||= {}
        failures[ip] = failures.fetch(ip, 0) + 1
        if failures[ip] >= 5
          (state['rules'] ||= []) << rule('soft', ip, true)
          failures.delete(ip)
          @store.record(state, 'softlock', nil)
        end
        failures.shift while failures.size > 4096
      end
      raise Denied, LOGIN_FAILED
    end

    def reauthenticate(ticket, password, ip)
      actor = @store.read { |state| lookup(state, ticket, ip) } or raise Error, SESSION_EXPIRED
      @limits.check(:change, ip, actor['id']) do
        raise Denied, 'Incorrect current password.' unless Password.valid?(actor.fetch('verifier'), password)
        yield if block_given?
      end
      actor
    end
  end
end

require_relative 'auth/limits'
require_relative 'auth/management'
