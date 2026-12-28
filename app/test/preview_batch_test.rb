# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/web'

class PreviewBatchTest < Minitest::Test
  CAMERA = 'a' * 24
  OTHER = 'b' * 24

  Library = Struct.new(:recordings, :images, :reads, :on_read) do
    def lookup(user, camera, id)
      unless user['cameras'].include?(camera) && recordings[id] == camera
        raise NVR::Invalid, 'Recording unavailable.'
      end
      [camera, id]
    end

    def preview(id)
      reads << id
      on_read&.call(id)
      images[id]
    end
  end

  def setup
    @ids = (1..25).map { |i| format('%064x', i) }
    @params = @ids.first(24).to_h { |id| [id, CAMERA] }
    @user = { 'cameras' => [CAMERA] }
    @library = Library.new(@params.dup, {}, [])
    @web = NVR::Web.allocate
    @web.instance_variable_set(:@library, @library)
  end

  def request(params, action: 'previews', recheck: @user)
    args = ['ticket', '192.0.2.1']
    auth = Minitest::Mock.new
    auth.expect(:current, @user, args)
    auth.expect(:current, recheck, args)
    @web.instance_variable_set(:@auth, auth)
    @web.send(:dispatch, action, params, *args, nil, nil).tap { auth.verify }
  end

  def test_complete_page_and_single_preview_compatibility
    first, second, third = @ids
    @library.images[first] = "\xff\xd8".b
    @library.images[second] = :failed
    result = request(@params)
    refute result[:more]
    assert_equal @params.keys, result[:images].keys
    assert_equal({ jpeg: '/9g=', failed: false }, result[:images][first])
    assert_equal({ jpeg: nil, failed: true }, result[:images][second])
    assert_equal({ jpeg: nil, failed: false }, result[:images][third])
    single = request({ 'id' => first, 'camera' => CAMERA }, action: 'preview')
    assert_equal result[:images][first], single
  end

  def test_rejects_malformed_or_oversized_requests_before_reading
    id = @ids.first
    [nil, [], {}, @params.merge(@ids.last => CAMERA), { id => CAMERA, 'page' => '1' },
     { 'A' * 64 => CAMERA }, { id[1..] => CAMERA }, { id => OTHER.upcase },
     { id => CAMERA + '0' }, { id => [CAMERA] }].each do |params|
      assert_raises(NVR::Invalid) { request(params) }
    end
    assert_empty @library.reads
  end

  def test_authorizes_even_the_tail_before_any_read
    @library.images.default = 'x' * NVR::Thumbnail::MAX_BYTES
    @library.recordings[@params.keys.last] = OTHER
    assert_raises(NVR::Invalid) { request(@library.recordings) }
    assert_raises(NVR::Invalid) { request(@params) }
    assert_empty @library.reads
  end

  def test_rejects_revoked_session_or_removed_recording_before_reply
    assert_raises(NVR::Auth::Error) { request(@params, recheck: nil) }
    @library.on_read = ->(id) { @library.recordings.delete(id) if id == @ids[10] }
    assert_raises(NVR::Invalid) { request(@params) }
  end

  def test_byte_limit_includes_crossing_image_and_allows_omitted_ids_to_resume
    @library.images.default = 'x' * NVR::Thumbnail::MAX_BYTES
    @library.images[@ids[2]] = 'y' * (256 * 1024 - 1)
    result = request(@params)
    assert result[:more]
    assert_equal @ids.first(4), result[:images].keys
    assert_equal @ids.first(4), @library.reads
    key = RbNaCl::PrivateKey.generate
    box = RbNaCl::Box.new(key.public_key, RbNaCl::PrivateKey.generate)
    frame = NVR::Channel::Reply.new(box, '0' * 48).json(result)
    assert_operator frame.bytesize, :<, 4 * 1024**2

    remaining = @params.except(*result[:images].keys)
    @library.images.default = nil
    rest = request(remaining)
    refute rest[:more]
    assert_equal remaining.keys, rest[:images].keys
    assert_equal @params.keys, @library.reads
  end
end
