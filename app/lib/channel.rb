# frozen_string_literal: true

require 'rbnacl'
require 'base64'
require 'securerandom'
require 'json'

module NVR
  # Each request uses a fresh browser keypair. Both directions use NaCl Box,
  # with separate random nonces and explicitly bound message types.
  class Channel
    class Rejected < StandardError; end

    def initialize
      @private_key = RbNaCl::PrivateKey.generate
      @public_key = Base64.strict_encode64(@private_key.public_key.to_bytes)
      @pending = {}
      @mutex = Mutex.new
    end

    def challenge(context)
      id = SecureRandom.hex(24)
      @mutex.synchronize do
        @pending.shift while @pending.length >= 2048
        @pending[id] = [context, clock + 90]
      end
      JSON.generate(key: @public_key, id: id)
    end

    def open(context, bytes)
      bytes = bytes.b
      raise Rejected unless bytes.bytesize.between?(73, 65_536)
      box = RbNaCl::Box.new(bytes[0, 32], @private_key)
      msg = JSON.parse(box.decrypt(bytes[32, 24], bytes[56..]), max_nesting: 5)
      raise Rejected unless msg.is_a?(Hash) && msg['type'] == 'request' && msg['id'].is_a?(String)
      bound, expires = @mutex.synchronize { @pending.delete(msg['id']) }
      raise Rejected unless bound == context && expires > clock
      params = msg['params']
      raise Rejected unless params.is_a?(Hash) && params.all? do |key, value|
        value.is_a?(String) || (key == 'cameras' && value.is_a?(Array) && value.all?(String))
      end
      [msg['action'], params, Reply.new(box, msg['id'])]
    rescue RbNaCl::CryptoError, JSON::ParserError, ArgumentError
      raise Rejected
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    class Reply
      def initialize(box, id)
        @box, @id, @seq = box, id, 0
      end

      def json(data)
        frame(JSON.generate(data))
      end

      # Length-prefixed encrypted records, sequence number and request ID
      # inside the box. Streams end with an authenticated empty record.
      def frame(bytes)
        nonce = RbNaCl::Random.random_bytes(24)
        encrypted = @box.encrypt(nonce, @id.b + [@seq].pack('N') + bytes.b)
        @seq += 1
        [nonce.bytesize + encrypted.bytesize].pack('N') + nonce + encrypted
      end
    end
  end
end
