# frozen_string_literal: true

require 'ipaddr'

module NVR
  class Auth
    class Limited < Error
      attr_reader :retry_after

      def initialize(seconds)
        @retry_after = seconds.ceil.clamp(1, 60)
        super("Try again in #{@retry_after} #{@retry_after == 1 ? 'second' : 'seconds'}.")
      end
    end

    # Short-lived budgets are independent from persisted IP bans. Reserve the
    # IP before doing expensive work. No request waits on another Argon2 call.
    class Limits
      def initialize
        @lock = Mutex.new
        @counts = {}
        @busy = {}
      end

      def check(stage, ip, name)
        address = IPAddr.new(ip)
        network = address.ipv6? ? address.mask(64).to_s : address.to_s
        pool = stage == :change ? :admin : :login
        target = [pool, ip]
        keys = [[stage, :service], [stage, :network, network]]
        keys << [stage, :account, name] unless stage == :setup
        @lock.synchronize do
          now = clock
          wait = keys.map do |key|
            count, deadline, retry_at = @counts[key]
            next 0 unless count
            limit = key[1] == :service ? 60 : 5
            [(count >= limit ? deadline : 0), retry_at].max - now
          end.max
          raise Limited.new(wait) if wait.positive?
          raise Limited.new(1) if @busy.key?(target) || @busy.keys.count { |group, _| group == pool } >= 2

          @busy[target] = true
        end
        begin
          yield
        rescue Denied
          @lock.synchronize do
            now = clock
            keys.each do |key|
              count, deadline, = @counts.delete(key)
              count, deadline = 0, now + 60 unless deadline && deadline > now
              @counts[key] = [count + 1, deadline, key[1] == :service ? 0 : now + 5]
            end
            @counts.shift while @counts.size > 4096
          end
          raise
        ensure
          @lock.synchronize { @busy.delete(target) }
        end
      end

      private

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
