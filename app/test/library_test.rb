# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'date'
require_relative '../lib/library'

class LibraryTest < Minitest::Test
  Store = Struct.new(:data, :cameras) do
    def read
      yield({ 'cameras' => cameras })
    end
  end

  def setup
    @tmp = Dir.mktmpdir
    @root, @cache = ENV.values_at('NVR_LOCAL_ROOT', 'NVR_CAM_ROOT')
    ENV['NVR_LOCAL_ROOT'] = @tmp
    ENV['NVR_CAM_ROOT'] = File.join(@tmp, 'cache')
    @id = 'a' * 24
    @camera = { 'id' => @id, 'name' => 'Garden', 'rev' => 1, 'source_rev' => 1,
                'protocol' => 'local', 'folder' => 'clips', 'timezone' => 'Europe/Vienna',
                'format' => '%Y%m%d/%H%M%S', 'extensions' => 'mp4' }
    @store = Store.new(@tmp, { @id => @camera })
    @library = NVR::Library.new(@store)
    @indexes = @library.instance_variable_get(:@indexes)
    @day = File.join(@tmp, 'clips', '20260615')
    FileUtils.mkdir_p(@day)
    %w[010101.mp4 010102.MP4].each { |name| File.write(File.join(@day, name), 'clip') }
  end

  def teardown
    @library.stop
    ENV['NVR_LOCAL_ROOT'], ENV['NVR_CAM_ROOT'] = @root, @cache
    FileUtils.remove_entry(@tmp)
  end

  def test_reuses_only_files_with_unchanged_source_and_camera_revision
    %w[.hidden @eaDir @eaDirectory].each do |name|
      FileUtils.mkdir_p(File.join(@day, name))
      File.write(File.join(@day, name, 'unknown.mp4'), 'clip')
    end
    first = @indexes[@id] = @library.send(:discover, @camera)
    assert_equal 3, first.files.size
    assert_same first.files, @library.send(:discover, @camera).files
    file = first.files.values.find { |f| f.path.end_with?('010101.mp4') }
    id = Digest::SHA256.hexdigest([@id, 1, file.path, file.size, File.mtime(File.join(@tmp, 'clips', file.path)).to_i].join("\0"))
    assert_same file, first.files.fetch(id)
    assert_same file.id, first.files.keys.find { |key| key == id }
    assert first.files.values.all? { |f| f.ext.equal?(file.ext) }

    File.write(File.join(@day, '010102.MP4'), 'longer clip')
    changed = @indexes[@id] = @library.send(:discover, @camera)
    refute_equal first.fingerprint, changed.fingerprint
    assert_same file, changed.files.fetch(id)
    assert_equal 2, (first.files.keys & changed.files.keys).size
    @camera['rev'] += 1
    @camera['playback'] = 'convert'
    assert_equal 2, @library.send(:discover, @camera).files.fetch(id).rev
  end

  def test_scan_releases_obsolete_lists_without_waiting_for_a_browser
    @library.define_singleton_method(:render) { |*| true }
    @library.start
    Timeout.timeout(5) { sleep 0.01 until @library.version == 1 }
    @library.list({ 'role' => 'admin', 'timezone' => 'UTC' }, {})
    lists = @library.instance_variable_get(:@lists)
    refute_empty lists
    @library.refresh(@id, force: true)
    Timeout.timeout(5) { sleep 0.01 until @library.version == 2 }
    refute_empty lists
    File.unlink(File.join(@day, '010101.mp4'))
    @library.refresh(@id, force: true)
    Timeout.timeout(5) { sleep 0.01 until @library.version == 3 }
    assert_empty lists
    @library.list({ 'role' => 'admin', 'timezone' => 'UTC' }, {})
    @store.cameras.clear
    @library.refresh(@id, force: true)
    assert_empty lists
  end

  def test_priority_preview_is_removed_from_the_background_queue
    index = @library.send(:discover, @camera)
    pending = @library.send(:missing_previews, index)
    @library.instance_variable_get(:@batches)[@id] = pending
    first, second = index.files.values
    @library.enqueue(second)
    assert_same second, @library.send(:next_file)
    assert_equal [first], pending.values
    assert_equal 2, index.files.size
  end

  def test_warm_sweep_checks_each_jpeg_and_rejects_directory_links
    index = @library.send(:discover, @camera)
    dir = @library.send(:preview_dir, @camera['name'])
    FileUtils.mkdir_p(dir)
    good, bad = index.files.keys
    File.binwrite(File.join(dir, "#{good}.jpg"), "\xff\xd8\xff".b + 'x' * 144 + "\xff\xd9".b)
    File.binwrite(File.join(dir, "#{bad}.jpg"), 'x' * 144)
    assert_equal [bad], @library.send(:missing_previews, index).keys

    File.rename(dir, "#{dir}-moved")
    File.symlink("#{dir}-moved", dir)
    assert_equal index.files, @library.send(:missing_previews, index)
  end

  def test_idle_release_keeps_the_index_and_page_order
    @indexes[@id] = @library.send(:discover, @camera)
    user = { 'role' => 'admin', 'timezone' => 'UTC' }
    initial = @library.list(user, {})
    @library.release_lists
    assert_empty @library.instance_variable_get(:@lists)
    assert_equal initial, @library.list(user, {})
  end
end
