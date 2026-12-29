# frozen_string_literal: true

require 'rack/utils'
require_relative 'log'
require_relative 'client_ip'
require_relative 'auth'
require_relative 'channel'
require_relative 'media'
require_relative 'stream_links'
require_relative 'operations'
require_relative 'idle_memory'
require_relative 'live'

module NVR
  class Web
    PUBLIC = %w[style.css login.js live.js nacl-fast.min.js channel.js].freeze
    PRIVATE = %w[viewer.js admin.js worker.js playback.js].freeze
    MANAGE = %w[user_save user_delete password totp_begin totp_enable totp_disable
                revoke revoke_all rule_add rule_delete].freeze
    PREVIEW_BATCH_BYTES = 1280 * 1024

    def initialize(store, auth, library)
      @store, @auth, @library = store, auth, library
      @channel = Channel.new
      @media = Media.new(library)
      @links = StreamLinks.new
      @operations = Operations.new
      @idle_memory = IdleMemory.new
      @live = Live.new(auth, store, library)
      @clients = ClientIP.new
      @assets = (PUBLIC + PRIVATE + %w[login.html setup.html viewer.html]).to_h do |name|
        [name, File.binread(File.expand_path("../public/#{name}", __dir__))]
      end
      # Keep the form and its script together across upgrades, even behind a caching proxy.
      login_version = Digest::SHA256.hexdigest(@assets.fetch('login.js'))[0, 12]
      %w[login.html setup.html].each do |page|
        @assets.fetch(page).sub!('/login.js', "/login.js?v=#{login_version}")
      end
    end

    def shutdown
      @live.shutdown
    end

    SECURITY_HEADERS = {
      'content-security-policy' => "default-src 'self'; base-uri 'none'; frame-ancestors 'none'; object-src 'none'; form-action 'none'; img-src 'self' blob: data:; media-src 'self' blob:",
      'x-content-type-options' => 'nosniff',
      'referrer-policy' => 'no-referrer',
      'cache-control' => 'no-store',
      'permissions-policy' => 'camera=(), microphone=(), geolocation=()',
      'cross-origin-resource-policy' => 'same-origin'
    }.freeze
    MAX_BODY = 65_536

    def call(env)
      status, headers, body = route(env)
      return [status, headers, body] if status == -1 # Puma handed the socket to Live.
      [status, SECURITY_HEADERS.merge(headers), body]
    end

    private

    def route(env)
      path = env['PATH_INFO']
      method = env['REQUEST_METHOD']
      if path == '/ready'
        return response(404) unless method == 'GET' && @clients.local?(env)
        return response(503, 'Unavailable') unless @library.healthy?

        @idle_memory.check(@last_transfer, @library) { @live.idle? && @media.idle? }
        return response(200, 'OK')
      end
      ip = @clients.resolve(env)
      raise Channel::Rejected if path == '/setup' && !@clients.setup_allowed?(ip)

      ticket = Rack::Utils.parse_cookies(env)[cookie_name(env)].to_s
      context = [ip, Digest::SHA256.hexdigest(ticket)]
      if method == 'GET'
        case path
        when '/live'
          raise Channel::Rejected unless same_origin?(env)
          return @live.connect(env, ticket, ip)
        when %r{\A/stream/}
          return native_stream(env, ticket, ip, context)
        when '/challenge'
          raise Channel::Rejected unless env['HTTP_X_REQUEST'] == '1'
          return response(200, @channel.challenge(context), 'application/json')
        else
          return asset(path, @auth.current(ticket, ip))
        end
      end
      raise Channel::Rejected unless method == 'POST' && path == '/request' && same_origin?(env) &&
                                     env['CONTENT_TYPE'] == 'application/octet-stream' &&
                                     !env['HTTP_TRANSFER_ENCODING'] && env['CONTENT_LENGTH'].to_i.between?(73, MAX_BODY)
      action, params, reply = @channel.open(context, env.fetch('rack.input').read(MAX_BODY + 1).to_s)
      @last_transfer = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if action == 'media'
        return @media.stream(reply, params) { media_access(ticket, ip, params) }
      end
      headers = {}
      data = dispatch(action, params, ticket, ip, env, headers)
      encrypted(reply, data, headers)
    rescue ClientIP::MissingClientAddress
      LOG.warn(:missing_client)
      response(403, 'This connection is configured as a reverse proxy but supplied no client address. ' \
                    'For direct access, remove this computer and its network from the trusted proxy list.')
    rescue ClientIP::Rejected
      LOG.warn(:invalid_client)
      response(403, 'Cannot identify the client. Check the forwarding headers and include only proxy addresses in NVR_TRUSTED_PROXIES.')
    rescue Channel::Rejected
      response(403)
    rescue Auth::SecondFactor => e
      encrypted(reply, { challenge: e.challenge })
    rescue Auth::Limited => e
      encrypted(reply, { error: e.message, retry: e.retry_after }, { 'retry-after' => e.retry_after.to_s }, 429)
    rescue Auth::Error, Invalid => e
      return response(403) unless reply
      encrypted(reply, { error: e.message, expired: e.message == Auth::SESSION_EXPIRED })
    rescue StandardError => e
      LOG.error(:request_failed, e)
      response(500)
    end

    def response(status, body = '', type = 'text/plain; charset=utf-8')
      [status, { 'content-type' => type }, [body]]
    end

    def encrypted(reply, data, headers = {}, status = 200)
      [status, headers.merge('content-type' => 'application/octet-stream'), [reply.json(data)]]
    end

    # Compare against the browser Host, including an external port. Puma's
    # rack.url_scheme can reflect untrusted headers, so check the peer first.
    def same_origin?(env)
      host = env['HTTP_HOST'].to_s
      origin = env['HTTP_ORIGIN'].to_s
      scheme, default_port = @clients.secure?(env) ? ['https://', ':443'] : ['http://', ':80']
      return false unless origin.start_with?(scheme)

      authority = origin.delete_prefix(scheme)
      return false unless [host, authority].all? do |value|
        /\A(?:[a-zA-Z0-9._-]+|\[[a-fA-F0-9:]+\])(?::\d{1,5})?\z/.match?(value)
      end

      authority.delete_suffix(default_port).casecmp?(host.delete_suffix(default_port))
    end

    def asset(path, user)
      name = case path
             when '/' then user ? 'viewer.html' : 'login.html'
             when '/setup' then 'setup.html' unless @store.read { |s| s['installed'] }
             else
               key = path.delete_prefix('/')
               key if PUBLIC.include?(key) || (user && PRIVATE.include?(key))
             end
      return response(404) unless name
      type = { '.js' => 'text/javascript', '.css' => 'text/css', '.html' => 'text/html' }.fetch(File.extname(name))
      response(200, @assets.fetch(name), "#{type}; charset=utf-8")
    end

    def cookie_name(env)
      @clients.secure?(env) ? '__Host-nvr_session' : 'nvr_session'
    end

    def cookie(env, headers, ticket)
      value = "#{cookie_name(env)}=#{ticket}; Path=/; HttpOnly; SameSite=Strict"
      value += '; Secure' if @clients.secure?(env)
      value += '; Max-Age=0' unless ticket
      headers['set-cookie'] = value
    end

    def media_access(ticket, ip, params)
      user = @auth.current(ticket, ip) or raise Auth::Error, Auth::SESSION_EXPIRED
      raise Invalid, 'Invalid media operation.' unless %w[play convert download].include?(params['mode'])
      raise Auth::Error, Auth::FORBIDDEN if params['mode'] == 'download' && !user['download']
      @library.lookup(user, params['camera'], params['id'])
    end

    def native_stream(env, ticket, ip, context)
      raise Channel::Rejected if env['HTTP_ORIGIN'] && !same_origin?(env)
      raise Channel::Rejected if env['HTTP_SEC_FETCH_SITE'] && env['HTTP_SEC_FETCH_SITE'] != 'same-origin'
      params = @links.resolve(env['PATH_INFO'], context) or raise Channel::Rejected
      @last_transfer = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @media.native(params.merge('range' => env['HTTP_RANGE'].to_s)) { media_access(ticket, ip, params) }
    rescue Auth::Error, Invalid
      raise Channel::Rejected
    end

    def preview_payload(image)
      { failed: image == :failed, jpeg: image.is_a?(String) ? Base64.strict_encode64(image) : nil }
    end

    def previews(params, user, ticket, ip)
      unless params.is_a?(Hash) && params.size.between?(1, 24) && params.all? { |id, camera|
        id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) && camera.is_a?(String) && camera.match?(/\A[0-9a-f]{24}\z/)
      }
        raise Invalid, 'Invalid preview request.'
      end

      # Authorize the entire request before reading or queuing any thumbnails.
      files = params.map { |id, camera| [id, @library.lookup(user, camera, id).last] }
      images = {}
      bytes = 0
      files.each do |id, file|
        image = @library.preview(file)
        images[id] = preview_payload(image)
        bytes += image.bytesize if image.is_a?(String)
        # One extra 512 KiB JPEG still leaves ample room in the 4 MiB encrypted frame.
        break if bytes >= PREVIEW_BATCH_BYTES
      end

      current = @auth.current(ticket, ip)
      raise Auth::Error, Auth::SESSION_EXPIRED unless current == user
      images.each_key { |id| @library.lookup(current, params.fetch(id), id) }
      { images: images, more: images.size < params.size }
    end

    def dispatch(action, params, ticket, ip, env, headers)
      case action
      when 'setup'
        raise Channel::Rejected unless @clients.setup_allowed?(ip)
        @auth.setup(params, ip)
        return {}
      when 'login'
        token = @auth.login(params, ip, env['HTTP_USER_AGENT'].to_s)
        @auth.logout(ticket) unless ticket.empty?
        cookie(env, headers, token)
        return {}
      when 'stream_link'
        media_access(ticket, ip, params)
        return { url: @links.issue(ticket, ip, params) }
      when 'logout'
        @auth.logout(ticket)
        cookie(env, headers, nil)
        return {}
      end

      user = @auth.current(ticket, ip) or raise Auth::Error, Auth::SESSION_EXPIRED
      case action
      when 'list', 'refresh'
        if action == 'refresh'
          user['role'] == 'admin' ? @library.refresh : user['cameras'].each { |id| @library.refresh(id) }
        end
        result = @library.list(user, params)
        raise Auth::Error, Auth::SESSION_EXPIRED unless @auth.current(ticket, ip) == user
        result.merge(user: user, local: !!ENV['NVR_LOCAL_ROOT'])
      when 'preview'
        _, file = @library.lookup(user, params['camera'], params['id'])
        image = @library.preview(file)
        @library.lookup(@auth.current(ticket, ip), params['camera'], params['id'])
        preview_payload(image)
      when 'previews'
        previews(params, user, ticket, ip)
      when 'lease'
        @live.reserve(ticket, ip, params)
      when 'overview'
        data = @auth.overview(ticket)
        data['sessions'].each { |s| s['online'] = @live.online?(s['id']) }
        if user['role'] == 'admin'
          data['system'] = @operations.snapshot(@library)
          data['events'] = @store.read { |s| s['events'].last(100).reverse }
        end
        data
      when 'camera_test'
        @auth.confirm(ticket, params['current_password'], ip)
        camera = @store.read do |state|
          @auth.authorize!(state, ticket, ip)
          @live.check!(ticket, params, 'camera') unless params['id'].to_s.empty?
          Cameras.configure({ 'cameras' => state['cameras'].dup }, 'camera_save', params)
        end
        sample = @library.sample(camera)
        raise Auth::Error, Auth::SESSION_EXPIRED unless @auth.current(ticket, ip) == user
        sample
      when 'camera_save', 'camera_delete'
        @auth.confirm(ticket, params['current_password'], ip)
        old_name = nil
        camera = @store.update do |state|
          old_name = state['cameras'].dig(params['id'], 'name')
          @auth.authorize!(state, ticket, ip)
          @live.check!(ticket, params, 'camera') unless params['id'].to_s.empty?
          changed = Cameras.configure(state, action, params)
          @store.record(state, "#{action} #{changed['id']}", user['id'])
          changed
        end
        if old_name && (action == 'camera_delete' || old_name != camera['name'])
          @library.remove_previews(old_name)
        end
        @library.refresh(camera['id'], force: true)
        {}
      when *MANAGE
        @auth.manage(action, params, ticket, ip) do
          @live.check!(ticket, params, 'user') unless params['id'].to_s.empty?
        end
      else
        raise Invalid, 'Unknown action.'
      end
    end
  end
end
