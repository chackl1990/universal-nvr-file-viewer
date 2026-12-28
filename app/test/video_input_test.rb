# frozen_string_literal: true

require 'minitest/autorun'
require 'digest'
require 'open3'
require 'tmpdir'
require_relative '../lib/video_input'

class VideoInputTest < Minitest::Test
  Clip = Struct.new(:path, :ext, :size)
  CAMERA = { 'protocol' => 'local', 'folder' => '' }.freeze

  def setup
    @dir = Dir.mktmpdir
    @previous = ENV['NVR_LOCAL_ROOT']
    ENV['NVR_LOCAL_ROOT'] = @dir
  end

  def teardown
    ENV['NVR_LOCAL_ROOT'] = @previous
    FileUtils.remove_entry(@dir)
  end

  def test_trailing_index_decodes_from_pipe_like_a_seekable_source
    file = recording
    expected, error, status = Open3.capture3(*decoder(File.join(@dir, file.path)))
    assert status.success?, error
    Open3.popen3(*decoder('pipe:0')) do |input, output, errors, worker|
      total = 0
      NVR::VideoInput.each_chunk(CAMERA, file) do |bytes|
        assert_operator bytes.bytesize, :<=, NVR::Storage::CHUNK
        total += input.write(bytes)
      end
      input.close
      assert_equal file.size, total
      assert worker.value.success?, errors.read
      assert_equal expected, output.read
    end
    assert_equal [file.path], Dir.children(@dir)
  end

  def test_fast_start_and_fragmented_files_pass_through
    %w[+faststart +frag_keyframe+empty_moov].each do |flags|
      file = recording('-movflags', flags)
      digest = Digest::SHA256.new
      NVR::VideoInput.each_chunk(CAMERA, file) { |bytes| digest << bytes }
      assert_equal Digest::SHA256.file(File.join(@dir, file.path)).digest, digest.digest
    end
  end

  def test_only_media_before_moov_moves_for_both_offset_widths
    first = box('mdat', 'one')
    last = box('mdat', 'two')
    %w[stco co64].each do |table|
      length = index(table, [0, 0]).bytesize
      second_offset = first.bytesize + length + 8
      source = first + index(table, [8, second_offset]) + last
      assert_equal index(table, [8 + length, second_offset]) + first + last, stream(source, 'mov')
      assert_equal source, stream(source, 'mkv')
    end
  end

  def test_invalid_or_unsupported_indexes_remain_untouched
    media = box('mdat', 'payload')
    [index('stco', [8, 999]), index('co64', [1]), box('moov', 'short'),
     box('moov', [0xffffffff, 'trak'].pack('Na4')), [1, 'moov', 7].pack('Na4Q>'),
     box('moof', '') + index('stco', [8])].each do |invalid|
      assert_equal media + invalid, stream(media + invalid)
    end
  end

  def test_bound_probes_and_stop_immediately_when_the_consumer_finishes
    reads = []
    source = Object.new
    source.define_singleton_method(:read) do |_path, offset, length, &sink|
      reads << [offset, length]
      raise 'Unbounded probe' if length > 65_536
      sink.call([80_000, 'free'].pack('Na4').ljust(length, '.'))
    end
    NVR::Storage.stub(:open, ->(_, &block) { block.call(source) }) do
      NVR::VideoInput.each_chunk(CAMERA, Clip.new('sample.mp4', 'mp4', 80_000_000)) { break }
    end
    assert_equal NVR::VideoInput::MAX_PROBES, reads.size
  end

  def test_typical_trailing_index_needs_only_three_storage_reads
    prefix = box('ftyp', 'isom') + box('free', '')
    media = box('mdat', 'x' * 180_000)
    movie = index('stco', [prefix.bytesize + 8])
    bytes = prefix + media + movie
    source = Object.new
    reads = []
    source.define_singleton_method(:read) do |_path, offset, length, &sink|
      reads << [offset, length]
      sink.call(bytes.byteslice(offset, length))
    end
    size = 0
    NVR::Storage.stub(:open, ->(_, &block) { block.call(source) }) do
      file = Clip.new('sample.mp4', 'mp4', bytes.bytesize)
      NVR::VideoInput.each_chunk(CAMERA, file) { |part| size += part.bytesize }
    end
    assert_equal bytes.bytesize, size
    tail = prefix.bytesize + media.bytesize
    assert_equal [[0, 65_536], [tail, movie.bytesize], [65_536, tail - 65_536]], reads
  end

  def test_oversized_moov_is_never_buffered
    size = NVR::VideoInput::MAX_MOOV + 1
    reads = first_read(100_000, [size, 'moov'].pack('Na4'), size)
    assert_equal [[0, 65_536], [100_000, 65_536]], reads
  end

  def test_relocation_cannot_wrap_a_32_bit_offset
    movie = index('stco', [0xffff_fff0])
    reads = first_read(0xffff_ffff, movie, movie.bytesize)
    assert_equal [[0, 65_536], [0xffff_ffff, movie.bytesize]], reads
  end

  def test_incomplete_source_raises_instead_of_attempting_relocation
    File.binwrite(File.join(@dir, 'short.mp4'), 'bad')
    assert_raises(NVR::Storage::IncompleteRead) do
      NVR::VideoInput.each_chunk(CAMERA, Clip.new('short.mp4', 'mp4', 100)) { flunk }
    end
  end

  private

  # Model large files with just their headers. Stop at the first output byte.
  def first_read(media_length, movie, movie_length)
    source = Object.new
    reads = []
    source.define_singleton_method(:read) do |_path, offset, length, &sink|
      reads << [offset, length]
      header = offset.zero? ? [media_length, 'mdat'].pack('Na4') : movie
      raise 'Unbounded probe' if length > 65_536
      sink.call(header.byteslice(0, length).ljust(length, '.'))
    end
    file = Clip.new('sample.m4v', 'm4v', media_length + movie_length)
    NVR::Storage.stub(:open, ->(_, &block) { block.call(source) }) do
      NVR::VideoInput.each_chunk(CAMERA, file) do |bytes|
        assert_equal 'mdat', bytes.byteslice(4, 4)
        break
      end
    end
    reads
  end

  def recording(*flags)
    path = File.join(@dir, 'sample.mp4')
    assert system('ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:r=15:d=3',
                  '-c:v', 'mpeg4', '-threads', '1', '-q:v', '3', *flags, path)
    assert_operator File.size(path), :>, NVR::Storage::CHUNK
    Clip.new(File.basename(path), 'mp4', File.size(path))
  end

  def decoder(source)
    ['ffmpeg', '-v', 'error', '-xerror', '-threads', '1', '-i', source, '-threads', '1', '-f', 'hash', '-']
  end

  def box(type, body)
    [body.bytesize + 8, type, body].pack('Na4a*')
  end

  def index(type, offsets)
    table = [0, offsets.length].pack('NN') + offsets.pack(type == 'stco' ? 'N*' : 'Q>*')
    %w[stbl minf mdia trak moov].reduce(box(type, table)) { |child, name| box(name, child) }
  end

  def stream(bytes, ext = 'mp4')
    File.binwrite(File.join(@dir, 'test'), bytes)
    result = ''.b
    NVR::VideoInput.each_chunk(CAMERA, Clip.new('test', ext, bytes.bytesize)) { |part| result << part }
    result
  end
end
