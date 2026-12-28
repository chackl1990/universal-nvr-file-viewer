# frozen_string_literal: true

module NVR
  class Auth
    def manage(action, params, ticket, ip)
      if %w[revoke revoke_all].include?(action)
        return revoke(action, params, ticket, ip)
      end

      verifier = nil
      reauthenticate(ticket, params['current_password'], ip) do
        if action == 'password' || (action == 'user_save' && (params['id'].to_s.empty? || !params['password'].to_s.empty?))
          verifier = Password.create(params['password'], params['confirm'])
        end
      end
      @store.update do |state|
        actor = lookup(state, ticket, ip) or raise Error, SESSION_EXPIRED
        result = {}
        target = actor
        case action
        when 'password'
          actor['verifier'] = verifier
        when 'totp_begin'
          secret = ROTP::Base32.random(20)
          @enrollments[ticket_key(ticket)] = [secret, clock + 300]
          result['secret'] = secret
        when 'totp_enable'
          secret, deadline = @enrollments.delete(ticket_key(ticket))
          raise Error, 'Start setup again.' unless secret && deadline > clock
          step = ROTP::TOTP.new(secret).verify(params['code'].to_s, drift_behind: 30, drift_ahead: 30)
          raise Error, 'Invalid code. Start setup again.' unless step

          codes = Array.new(8) { SecureRandom.hex(10) }
          actor['totp'] = { 'secret' => secret, 'step' => step, 'recovery' => codes.map { |c| digest(c) } }
          result['codes'] = codes
        when 'totp_disable'
          actor.delete('totp')
        else
          raise Error, FORBIDDEN unless actor['role'] == 'admin'
          yield if block_given? && %w[user_save user_delete].include?(action)
          case action
          when 'user_save'
            target = save_user(state, params, verifier, actor)
          when 'user_delete'
            require_confirmation(params)
            target = existing(state, params)
            raise Error, 'You cannot remove your own account.' if actor == target
            state['users'].delete(target['id'])
          when 'rule_add', 'rule_delete'
            change_rule(state, params, action, ip)
            target = nil
          else
            raise Error, FORBIDDEN
          end
        end
        if target && action != 'totp_begin'
          invalidate(target['id'])
          target['rev'] += 1 unless action == 'user_save'
        end
        event = %w[user_save user_delete].include?(action) ? "#{action} #{target['id']}" : action
        @store.record(state, event, actor['id'])
        result
      end
    end

    private

    def revoke(action, params, ticket, ip)
      require_confirmation(params)
      id = params['id']
      owner = @store.read do
        action == 'revoke_all' ? id : @sessions.values.find { |session| session['id'] == id }&.fetch('user_id')
      end
      actor = current(ticket, ip) or raise Error, SESSION_EXPIRED
      confirm(ticket, params['current_password'], ip) unless owner == actor['id']

      @store.update do |state|
        user = lookup(state, ticket, ip) or raise Error, SESSION_EXPIRED
        raise Error, FORBIDDEN unless owner && (owner == user['id'] || user['role'] == 'admin')

        if action == 'revoke_all'
          invalidate(owner)
        else
          @sessions.delete_if { |_, session| session['id'] == id && session['user_id'] == owner }
        end
        @store.record(state, action, user['id'])
        {}
      end
    end

    def invalidate(user_id)
      @sessions.delete_if { |_, session| session['user_id'] == user_id }
      @challenges.delete_if { |_, challenge| challenge[1] == user_id }
      prune
    end

    def require_confirmation(params)
      raise Error, 'Confirmation is required.' unless params['confirmed'] == '1'
    end

    def normalize(name)
      name.to_s.strip.unicode_normalize(:nfc)
    end

    def existing(state, params)
      user = state['users'][params['id']]
      raise Error, 'This account has changed. Reload the page.' unless user && user['rev'].to_s == params['rev'].to_s
      user
    end

    def save_user(state, params, verifier, actor)
      users = state.fetch('users')
      user = if params['id'].to_s.empty?
               raise Error, 'Enter a new password.' unless verifier
               { 'id' => SecureRandom.hex(16), 'rev' => 0 }
             else
               existing(state, params)
             end
      name = normalize(params['name'])
      raise Error, 'Invalid username.' unless name.match?(/\A[\p{L}\p{N}_.@-]{1,64}\z/)
      if users.values.any? { |u| u != user && u['name'].downcase == name.downcase }
        raise Error, 'This username is already taken.'
      end
      role = params['role']
      active = params['active'] == '1'
      raise Error, 'Invalid role.' unless %w[admin viewer].include?(role)
      if user == actor && (!active || role != 'admin')
        raise Error, 'You cannot revoke your own administrator privileges.'
      end
      cameras = role == 'admin' ? [] : Array(params['cameras']).uniq
      raise Error, 'Camera not found.' unless (cameras - state.fetch('cameras').keys).empty?

      zone = TZInfo::Timezone.get(params['timezone'].to_s).identifier
      user.delete('totp') if params['reset_totp'] == '1'
      user['verifier'] = verifier if verifier
      users[user['id']] = user.merge('name' => name, 'timezone' => zone, 'role' => role, 'active' => active,
                                     'rev' => user['rev'] + 1, 'cameras' => cameras,
                                     'download' => role == 'admin' || params['download'] == '1')
    rescue TZInfo::InvalidTimezoneIdentifier
      raise Error, 'Invalid time zone.'
    end

    def rule(kind, network, automatic)
      { 'id' => SecureRandom.hex(12), 'kind' => kind, 'network' => network, 'automatic' => automatic }
    end

    def rule_kind(state, ip, include_allow: false)
      rules = state['rules']
      return if !rules || rules.empty?

      address = IPAddr.new(ip)
      kinds = rules.filter_map { |r| r['kind'] if IPAddr.new(r['network']).include?(address) }
      return include_allow ? 'allow' : nil if kinds.include?('allow')

      kinds.include?('hard') ? 'hard' : kinds.first
    end

    def change_rule(state, params, action, ip)
      rules = state['rules'] ||= []
      previous = rule_kind(state, ip)
      if action == 'rule_add'
        kind = params['kind']
        raise Error, 'Invalid rule.' unless %w[soft hard allow].include?(kind)
        address = IPAddr.new(params['network'].to_s.strip)
        raise Error, 'Rules cannot apply to all IP addresses.' if address.prefix.zero?
        network = "#{address}/#{address.prefix}"
        if rules.any? { |r| r['kind'] == kind && IPAddr.new(r['network']).to_range == address.to_range }
          raise Error, 'This rule already exists.'
        end
        rules << rule(kind, network, false)
      else
        require_confirmation(params)
        entry = rules.find { |r| r['id'] == params['id'] } or raise Error, 'Rule not found.'
        rules.delete(entry)
      end
      current = rule_kind(state, ip)
      raise Error, 'This rule would block your own access.' if current && current != previous
    rescue IPAddr::Error
      raise Error, 'Enter an IP address or a network in CIDR notation.'
    end
  end
end
