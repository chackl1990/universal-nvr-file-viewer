# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'open3'
require 'rbconfig'
require_relative '../lib/store'
require_relative '../lib/auth'

class AuthTest < Minitest::Test
  Auth = NVR::Auth
  IP = '192.0.2.1'
  SECOND_IP = '198.51.100.42'
  ADMIN = { 'name' => 'Admin', 'timezone' => 'Europe/Vienna', 'password' => 'My secret test password!' }.freeze
  USER = { 'name' => 'Anna', 'timezone' => 'UTC', 'role' => 'viewer', 'active' => '1',
           'cameras' => ['cam-1'], 'password' => 'Test account for Café Camera' }.freeze

  def setup
    @root = Dir.mktmpdir
    @socket = File.join(@root, 'private', 'control.sock')
    @store = NVR::Store.new(data: @root, config: @root, keys: @root, create: true)
    @store.update { |s| s['cameras']['cam-1'] = {} }
    start
  end

  def teardown
    @auth.stop
    @store.close
    FileUtils.remove_entry(@root)
  end

  def test_token_rotation_and_setup_lockout
    old = setup_params
    fresh = setup_params
    assert_raises(Auth::Error) { @auth.setup(old, SECOND_IP) }
    assert @auth.setup(fresh, IP)
    refute File.exist?(@socket)
    start
    refute File.exist?(@socket)
    assert_raises(Auth::Error) { @auth.setup(fresh, IP) }
    assert_equal 1, @store.read { |s| s['users'].size }
    refute_includes File.binread(File.join(@root, 'state.enc')), ADMIN['password']
  end

  def test_token_deadline_and_restart
    old = setup_params
    @auth.stop
    start
    assert_raises(Auth::Error) { @auth.setup(old, SECOND_IP) }
    now = 120
    @auth.define_singleton_method(:clock) { now }
    stale = setup_params
    now += 600
    assert_raises(Auth::Error) { @auth.setup(stale, IP) }
    valid = setup_params
    now += 599
    assert @auth.setup(valid, '198.51.100.12')
  end

  def test_only_one_parallel_setup_succeeds
    params = setup_params
    results = [IP, SECOND_IP].map do |ip|
      Thread.new do
        @auth.setup(params, ip)
      rescue Auth::Error
        false
      end
    end.map(&:value)
    assert_equal 1, results.count(true)
  end

  def test_sessions_and_revocation
    admin = install
    second = login
    data = @auth.overview(admin)
    assert_equal 2, data['sessions'].size
    tampered = second.dup
    tampered[0] = tampered[0] == 'M' ? 'N' : 'M'
    assert_nil @auth.current(tampered)
    identifier = @store.unseal(Base64.urlsafe_decode64(second), 'nvr/session/v1')
    assert_equal 32, identifier.bytesize
    assert_nil @auth.current(Base64.urlsafe_encode64(identifier))
    refute data['users'].first.key?('verifier')
    session = data['sessions'].find { |s| !s['current'] }
    refute_includes JSON.generate(data), second
    @auth.manage('revoke', { 'id' => session['id'], 'confirmed' => '1' }, admin, IP)
    assert_nil @auth.current(second)
    @auth.manage('revoke_all', { 'id' => @auth.current(admin)['id'], 'confirmed' => '1' }, admin, IP)
    assert_nil @auth.current(admin)
  end

  def test_camera_rights_revocation_roles_unique_names_and_password_confirmation
    admin = install
    save(admin, USER)
    viewer = login(USER, SECOND_IP)
    assert_equal ['cam-1'], @auth.current(viewer)['cameras']
    refute @auth.current(viewer)['download']
    assert_raises(Auth::Error) { @auth.confirm(viewer, USER['password'], SECOND_IP) }
    assert_raises(Auth::Error) { save(admin, USER.merge('name' => 'anna')) }
    assert_equal 1, @auth.overview(viewer)['users'].size
    assert_raises(Auth::Error) { save(admin, USER.merge('id' => @auth.current(admin)['id'], 'rev' => '1')) }
    params = { 'id' => @auth.current(viewer)['id'], 'rev' => '1', 'cameras' => [] }
    save(admin, USER.merge(params))
    assert_nil @auth.current(viewer)
    assert_raises(Auth::Error) { save(admin, USER.merge(params)) }
    assert_raises(Auth::Error) { save(admin, USER.merge('name' => 'Other'), USER['password']) }
    assert_equal 2, @auth.overview(admin)['users'].size
  end

  def test_credentials_have_unique_salts_and_encrypted_persistence
    admin = install
    save(admin, USER.merge('password' => ADMIN['password']))
    verifiers = @store.read { |s| s.fetch('users').values.map { |u| u.fetch('verifier') } }
    assert_equal 2, verifiers.map { |v| v.split('$')[4] }.uniq.size
    verifiers.each { |v| assert Auth::Password.valid?(v, ADMIN['password']) }

    @store.backup(File.join(@root, 'safety.enc'))
    %w[state.enc safety.enc].each do |filename|
      bytes = File.binread(File.join(@root, filename))
      [admin, ADMIN['password'], USER['name'], *verifiers].each { |value| refute_includes bytes, value }
      bytes.setbyte(32, bytes.getbyte(32) ^ 1)
      assert_raises(OpenSSL::Cipher::CipherError) { @store.unseal(bytes, 'state') }
    end
  end

  def test_password_length_at_setup_and_user_creation
    ten = 'A9bx!mQ3tZ'
    nine = ten[0, 9]
    params = setup_params
    error = assert_raises(Auth::Error) { @auth.setup(params.merge('password' => nine, 'confirm' => nine), IP) }
    assert_includes error.message, '10 to 256'
    assert @auth.setup(params.merge('password' => ten, 'confirm' => ten), IP)
    admin = login(ADMIN.merge('password' => ten))
    viewer = USER.merge('password' => 'Viewer4!yz')
    save(admin, viewer, ten)
    assert @auth.current(login(viewer, SECOND_IP))

    max = 'x' * 255 + 'Z'
    assert Auth::Password.valid?(Auth::Password.create(max, max), max)
    assert_raises(Auth::Error) { Auth::Password.create(max + 'a', max + 'a') }
    assert_raises(Auth::Error) { Auth::Password.create('password12', 'password12') }
  end

  def test_password_change_ends_all_sessions
    admin = install
    other = login
    assert_raises(Auth::Error) { @auth.manage('password', protected_change('A9bx!mQ3t'), admin, IP) }
    password = 'A9bx!mQ3tZ'
    @auth.manage('password', protected_change(password), admin, IP)
    assert_nil @auth.current(other)
    assert_nil @auth.current(admin)
    assert @auth.current(login(ADMIN.merge('password' => password)))
    assert_raises(Auth::Error) { login }
  end

  def test_totp_enrollment_second_step_replay_protection_and_recovery
    admin = install
    params = { 'current_password' => ADMIN['password'] }
    enrollment = @auth.manage('totp_begin', params, admin, IP)
    assert_equal 32, enrollment.fetch('secret').length
    code = ROTP::TOTP.new(enrollment.fetch('secret')).now
    codes = @auth.manage('totp_enable', params.merge('code' => code), admin, IP).fetch('codes')
    assert_equal 8, codes.size
    assert_nil @auth.current(admin)
    challenge = assert_raises(Auth::SecondFactor) { login }.challenge
    assert_nil @auth.current(challenge)
    assert_raises(Auth::Denied) { login({ 'challenge' => challenge, 'code' => code }) }
    assert_raises(Auth::Denied) { login({ 'challenge' => challenge, 'code' => codes.first }) }
    start
    second = assert_raises(Auth::SecondFactor) { login }.challenge
    ticket = login({ 'challenge' => second, 'code' => codes.first })
    assert @auth.current(ticket)['totp']
    assert_raises(Auth::Denied) { login(ADMIN.merge('code' => codes.first)) }
    refute_includes JSON.generate(@auth.overview(ticket)), enrollment['secret']
  end

  def test_temporary_limits_and_persistent_ip_rules
    admin = install
    now = 100
    @auth.instance_variable_get(:@limits).define_singleton_method(:clock) { now }
    5.times do |index|
      assert_raises(Auth::Denied) { login(ADMIN.merge('name' => "unknown#{index}"), SECOND_IP) }
      error = assert_raises(Auth::Limited) { login(ADMIN, SECOND_IP) }
      assert_operator error.retry_after, :>=, 5
      now += 6
    end
    start
    @auth.instance_variable_get(:@limits).define_singleton_method(:clock) { now }
    assert_raises(Auth::Denied) { login(ADMIN, SECOND_IP) }
    now += 6
    assert_nil @auth.current(admin)
    admin = login
    params = { 'current_password' => ADMIN['password'], 'network' => '198.51.100.0/24' }
    @auth.manage('rule_add', params.merge('kind' => 'hard'), admin, IP)
    assert_nil @auth.current(admin, SECOND_IP)
    @auth.manage('rule_add', params.merge('kind' => 'allow', 'network' => SECOND_IP), admin, IP)
    assert @auth.current(admin, SECOND_IP)
    assert_equal 3, @auth.overview(admin)['rules'].size
    assert_raises(Auth::Error) do
      @auth.manage('rule_add', params.merge('kind' => 'hard', 'network' => IP), admin, IP)
    end
    assert @auth.current(admin, IP)
  end

  def test_local_cli_refuses_reset_with_live_writer
    install
    dirs = { 'NVR_DATA' => @root, 'NVR_CONFIG' => @root, 'NVR_KEYS' => @root }
    _, err, result = Open3.capture3(dirs, RbConfig.ruby, File.expand_path('../bin/appctl', __dir__), 'reset-password', 'Admin')
    refute result.success?
    assert_includes err.force_encoding('UTF-8'), 'already open'
    assert @auth.current(login)
  end

  private

  def start
    @auth = Auth.new(@store)
    @auth.start(@socket)
  end

  def setup_params
    token = UNIXSocket.open(@socket) { |s| s.gets.chomp }
    ADMIN.merge('confirm' => ADMIN['password'], 'token' => token)
  end

  def install
    @auth.setup(setup_params, IP)
    login
  end

  def login(params = ADMIN, ip = IP)
    @auth.login(params, ip, 'Test browser')
  end

  def save(ticket, user, password = ADMIN['password'])
    params = user.merge('current_password' => password, 'confirm' => user['password'])
    @auth.manage('user_save', params, ticket, IP)
  end

  def protected_change(password)
    { 'current_password' => ADMIN['password'], 'password' => password, 'confirm' => password }
  end
end
