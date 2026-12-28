# Asks the client to watch config files for changes, if it's able to,
# and calls `#on_config_change` once any of them changes.
#
# Ameba looks for a config file in the directory of a document and each of its
# parents, then in the user's global config locations, all of which might lie
# outside of the workspace. Clients supporting relative patterns get to watch
# each of these places, as the documents get analysed, while the rest watch
# the config files within the workspace only.
module AmebaLS::ConfigWatcher
  # The prefix of the IDs of the registrations watching config files for changes.
  CONFIG_WATCHER_ID = "ameba-ls/config-watcher"

  # The config files Ameba falls back to, when there's none in the directories of a document.
  GLOBAL_CONFIG_PATHS = Ameba::Config::Loader::DEFAULT_PATHS.to_a.map(&.expand(home: true))

  @watched_config_paths = Set(Path).new
  @watched_config_paths_mutex = Mutex.new
  @last_config_watcher_id = Atomic(Int32).new(0)

  # Called once any of the watched config files has changed, with their paths.
  abstract def on_config_change(config_paths : Array(Path)) : Nil

  def when_ready : Nil
    return unless (capabilities = watched_files_capabilities)

    if capabilities.relative_pattern_support
      watch_config_paths(GLOBAL_CONFIG_PATHS)
    else
      register_config_watchers([
        LSProtocol::FileSystemWatcher.new(glob_pattern: "**/#{Ameba::Config::Loader::FILENAME}"),
      ])
    end
  end

  def on_watched_files_change(changes : Array(LSProtocol::FileEvent)) : Nil
    config_paths = changes.compact_map do |change|
      change.uri.file_path?.try { |path| path if config_path?(path) }
    end
    return if config_paths.empty?

    on_config_change(config_paths)
  end

  # Returns `true` if a change of any of the *config_paths* might affect
  # the config of the document at *path*.
  private def config_affects?(path : Path, config_paths : Array(Path)) : Bool
    directories = path.parents

    config_paths.any? do |config_path|
      config_path.in?(GLOBAL_CONFIG_PATHS) ||
        config_path.parent.in?(directories)
    end
  end

  # Watches the places Ameba looks for the config of the document at *path* in,
  # if the client is able to watch them.
  #
  # A path can't be watched by a URI unless it's absolute, which on Windows
  # a path rooted without a drive (`\dir`) is not.
  private def watch_configs_of(path : Path) : Nil
    return unless path.absolute?
    return unless watched_files_capabilities.try(&.relative_pattern_support)

    watch_config_paths(path.parents.map(&./(Ameba::Config::Loader::FILENAME)))
  end

  # Registers watchers of the given config files, unless they're watched already.
  #
  # Clients might be unable to watch a missing directory (Neovim reports an error),
  # so the files are watched from their nearest existing one, which also lets
  # the client notice them being created later on, along with their directories.
  private def watch_config_paths(paths : Array(Path)) : Nil
    paths = @watched_config_paths_mutex.synchronize do
      paths.select { |path| @watched_config_paths.add?(path) }
    end
    return if paths.empty?

    register_config_watchers(paths.map do |path|
      directory = nearest_directory(path)

      LSProtocol::FileSystemWatcher.new(
        glob_pattern: LSProtocol::RelativePattern.new(
          base_uri: directory.to_file_uri,
          pattern: path.relative_to(directory).to_posix.to_s,
        ),
      )
    end)
  end

  # Returns the nearest existing directory containing *path*, or its parent if there's none.
  private def nearest_directory(path : Path) : Path
    path.parents.reverse_each.find { |directory| directory?(directory) } || path.parent
  end

  # Returns `true` if there's a directory at *path*, as far as it's permitted to tell.
  private def directory?(path : Path) : Bool
    Dir.exists?(path)
  rescue File::Error
    false
  end

  private def register_config_watchers(watchers : Array(LSProtocol::FileSystemWatcher)) : Nil
    # Each request and registration needs an ID of its own.
    id = "#{CONFIG_WATCHER_ID}/#{@last_config_watcher_id.add(1) + 1}"
    options = LSProtocol::DidChangeWatchedFilesRegistrationOptions.new(
      watchers: watchers,
    )

    controller.server.send_msg(
      LSProtocol::RegistrationRequest.new(
        id: id,
        params: LSProtocol::RegistrationParams.new(
          registrations: [
            LSProtocol::Registration.new(
              id: id,
              method: "workspace/didChangeWatchedFiles",
              register_options: JSON.parse(options.to_json),
            ),
          ],
        ),
      )
    )
  end

  # Returns the capabilities of the client to watch files, if it's able to register watchers.
  private def watched_files_capabilities : LSProtocol::DidChangeWatchedFilesClientCapabilities?
    controller.capabilities
      .try(&.workspace)
      .try(&.did_change_watched_files)
      .try { |capabilities| capabilities if capabilities.dynamic_registration }
  end

  private def config_path?(path : Path) : Bool
    path.basename == Ameba::Config::Loader::FILENAME ||
      path.in?(GLOBAL_CONFIG_PATHS)
  end
end
