# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/media'

class MediaTest < Minitest::Test
  Reply = Struct.new(:meta, :frames) do
    def json(data)
      self.meta = data
      'metadata'
    end

    def frame(bytes)
      frames << bytes
      'frame'
    end
  end

  def setup
    @root = Dir.mktmpdir
    @old_root = ENV['NVR_LOCAL_ROOT']
    ENV['NVR_LOCAL_ROOT'] = @root
    @media = NVR::Media.new(nil)
    @camera = { 'protocol' => 'local', 'folder' => '' }
    @file = NVR::Recording.new(path: 'Café "clip" #1.mp4', ext: 'mp4', size: 10)
    @path = File.join(@root, @file.path)
    File.write(@path, '0123456789')
  end

  def teardown
    ENV['NVR_LOCAL_ROOT'] = @old_root
    FileUtils.remove_entry(@root)
  end

  def native(mode = 'play', range = '', &access)
    access ||= -> { [@camera, @file] }
    @media.native({ 'mode' => mode, 'range' => range }, &access)
  end

  def test_native_full_range_and_download_headers
    status, headers, body = native
    assert_equal 200, status
    assert_equal 'no-store', headers['cache-control']
    assert_equal 'nosniff', headers['x-content-type-options']
    assert_equal 'video/mp4', headers['content-type']
    assert_equal '10', headers['content-length']
    assert_equal 'bytes', headers['accept-ranges']
    assert_equal '0123456789', body.to_a.join
    status, headers, body = native('download', 'bytes=-4')
    assert_equal 206, status
    assert_equal 'bytes 6-9/10', headers['content-range']
    assert_equal '4', headers['content-length']
    assert_equal %q(attachment; filename="recording.mp4"; filename*=UTF-8''Caf%C3%A9%20%22clip%22%20%231.mp4),
                 headers['content-disposition']
    assert_equal '6789', body.to_a.join
    @file.ext = 'html'
    _, headers, = native
    assert_equal 'application/octet-stream', headers['content-type']
    assert_match(/\Aattachment;/, headers['content-disposition'])
  end

  def test_unsatisfiable_range_never_starts_reader
    File.unlink(@path)
    %w[bytes=10- bytes=4-1 bytes=0-2,5-9 bytes=-0].each do |range|
      status, headers, body = native('play', range)
      assert_equal 416, status
      assert_equal 'bytes */10', headers['content-range']
      assert_equal '0', headers['content-length']
      assert_empty body
      reply = Reply.new(nil, [])
      status, _, body = @media.stream(reply, { 'range' => range }) { [@camera, @file] }
      assert_equal 200, status
      assert_equal ['metadata'], body.to_a
      assert_equal({ status: 416, size: 10 }, reply.meta)
      assert_empty reply.frames
    end
  end

  def test_encrypted_range_and_incomplete_read
    reply = Reply.new(nil, [])
    access = -> { [@camera, @file] }
    status, headers, body = @media.stream(reply, { 'range' => 'bytes=3-5' }, &access)
    assert_equal 200, status
    assert_equal 'application/octet-stream', headers['content-type']
    assert_nil headers['content-length']
    assert_nil reply.meta
    assert_equal %w[metadata frame frame], body.to_a
    assert_equal [206, 3, 3], reply.meta.values_at(:status, :start, :length)
    assert_equal ['345', ''], reply.frames
    @file.size = 12
    reply.frames.clear
    capture_io do
      assert_raises(IOError) { @media.stream(reply, {}, &access).last.to_a }
      assert_raises(IOError) { native.last.to_a }
    end
    refute_includes reply.frames, ''
    assert @media.idle?
  end

  def test_revocation_stops_before_the_next_chunk
    @file.size = NVR::Storage::CHUNK + 1
    File.write(@path, 'x' * @file.size)
    checks = 0
    _, _, body = native do
      checks += 1
      raise NVR::Auth::Error if checks > 2
      [@camera, @file]
    end
    assert_equal 1, checks
    output = 0
    assert_raises(IOError) { body.each { |chunk| output += chunk.bytesize } }
    assert_equal NVR::Storage::CHUNK, output
    assert @media.idle?
  end

  def test_conversion_drains_both_pipes_and_aborts_a_disconnected_client
    assert system('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:r=25:d=8',
                  '-c:v', 'libx264', '-preset', 'ultrafast', '-threads', '1', '-y', @path)
    @file.size = File.size(@path)
    status, headers, body = native('convert', 'bytes=3-5')
    assert_equal 200, status
    assert_equal 'none', headers['accept-ranges']
    assert_nil headers['content-length']
    assert_nil headers['transfer-encoding']
    closed = false
    source = NVR::VideoInput.method(:each_chunk)
    blocked = lambda do |camera, file, &sink|
      source.call(camera, file, &sink)
      sleep 30
    ensure
      closed = true
    end
    Timeout.timeout(15) do
      NVR::VideoInput.stub(:each_chunk, blocked) do
        assert_raises(IOError) { body.each { raise Errno::EPIPE } }
      end
      assert closed, 'The feeder must release the source on disconnect'
      # The same encoder slot must be immediately reusable.
      bytes = native('convert').last.to_a.join
      assert_equal 'ftyp', bytes.byteslice(4, 4)
      assert bytes.include?('moof')
      assert bytes.include?('mdat')
    end
  end
end
