# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../lib/thumbnail'

class ThumbnailTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @output = File.join(@dir, 'cache', 'preview.jpg')
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_sample_every_half_second_then_reuse_the_first_good_frame
    video = recording("black:s=160x90:r=8:d=12," \
                      "drawbox=color=red:t=fill:enable='gt(t,10)'," \
                      "drawbox=color=lime:t=fill:enable='eq(t,10.5)'")
    assert NVR::Thumbnail.generate(video, @output)
    assert_green_preview
    assert_equal 0o600, File.stat(@output).mode & 0o777
    assert_equal ['preview.jpg'], Dir.children(File.dirname(@output))

    File.unlink(video)
    assert NVR::Thumbnail.generate(video, @output), 'cache hit requires no input access'
  end

  def test_limit_to_640_pixels_without_upscaling
    [[1920,1080,640,360], [1080,1920,360,640], [320,180,320,180]].each do |w,h,tw,th|
      video = recording("lime:s=#{w}x#{h}:r=1:d=1")
      assert NVR::Thumbnail.generate(video, @output)
      actual = run_tool('ffprobe', '-v', 'error', '-show_entries', 'stream=width,height',
                        '-of', 'csv=p=0:s=x', @output)
      assert_equal "#{tw}x#{th}", actual.strip
      File.unlink(video)
      File.unlink(@output)
    end
  end

  def test_large_recordings_can_stop_reading_early
    video = recording('lime:s=320x180:r=8:d=2', 'mkv')
    chunks = 0
    success = NVR::Thumbnail.from_stream(@output) do |sink|
      bytes = File.binread(video)
      10_000.times do
        sink.call(bytes)
        chunks += 1
      end
    end
    assert success
    assert_operator chunks, :<, 10_000
    assert_green_preview
  end

  def test_recover_after_a_damaged_keyframe
    video = recording("red:s=160x90:r=8:d=2,drawbox=color=lime:t=fill:enable='gte(t,1)'")
    packets = run_tool('ffprobe', '-v', 'error', '-select_streams', 'v', '-show_entries',
                       'packet=size,pos', '-of', 'csv=p=0', video)
    size, offset = packets.lines.first.split(',').map(&:to_i)
    File.binwrite(video, "\0" * size, offset)
    assert NVR::Thumbnail.generate(video, @output)
    assert_green_preview
  end

  def test_short_mkv_replaces_an_incomplete_cache_file
    video = recording('lime:s=160x90:r=20:d=0.05', 'mkv')
    FileUtils.mkdir_p(File.dirname(@output))
    File.binwrite(@output, "\xff\xd8")
    refute NVR::Thumbnail.cached?(@output)
    assert NVR::Thumbnail.generate(video, @output)
    assert_green_preview
  end

  def test_cache_sweep_and_preview_reads_apply_the_same_file_checks
    path = File.join(@dir, 'cached.jpg')
    jpeg = "\xff\xd8\xff".b + 'x' * 128 + "\xff\xd9".b
    File.binwrite(path, jpeg)
    assert NVR::Thumbnail.cached?(path)
    assert_equal jpeg, NVR::Thumbnail.read_cached(path)

    link = File.join(@dir, 'link.jpg')
    File.symlink(path, link)
    refute NVR::Thumbnail.cached?(link)
    assert_nil NVR::Thumbnail.read_cached(link)
    File.unlink(link)
    File.link(path, link)
    refute NVR::Thumbnail.cached?(path)
    assert_nil NVR::Thumbnail.read_cached(path)
    File.unlink(link)

    [jpeg[1..], jpeg[0...-1], jpeg * 4000].each do |bad|
      File.binwrite(path, bad)
      refute NVR::Thumbnail.cached?(path)
      assert_nil NVR::Thumbnail.read_cached(path)
    end
    File.unlink(path)
    refute NVR::Thumbnail.cached?(path)
    assert_nil NVR::Thumbnail.read_cached(path)
  end

  def test_black_only_has_no_cache_entry
    video = recording('black:s=160x90:r=8:d=1')
    refute NVR::Thumbnail.generate(video, @output)
    assert_empty Dir.children(File.dirname(@output))
  end

  def test_nearly_black_recording_uses_brightest_candidate_from_one_read
    video = recording("black:s=160x90:r=8:d=2," \
                      "drawbox=x=0:y=0:w=8:h=8:color=white:t=fill," \
                      "drawbox=x=100:y=50:w=10:h=10:color=white:t=fill:enable='eq(t,1)'", 'mkv')
    reads = 0
    assert NVR::Thumbnail.from_stream(@output) { |sink|
      reads += 1
      sink.call(File.binread(video))
    }
    assert_equal 1, reads
    pixels = run_tool('ffmpeg', '-v', 'error', '-i', @output, '-pix_fmt', 'gray',
                      '-threads', '1', '-f', 'rawvideo', '-')
    assert_operator pixels.getbyte(55 * 160 + 105), :>, 180
  end

  def test_bright_frame_takes_priority_over_a_dark_candidate
    video = recording("black:s=160x90:r=8:d=2,drawbox=w=8:h=8:color=white:t=fill," \
                      "drawbox=color=lime:t=fill:enable='gte(t,1)'")
    assert NVR::Thumbnail.generate(video, @output)
    assert_green_preview
  end

  def test_rejects_oversized_and_truncated_decoded_frames
    require 'stringio'
    assert_nil NVR::Thumbnail.choose(StringIO.new("YUV4MPEG2 W642 H360 F20:1 C420jpeg\nFRAME\n"))
    assert_nil NVR::Thumbnail.choose(StringIO.new("YUV4MPEG2 W640 H360 F20:1 C420jpeg\nFRAME\nshort"))
  end

  def test_reused_planes_preserve_the_best_dark_frame_and_its_chroma
    require 'stringio'
    header = "YUV4MPEG2 W8 H8 F20:1 C420jpeg\n".b
    samples = [4, 8, 12, 16, 2, 1].map { |n| n.chr * 63 + (n + 1).chr + (128 + n).chr * 32 }
    data = header + samples.map { |sample| "FRAME\n".b + sample }.join
    frame = NVR::Thumbnail.choose(StringIO.new(data))
    assert_equal samples[3], frame.pixels
    assert_equal 16, frame.black_point
    assert_nil NVR::Thumbnail.choose(StringIO.new(data[0...-1]))
  end

  def test_brightness_threshold_uses_the_whole_frame
    require 'stringio'
    header = "YUV4MPEG2 W10 H10 F20:1 C420jpeg\nFRAME\n".b
    dark = "\x10".b * 100 + "\x80".b * 50
    dark[54, 2] = "\x20".b * 2 # Exactly 2%, both in the central strip.
    refute_nil NVR::Thumbnail.choose(StringIO.new(header + dark)).black_point
    lit = dark.dup
    lit.setbyte(0, 32)
    assert_nil NVR::Thumbnail.choose(StringIO.new(header + lit)).black_point
  end

  def test_reject_playlist_disguised_as_video
    video = recording('lime:s=160x90:r=8:d=1')
    playlist = File.join(@dir, 'fake.mp4')
    File.write(playlist, "ffconcat version 1.0\nfile '#{video}'\n")
    refute NVR::Thumbnail.generate(playlist, @output)
    refute File.exist?(@output)
  end

  private

  def recording(pattern, extension = 'mp4')
    video = File.join(@dir, "camera (01); clip.#{extension}")
    run_tool('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', "color=#{pattern}",
             '-threads', '1', '-g', '8', '-c:v', 'libx264', video)
    video
  end

  def assert_green_preview
    rgb = run_tool('ffmpeg', '-v', 'error', '-i', @output, '-vf', 'scale=1:1',
                   '-pix_fmt', 'rgb24', '-threads', '1', '-f', 'rawvideo', '-')
    assert_equal 3, rgb.bytesize
    assert_operator rgb.bytes[1], :>, 220
    assert_operator rgb.bytes.values_at(0, 2).max, :<, 30
  end

  def run_tool(*args)
    result, errors, status = Open3.capture3(*args, binmode: true)
    assert status.success?, errors
    result
  end
end
