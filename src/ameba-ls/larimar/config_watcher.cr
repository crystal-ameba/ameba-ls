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

  # The places already watched, as the base directory and the file name within it.
  @watched_configs = Set({Path, String}).new
  @watched_configs_mutex = Mutex.new
  @last_config_watcher_id = 0

  # Called once any of the watched config files has changed.
  abstract def on_config_change : Nil

  def when_ready : Nil
    return unless watches_files?

    if watches_relative_patterns?
      watch_configs(global_config_paths.map { |path| {path.parent, path.basename} })
    else
      register_config_watchers([
        LSProtocol::FileSystemWatcher.new(glob_pattern: "**/#{Ameba::Config::Loader::FILENAME}"),
      ])
    end
  end

  def on_watched_files_change(changes : Array(LSProtocol::FileEvent)) : Nil
    return unless changes.any? { |change| config_file?(change.uri) }

    on_config_change
  end

  # Watches the places Ameba looks for the config of the document at *path* in,
  # if the client is able to watch them.
  private def watch_configs_of(path : Path) : Nil
    return unless watches_files? && watches_relative_patterns?

    directory = path.parent
    watch_configs((directory.parents << directory).map { |parent| {parent, Ameba::Config::Loader::FILENAME} })
  end

  # Registers watchers of the given places, unless they're watched already.
  private def watch_configs(configs : Array({Path, String})) : Nil
    watchers = @watched_configs_mutex.synchronize do
      configs.select { |config| @watched_configs.add?(config) }
    end
    return if watchers.empty?

    register_config_watchers(watchers.map do |directory, filename|
      LSProtocol::FileSystemWatcher.new(
        glob_pattern: LSProtocol::RelativePattern.new(
          base_uri: directory.to_uri,
          pattern: filename,
        ),
      )
    end)
  end

  private def register_config_watchers(watchers : Array(LSProtocol::FileSystemWatcher)) : Nil
    # Each request and registration needs an ID of its own.
    id = @watched_configs_mutex.synchronize do
      "#{CONFIG_WATCHER_ID}/#{@last_config_watcher_id += 1}"
    end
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

  # Returns `true` if the client is able to register watchers.
  private def watches_files? : Bool
    !!controller.capabilities
      .try(&.workspace)
      .try(&.did_change_watched_files)
      .try(&.dynamic_registration)
  end

  # Returns `true` if the client is able to watch files outside of the workspace.
  private def watches_relative_patterns? : Bool
    !!controller.capabilities
      .try(&.workspace)
      .try(&.did_change_watched_files)
      .try(&.relative_pattern_support)
  end

  # The config files Ameba falls back to, when there's none in the directories of a document.
  private def global_config_paths : Array(Path)
    Ameba::Config::Loader::DEFAULT_PATHS.to_a.map(&.expand(home: true))
  end

  private def config_file?(uri : URI) : Bool
    return false unless uri.scheme == "file"

    path = Path[URI.decode(uri.path)]

    path.basename == Ameba::Config::Loader::FILENAME ||
      path.in?(global_config_paths)
  end
end
