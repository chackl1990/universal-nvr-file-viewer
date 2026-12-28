# frozen_string_literal: true

require 'tzinfo'
require 'digest'
require_relative 'storage'

module NVR
  class Invalid < StandardError; end

  class Filename
    TOKENS = %w[%Y %m %d %H %M %S].freeze
    EXTENSIONS = %w[mp4 mkv webm mov avi ts m4v h264 hevc].freeze
    DEFAULT = '%Y%m%d/%H%M%S'.freeze

    def initialize(camera)
      mode = camera.fetch('clock', 'local')
      raise Invalid, 'Unknown camera clock setting.' unless %w[local utc].include?(mode)
      @zone = TZInfo::Timezone.get(mode == 'utc' ? 'UTC' : camera.fetch('timezone'))
      @extensions = camera.fetch('extensions').downcase.split(/[,;\s]+/).uniq
      if @extensions.empty? || !(@extensions - EXTENSIONS).empty?
        raise Invalid, "Choose one or more of #{EXTENSIONS.join(', ')}."
      end

      format = camera.fetch('format')
      if format.bytesize > 200 || format.match?(/%(?![YmdHMS])/) ||
         TOKENS.any? { |key| format.scan(key).size != 1 }
        raise Invalid, 'Use %Y, %m, %d, %H, %M and %S exactly once each. Omit the file extension.'
      end
      pattern = format.split(/(%[YmdHMS])/).map do |part|
        if TOKENS.include?(part)
          "(?<#{part[1]}>[0-9]{#{part == '%Y' ? 4 : 2}})"
        else
          Regexp.escape(part)
        end
      end.join
      @pattern = Regexp.new("(?:\\A|/)#{pattern}\\z")
    rescue TZInfo::InvalidTimezoneIdentifier
      raise Invalid, 'Unknown time zone. Use an IANA identifier such as Europe/Vienna.'
    end

    def parse(path)
      ext = File.extname(path).downcase.delete_prefix('.')
      return unless @extensions.include?(ext)
      match = @pattern.match(path[0...-(ext.length + 1)])
      return [ext, nil] unless match
      parts = TOKENS.map { |t| match[t[1]].to_i }
      return [ext, nil] unless Date.valid_date?(*parts.first(3)) && parts[3] < 24 && parts[4] < 60 && parts[5] < 60
      [ext, @zone.local_to_utc(Time.utc(*parts)) { |periods| periods.first }.to_i]
    rescue TZInfo::PeriodNotFound, ArgumentError
      [ext, nil]
    end
  end

  class Cameras
    FIELDS = %w[name protocol host share folder username password domain uid gid nfs_version
                clock timezone extensions format].freeze
    TARGET = %w[protocol host share username domain].freeze

    def self.visible?(user, camera)
      user && camera && (user['role'] == 'admin' || user['cameras'].include?(camera['id']))
    end

    def self.configure(state, action, params)
      cameras = state.fetch('cameras')
      old = cameras[params['id']]
      if !params['id'].to_s.empty? && (!old || old['rev'].to_s != params['rev'])
        raise Invalid, 'This camera has changed. Reload the page.'
      end
      if action == 'camera_delete'
        raise Invalid, 'Confirm deletion.' unless old && params['confirmed'] == '1'
        if state.fetch('users').values.any? { |u| u['cameras']&.include?(old['id']) }
          raise Invalid, 'Remove this camera from all user accounts first.'
        end
        return cameras.delete(old['id'])
      end
      camera = FIELDS.to_h { |key| [key, params[key].to_s] }
      camera['name'] = camera['name'].strip.unicode_normalize(:nfc)
      unless /\A[\p{L}\p{N}][\p{L}\p{N}\p{M} _.()-]{0,79}\z/.match?(camera['name']) && camera['name'].bytesize <= 240
        raise Invalid, 'Start the camera name with a letter or number. Use up to 80 characters without path separators.'
      end
      if cameras.values.any? { |c| c != old && c['name'].casecmp?(camera['name']) }
        raise Invalid, 'This camera name is already in use.'
      end
      if camera['protocol'] != 'smb'
        camera = camera.except('password', 'username', 'domain')
      elsif old && camera['password'].empty? && params['clear_password'] != '1' &&
            old.values_at(*TARGET) == camera.values_at(*TARGET)
        camera['password'] = old['password']
      end
      camera['clock'] = 'local' if camera['clock'].empty?
      camera['timezone'] = 'UTC' if camera['clock'] == 'utc'
      camera['playback'] = params.fetch('playback', old&.fetch('playback', 'original') || 'original')
      raise Invalid, 'Choose a playback mode.' unless %w[original convert].include?(camera['playback'])
      Filename.new(camera)
      Storage.validate!(camera)
      id = old ? old['id'] : SecureRandom.hex(12)
      raise Invalid, 'You can add up to 64 cameras.' if !old && cameras.length >= 64
      revision = old.to_h.fetch('rev', 0) + 1
      # Keep the recording IDs and JPEGs when only the player preference changes.
      source_revision = old && old.slice(*FIELDS) == camera.slice(*FIELDS) ? old.fetch('source_rev', old['rev']) : revision
      cameras[id] = camera.merge('id' => id, 'rev' => revision, 'source_rev' => source_revision)
    rescue ArgumentError => error
      raise Invalid, error.message
    end
  end
end
