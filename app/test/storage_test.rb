# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/storage'

class StorageTest < Minitest::Test
  Storage = NVR::Storage

  def setup
    @root = Dir.mktmpdir
    @old_root = ENV['NVR_LOCAL_ROOT']
    ENV['NVR_LOCAL_ROOT'] = @root
    @camera = { 'protocol' => 'local', 'folder' => 'Entrance/Courtyard #4' }
    @dir = File.join(@root, @camera['folder'])
    FileUtils.mkdir_p(File.join(@dir, '20260302'))
    @name = '20260302/153000.mp4'
    @content = (0..255).to_a.pack('C*') * 1200
    File.binwrite(File.join(@dir, @name), @content)
  end

  def teardown
    ENV['NVR_LOCAL_ROOT'] = @old_root
    FileUtils.remove_entry(@root)
  end

  def test_lists_only_own_files_and_delivers_ranges
    File.write(File.join(@root, 'elsewhere.mp4'), 'private')
    File.symlink(@root, File.join(@dir, 'parent'))
    File.symlink(File.join(@root, 'elsewhere.mp4'), File.join(@dir, 'film'))
    File.link(File.join(@root, 'elsewhere.mp4'), File.join(@dir, 'duplicate'))
    Storage.open(@camera) do |s|
      mtime = File.mtime(File.join(@dir, @name)).to_i
      assert_equal [[@name, @content.size, mtime]], s.each_file.to_a
      assert_equal @content.byteslice(33, 180_000), s.read(@name, 33, 180_000).to_a.join
      assert_equal [], s.read(@name, 0, 0).to_a
      assert_raises(Storage::Error) { s.read(@name, @content.size - 1, 2).to_a }
      %w[film duplicate parent/elsewhere.mp4].each do |name|
        assert_raises(Storage::Error) { s.read(name, 0, 1).to_a }
      end
    end
  end

  def test_path_component_limits_apply_in_bytes
    ['.', '..', 'a/', './a', 'a/.', 'a/..', 'a//file', '/file', "a/\n", 'x' * 256, 'a/' + 'é' * 128].each do |path|
      refute Storage.valid_path?(path), path
    end
    ['...', 'a/.clip', 'a/..clip', 'a/' + 'x' * 255, 'é' * 127 + '/x'].each do |path|
      assert Storage.valid_path?(path), path
    end
  end

  def test_invalid_ranges_and_paths_never_reach_source
    Storage.open(@camera) do |s|
      [[-1, 1], [1, -1], [1, 2**63]].each do |offset, length|
        assert_raises(ArgumentError) { s.read(@name, offset, length).to_a }
      end
      ["a\0b", '../outside', '/root', 'a//b', 'a/./b', 'a/../b', '..\\outside'].each do |name|
        assert_raises(ArgumentError) { s.read(name, 0, 1).to_a }
        assert_raises(ArgumentError) { Storage.validate!(@camera.merge('folder' => name)) }
      end
    end
    ENV.delete('NVR_LOCAL_ROOT')
    assert_raises(ArgumentError) { Storage.validate!(@camera) }
    ENV['NVR_LOCAL_ROOT'] = '/'
    assert_raises(ArgumentError) { Storage.validate!(@camera) }
    File.symlink(@root, File.join(@root, 'link'))
    ENV['NVR_LOCAL_ROOT'] = File.join(@root, 'link')
    Storage.open(@camera) { |s| assert_raises(Storage::Error) { s.each_file.to_a } }
  end

  def test_remote_settings
    smb = { 'protocol' => 'smb', 'host' => 'nas.lan', 'share' => 'My Videos' }
    nfs = { 'protocol' => 'nfs', 'host' => '192.168.10.1', 'share' => '/disk/videos' }
    assert Storage.validate!(smb)
    assert Storage.validate!(nfs.merge('nfs_version' => '4', 'uid' => '1023'))
    %w[user@host host:8000 host/folder example#foo].each do |host|
      assert_raises(ArgumentError) { Storage.validate!(smb.merge('host' => host)) }
    end
    assert_raises(ArgumentError) { Storage.validate!(smb.merge('share' => 'Bad/Folder')) }
    assert_raises(ArgumentError) { Storage.validate!(smb.merge('username' => "a\0b")) }
    assert_raises(ArgumentError) { Storage.validate!(nfs.merge('share' => 'disk')) }
    assert_raises(ArgumentError) { Storage.validate!(nfs.merge('gid' => '-1')) }
    assert_raises(ArgumentError) { Storage.validate!(nfs.merge('nfs_version' => '2')) }
  end

  def test_disconnected_sources_report_failure_instead_of_empty_list
    %w[smb nfs].each do |protocol|
      config = { 'protocol' => protocol, 'host' => '127.0.0.1',
                 'share' => protocol == 'smb' ? 'missing' : '/missing', 'nfs_version' => 4 }
      Storage.open(config) do |s|
        error = assert_raises(Storage::Error) { s.each_file.to_a }
        refute_match(/Storage reader is missing/, error.message)
        assert_match(/NFS export|timed out/, error.message) if protocol == 'nfs'
      end
    end
  end

  def test_nfs_uses_explicit_ids_including_zero_and_never_promotes_blank_ids
    config = { 'protocol' => 'nfs', 'host' => 'nas.lan', 'share' => '/videos', 'folder' => 'entrance' }
    echo = [RbConfig.ruby, '-e', 'print "1\t1\t", STDIN.read.split("\0").last(3).join("-"), "\0"']
    NVR::Sandbox.stub(:command, echo) do
      [['', '', '3-65534-65534'], ['0', '0', '3-0-0'], ['1234', '2345', '3-1234-2345']].each do |uid, gid, expected|
        Storage.open(config.merge('uid' => uid, 'gid' => gid)) do |source|
          assert_equal [[expected, 1, 1]], source.each_file.to_a
        end
      end
    end
  end

  def test_nfs_errors_distinguish_export_folder_and_recording
    config = { 'protocol' => 'nfs', 'host' => 'nas.lan', 'share' => '/videos' }
    Storage.open(config) do |source|
      { 11 => /rejected the NFS export/, 14 => /folder access was denied/,
        15 => /folder was not found/, 19 => /denied access to the recording/ }.each do |code, message|
        NVR::Sandbox.stub(:command, [RbConfig.ruby, '-e', 'STDIN.read; exit ARGV.first.to_i', code.to_s]) do
          error = assert_raises(Storage::Error) do
            code == 19 ? source.read('video.mp4', 0, 1).to_a : source.each_file.to_a
          end
          assert_match message, error.message
        end
      end
    end
  end

  def test_partial_nfs_scan_keeps_readable_files_and_warns
    config = { 'protocol' => 'nfs', 'host' => 'nas.lan', 'share' => '/videos' }
    partial = [RbConfig.ruby, '-e', 'STDIN.read; print "1\t2\tclip.mp4\0"; exit 17']
    NVR::Sandbox.stub(:command, partial) do
      Storage.open(config) do |source|
        files = []
        error = assert_raises(Storage::Error) { source.each_file { |name, *_| files << name } }
        assert_equal ['clip.mp4'], files
        assert_match(/Partial NFS scan/, error.message)
      end
    end
  end
end

# Run against isolated Samba/Ganesha fixtures, never against camera data.
if ENV['NVR_STORAGE_TEST_FILE']
  require 'json'

  class NetworkStorageTest < Minitest::Test
    def test_listing_and_exact_ranges
      cameras = JSON.parse(File.read(ENV.fetch('NVR_STORAGE_TEST_FILE')))
      refute_empty cameras
      cameras.each do |camera|
        NVR::Storage.open(camera) do |s|
          rows = s.each_file.to_a.sort
          assert_equal [['20260302/153000.mp4', 10], ['20260302/173000_ü%20.mp4', 10]],
                       rows.map { |r| r.first(2) }
          assert rows.all? { |r| r.last.is_a?(Integer) }
          assert_equal '0123456789', s.read(rows[0][0], 0, 10).to_a.join
          assert_equal '1234', s.read(rows[0][0], 1, 4).to_a.join
          assert_equal '2345', s.read(rows[1][0], 1, 4).to_a.join
          assert_raises(NVR::Storage::Error) { s.read(rows[1][0], 5, 6).to_a }
        end
      end
    end
  end
end
