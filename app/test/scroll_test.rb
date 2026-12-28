# frozen_string_literal: true

require 'minitest/autorun'
require 'date'
require_relative '../lib/library'

class ScrollTest < Minitest::Test
  Store = Struct.new(:data, :cameras) do
    def read
      yield({ 'cameras' => cameras })
    end
  end

  def setup
    @tmp = Dir.mktmpdir
    @old_root, @old_cache = ENV.values_at('NVR_LOCAL_ROOT', 'NVR_CAM_ROOT')
    ENV['NVR_LOCAL_ROOT'] = @tmp
    ENV['NVR_CAM_ROOT'] = File.join(@tmp, 'cache')
    @cameras = {}
    @library = NVR::Library.new(Store.new(@tmp, @cameras))
    @indexes = @library.instance_variable_get(:@indexes)
    @a, @b = %w[a b].map do |name|
      id = name * 24
      @cameras[id] = { 'id' => id, 'name' => name, 'rev' => 1, 'folder' => name, 'protocol' => 'local',
                       'timezone' => 'UTC', 'format' => '%Y%m%d_%H%M%S', 'extensions' => 'mp4,mkv' }
      Dir.mkdir(File.join(@tmp, name))
      25.times { |i| File.write(File.join(@tmp, name, format('20261005_0000%02d.mp4', i)), name) }
      scan(id)
      id
    end
    @user = { 'role' => 'viewer', 'timezone' => 'UTC', 'cameras' => [@a, @b], 'download' => false }
  end

  def teardown
    ENV['NVR_LOCAL_ROOT'], ENV['NVR_CAM_ROOT'] = @old_root, @old_cache
    FileUtils.remove_entry(@tmp)
  end

  def scan(id)
    @indexes[id] = @library.send(:discover, @cameras.fetch(id))
  end

  def test_global_order_ties_unknown_dates_and_legacy_pages
    %w[unknown.mkv 19600101_010203.mp4].each { |name| File.write(File.join(@tmp, 'a', name), 'x') }
    scan(@a)
    first = @library.list(@user, {})
    assert_equal [52, 3, 1, 24], first.values_at(:total, :pages, :page) + [first[:items].length]
    snapshot = first.fetch(:snapshot)
    assert_match(/\A[0-9a-f]{64}\z/, snapshot)
    second = @library.list(@user, 'page' => '2', 'snapshot' => snapshot)
    last = @library.list(@user, 'page' => '3')
    assert_equal [2, 3], [second[:page], last[:page]]
    rows = first[:items] + second[:items] + last[:items]
    assert_equal 52, rows.map { |r| r[:id] }.uniq.size
    assert_equal %w[19600101_010203.mp4 unknown.mkv], rows.last(2).map { |r| r[:name] }
    rows.first(50).each_slice(2).with_index do |pair, i|
      assert_equal [format('20261005_0000%02d.mp4', 24 - i)], pair.map { |r| r[:name] }.uniq
      assert_operator pair.first[:id], :<, pair.last[:id]
    end
  end

  def test_identical_rescan_and_filter_changes
    snapshot = @library.list(@user, {})[:snapshot]
    next_page = { 'snapshot' => snapshot, 'page' => '2' }
    scan(@a)
    @indexes[@a].updated += 10
    assert_equal [snapshot, 2], @library.list(@user, next_page).values_at(:snapshot, :page)
    { 'camera' => @a, 'search' => '2026', 'ext' => 'mp4', 'date' => '2026-10-05' }.each do |key, value|
      changed = @library.list(@user, next_page.merge(key => value))
      assert_equal 1, changed[:page]
      refute_equal snapshot, changed[:snapshot]
    end
    %w[timezone download].zip(['Europe/Vienna', true]).each do |key, value|
      assert_equal 1, @library.list(@user.merge(key => value), next_page)[:page]
    end
    File.write(File.join(@tmp, 'b', '20261005_000000.mp4'), 'changed')
    scan(@b)
    assert_equal 1, @library.list(@user, next_page)[:page]
  end

  def test_snapshot_never_grants_access_or_reveals_other_cameras
    both = @library.list(@user, {})
    @user['cameras'] = [@a]
    one = @library.list(@user, 'snapshot' => both[:snapshot], 'page' => '2')
    assert_equal [25, 1], one.values_at(:total, :page)
    assert_equal [@a], one[:cameras].map { |c| c['id'] }
    assert_equal [@a], one[:items].map { |r| r[:camera] }.uniq
    refute one[:cameras].first.key?('folder')
    assert_empty @library.list(@user, 'camera' => @b)[:items]
    @cameras[@b]['rev'] += 1
    scan(@b)
    assert_equal one[:snapshot], @library.list(@user, {})[:snapshot]
    @cameras[@a]['rev'] += 1
    changed = @library.list(@user, 'snapshot' => one[:snapshot], 'page' => '2')
    refute_equal one[:snapshot], changed[:snapshot]
    assert_empty changed[:items]
  end
end
