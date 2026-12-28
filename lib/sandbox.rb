# frozen_string_literal: true

module NVR
  module Sandbox
    LAUNCHER = File.expand_path('../bin/landlock', __dir__)

    # Callers use unsetenv_others to avoid exposing the service environment.
    def self.command(profile, *args)
      [{ 'NVR_LANDLOCK' => ENV.fetch('NVR_LANDLOCK', 'required'), 'LANG' => 'C.UTF-8' },
       LAUNCHER, profile, *args]
    end
  end
end
