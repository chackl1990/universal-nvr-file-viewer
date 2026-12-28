# frozen_string_literal: true

# Offline helper for the installer. Only /target is writable. Never initialize
# a store here or open the legacy volumes through a writable Store instance.
require '/app/lib/store'
require 'tmpdir'
require 'fiddle/import'

module PrepareData
  extend self
  extend Fiddle::Importer
  dlload Fiddle.dlopen(nil)
  extern 'int renameat2(int, const char*, int, const char*, unsigned int)'

  OWNER = 10_001
  DIRS = %w[config keys cams backups logs state].freeze # Publish state last.
  FILES = { 'config' => %w[installation], 'keys' => %w[master], 'state' => %w[.lock state.enc] }.freeze

  def check(condition, message = 'Unsafe file, directory, or link in the data tree.')
    abort message unless condition
  end

  def directory(path)
    check(File.lstat(path).directory?)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |dir|
      check(dir.stat.directory?)
      yield dir, "/proc/self/fd/#{dir.fileno}"
    end
  end

  def prepare(path)
    Dir.mkdir(path, 0o700) unless File.exist?(path)
    directory(path) do |dir, base|
      check(Dir.empty?(base), 'Installation requires empty directories.')
      dir.chown(OWNER, OWNER)
      dir.chmod(0o700)
    end
  end

  # Use a directory descriptor for each path component. Copy only independent
  # regular files, never a link, device, FIFO or socket from a source volume.
  def tree(source, destination = nil, depth = 0)
    check(depth < 64)
    stat = File.lstat(source)
    if stat.directory?
      prepare(destination) if destination
      directory(source) do |_, base|
        Dir.each_child(base) do |name|
          tree(File.join(base, name), destination && File.join(destination, name), depth + 1)
        end
      end
      File.open(destination, &:fsync) if destination
    else
      check(stat.file? && stat.nlink == 1)
      return unless destination

      File.open(source, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |input|
        opened = input.stat
        check(opened.file? && opened.nlink == 1 && opened.ino == stat.ino && opened.dev == stat.dev)
        File.open(destination, 'wbx', 0o600) do |out|
          check(IO.copy_stream(input, out) == opened.size && input.stat.ctime == opened.ctime,
                'The legacy data changed during migration.')
          out.chown(OWNER, OWNER)
          out.fsync
        end
      end
    end
  end

  def verify(root, names = DIRS)
    names.each do |name|
      path = File.join(root, name)
      directory(path) do |dir, base|
        stat = dir.stat
        check(stat.uid == OWNER && stat.gid == OWNER && (stat.mode & 0o7777) == 0o700,
              "Expected #{name} to have owner 10001:10001 and mode 0700.")
        next unless FILES.key?(name)
        check(Dir.children(base).sort == FILES[name], "Missing or unexpected files in #{name}.")
        FILES[name].each { |file| check(File.lstat(File.join(base, file)).file?) }
      end
      tree(path)
    end
    NVR::Store.new(data: "#{root}/state", config: "#{root}/config", keys: "#{root}/keys").close
  end

  def move(source, target)
    # AT_FDCWD and RENAME_NOREPLACE prevent replacing even an empty directory.
    return if renameat2(-100, source, -100, target, 1).zero?
    raise SystemCallError.new('Cannot promote staged data', Fiddle.last_error)
  end

  def migrate(root, legacy)
    old = "#{legacy}/data"
    check(File.lstat(old).directory? && File.lstat("#{old}/.lock").file?)
    check((Dir.children(old) - %w[.lock state.enc cams]).empty?, 'Unexpected files in the legacy data volume.')
    File.open("#{old}/.lock", File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |lock|
      check(lock.flock(File::LOCK_EX | File::LOCK_NB), 'Stop the previous service before migration.')
      Dir.mktmpdir('.migrate-', root) do |stage|
        prepare("#{stage}/state")
        FILES['state'].each { |name| tree("#{old}/#{name}", "#{stage}/state/#{name}") }
        (DIRS - ['state']).each do |name|
          source = name == 'cams' ? "#{old}/cams" : "#{legacy}/#{name}"
          if name == 'logs' || (!File.exist?(source) && !File.symlink?(source) && %w[cams backups].include?(name))
            prepare("#{stage}/#{name}")
          else
            tree(source, "#{stage}/#{name}")
          end
        end
        verify(stage)
        moved = []
        begin
          DIRS.each do |name|
            move("#{stage}/#{name}", "#{root}/#{name}")
            moved << name
          end
        rescue StandardError
          moved.reverse_each { |name| move("#{root}/#{name}", "#{stage}/#{name}") }
          raise
        end
      end
    end
  end

  def run(action, root: '/target', legacy: '/legacy')
    directory(root) do |target, base|
      check(target.flock(File::LOCK_EX | File::LOCK_NB), 'Data preparation is already running.')
      names = Dir.children(base)
      case action
      when 'install'
        check((names - DIRS).empty? && names.all? { |name| directory("#{base}/#{name}") { |_, dir| Dir.empty?(dir) } },
              'Installation requires an empty data directory.')
        DIRS.each { |name| prepare("#{root}/#{name}") }
      when 'upgrade'
        # Older installations may still contain private certificates. Leave
        # that directory on the host without opening it or mounting it.
        names.delete('tls') if names.include?('tls') && File.lstat("#{base}/tls").directory?
        prior = names.sort == (DIRS - ['logs']).sort
        check(prior || names.sort == DIRS.sort, 'Upgrade requires a complete existing installation.')
        verify(root, names)
        prepare("#{root}/logs") if prior
      when 'migrate'
        check(names.empty?, 'Migration requires an empty data directory.')
        migrate(root, legacy)
      else
        abort 'Usage: prepare-data install|upgrade|migrate'
      end
      target.fsync
    end
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0o077)
  begin
    action = ARGV.length == 1 && ARGV.first
    PrepareData.run(action)
    puts "Offline data preparation completed (#{action})."
  rescue StandardError => e
    abort "Data preparation failed (#{e.class}). Check existing files, permissions, installation key, and available space."
  end
end
