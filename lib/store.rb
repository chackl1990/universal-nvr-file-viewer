# frozen_string_literal: true

require 'json'
require 'openssl'
require 'securerandom'
require 'fileutils'
require 'time'

module NVR
  # The only durable metadata is the small, authenticated control plane.
  # Recordings stay on the NAS. The rebuildable file index lives in RAM.
  class Store
    attr_reader :data

    def initialize(create: false, data: ENV.fetch('NVR_DATA', '/data'),
                   config: ENV.fetch('NVR_CONFIG', '/config'), keys: ENV.fetch('NVR_KEYS', '/keys'))
      @data = data
      @file = File.join(data, 'state.enc')
      @anchor = File.join(config, 'installation')
      @keyfile = File.join(keys, 'master')
      @mutex = Mutex.new
      @lock = File.open(File.join(data, '.lock'), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600)
      raise 'The data store is already open.' unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
      bootstrap if create
      @key = load_file(@keyfile)
      raise 'Invalid encryption key.' unless @key.bytesize == 32
      @state = decode(load_file(@file))
      verify!(@state)
    rescue StandardError
      close
      raise
    end

    def close
      @lock&.close
    end

    def read(&block)
      @mutex.synchronize { block.call(@state) }
    end

    def update
      @mutex.synchronize do
        next_state = JSON.parse(JSON.generate(@state))
        result = yield next_state
        if next_state != @state
          verify_admin!(next_state) if next_state['installed']
          if !@state['installed'] && next_state['installed']
            # Fail closed if power is lost between these two replacements.
            atomic(@anchor, next_state.fetch('installation') + ':complete')
          end
          verify!(next_state)
          atomic(@file, seal(JSON.generate(next_state), 'state'))
          @state = next_state
        end
        result
      end
    end

    def record(state, action, actor)
      events = state.fetch('events')
      events << { 'time' => Time.now.utc.iso8601, 'action' => action, 'actor' => actor }
      cutoff = (Time.now.utc - 30 * 86_400).iso8601
      events.shift while events.size > 500 || events.first['time'] < cutoff
    end

    def audit(action, actor)
      update { |s| record(s, action, actor) }
    end

    def backup(path)
      read do |state|
        verify!(state)
        exclusive(path, load_file(@file))
        raise 'Backup verification failed.' unless decode(load_file(path)) == state
      end
    end

    def restore(path)
      read do |state|
        copy = decode(load_file(path))
        verify!(copy)
        raise 'Finish setup before restoring a backup from a configured system.' unless state['installed'] && copy['installed']
        copy.delete('sessions')
        record(copy, 'restore', 'local')
        atomic(@file, seal(JSON.generate(copy), 'state'))
        @state = copy
      end
    end

    def seal(bytes, context)
      cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
      cipher.key = @key
      iv = cipher.random_iv
      cipher.auth_data = context
      encrypted = cipher.update(bytes) + cipher.final
      iv + cipher.auth_tag + encrypted
    end

    def unseal(bytes, context)
      raise ArgumentError if bytes.bytesize <= 28
      cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
      cipher.key = @key
      cipher.iv = bytes[0, 12]
      cipher.auth_tag = bytes[12, 16]
      cipher.auth_data = context
      cipher.update(bytes[28..]) + cipher.final
    end

    private

    def load_file(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
        raise 'Unsafe file.' unless f.stat.file? && f.stat.nlink == 1
        f.binmode.read
      end
    end

    def verify_admin!(state)
      return if state.fetch('users').values.any? { |u| u['active'] && u['role'] == 'admin' }
      raise 'No active administrator account found.'
    end

    def verify!(state)
      complete = state['installed']
      verify_admin!(state) if complete
      expected = state.fetch('installation') + (complete ? ':complete' : ':new')
      raise 'The installation marker is missing or invalid.' unless load_file(@anchor) == expected
      raise 'Unsupported data format version.' unless state['version'] == 1
      raise 'The account data is inconsistent with the installation status.' unless complete == !state.fetch('users').empty?
    end

    def decode(bytes)
      JSON.parse(unseal(bytes, 'state'))
    end

    def bootstrap
      raise 'An installation already exists.' if [@keyfile, @file, @anchor].any? { |p| File.exist?(p) }
      id = SecureRandom.uuid
      @key = SecureRandom.random_bytes(32)
      exclusive(@keyfile, @key)
      exclusive(@anchor, id + ':new')
      initial = { installation: id, version: 1, installed: false, users: {}, cameras: {}, events: [] }
      exclusive(@file, seal(JSON.generate(initial), 'state'))
    end

    def exclusive(path, bytes)
      File.open(path, 'wbx', 0o600) do |f|
        f.write(bytes)
        f.fsync
      end
      File.open(File.dirname(path)) { |dir| dir.fsync }
    end

    def atomic(path, bytes)
      tmp = path + '.' + SecureRandom.hex(12)
      exclusive(tmp, bytes)
      File.rename(tmp, path)
      File.open(File.dirname(path)) { |dir| dir.fsync }
    ensure
      FileUtils.rm_f(tmp) if tmp
    end
  end
end
