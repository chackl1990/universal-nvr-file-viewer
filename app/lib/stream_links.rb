# frozen_string_literal: true

require 'securerandom'
require 'digest'

module NVR
  # The native browser media and download APIs cannot add a request body.
  # Exchange an encrypted request for a short-lived URL bound to this session,
  # client, recording and operation. Store no media data and no raw cookie.
  class StreamLinks
    CAPACITY = 512
    Entry = Struct.new(:context, :params, :deadline)

    def initialize
      @entries = {}
      @mutex = Mutex.new
    end

    def issue(ticket, ip, params)
      path = "/stream/#{SecureRandom.hex(24)}"
      seconds = params['mode'] == 'download' ? 90 : 3600
      entry = Entry.new([ip, Digest::SHA256.hexdigest(ticket)], params.slice('mode', 'id', 'camera'), clock + seconds)
      @mutex.synchronize do
        @entries.delete_if { |_, old| old.deadline <= clock }
        @entries.shift while @entries.length >= CAPACITY
        @entries[path] = entry
      end
      path
    end

    def resolve(path, context)
      entry = @mutex.synchronize { @entries[path] }
      entry.params if entry && entry.context == context && entry.deadline > clock
    end

    private

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
