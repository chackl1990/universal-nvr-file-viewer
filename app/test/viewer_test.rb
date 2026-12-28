# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'timeout'
require_relative '../lib/store'
require_relative '../lib/web'

class ViewerTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir
    @options = { data: @tmp, config: @tmp, keys: @tmp }
    @store = NVR::Store.new(**@options, create: true)
    @old_cache = ENV['NVR_CAM_ROOT']
    ENV['NVR_CAM_ROOT'] = File.join(@tmp, 'separate', 'cams')
    @library = NVR::Library.new(@store)
    @camera = { 'name' => 'Café South Entrance', 'protocol' => 'local', 'folder' => 'camera',
                'timezone' => 'Europe/Vienna', 'format' => '%Y%m%d/%H%M%S', 'extensions' => 'mp4,mkv' }
    @root = ENV['NVR_LOCAL_ROOT']
    ENV['NVR_LOCAL_ROOT'] = @tmp
  end

  def teardown
    ENV['NVR_LOCAL_ROOT'] = @root
    ENV['NVR_CAM_ROOT'] = @old_cache
    @library.stop
    @store.close
    FileUtils.remove_entry(@tmp)
  end

  def test_installation_lock_backup_and_tamper
    assert_raises(RuntimeError) { NVR::Store.new(**@options) }
    assert_raises(RuntimeError) { NVR::Store.new(**@options, create: true) }
    @store.update do |s|
      s['users']['a'] = { 'name' => 'protected-data', 'role' => 'admin', 'active' => true }
      s['installed'] = true
    end
    path = File.join(@tmp, 'test.enc')
    @store.backup(path)
    refute_includes File.binread(path), 'protected-data'
    @store.update { |s| s['users']['a']['name'] = 'updated' }
    @store.restore(path)
    assert_equal 'protected-data', @store.read { |s| s['users']['a']['name'] }
    File.open(path, 'ab') { |f| f.write('x') }
    assert_raises(OpenSSL::Cipher::CipherError) { @store.restore(path) }
    @store.close
    File.unlink(File.join(@tmp, 'state.enc'))
    assert_raises(Errno::ENOENT) { NVR::Store.new(**@options) }
    assert_raises(RuntimeError) { NVR::Store.new(**@options, create: true) }
  end

  def test_formats_and_ranges
    parser = NVR::Filename.new(@camera)
    assert_equal ['mp4', Time.utc(2026, 10, 5, 4, 36, 6).to_i], parser.parse('20261005/063606.MP4')
    assert_equal ['mkv', nil], parser.parse('20260230/000000.mkv')
    assert_nil parser.parse('20261005/063606.jpg')
    other = NVR::Filename.new(@camera.merge('format' => 'Cam.1_%d-%m-%Y_%H-%M-%S'))
    assert_equal parser.parse('20261005/063606.mp4'), other.parse('dir/Cam.1_05-10-2026_06-36-06.mp4')
    assert_nil other.parse('CamX1_05-10-2026_06-36-06.mp4').last
    assert_equal [5, 3], NVR::Media.range('bytes=5-7', 10)
    assert_equal [7, 3], NVR::Media.range('bytes=-3', 10)
    assert_equal [0, 10], NVR::Media.range('bytes=0-', 10)
    assert_nil NVR::Media.range('bytes=10-', 10)
    assert_nil NVR::Media.range('bytes=2-1', 10)
  end

  def test_camera_time_zone_dst_and_midnight
    local = NVR::Filename.new(@camera)
    utc = NVR::Filename.new(@camera.merge('clock' => 'utc'))
    assert_equal Time.utc(2026, 6, 30, 22, 10).to_i, local.parse('20260701/001000.mp4').last
    assert_equal Time.utc(2026, 7, 1, 0, 10).to_i, utc.parse('20260701/001000.mp4').last
    assert_equal Time.utc(2026, 1, 1, 23, 10).to_i, local.parse('20260102/001000.mp4').last
    assert_nil local.parse('20260329/023000.mp4').last
    assert_equal Time.utc(2026, 10, 25, 0, 30).to_i, local.parse('20261025/023000.mp4').last
    assert_raises(NVR::Invalid) { NVR::Filename.new(@camera.merge('clock' => 'unknown')) }
  end

  def test_credentials_and_constraints
    cam = @camera.merge('protocol' => 'smb', 'host' => 'nas.lan', 'share' => 'videos', 'username' => 'reader', 'password' => 'fixture')
    @store.update do |s|
      old = NVR::Cameras.configure(s, 'camera_save', cam)
      change = old.merge('password' => '', 'rev' => '1')
      kept = NVR::Cameras.configure(s, 'camera_save', change)
      assert_equal 'fixture', kept['password']
      assert_raises(NVR::Invalid) { NVR::Cameras.configure(s, 'camera_save', change) }
      moved = NVR::Cameras.configure(s, 'camera_save', change.merge('rev' => '2', 'host' => 'new.lan'))
      assert_empty moved['password']
      ['../test', '.', 'a/b', 'A\\b', ''].each do |bad|
        assert_raises(NVR::Invalid) { NVR::Cameras.configure(s, 'camera_save', cam.merge('name' => bad)) }
      end
      assert_raises(NVR::Invalid) { NVR::Cameras.configure(s, 'camera_save', cam) }
    end
  end

  def test_background_index_acl_and_jpeg_previews
    path = File.join(@tmp, 'camera', '20261005', '063606.mp4')
    FileUtils.mkdir_p(File.dirname(path))
    assert system('ffmpeg','-v','error','-f','lavfi','-i','testsrc2=s=320x180:d=1','-c:v','libx264',path)
    camera = @store.update { |s| NVR::Cameras.configure(s, 'camera_save', @camera) }
    @library.start
    Timeout.timeout(15) { sleep 0.05 until @library.generated == 1 }
    id = camera['id']
    user = { 'role' => 'viewer', 'cameras' => [id], 'timezone' => 'Europe/Vienna' }
    results = @library.list(user, 'date' => '2026-10-05')
    assert_equal 1, results[:total]
    assert_equal 0, @library.list(user, 'date' => '2026-10-06')[:total]
    viewer_west = user.merge('timezone' => 'America/Los_Angeles')
    assert_equal 1, @library.list(viewer_west, 'date' => '2026-10-04')[:total]
    assert_equal 0, @library.list(viewer_west, 'date' => '2026-10-05')[:total]
    refute results[:cameras].first.key?('folder')
    clip = results[:items].first[:id]
    _, file = @library.lookup(user, id, clip)
    jpg = @library.preview(file)
    assert_equal "\xff\xd8".b, jpg[0, 2]
    cache = File.join(@tmp, 'separate', 'cams', camera['name'], 'previews', clip + '.jpg')
    assert_equal jpg, File.binread(cache)
    assert_equal 0o600, File.stat(cache).mode & 0o777
    File.binwrite(cache, 'corrupt')
    assert_nil @library.preview(file)
    Timeout.timeout(15) { sleep 0.05 until @library.generated == 2 }
    assert_equal jpg, @library.preview(file)
    user['cameras'] = []
    assert_empty @library.list(user, {})[:items]
    assert_raises(NVR::Invalid) { @library.lookup(user, id, clip) }
    File.unlink(path)
    @library.refresh(id, force: true)
    Timeout.timeout(5) { sleep 0.05 while File.exist?(cache) }
    assert_equal 0, @library.list(user.merge('role'=>'admin'), {})[:total]
  end

  def test_channel_binding_and_replay
    channel = NVR::Channel.new
    challenge = JSON.parse(channel.challenge('tab'))
    key = RbNaCl::PrivateKey.generate
    box = RbNaCl::Box.new(Base64.strict_decode64(challenge['key']), key)
    nonce = SecureRandom.random_bytes(24)
    json = JSON.generate(type: 'request', action: 'list', params: {}, id: challenge['id'])
    bytes = key.public_key.to_bytes + nonce + box.encrypt(nonce, json)
    action, _, reply = channel.open('tab', bytes)
    assert_equal 'list', action
    response = reply.json('ok' => true)
    assert_equal '{"ok":true}', box.decrypt(response[4, 24], response[28..])[52..]
    assert_raises(NVR::Channel::Rejected) { channel.open('tab', bytes) }
    assert_raises(NVR::Channel::Rejected) { channel.open('tab', json) }
  end
end
