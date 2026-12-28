# frozen_string_literal: true

require 'minitest/autorun'
require 'stringio'
require 'tmpdir'
require 'webrick'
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

  def response
    WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
  end

  def native(mode = 'play', range = '', &access)
    res = response
    access ||= -> { [@camera, @file] }
    @media.native(res, { 'mode' => mode, 'range' => range }, &access)
    res
  end

  def read(res)
    io = StringIO.new(''.b)
    res.body.call(io)
    io.string
  end

  def test_native_full_range_and_download_headers
    res = native
    assert_equal 200, res.status
    assert_equal 'no-store', res['Cache-Control']
    assert_equal 'nosniff', res['X-Content-Type-Options']
    assert_equal 'video/mp4', res['Content-Type']
    assert_equal '10', res['Content-Length']
    assert_equal 'bytes', res['Accept-Ranges']
    assert_equal '0123456789', read(res)
    res = native('download', 'bytes=-4')
    assert_equal 206, res.status
    assert_equal 'bytes 6-9/10', res['Content-Range']
    assert_equal '4', res['Content-Length']
    assert_equal %q(attachment; filename="recording.mp4"; filename*=UTF-8''Caf%C3%A9%20%22clip%22%20%231.mp4),
                 res['Content-Disposition']
    assert_equal '6789', read(res)
    @file.ext = 'html'
    assert_equal 'application/octet-stream', native['Content-Type']
    assert_match(/\Aattachment;/, native['Content-Disposition'])
  end

  def test_unsatisfiable_range_never_starts_reader
    File.unlink(@path)
    %w[bytes=10- bytes=4-1 bytes=0-2,5-9 bytes=-0].each do |range|
      res = native('play', range)
      assert_equal 416, res.status
      assert_equal 'bytes */10', res['Content-Range']
      assert_equal '0', res['Content-Length']
      assert_empty res.body
    end
  end

  def test_encrypted_range_and_incomplete_read
    reply = Reply.new(nil, [])
    res = response
    access = -> { [@camera, @file] }
    @media.stream(res, reply, { 'range' => 'bytes=3-5' }, &access).call(StringIO.new)
    assert_equal [206, 3, 3], reply.meta.values_at(:status, :start, :length)
    assert_equal ['345', ''], reply.frames
    @file.size = 12
    reply.frames.clear
    capture_io do
      assert_raises(IOError) { @media.stream(res, reply, {}, &access).call(StringIO.new) }
      assert_raises(IOError) { read(native) }
    end
    refute_includes reply.frames, ''
    refute res.keep_alive
  end

  def test_revocation_stops_before_the_next_chunk
    @file.size = NVR::Storage::CHUNK + 1
    File.write(@path, 'x' * @file.size)
    checks = 0
    res = native do
      checks += 1
      raise NVR::Auth::Error if checks > 2
      [@camera, @file]
    end
    output = StringIO.new
    assert_raises(IOError) { res.body.call(output) }
    assert_equal NVR::Storage::CHUNK, output.size
    refute res.keep_alive
  end

  def test_conversion_drains_both_pipes_and_aborts_a_disconnected_client
    assert system('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:r=25:d=8',
                  '-c:v', 'libx264', '-preset', 'ultrafast', '-threads', '1', '-y', @path)
    @file.size = File.size(@path)
    res = native('convert', 'bytes=3-5')
    assert_equal 200, res.status
    assert_equal 'none', res['Accept-Ranges']
    assert_nil res['Content-Length']
    assert res.chunked?
    closed = false
    source = NVR::VideoInput.method(:each_chunk)
    blocked = lambda do |camera, file, &sink|
      source.call(camera, file, &sink)
      sleep 30
    ensure
      closed = true
    end
    client = Object.new
    def client.write(_bytes)
      raise Errno::EPIPE
    end
    Timeout.timeout(15) do
      NVR::VideoInput.stub(:each_chunk, blocked) do
        assert_raises(IOError) { res.body.call(client) }
      end
      assert closed, 'The feeder must release the source on disconnect'
      # The same encoder slot must be immediately reusable.
      bytes = read(native('convert'))
      assert_equal 'ftyp', bytes.byteslice(4, 4)
      assert bytes.include?('moof')
      assert bytes.include?('mdat')
    end
  end
end
