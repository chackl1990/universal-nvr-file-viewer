# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/web'

class LoggerTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @now = Time.utc(2026, 10, 5, 23, 59, 59)
    @path = File.join(@dir, '2026-10-05.log')
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def logger(level = 'warn', file: false, retention: 30)
    NVR::Log.new(level: level, file: file, retention: retention, directory: @dir, clock: -> { @now })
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
    assert_empty out
    assert_match(/\A2026-10-05 23:59:59 UTC \[WARN\] +\[logger_test.rb\] - HTTP 403/, err)
    assert_equal %w[WARN ERROR CRITICAL], err.scan(/\[([A-Z]+)\]/).flatten
    assert_empty Dir.children(@dir)
    _, err = capture_io { assert_equal Logger::WARN, logger('invalid').level }
    assert_includes err, 'NVR_LOG_LEVEL'
    assert_equal Logger::FATAL, logger('critical').level
    assert_equal Logger::FATAL, logger('fatal').level
  end

  def test_supervisor_combines_ruby_and_caddy_without_raw_data
    log = logger('debug', file: true)
    out, err = capture_io do
      input, output = IO.pipe
      thread = log.follow(input, 'ruby')
      child = NVR::Log.new(level: 'debug', relay: output)
      child.info(:ready)
      child.warn(:media_busy)
      child.error(:request_failed, IOError.new('secret'))
      output.close
      thread.value
      log.ingest('{"level":"info","msg":"server running"}', 'caddy')
      log.ingest('{"level":"info","msg":"secret"}', 'caddy')
      log.ingest('{"level":"warn","msg":"admin endpoint disabled","credentials":"secret"}', 'caddy')
      log.ingest('{"level":"error","msg":"secret","request":{"uri":"/secret"}}', 'caddy')
      log.ingest('Landlock ABI 3 or newer required (detected 0). WARNING: auto mode is running without Landlock.', 'ruby')
      log.ingest('Error: secret', 'caddy')
    end
    assert_empty out
    assert_equal %w[WARN ERROR WARN ERROR WARN ERROR], err.scan(/\[([A-Z]+)\]/).flatten
    assert_includes err, '[caddy] - Caddy admin endpoint disabled.'
    assert_includes err, '[landlock]'
    assert_includes err, 'IOError'
    assert_includes File.read(@path), 'Viewer service is listening.'
    assert_includes File.read(@path), 'HTTPS server running.'
    assert_equal 1, File.read(@path).scan('HTTPS server diagnostic details withheld.').length
    refute_match(/secret|credentials|\{/, err + File.read(@path))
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
    assert_empty out
    assert_equal 0o600, File.stat("#{@path}.gz").mode & 0o7777
    refute File.exist?(@path)
    text = Zlib::GzipReader.open("#{@path}.gz", &:read)
    assert_includes text, '[DEBUG]'
    assert_equal err, text.lines.last
    assert_includes File.read(File.join(@dir, '2026-10-06.log')), '[INFO]'
  end

  def test_rotation_at_startup_and_retention_on_quiet_days
    older = File.join(@dir, 'nvr-2026-09-06.log')
    expired = File.join(@dir, '2026-09-05.log.gz')
    unrelated = File.join(@dir, 'notes.log')
    [older, expired, unrelated, @path].each { |p| File.open(p, 'w', 0o600) { |io| io.write('message') } }
    logger.maintain
    assert File.exist?(expired)
    log = logger(file: true)
    log.maintain
    refute File.exist?(expired)
    assert_equal 'message', Zlib::GzipReader.open("#{older}.gz", &:read)
    assert File.exist?(@path)
    @now += 1
    log.maintain
    refute File.exist?("#{older}.gz")
    assert_equal 'message', Zlib::GzipReader.open("#{@path}.gz", &:read)
    assert_equal 'message', File.read(unrelated)
    logger(file: true, retention: '1').maintain
    refute File.exist?("#{@path}.gz")
    assert_equal ['notes.log'], Dir.children(@dir)
  end

  def test_rotation_preserves_links_and_existing_archives
    target = File.join(@dir, 'target')
    File.open(target, 'w', 0o600) { |io| io.write('private') }
    File.symlink(target, File.join(@dir, '2026-09-01.log'))
    File.link(target, File.join(@dir, '2026-09-02.log.gz'))
    plain = File.join(@dir, '2026-10-04.log')
    File.open(plain, 'w', 0o600) { |io| io.write('text') }
    File.symlink(target, "#{plain}.gz")
    logger(file: true).maintain
    assert_equal 'private', File.read(target)
    assert_equal 'text', File.read(plain)
    assert_equal 5, Dir.children(@dir).size
  end

  def test_refuses_links_and_disables_file_on_first_error
    target = File.join(@dir, 'other')
    File.open(target, 'w', 0o600) { |io| io.write('private') }
    %i[symlink link].each do |method|
      File.public_send(method, target, @path)
      log = logger('info', file: true)
      out, err = capture_io do
        log.info(:starting)
        File.unlink(@path)
        log.info(:ready)
      end
      assert_empty out
      assert_equal 1, err.lines.size
      refute File.exist?(@path)
      assert_equal 'private', File.read(target)
    end
    File.chmod(0o755, @dir)
    _, err = capture_io { logger('info', file: true).info(:starting) }
    assert_includes err, 'console output only'
    refute File.exist?(@path)
  end
end
