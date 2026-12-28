# frozen_string_literal: true

require 'webrick'
require_relative 'client_ip'
require_relative 'auth'
require_relative 'channel'
require_relative 'media'
require_relative 'operations'
require_relative 'live'

module NVR
  class Web
    PUBLIC = %w[style.css login.js live.js nacl-fast.min.js channel.js].freeze
    PRIVATE = %w[viewer.js admin.js worker.js].freeze
    MANAGE = %w[user_save user_delete password totp_begin totp_enable totp_disable
                revoke revoke_all rule_add rule_delete].freeze

    def initialize(store, auth, library)
      @store, @auth, @library = store, auth, library
      @channel = Channel.new
      @media = Media.new(library)
      @operations = Operations.new
      @live = Live.new(auth, store, library)
      @origin = ENV.fetch('NVR_ORIGIN', 'https://10.0.0.10:3000').delete_suffix('/')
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
        return
      end
      raise Channel::Rejected if req.path == '/setup' && !@clients.setup_allowed?(ip)
      ticket = req.cookies.find { |c| c.name == 'session' }&.value.to_s
      context = [ip, Digest::SHA256.hexdigest(ticket)]
      if req.request_method == 'GET'
        if req.path == '/live'
          raise Channel::Rejected unless req['origin'] == @origin
          @live.connect(req, res, ticket, ip)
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
                                     req['origin'] == @origin && req['content-type'] == 'application/octet-stream' &&
                                     req['transfer-encoding'].nil? && req['content-length'].to_i.between?(73, 65_536)
      action, params, reply = @channel.open(context, req.body.to_s.b)
      res['Content-Type'] = 'application/octet-stream'
      if action == 'media'
        res.body = @media.stream(res, reply, params) do
          user = @auth.current(ticket, ip) or raise Auth::Error, Auth::SESSION_EXPIRED
          raise Auth::Error, Auth::FORBIDDEN if params['mode'] == 'download' && !user['download']
          @library.lookup(user, params['camera'], params['id'])
        end
      else
        data = dispatch(action, params, ticket, ip, req, res)
        res.body = reply.json(data)
      end
    rescue ClientIP::MissingClientAddress
      res.status = 403
      res['Content-Type'] = 'text/plain; charset=utf-8'
      res.body = 'This connection is configured as a reverse proxy but supplied no client address. ' \
                 'For direct access, remove this computer and its network from the trusted proxy list.'
      warn 'HTTP 403: Missing forwarded client address. Check NVR_TRUSTED_PROXIES and the legacy NVR_TRUSTED_PROXY setting.'
    rescue Channel::Rejected, ClientIP::Rejected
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
      warn "Request failed (#{e.class}, #{File.basename(e.backtrace.first)})"
      res.status = 500
      res.body = ''
    end

    private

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
        { failed: image == :failed, jpeg: image.is_a?(String) ? Base64.strict_encode64(image) : nil }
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
