# frozen_string_literal: true

require 'webrick'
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
    end

    def shutdown
      @live.shutdown
    end

    def call(req, res)
      res['Content-Security-Policy'] = "default-src 'self'; base-uri 'none'; frame-ancestors 'none'; object-src 'none'; form-action 'none'; img-src 'self' blob: data:; media-src 'self' blob:"
      res['X-Content-Type-Options'] = 'nosniff'
      res['Referrer-Policy'] = 'no-referrer'
      res['Cache-Control'] = 'no-store'
      res['Permissions-Policy'] = 'camera=(), microphone=(), geolocation=()'
      res['Cross-Origin-Resource-Policy'] = 'same-origin'
      ip = @clients.resolve(req)
      if req.path == '/ready'
        res.status = @library.healthy? ? 200 : 503
        res.body = res.status == 200 ? 'OK' : 'Unavailable'
        if res.status == 200
          @idle_memory.check(@last_transfer, @library) { @live.idle? && @media.idle? }
        end
        return
      end
      raise Channel::Rejected if req.path == '/setup' && !@clients.setup_allowed?(ip)
      ticket = req.cookies.find { |c| c.name == 'session' }&.value.to_s
      context = [ip, Digest::SHA256.hexdigest(ticket)]
      if req.request_method == 'GET'
        if req.path == '/live'
          raise Channel::Rejected unless same_origin?(req)
          @live.connect(req, res, ticket, ip)
        elsif req.path.start_with?('/stream/')
          native_stream(req, res, ticket, ip, context)
        elsif req.path == '/challenge'
          raise Channel::Rejected unless req['x-request'] == '1'
          res['Content-Type'] = 'application/json'
          res.body = @channel.challenge(context)
        else
          asset(req.path, res, @auth.current(ticket, ip))
        end
        return
      end
      raise Channel::Rejected unless req.request_method == 'POST' && req.path == '/request' &&
                                     same_origin?(req) && req['content-type'] == 'application/octet-stream' &&
                                     req['transfer-encoding'].nil? && req['content-length'].to_i.between?(73, 65_536)
      action, params, reply = @channel.open(context, req.body.to_s.b)
      @last_transfer = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      res['Content-Type'] = 'application/octet-stream'
      if action == 'media'
        res.body = @media.stream(res, reply, params) { media_access(ticket, ip, params) }
      else
        data = dispatch(action, params, ticket, ip, req, res)
        res.body = reply.json(data)
      end
    rescue ClientIP::MissingClientAddress
      res.status = 403
      res['Content-Type'] = 'text/plain; charset=utf-8'
      res.body = 'This connection is configured as a reverse proxy but supplied no client address. ' \
                 'For direct access, remove this computer and its network from the trusted proxy list.'
      LOG.warn(:missing_client)
    rescue ClientIP::Rejected
      res.status = 403
      res['Content-Type'] = 'text/plain; charset=utf-8'
      res.body = 'Cannot identify the client. Check the forwarding headers and include only proxy addresses in NVR_TRUSTED_PROXIES.'
      LOG.warn(:invalid_client)
    rescue Channel::Rejected
      res.status = 403
      res.body = ''
    rescue Auth::SecondFactor => e
      res.body = reply.json(challenge: e.challenge)
    rescue Auth::Limited => e
      res.status = 429
      res['Retry-After'] = e.retry_after.to_s
      res.body = reply.json(error: e.message, retry: e.retry_after)
    rescue Auth::Error, Invalid => e
      res.body = reply.json(error: e.message, expired: e.message == Auth::SESSION_EXPIRED)
    rescue StandardError => e
      LOG.error(:request_failed, e)
      res.status = 500
      res.body = ''
    end

    private

    # Caddy preserves the browser's Host, including any external port.
    # Ignore Forwarded and X-Forwarded-Host, which clients can supply.
    def same_origin?(req)
      host = req['host'].to_s
      origin = req['origin'].to_s
      return false unless origin.start_with?('https://')

      authority = origin.delete_prefix('https://')
      return false unless [host, authority].all? do |value|
        /\A(?:[a-zA-Z0-9._-]+|\[[a-fA-F0-9:]+\])(?::\d{1,5})?\z/.match?(value)
      end

      authority.delete_suffix(':443').casecmp?(host.delete_suffix(':443'))
    end

    def asset(path, res, user)
      name = case path
             when '/' then user ? 'viewer.html' : 'login.html'
             when '/setup' then 'setup.html' unless @store.read { |s| s['installed'] }
             else
               key = path.delete_prefix('/')
               key if PUBLIC.include?(key) || (user && PRIVATE.include?(key))
             end
      unless name
        res.status = 404
        res.body = ''
        return
      end
      res['Content-Type'] = { '.js' => 'text/javascript', '.css' => 'text/css',
                              '.html' => 'text/html' }.fetch(File.extname(name)) + '; charset=utf-8'
      res.body = @assets.fetch(name)
    end

    def cookie(res, ticket)
      value = "session=#{ticket}; Path=/; HttpOnly; SameSite=Strict; Secure"
      value += '; Max-Age=0' unless ticket
      res['Set-Cookie'] = value
    end

    def media_access(ticket, ip, params)
      user = @auth.current(ticket, ip) or raise Auth::Error, Auth::SESSION_EXPIRED
      raise Invalid, 'Invalid media operation.' unless %w[play convert download].include?(params['mode'])
      raise Auth::Error, Auth::FORBIDDEN if params['mode'] == 'download' && !user['download']
      @library.lookup(user, params['camera'], params['id'])
    end

    def native_stream(req, res, ticket, ip, context)
      raise Channel::Rejected if req['origin'] && !same_origin?(req)
      raise Channel::Rejected if req['sec-fetch-site'] && req['sec-fetch-site'] != 'same-origin'
      params = @links.resolve(req.path, context) or raise Channel::Rejected
      @last_transfer = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @media.native(res, params.merge('range' => req['range'].to_s)) { media_access(ticket, ip, params) }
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

    def dispatch(action, params, ticket, ip, req, res)
      case action
      when 'setup'
        raise Channel::Rejected unless @clients.setup_allowed?(ip)
        @auth.setup(params, ip)
        return {}
      when 'login'
        token = @auth.login(params, ip, req['user-agent'].to_s)
        @auth.logout(ticket) unless ticket.empty?
        cookie(res, token)
        return {}
      when 'stream_link'
        media_access(ticket, ip, params)
        return { url: @links.issue(ticket, ip, params) }
      when 'logout'
        @auth.logout(ticket)
        cookie(res, nil)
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
