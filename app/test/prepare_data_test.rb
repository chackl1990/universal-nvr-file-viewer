# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
load '/app/bin/prepare-data'

# Run in the test image, where root can set the same ownership as the installer.
class PrepareDataTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir
    @target = File.join(@tmp, 'target')
    @old = File.join(@tmp, 'legacy')
    Dir.mkdir(@target)
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def prepare(action)
    PrepareData.run(action, root: @target, legacy: @old)
  end

  def rejected(action)
    capture_io { assert_raises(SystemExit) { prepare(action) } }
  end

  def legacy
    %w[data/cams/Yard/previews config keys backups].each { |name| FileUtils.mkdir_p("#{@old}/#{name}") }
    NVR::Store.new(create: true, data: "#{@old}/data", config: "#{@old}/config", keys: "#{@old}/keys").close
    %w[data/cams/Yard/previews/fixture.jpg backups/fixture.enc].each do |name|
      File.write("#{@old}/#{name}", name)
    end
  end

  def test_install_only_prepares_empty_directories
    rejected('upgrade')
    prepare('install')
    assert_equal %w[backups cams config keys logs state], Dir.children(@target).sort
    Dir.each_child(@target) do |name|
      dir = File.stat("#{@target}/#{name}")
      assert_equal [10_001, 10_001, 0o700], [dir.uid, dir.gid, dir.mode & 0o777]
    end
    rejected('upgrade')
    File.write("#{@target}/keys/master", 'existing')
    rejected('install')
    assert_equal 'existing', File.read("#{@target}/keys/master")
  end

  def test_migration_preserves_the_original_and_all_data
    legacy
    prepare('migrate')
    assert Dir.empty?("#{@target}/logs")
    prepare('upgrade')
    rejected('migrate')
    rejected('install')
    %w[state/state.enc config/installation keys/master cams/Yard/previews/fixture.jpg
       backups/fixture.enc].each do |file|
      source = file.sub(%r{^state/}, 'data/').sub(%r{^cams/}, 'data/cams/')
      assert FileUtils.compare_file("#{@old}/#{source}", "#{@target}/#{file}"), file
      assert_equal 0o600, File.stat("#{@target}/#{file}").mode & 0o777
    end
  end

  def test_upgrade_leaves_obsolete_certificates_on_the_host
    legacy
    prepare('migrate')
    path = "#{@target}/tls"
    Dir.mkdir(path)
    File.write("#{path}/old.key", 'unchanged')
    prepare('upgrade')
    assert_equal 'unchanged', File.read("#{path}/old.key")
    File.rename(path, "#{@tmp}/outside")
    File.symlink("#{@tmp}/outside", path)
    rejected('upgrade')
  end

  def test_upgrade_adds_private_logs_to_existing_installations_only
    legacy
    prepare('migrate')
    path = "#{@target}/logs"
    Dir.rmdir(path)
    prepare('upgrade')
    stat = File.stat(path)
    assert_equal [10_001, 10_001, 0o700], [stat.uid, stat.gid, stat.mode & 0o7777]
    File.write("#{path}/existing.log", 'keep')
    prepare('upgrade')
    assert_equal 'keep', File.read("#{path}/existing.log")
    File.rename(path, "#{@tmp}/outside")
    File.symlink("#{@tmp}/outside", path)
    rejected('upgrade')
  end

  def test_migration_rejects_an_invalid_key_before_promotion
    legacy
    File.binwrite("#{@old}/keys/master", 'x' * 32)
    assert_raises(OpenSSL::Cipher::CipherError) { prepare('migrate') }
    assert_empty Dir.children(@target)
  end

  def test_migration_rejects_links_and_active_installations
    legacy
    File.open("#{@old}/data/.lock") do |lock|
      lock.flock(File::LOCK_EX)
      rejected('migrate')
    end
    link = "#{@old}/data/cams/link"
    File.symlink("#{@old}/keys/master", link)
    rejected('migrate')
    File.unlink(link)
    File.link("#{@old}/keys/master", link)
    rejected('migrate')
    assert_empty Dir.children(@target)
  end
end
