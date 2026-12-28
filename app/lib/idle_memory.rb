# frozen_string_literal: true

require 'fiddle'

module NVR
  # Piggyback on Docker's internal readiness check. No polling thread and
  # no repeated GC while the process sits idle between scheduled scans.
  class IdleMemory
    TRIM = begin
      Fiddle::Function.new(Fiddle::Handle::DEFAULT['malloc_trim'], [Fiddle::TYPE_SIZE_T], Fiddle::TYPE_INT)
    rescue Fiddle::DLError
      nil # Only glibc provides this optional allocator hint.
    end

    def initialize
      @observed = [nil, 0, 0]
      @collections = GC.count
    end

    def check(last_transfer, library)
      work = [last_transfer, library.version, library.preview_version]
      if work != @observed
        @observed = work
        @pending = true
        return
      end
      # Wait for one quiet interval and for all tabs and transfers to end.
      return unless @pending && yield

      @pending = false
      library.release_lists
      return if GC.count == @collections && GC.stat(:malloc_increase_bytes) < 4 * 1024 * 1024

      # Collect discarded lists and image buffers before returning free
      # pages to Linux. The live recording index stays immediately available.
      GC.start
      TRIM&.call(0)
      @collections = GC.count
    end
  end
end
