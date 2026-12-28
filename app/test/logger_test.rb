# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/web'

class LoggerTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @now = Time.utc(2026, 10, 5, 23, 59, 59)
    @path = File.join(@dir, 'nvr-2026-10-05.log')
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def logger(level = 'info', file: false)
    NVR::Log.new(level: level, file: file, directory: @dir, clock: -> { @now })
  end

  def test_severity_filter_streams_and_caller
    log = logger('InFo')
    assert log.info?
    refute log.debug?
    out, err = capture_io do
      log.debug(:media_started)
      log.info(:ready)
      log.warn(:missing_client)
      log.error(:request_failed)
      log.fatal(:service_failed)
    end
    assert_match(/\A2026-10-05 23:59:59 UTC \[INFO\] +\[logger_test.rb\] - Viewer service is listening\.\n\z/, out)
    assert_equal %w[WARN ERROR FATAL], err.scan(/\[([A-Z]+)\]/).flatten
    assert_empty Dir.children(@dir)
    _, err = capture_io { assert_equal Logger::INFO, logger('invalid').level }
    assert_includes err, 'NVR_LOG_LEVEL'
  end

  def test_redacts_untrusted_messages_exceptions_and_http_server_output
    secret = "password=secret\n203.0.113.8 /private/camera.mp4"
    log = logger('debug', file: true)
    out, err = capture_io do
      log.info(secret)
      log.error(:request_failed, IOError.new(secret))
      WEBrick::Log.new(log, WEBrick::Log::FATAL).fatal(secret)
    end
    assert_includes err, 'IOError'
    assert_includes err, 'HTTP server failure'
    refute_match(/secret|203\.0\.113|private/, out + err + File.read(@path))
  end

  def test_private_files_follow_utc_days_and_append
    log = logger('debug', file: true)
    out, err = capture_io do
      log.debug(:media_started)
      log.warn(:media_busy)
      @now += 1
      log.info(:stopped)
    end
    assert_equal 0o600, File.stat(@path).mode & 0o7777
    assert_equal out.lines.first + err, File.read(@path)
    assert_equal out.lines.last, File.read(File.join(@dir, 'nvr-2026-10-06.log'))
  end

  def test_refuses_links_and_disables_file_on_first_error
    target = File.join(@dir, 'other')
    File.open(target, 'w', 0o600) { |io| io.write('private') }
    %i[symlink link].each do |method|
      File.public_send(method, target, @path)
      log = logger(file: true)
      out, err = capture_io do
        log.info(:starting)
        File.unlink(@path)
        log.info(:ready)
      end
      assert_equal 2, out.lines.size
      assert_equal 1, err.lines.size
      refute File.exist?(@path)
      assert_equal 'private', File.read(target)
    end
    File.chmod(0o755, @dir)
    _, err = capture_io { logger(file: true).info(:starting) }
    assert_includes err, 'console output only'
    refute File.exist?(@path)
  end
end
