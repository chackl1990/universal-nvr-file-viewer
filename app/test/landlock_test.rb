# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tempfile'

class LandlockTest < Minitest::Test
  LAUNCHER = '/app/bin/landlock'
  RUBY_BIN = '/usr/bin/ruby'

  def launch(mode, *args, input: '')
    Open3.capture3({ 'NVR_LANDLOCK' => mode, 'NVR_LOCAL_ROOT' => nil, 'NVR_LANDLOCK_ABI' => '999' },
                   LAUNCHER, *args, stdin_data: input)
  end

  def abi
    out, err, status = launch(nil, '--abi')
    assert status.success?, err
    assert_match(/\A\d+\n\z/, out)
    out.to_i
  end

  def test_invalid_profiles_and_modes_never_run_the_command
    [['auto', 'unknown'], ['off', 'web'], ['', 'media']].each do |mode, profile|
      out, err, status = launch(mode, profile, RUBY_BIN, '-e', 'print "unexpected"')
      assert_equal 125, status.exitstatus
      assert_empty out
      refute_empty err
    end
  end

  def test_default_and_explicit_required_modes
    version = abi
    [nil, 'required'].each do |mode|
      out, err, status = launch(mode, 'web', RUBY_BIN, '-e', 'print ENV.fetch("NVR_LANDLOCK_ABI")')
      if version < 3
        assert_equal 125, status.exitstatus
        assert_empty out
        assert_includes err, 'Refusing to start'
      else
        assert status.success?, err
        assert_equal version.to_s, out
      end
    end
  end

  def test_auto_mode_and_media_descriptor_pipeline
    version = abi
    active, warning, service = launch('auto', 'web', RUBY_BIN, '-e', 'print ENV.fetch("NVR_LANDLOCK_ABI")')
    assert service.success?, warning
    assert_equal (version >= 3 ? version : 0).to_s, active
    out, err, status = launch('auto', 'media', '/usr/bin/timeout', '15', '/usr/bin/ffmpeg',
                              '-v', 'error', '-f', 'rawvideo', '-video_size', '1x1', '-pixel_format', 'gray',
                              '-fd', '0', '-i', 'fd:', '-c:v', 'copy', '-f', 'rawvideo', 'pipe:1', input: 'M')
    assert status.success?, err
    assert_equal 'M', out
    if version < 3
      assert_includes err, 'WARNING: auto mode is running without Landlock'
    else
      refute_includes err, 'WARNING'
    end
  end

  # Only an enforcing kernel can verify these decisions. Keep fallback
  # behavior separate from the tests of actual kernel access controls.
  def test_profile_boundaries
    skip 'Landlock ABI 3+ unavailable' if abi < 3

    probe = <<~'CODE'
      require 'tempfile'
      require_relative 'lib/web'
      Thread.new { %w[status io].each { |name| File.read("/proc/self/#{name}") } }.value
      %w[/data /config /tmp].each { |dir| Tempfile.create('probe', dir) { |f| f.write('ok') } }
      Dir.entries('/keys')
      begin
        Tempfile.create('probe', '/keys') { abort 'Unexpected write access to /keys' }
      rescue Errno::EACCES
      end
      %w[/tls /backups].each do |dir|
        begin
          Dir.entries(dir)
          abort "Unexpected access to #{dir}"
        rescue Errno::EACCES
        end
      end
      abort 'Nested media profile failed' unless system('/app/bin/landlock', 'media', '/usr/bin/ffmpeg', '-version')
      system('/app/bin/landlock', 'reader', '/app/lib/storage/reader')
      abort 'Reader did not reject missing arguments' unless $?.exitstatus == 2
    CODE
    _, err, status = launch('required', 'web', RUBY_BIN, '-e', probe)
    assert status.success?, err

    %w[reader media proxy].each do |profile|
      _, err, status = launch('auto', profile, RUBY_BIN, '-e', 'exit 0')
      assert_equal 125, status.exitstatus
      assert_includes err, 'execute command'
      refute_includes err, 'WARNING'
    end
    Tempfile.create('private') do |f|
      _, err, status = launch('required', 'media', '/usr/bin/ffmpeg', '-v', 'error',
                              '-i', f.path, '-f', 'null', '-')
      refute status.success?
      assert_includes err, 'Permission denied'
      _, err, status = launch('required', 'proxy', '/usr/bin/caddy', 'validate',
                              '--config', f.path, '--adapter', 'caddyfile')
      refute status.success?
      assert_includes err.downcase, 'permission denied'
    end
  end

  def test_media_tcp_restrictions
    skip 'Landlock ABI 4+ unavailable' if abi < 4

    ['tcp://127.0.0.1:65431?listen=1&listen_timeout=1000', 'tcp://127.0.0.1:65431'].each do |url|
      _, err, status = launch('required', 'media', '/usr/bin/timeout', '5', '/usr/bin/ffmpeg',
                              '-v', 'error', '-i', url, '-f', 'null', '-')
      refute status.success?
      assert_includes err, 'Permission denied'
    end
  end
end
