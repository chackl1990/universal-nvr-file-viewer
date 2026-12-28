# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/idle_memory'
require_relative '../lib/media'
require_relative '../lib/live'

class IdleMemoryTest < Minitest::Test
  Library = Struct.new(:version, :preview_version, :releases) do
    def release_lists
      self.releases += 1
    end
  end

  def test_only_one_collection_after_work_and_a_quiet_interval
    memory = NVR::IdleMemory.new
    library = Library.new(0, 0, 0)
    collections = 0

    GC.stub(:start, -> { collections += 1 }) do
      10.times { memory.check(nil, library) { true } }
      assert_equal 0, collections
      assert_equal 0, library.releases

      library.version += 1
      memory.check(nil, library) { true }
      3.times do
        library.preview_version += 1
        memory.check(nil, library) { true }
      end
      assert_equal 0, library.releases
      GC.stub(:count, GC.count + 1) do
        10.times { memory.check(nil, library) { true } }
      end
      assert_equal 1, collections
      assert_equal 1, library.releases
    end
  end

  def test_waits_for_tab_close_and_the_end_of_a_native_download
    memory = NVR::IdleMemory.new
    library = Library.new(0, 0, 0)
    auth = Object.new
    def auth.session_id(*) = nil
    live = NVR::Live.new(auth, nil, library)
    media = NVR::Media.new(nil)
    idle = -> { live.idle? && media.idle? }
    tab = live.send(:register, '', '127.0.0.1')
    3.times { memory.check(20, library, &idle) }
    live.send(:disconnect, tab)
    media.send(:limit, media.instance_variable_get(:@slots)) do
      memory.check(20, library, &idle)
    end
    assert_equal 0, library.releases
    10.times { memory.check(20, library, &idle) }
    assert_equal 1, library.releases
  end
end
