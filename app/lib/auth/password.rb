# frozen_string_literal: true

require 'fiddle/import'
require 'securerandom'

module NVR
  class Auth
    # Debian's maintained reference implementation. The encoded PHC string
    # includes algorithm, cost, salt and verifier. Only Store persists it.
    module Password
      LENGTH = (10..256).freeze

      extend Fiddle::Importer
      dlload 'libargon2.so.1'
      extern 'int argon2id_hash_encoded(unsigned int, unsigned int, unsigned int, void*, size_t, void*, size_t, size_t, void*, size_t)'
      extern 'int argon2id_verify(const char*, void*, size_t)'

      def self.create(value, confirmation)
        raise Error, 'The passwords do not match.' unless value == confirmation
        unless value.is_a?(String) && LENGTH.cover?(value.length)
          raise Error, "The password must be #{LENGTH.min} to #{LENGTH.max} characters long."
        end
        if value.match?(/\A(?:(.{1,8})\1+|\s*|(?:password|passwort|qwerty|qwertz|administrator|changeme)[\d\W]*)\z/i)
          raise Error, 'Choose a less predictable password.'
        end

        buffer = "\0" * 256
        salt = SecureRandom.random_bytes(16)
        status = argon2id_hash_encoded(3, 32 * 1024, 1, value, value.bytesize, salt, salt.bytesize, 32, buffer, buffer.bytesize)
        raise Error, 'Password verification is temporarily unavailable.' unless status.zero?

        buffer.partition("\0").first
      end

      def self.valid?(encoded, password)
        password.is_a?(String) && password.length <= LENGTH.max && argon2id_verify(encoded, password, password.bytesize).zero?
      end
    end
  end
end
