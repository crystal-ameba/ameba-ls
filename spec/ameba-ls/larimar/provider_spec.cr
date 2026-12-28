require "../../spec_helper"
require "file_utils"

private def with_workspace(ameba_yml = nil, &)
  tmp_dir = Path[File.tempname("ameba-ls-spec")]
  dir = tmp_dir / "workspace"
  Dir.mkdir_p(dir)
  File.write(dir / "shard.yml", "name: spec\nversion: 0.0.0\n")
  File.write(dir / Ameba::Config::Loader::FILENAME, ameba_yml) if ameba_yml

  yield (dir / "subject.cr").to_uri
ensure
  FileUtils.rm_rf(tmp_dir.to_s) if tmp_dir
end

# Disabled by default, since rules are collected from all of the subclasses of `Ameba::Rule::Base`.
module Ameba::Rule::AmebaLSSpec
  class Raising < Base
    properties do
      since_version("1.0.0")
      description("Raises on every source, for the specs of failed runs")
      enabled(false)
    end

    # Ameba reports exceptions raised by `#test` as issues, instead of failing the run.
    def excluded?(source, root = Dir.current)
      raise "Raising rule"
    end
  end

  class Crashing < Base
    properties do
      since_version("1.0.0")
      description("Crashes on every source, for the specs of crashed rules")
      enabled(false)
    end

    def test(source)
      raise "Crashing rule"
    end
  end
end

private def initialize_client(harness, capabilities)
  harness.controller.on_init(LSProtocol::InitializeParams.from_json({
    processId:    nil,
    rootUri:      nil,
    capabilities: capabilities,
  }.to_json))
end

private def watched_files_notification(*uris)
  LSProtocol::DidChangeWatchedFilesNotification.from_json({
    jsonrpc: "2.0",
    method:  "workspace/didChangeWatchedFiles",
    params:  {changes: uris.map { |uri| {uri: uri.to_s, type: 2} }},
  }.to_json)
end

private def registrations(harness)
  harness.published.select(&.["method"]?.==("client/registerCapability"))
end

# Returns the paths of the config files the client was asked to watch with relative patterns.
private def watched_configs(harness)
  registrations(harness).flat_map do |request|
    request["params"]["registrations"].as_a.flat_map do |registration|
      registration["registerOptions"]["watchers"].as_a.map do |watcher|
        pattern = watcher["globPattern"]
        # VS Code watches the whole directory recursively otherwise.
        pattern["pattern"].as_s.should_not contain('/')

        URI.parse(pattern["baseUri"].as_s).file_path?.should_not(be_nil) / pattern["pattern"].as_s
      end
    end
  end.to_set
end

# Returns the global config files within the directories that exist.
private def watchable_global_configs
  Ameba::Config::Loader::DEFAULT_PATHS
    .map(&.expand(home: true))
    .select { |path| Dir.exists?(path.parent) }
    .to_set
end

private def published_codes(harness)
  harness.published.last["params"]["diagnostics"].as_a.map(&.["code"].as_s)
end

private def action_titles(actions)
  actions.map(&.title)
end

private def with_spec_file(&)
  with_workspace do |uri|
    path = Path[uri.path].parent / "spec" / "foo.cr"
    Dir.mkdir_p(path.parent)
    File.write(path, "puts 1\n")

    yield path.to_uri, path
  end
end

describe AmebaLS::Provider do
  describe "diagnostics lifecycle" do
    it "publishes diagnostics on open" do
      harness = ProviderHarness.new
      harness.open("pp 1\n")

      message = harness.published.last
      message["method"].should eq("textDocument/publishDiagnostics")
      message["params"]["uri"].should eq(SPEC_URI.to_s)
      message["params"]["diagnostics"].as_a.map(&.["code"].as_s).should eq(["Lint/DebugCalls"])
    end

    it "publishes nothing but an empty list for a clean file" do
      harness = ProviderHarness.new
      harness.open("foo = 1\nputs foo\n")

      harness.published.last["params"]["diagnostics"].as_a.should be_empty
    end

    it "skips documents with a non-file URI" do
      harness = ProviderHarness.new
      uri = URI.parse("untitled:Untitled-1")
      document = harness.open("pp 1\n", uri)

      harness.published.should be_empty
      harness.provider
        .provide_code_actions(document, far_away_range, code_action_context, nil)
        .should be_nil
    end

    it "reports syntax errors" do
      harness = ProviderHarness.new
      harness.open("def foo(\n")

      harness.rule_names.should eq(["Lint/Syntax"])
    end

    it "disables the noisy rules on change, while still running the others" do
      harness = ProviderHarness.new
      document = harness.document("pp 1  \n\n\n")

      harness.provider.on_change(document)

      harness.rule_names.should eq(["Lint/DebugCalls"])
      AmebaLS::Provider::RULES_DISABLED.each do |rule_name|
        harness.rule_names.should_not contain(rule_name)
      end
    end

    it "doesn't report directives of the rules disabled on change as unneeded" do
      harness = ProviderHarness.new
      harness.provider.on_change(
        harness.document("# ameba:disable Layout/TrailingWhitespace\nputs 1   \n")
      )

      harness.rule_names.should be_empty
    end

    it "still reports directives of the other rules as unneeded on change" do
      harness = ProviderHarness.new
      harness.provider.on_change(
        harness.document("# ameba:disable Lint/DebugCalls\nputs 1\n")
      )

      harness.rule_names.should eq(["Lint/UnneededDisableDirective"])
    end

    it "runs all of the rules on open and save" do
      code = "pp 1  \n\n\n"

      opened = ProviderHarness.new
      opened.open(code)
      opened.rule_names.should contain("Layout/TrailingWhitespace")
      opened.rule_names.should contain("Layout/TrailingBlankLines")
      opened.rule_names.should contain("Lint/Formatting")

      saved = ProviderHarness.new
      saved.provider.on_save(saved.document(code))
      saved.rule_names.sort.should eq(opened.rule_names.sort)
    end

    it "replaces the previous diagnostics when the document is analysed again" do
      harness = ProviderHarness.new
      document = harness.open("pp 1\n")
      harness.rule_names.should eq(["Lint/DebugCalls"])

      document.update_whole("puts 1\n")
      harness.provider.on_save(document)

      harness.rule_names.should be_empty
      harness.published.last["params"]["diagnostics"].as_a.should be_empty
    end

    it "skips issues disabled with an inline comment" do
      harness = ProviderHarness.new
      harness.open("pp 1 # ameba:disable Lint/DebugCalls\n")

      harness.rule_names.should be_empty
    end

    it "forgets diagnostics and clears them on the client on close" do
      harness = ProviderHarness.new
      document = harness.open("pp 1\n")

      harness.provider.on_close(document)

      message = harness.published.last
      message["params"]["uri"].should eq(SPEC_URI.to_s)
      message["params"]["diagnostics"].as_a.should be_empty
      harness.provider
        .provide_code_actions(document, far_away_range, code_action_context, nil)
        .should be_nil
    end

    {
      LSProtocol::PositionEncodingKind::Utf8  => 7,
      LSProtocol::PositionEncodingKind::Utf16 => 4,
      LSProtocol::PositionEncodingKind::Utf32 => 3,
    }.each do |encoding, character|
      it "expresses the ranges in the #{encoding} code units negotiated with the client" do
        harness = ProviderHarness.new
        harness.open(%({"ź😀", pp 1}\n), position_encoding: encoding)

        diagnostic = harness.provider.@diagnostics[SPEC_URI]
          .find!(&.issue.rule.name.==("Lint/DebugCalls"))
          .diagnostic
        diagnostic.range.start.to_json.should eq(lsp_position(0, character + 4).to_json)
      end
    end

    it "clears the diagnostics on the client when analysing the document fails" do
      with_workspace("AmebaLSSpec/Raising:\n  Enabled: true\n") do |uri|
        harness = ProviderHarness.new
        document = harness.document("pp 1\n", uri)
        harness.stub_diagnostics(uri, [stub_diagnostic])

        expect_raises(Exception, "Raising rule") do
          harness.provider.on_change(document)
        end

        harness.published.last["params"]["diagnostics"].as_a.should be_empty
        harness.provider.@diagnostics[uri]?.should be_nil
      end
    end

    describe "configuration" do
      it "resolves rule's `Excluded` against the shard root" do
        with_workspace("Lint/DebugCalls:\n  Excluded:\n    - gen/a.cr\n") do |uri|
          root = Path[uri.path].parent
          excluded, other = (root / "gen" / "a.cr").to_uri, (root / "gen" / "b.cr").to_uri

          harness = ProviderHarness.new
          harness.open("pp 1\n", excluded)
          harness.open("pp 1\n", other)

          harness.rule_names(excluded).should be_empty
          harness.rule_names(other).should eq(["Lint/DebugCalls"])
        end
      end

      it "looks for .ameba.yml starting from the shard root, not the working directory" do
        with_workspace("Lint/DebugCalls:\n  Enabled: false\n") do |uri|
          nested = Path[uri.path].parent / "nested"
          Dir.mkdir_p(nested)
          File.write(nested / "shard.yml", "name: nested\nversion: 0.0.0\n")
          nested_uri = (nested / "subject.cr").to_uri

          harness = ProviderHarness.new
          harness.open("pp 1\n", nested_uri)

          harness.rule_names(nested_uri).should be_empty
        end
      end

      it "uses .ameba.yml from the closest shard root" do
        with_workspace("Lint/DebugCalls:\n  Enabled: false\n") do |uri|
          harness = ProviderHarness.new
          harness.open("pp 1\n", uri)

          harness.rule_names(uri).should be_empty
        end
      end

      it "falls back to the defaults on an invalid .ameba.yml" do
        with_workspace("a: [\n") do |uri|
          harness = ProviderHarness.new
          harness.open("pp 1\n", uri)

          harness.rule_names(uri).should eq(["Lint/DebugCalls"])
          harness.published.last["method"].should eq("textDocument/publishDiagnostics")
        end
      end

      it "reports an invalid .ameba.yml only once, until it gets fixed and broken again" do
        with_workspace("a: [\n") do |uri|
          harness = ProviderHarness.new
          config_errors = -> {
            harness.published.select(&.["method"].==("window/showMessage"))
          }

          document = harness.open("pp 1\n", uri)
          harness.provider.on_change(document)

          config_errors.call.size.should eq(1)
          message = config_errors.call.first["params"]
          message["type"].should eq(LSProtocol::MessageType::Error.value)
          message["message"].as_s.should contain(Ameba::Config::Loader::FILENAME)

          config_path = Path[uri.path].parent / Ameba::Config::Loader::FILENAME

          File.write(config_path, "Lint/DebugCalls:\n  Enabled: false\n")
          harness.provider.on_change(document)
          harness.rule_names(uri).should be_empty

          File.write(config_path, "a: [\n")
          harness.provider.on_change(document)
          config_errors.call.size.should eq(2)
        end
      end

      it "names the .ameba.yml found in a parent directory of the shard root when reporting it" do
        with_workspace do |uri|
          config_path = Path[uri.path].parent.parent / Ameba::Config::Loader::FILENAME
          File.write(config_path, "a: [\n")

          harness = ProviderHarness.new
          harness.open("pp 1\n", uri)

          message = harness.published
            .find!(&.["method"].==("window/showMessage"))["params"]["message"].as_s
          message.should start_with("#{config_path}: ")
        end
      end

      it "uses .ameba.yml from a shard root with percent-encoded characters in its path" do
        {"my project": "my%20project", "a%20b": "a%2520b"}.each do |name, encoded|
          with_workspace do |uri|
            root = Path[uri.path].parent / name.to_s
            Dir.mkdir_p(root)
            File.write(root / "shard.yml", "name: spec\nversion: 0.0.0\n")
            File.write(root / Ameba::Config::Loader::FILENAME, "Lint/DebugCalls:\n  Enabled: false\n")

            # Percent-encoded, the way clients send it (unlike `Path#to_uri`)
            encoded_uri = URI.new("file", path: URI.encode_path((root / "subject.cr").to_posix.to_s))
            encoded_uri.path.should end_with("/#{encoded}/subject.cr")

            harness = ProviderHarness.new
            harness.open("pp 1\n", encoded_uri)

            harness.rule_names(encoded_uri).should be_empty
          end
        end
      end

      it "uses a shard root with an unrelated `lib` directory two levels up" do
        with_workspace do |uri|
          # Like `/lib` is for a shard placed in `/app` on Linux.
          tmp_dir = Path[uri.path].parent.parent
          Dir.mkdir_p(tmp_dir / "lib")
          root = tmp_dir / "group" / "app"
          Dir.mkdir_p(root / "src")
          File.write(root / "shard.yml", "name: app\nversion: 0.0.0\n")
          File.write(root / Ameba::Config::Loader::FILENAME, "Lint/DebugCalls:\n  Excluded:\n    - src/subject.cr\n")
          subject_uri = (root / "src" / "subject.cr").to_uri

          harness = ProviderHarness.new
          harness.open("pp 1\n", subject_uri)

          harness.rule_names(subject_uri).should be_empty
        end
      end

      it "uses the shard root of a dependency installed into another shard, like Ameba's CLI" do
        with_workspace("Lint/DebugCalls:\n  Enabled: false\n") do |uri|
          dependency = Path[uri.path].parent / "lib" / "dependency"
          Dir.mkdir_p(dependency / "src")
          File.write(dependency / "shard.yml", "name: dependency\nversion: 0.0.0\n")
          File.write(dependency / Ameba::Config::Loader::FILENAME, "Lint/DebugCalls:\n  Excluded:\n    - src/excluded.cr\n")
          subject_uri = (dependency / "src" / "subject.cr").to_uri
          excluded_uri = (dependency / "src" / "excluded.cr").to_uri

          harness = ProviderHarness.new
          harness.open("pp 1\n", subject_uri)
          harness.open("pp 1\n", excluded_uri)

          # Not excluded by the default `!lib` glob of the shard it's installed into.
          harness.rule_names(subject_uri).should eq(["Lint/DebugCalls"])
          harness.rule_names(excluded_uri).should be_empty
        end
      end

      it "uses the closest directory with a .ameba.yml as the root, even without a shard.yml" do
        with_workspace do |uri|
          root = Path[uri.path].parent / "scripts"
          Dir.mkdir_p(root / "src")
          File.write(root / Ameba::Config::Loader::FILENAME, "Lint/DebugCalls:\n  Excluded:\n    - src/subject.cr\n")
          subject_uri = (root / "src" / "subject.cr").to_uri

          harness = ProviderHarness.new
          harness.open("pp 1\n", subject_uri)

          harness.rule_names(subject_uri).should be_empty
        end
      end

      it "uses the defaults when the shard root has no .ameba.yml" do
        with_workspace do |uri|
          harness = ProviderHarness.new
          harness.open("pp 1\n", uri)

          harness.rule_names(uri).should eq(["Lint/DebugCalls"])
        end
      end
    end
  end

  describe "config watching" do
    it "asks the client to watch config files, if it's able to register watchers" do
      harness = ProviderHarness.new
      initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true}}})

      harness.provider.when_ready

      request = harness.published.last
      request["method"].should eq("client/registerCapability")
      registration = request["params"]["registrations"][0]
      registration["method"].should eq("workspace/didChangeWatchedFiles")
      registration["registerOptions"]["watchers"][0]["globPattern"].should eq("**/#{Ameba::Config::Loader::FILENAME}")
    end

    it "asks a client supporting relative patterns to watch the global config files" do
      harness = ProviderHarness.new
      initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true, relativePatternSupport: true}}})

      harness.provider.when_ready

      watched_configs(harness).should eq(watchable_global_configs)
    end

    it "asks a client supporting relative patterns to watch the directories of a document, including the ones outside of the workspace" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true, relativePatternSupport: true}}})

        harness.open("pp 1\n", uri)

        watched_configs(harness).should eq(
          uri.file_path?.should_not(be_nil).parents.map(&./(Ameba::Config::Loader::FILENAME)).to_set + watchable_global_configs
        )
      end
    end

    it "asks to watch a missing directory only once it exists" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true, relativePatternSupport: true}}})

        directory = uri.file_path?.should_not(be_nil).parent / "missing"
        document = harness.open("pp 1\n", (directory / "foo.cr").to_uri)

        watched_configs(harness).should_not contain(directory / Ameba::Config::Loader::FILENAME)

        Dir.mkdir(directory)
        harness.provider.on_save(document)

        watched_configs(harness).should contain(directory / Ameba::Config::Loader::FILENAME)
      end
    end

    it "asks to watch each directory only once" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true, relativePatternSupport: true}}})

        document = harness.open("pp 1\n", uri)
        published_count = harness.published.size

        harness.provider.on_save(document)
        harness.open("pp 2\n", (Path[uri.path].parent / "other.cr").to_uri)

        harness.published[published_count..]
          .none?(&.["method"]?.==("client/registerCapability"))
          .should be_true
      end
    end

    it "gives each registration an ID of its own" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true, relativePatternSupport: true}}})

        harness.provider.when_ready
        harness.open("pp 1\n", uri)

        ids = registrations(harness).map(&.["params"]["registrations"][0]["id"])
        ids.size.should eq(2)
        ids.uniq.size.should eq(2)
      end
    end

    it "doesn't ask to watch the directories of a document without an absolute path" do
      harness = ProviderHarness.new
      initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true, relativePatternSupport: true}}})

      harness.open("pp 1\n", URI.parse("file:subject.cr"))

      registrations(harness).should be_empty
      harness.rule_names(URI.parse("file:subject.cr")).should eq(["Lint/DebugCalls"])
    end

    it "doesn't ask to watch the directories of a document a client unable to use relative patterns" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: true}}})

        harness.open("pp 1\n", uri)

        registrations(harness).should be_empty
      end
    end

    it "doesn't ask a client unable to register watchers" do
      harness = ProviderHarness.new
      initialize_client(harness, {workspace: {didChangeWatchedFiles: {dynamicRegistration: false}}})

      harness.provider.when_ready

      harness.published.should be_empty
    end

    it "analyses the open documents again once a config file changes" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        harness.open("pp 1\n", uri)
        harness.rule_names(uri).should eq(["Lint/DebugCalls"])

        config_path = Path[uri.path].parent / Ameba::Config::Loader::FILENAME
        File.write(config_path, "Lint/DebugCalls:\n  Enabled: false\n")
        harness.controller.on_notification(watched_files_notification(config_path.to_uri))

        harness.rule_names(uri).should be_empty
        published_codes(harness).should be_empty
      end
    end

    it "analyses the rest of the open documents once one of them fails" do
      with_workspace do |uri|
        failing_root = Path[uri.path].parent / "failing"
        Dir.mkdir_p(failing_root)
        File.write(failing_root / Ameba::Config::Loader::FILENAME, "AmebaLSSpec/Raising:\n  Enabled: true\n")

        harness = ProviderHarness.new
        # Registered first, so it gets analysed first.
        harness.document("pp 1\n", (failing_root / "subject.cr").to_uri)
        harness.open("pp 1\n", uri)
        harness.rule_names(uri).should eq(["Lint/DebugCalls"])

        config_path = Path[uri.path].parent / Ameba::Config::Loader::FILENAME
        File.write(config_path, "Lint/DebugCalls:\n  Enabled: false\n")
        harness.controller.on_notification(watched_files_notification(config_path.to_uri))

        harness.rule_names(uri).should be_empty
      end
    end

    it "analyses the open documents again once a global config file changes" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        harness.open("pp 1\n", uri)
        published_count = harness.published.size

        global_config_path = Ameba::Config::Loader::DEFAULT_PATHS.last.expand(home: true)
        global_config_path.basename.should_not eq(Ameba::Config::Loader::FILENAME)
        harness.controller.on_notification(watched_files_notification(global_config_path.to_uri))

        harness.published.size.should be > published_count
      end
    end

    it "analyses again the documents of the subdirectories of a changed config" do
      with_workspace do |uri|
        root = Path[uri.path].parent
        Dir.mkdir_p(root / "src")

        harness = ProviderHarness.new
        document_uri = (root / "src" / "subject.cr").to_uri
        harness.open("pp 1\n", document_uri)
        harness.rule_names(document_uri).should eq(["Lint/DebugCalls"])

        File.write(root / Ameba::Config::Loader::FILENAME, "Lint/DebugCalls:\n  Enabled: false\n")
        harness.controller.on_notification(watched_files_notification((root / Ameba::Config::Loader::FILENAME).to_uri))

        harness.rule_names(document_uri).should be_empty
      end
    end

    it "doesn't analyse again the documents a changed config doesn't apply to" do
      with_workspace do |uri|
        root = Path[uri.path].parent
        Dir.mkdir_p(root / "other")

        harness = ProviderHarness.new
        harness.open("pp 1\n", uri)
        published_count = harness.published.size

        harness.controller.on_notification(watched_files_notification(
          (root / "other" / Ameba::Config::Loader::FILENAME).to_uri,
          (root.parent / "sibling" / Ameba::Config::Loader::FILENAME).to_uri,
        ))

        harness.published.size.should eq(published_count)
      end
    end

    it "ignores changes of other files" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        harness.open("pp 1\n", uri)
        published_count = harness.published.size

        harness.controller.on_notification(watched_files_notification((Path[uri.path].parent / "shard.yml").to_uri))

        harness.published.size.should eq(published_count)
      end
    end
  end

  describe "top-level config sections" do
    it "honors `Excluded`" do
      with_workspace("Excluded:\n  - gen\n") do |uri|
        root = Path[uri.path].parent
        harness = ProviderHarness.new

        harness.open("pp 1\n", (root / "gen" / "deep" / "a.cr").to_uri)
        published_codes(harness).should be_empty

        harness.open("pp 1\n", (root / "src" / "a.cr").to_uri)
        published_codes(harness).should eq(["Lint/DebugCalls"])
      end
    end

    it "honors `Globs`" do
      with_workspace("Globs:\n  - src/**/*.cr\n") do |uri|
        root = Path[uri.path].parent
        harness = ProviderHarness.new

        harness.open("pp 1\n", (root / "other" / "a.cr").to_uri)
        published_codes(harness).should be_empty

        harness.open("pp 1\n", (root / "src" / "a.cr").to_uri)
        published_codes(harness).should eq(["Lint/DebugCalls"])
      end
    end

    it "reports a malformed glob once, falling back to the default section for every file" do
      with_workspace("Excluded:\n  - gen/[a.cr\n") do |uri|
        root = Path[uri.path].parent
        harness = ProviderHarness.new
        config_errors = -> {
          harness.published.select(&.["method"].==("window/showMessage"))
        }

        # Only matching paths under `gen` would reach the malformed part.
        {root / "gen" / "a.cr", root / "src" / "a.cr"}.each do |path|
          harness.open("pp 1\n", path.to_uri)
          published_codes(harness).should eq(["Lint/DebugCalls"])
        end

        config_errors.call.size.should eq(1)
        config_errors.call.first["params"]["message"].as_s.should contain("gen/[a.cr")
      end
    end

    it "keeps the rest of the config when a glob is malformed" do
      with_workspace("Excluded:\n  - gen/[a.cr\nLint/DebugCalls:\n  Enabled: false\n") do |uri|
        root = Path[uri.path].parent
        harness = ProviderHarness.new

        harness.open("pp 1\n", (root / "src" / "a.cr").to_uri)
        published_codes(harness).should be_empty

        harness.published.count(&.["method"].==("window/showMessage")).should eq(1)
      end
    end

    # On Windows, `\` is a path separator, so a file name can't end with it.
    {% unless flag?(:windows) %}
      it "doesn't inspect a file the globs raise on" do
        with_workspace("Globs:\n  - src/*[ab]\n") do |uri|
          root = Path[uri.path].parent
          harness = ProviderHarness.new

          # A character set reaching a `\` ending the file name raises,
          # as it does for `Dir.glob`. `Path#to_uri` would escape it.
          harness.open("pp 1\n", URI.new("file", path: "#{root}/src/a\\"))
          published_codes(harness).should be_empty

          harness.open("pp 1\n", (root / "src" / "b").to_uri)
          published_codes(harness).should eq(["Lint/DebugCalls"])
        end
      end
    {% end %}

    it "clears diagnostics and code actions after a file becomes excluded" do
      with_workspace do |uri|
        harness = ProviderHarness.new
        document = harness.open("pp 1\n", uri)
        published_codes(harness).should eq(["Lint/DebugCalls"])

        File.write(Path[uri.path].parent / Ameba::Config::Loader::FILENAME, "Excluded:\n  - subject.cr\n")
        harness.provider.on_change(document)

        published_codes(harness).should be_empty
        harness.provider
          .provide_code_actions(document, lsp_range(0, 0, 0, 0), code_action_context, nil)
          .should be_nil
      end
    end
  end

  describe "#provide_code_actions" do
    it "returns nil for a document that hasn't been analysed" do
      harness = ProviderHarness.new
      document = harness.document("pp 1\n")

      harness.provider
        .provide_code_actions(document, far_away_range, code_action_context, nil)
        .should be_nil
    end

    it "offers only the actions of diagnostics overlapping the range" do
      harness = ProviderHarness.new
      document = harness.document("foo\nbar\n")
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(rule: Ameba::Rule::Lint::DebugCalls.new, line: 1),
        stub_diagnostic(rule: Ameba::Rule::Style::UnlessElse.new, line: 2),
      ])

      action_titles(harness.actions(document, lsp_range(1, 0, 1, 0)))
        .should eq(["Ignore Style/UnlessElse"])
    end

    it "doesn't offer the actions of the line following a selection of whole lines" do
      harness = ProviderHarness.new
      document = harness.document("foo\nbar\n")
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(rule: Ameba::Rule::Lint::DebugCalls.new, line: 1),
        stub_diagnostic(rule: Ameba::Rule::Style::UnlessElse.new, line: 2),
      ])

      action_titles(harness.actions(document, lsp_range(0, 0, 1, 0)))
        .should eq(["Ignore Lint/DebugCalls"])
    end

    it "only offers to ignore issues that can't be corrected" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first
      action.title.should eq("Ignore Layout/TrailingWhitespace")
      action.kind.should eq(LSProtocol::CodeActionKind::QuickFix)
      action.is_preferred.should be_falsey
      action.diagnostics.should_not(be_nil).size.should eq(1)
    end

    it "offers to fix and ignore correctable issues, with the preferred fix first" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(rule: Ameba::Rule::Lint::DebugCalls.new),
        stub_diagnostic(correction: noop_correction),
      ])

      actions = harness.actions(document, lsp_range(0, 0, 0, 0))
      action_titles(actions).first.should eq("Fix Layout/TrailingWhitespace")
      actions.first.is_preferred.should be_true
      action_titles(actions).should contain("Ignore Layout/TrailingWhitespace")
      action_titles(actions).should contain("Ignore Lint/DebugCalls")
    end

    it "doesn't offer to ignore issues on the first line of a script with a shebang" do
      harness = ProviderHarness.new
      document = harness.document("#!/usr/bin/env crystal\nfoo\n")
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(line: 1),
        stub_diagnostic(line: 2),
      ])

      harness.actions(document, lsp_range(0, 0, 1, 3))
        .compact_map(&.diagnostics.try(&.first.range.start.line))
        .should eq([1])
    end

    it "offers to ignore a rule once per line" do
      harness = ProviderHarness.new
      document = harness.open("a = 1; b = 2\nc = 3\n")

      action_titles(harness.actions(document, lsp_range(0, 0, 1, 5)))
        .should eq(["Ignore Lint/UselessAssign", "Ignore Lint/UselessAssign"])
      harness.actions(document, lsp_range(0, 0, 1, 5))
        .compact_map(&.diagnostics.try(&.first.range.start.line))
        .should eq([0, 1])
    end

    it "doesn't offer to ignore crashes of the rules" do
      with_workspace("AmebaLSSpec/Crashing:\n  Enabled: true\n") do |uri|
        harness = ProviderHarness.new
        document = harness.open("pp 1\n", uri)

        harness.rule_names(uri).should contain("AmebaLSSpec/Crashing")
        action_titles(harness.actions(document, lsp_range(0, 0, 0, 0)))
          .should eq(["Ignore Lint/DebugCalls"])
      end
    end

    it "doesn't offer to ignore special rules" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(rule: Ameba::Rule::Lint::Syntax.new),
        stub_diagnostic(rule: Ameba::Rule::Lint::UnneededDisableDirective.new, correction: noop_correction),
      ])

      action_titles(harness.actions(document, lsp_range(0, 0, 0, 0)))
        .should eq(["Fix Lint/UnneededDisableDirective", "Fix all auto-correctable issues"])
    end

    it "offers nothing for a real syntax error" do
      harness = ProviderHarness.new
      document = harness.open("def foo(\n")

      harness.actions(document, lsp_range(0, 0, 9, 0)).should be_empty
    end
  end

  describe "cancellation" do
    cancelled_token = -> {
      CancellationTokenSource.new.tap(&.cancel).token
    }

    it "aborts providing code actions" do
      harness = ProviderHarness.new
      document = harness.open("pp 1\n")

      expect_raises(CancellationException) do
        harness.provider
          .provide_code_actions(document, far_away_range, code_action_context, cancelled_token.call)
      end
    end

    it "aborts resolving a code action" do
      harness = ProviderHarness.new
      document = harness.open("pp 1\n")
      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      expect_raises(CancellationException) do
        harness.provider.resolve_code_action(action, cancelled_token.call)
      end
    end

    it "carries on with a token that wasn't cancelled" do
      harness = ProviderHarness.new
      document = harness.open("pp 1\n")
      token = CancellationTokenSource.new.token

      actions = harness.provider
        .provide_code_actions(document, lsp_range(0, 0, 0, 0), code_action_context, token)
        .should_not(be_nil)
      action = actions.first.as(LSProtocol::CodeAction)

      harness.provider.resolve_code_action(action, token).should_not be_nil
    end
  end

  describe "#resolve_code_action" do
    it "returns nil when the action carries no data" do
      harness = ProviderHarness.new

      harness.provider
        .resolve_code_action(LSProtocol::CodeAction.new(title: "x"), nil)
        .should be_nil
    end

    it "returns nil for an unknown document" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1  \nbar = 2  \nputs foo, bar\n")
      action = harness.actions(document, lsp_range(0, 0, 9, 0)).first

      other = ProviderHarness.new
      other.provider.resolve_code_action(action, nil).should be_nil
    end

    it "returns nil for a document without diagnostics" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1  \nbar = 2  \nputs foo, bar\n")
      action = harness.actions(document, lsp_range(0, 0, 9, 0)).first

      harness.provider.on_close(document)

      harness.provider.resolve_code_action(action, nil).should be_nil
    end

    it "returns nil when the document version is missing or outdated" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])
      diagnostic = harness.actions(document, lsp_range(0, 0, 0, 0)).first.diagnostics

      {nil, document.version + 1}.each do |version|
        data = {"uri" => JSON::Any.new(document.uri.to_s)} of String => JSON::Any
        data["version"] = JSON::Any.new(version.to_i64) if version

        action = LSProtocol::CodeAction.new(
          title: "x",
          diagnostics: diagnostic,
          data: JSON::Any.new(data),
        )
        harness.provider.resolve_code_action(action, nil).should be_nil
      end
    end

    it "returns nil when the document has changed since the action was offered" do
      harness = ProviderHarness.new
      document = harness.open("puts 1.is_a?(Nil)\nputs 2.is_a?(Nil)\nputs 3.is_a?(Nil)\n")
      action = harness.actions(document, lsp_range(1, 0, 1, 20))
        .find!(&.title.==("Fix Style/IsANil"))

      # The remaining issues match the one above in everything but the document version
      document.update_whole("puts 2.is_a?(Nil)\nputs 3.is_a?(Nil)\n", version: 1)
      harness.provider.on_change(document)

      harness.provider.resolve_code_action(action, nil).should be_nil
    end

    it "returns nil when the diagnostic is no longer there" do
      harness = ProviderHarness.new
      document = harness.open("puts 1.is_a?(Nil)\n")
      action = harness.actions(document, lsp_range(0, 0, 0, 20))
        .find!(&.title.==("Fix Style/IsANil"))

      document.update_whole("puts 1\n")
      harness.provider.on_save(document)

      harness.provider.resolve_code_action(action, nil).should be_nil
    end

    it "finds the issue after the same version got analysed with different rules" do
      harness = ProviderHarness.new
      document = harness.document("puts 1.is_a?(Nil)   \nputs 2.is_a?(Nil)\n")

      harness.provider.on_change(document)
      action = harness.actions(document, lsp_range(1, 0, 1, 20))
        .find!(&.title.==("Fix Style/IsANil"))

      # Shifts the following issues, due to the rules disabled on change
      harness.provider.on_save(document)

      apply_edits(document, harness.resolve(action))
        .should eq("puts 1.is_a?(Nil)   \nputs 2.nil?\n")
    end

    {% for encoding in %i[utf8 utf16 utf32] %}
      it "fixes an issue following multibyte characters in {{ encoding.id }}" do
        harness = ProviderHarness.new
        document = harness.open(%(x = "ź😀"\nputs "ź😀", 1.is_a?(Nil)\n), position_encoding: {{ encoding }})
        action = harness.actions(document, lsp_range(1, 0, 1, 40))
          .find!(&.title.==("Fix Style/IsANil"))

        apply_edits(document, harness.resolve(action))
          .should eq(%(x = "ź😀"\nputs "ź😀", 1.nil?\n))
      end
    {% end %}

    it "returns nil when a single issue action has no diagnostics" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = LSProtocol::CodeAction.new(
        title: "x",
        data: JSON::Any.new({
          "uri"     => JSON::Any.new(document.uri.to_s),
          "version" => JSON::Any.new(document.version.to_i64),
        } of String => JSON::Any),
      )
      harness.provider.resolve_code_action(action, nil).should be_nil
    end

    it "isn't blocked by other readers of the document" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1   \nputs foo\n")
      action = harness.actions(document, lsp_range(0, 7, 0, 7)).first

      resolved = Channel(LSProtocol::CodeAction?).new
      document.mutex.read do
        spawn do
          resolved.send(harness.provider.resolve_code_action(action, nil))
        end

        select
        when result = resolved.receive
          result.should_not be_nil
        when timeout(1.second)
          fail "Blocked by a reader of the document"
        end
      end
    end

    it "resolves actions after a JSON round trip, as received from a client" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1   \nbar = 2  \nputs foo, bar\n")

      harness.actions(document, lsp_range(0, 0, 9, 0)).each do |action|
        received = LSProtocol::CodeAction.from_json(action.to_json)
        resolved = harness.resolve(received)

        resolved.title.should eq(action.title)
        resolved.edit.should_not be_nil
        resolved.to_json.should_not be_empty
      end
    end
  end

  describe "fix action" do
    it "only corrects the issue it was requested for" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1   \nbar = 2  \nputs foo, bar\n")

      action = harness.actions(document, lsp_range(0, 7, 0, 7))
        .find!(&.title.==("Fix Layout/TrailingWhitespace"))
      resolved = harness.resolve(action)

      resolved.kind.should eq(LSProtocol::CodeActionKind::QuickFix)
      resolved.is_preferred.should be_true
      resolved.diagnostics.should_not(be_nil).size.should eq(1)
      apply_edits(document, resolved).should eq("foo = 1\nbar = 2  \nputs foo, bar\n")
    end

    it "supports corrections made of several edits" do
      code = "unless a\n  b\nelse\n  c\nend\n"
      harness = ProviderHarness.new
      document = harness.open(code)

      action = harness.actions(document, lsp_range(0, 0, 0, 0))
        .find!(&.title.==("Fix Style/UnlessElse"))

      apply_edits(document, harness.resolve(action))
        .should eq("if a\n  c\nelse\n  b\nend\n")
    end

    it "applies text inserted before a replacement ahead of it" do
      code = "foo bar"
      harness = ProviderHarness.new
      document = harness.document(code)
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(4...7, "baz")
          corrector.wrap(4...7, "<", ">")
          nil
        }),
      ])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action)).should eq("foo <baz>")
    end

    it "applies text inserted after nested edits behind them, like `Corrector#process`" do
      code = "foo bar"
      correction = ->(corrector : Ameba::Source::Corrector) {
        corrector.wrap(0...7, "(", ")")
        corrector.insert_after(4...7, "!")
        nil
      }
      harness = ProviderHarness.new
      document = harness.document(code)
      harness.stub_diagnostics(document.uri, [stub_diagnostic(code, correction: correction)])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      corrector = Ameba::Source::Corrector.new(code)
      correction.call(corrector)
      corrector.process.should eq("(foo bar!)")

      apply_edits(document, harness.resolve(action)).should eq(corrector.process)
    end
  end

  describe "Lint/SpecFilename" do
    it "is reported for spec files without the `_spec` suffix" do
      with_spec_file do |uri, _path|
        harness = ProviderHarness.new
        harness.open("puts 1\n", uri)

        harness.rule_names(uri).should eq(["Lint/SpecFilename"])
      end
    end

    it "only offers to ignore the issue" do
      with_spec_file do |uri, _path|
        harness = ProviderHarness.new
        document = harness.open("puts 1\n", uri)

        harness.actions(document, lsp_range(0, 0, 0, 0)).map(&.title)
          .should eq(["Ignore Lint/SpecFilename"])
      end
    end

    it "doesn't rename the file when resolving a fix action" do
      with_spec_file do |uri, path|
        harness = ProviderHarness.new
        document = harness.open("puts 1\n", uri)

        ignore = harness.actions(document, lsp_range(0, 0, 0, 0)).first
        fix = LSProtocol::CodeAction.new(
          title: "Fix Lint/SpecFilename",
          diagnostics: ignore.diagnostics,
          data: JSON::Any.new(ignore.data.should_not(be_nil).as_h.reject("ignore")),
        )

        harness.provider.resolve_code_action(fix, nil).should be_nil

        File.exists?(path).should be_true
        File.exists?(path.sibling("foo_spec.cr")).should be_false
      end
    end

    it "is left out of the fix all action" do
      with_spec_file do |uri, path|
        harness = ProviderHarness.new
        document = harness.open("puts 1   \n", uri)
        harness.rule_names(uri).should contain("Lint/SpecFilename")

        resolved = harness.resolve(harness.fix_all_action(document))
        resolved.diagnostics.should_not(be_nil).map(&.code).should_not contain("Lint/SpecFilename")
        apply_edits(document, resolved).should eq("puts 1\n")

        File.exists?(path).should be_true
        File.exists?(path.sibling("foo_spec.cr")).should be_false
      end
    end
  end

  describe "ignore action" do
    it "adds a comment above the offending line" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0))
        .find!(&.title.==("Ignore Layout/TrailingWhitespace"))
      resolved = harness.resolve(action)

      resolved.title.should eq("Ignore Layout/TrailingWhitespace")
      resolved.kind.should eq(LSProtocol::CodeActionKind::QuickFix)
      resolved.is_preferred.should be_falsey
      apply_edits(document, resolved).should eq("# ameba:disable Layout/TrailingWhitespace\nfoo\n")
    end

    it "keeps the indentation of the offending line" do
      harness = ProviderHarness.new
      document = harness.document("def a\n  foo\nend\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("def a\n  # ameba:disable Layout/TrailingWhitespace\n  foo\nend\n")
    end

    it "extends a directive on the previous line" do
      harness = ProviderHarness.new
      document = harness.document("  # ameba:disable Lint/DebugCalls\n  foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("  # ameba:disable Lint/DebugCalls, Layout/TrailingWhitespace\n  foo\n")
    end

    it "extends a directive at the end of the offending line" do
      harness = ProviderHarness.new
      document = harness.document("foo # ameba:disable Lint/DebugCalls\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("foo # ameba:disable Lint/DebugCalls, Layout/TrailingWhitespace\n")
    end

    it "extends a directive at the end of the offending line, followed by whitespace" do
      harness = ProviderHarness.new
      document = harness.document("foo # ameba:disable Lint/DebugCalls  \n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("foo # ameba:disable Lint/DebugCalls, Layout/TrailingWhitespace  \n")
    end

    it "doesn't extend a directive above the offending line, followed by another comment" do
      harness = ProviderHarness.new
      document = harness.document("# ameba:disable Lint/DebugCalls # why\nfoo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      # Ameba ignores a directive followed by another comment.
      apply_edits(document, harness.resolve(action))
        .should eq("# ameba:disable Lint/DebugCalls # why\n# ameba:disable Layout/TrailingWhitespace\nfoo\n")
    end

    it "doesn't extend a commented out directive" do
      harness = ProviderHarness.new
      document = harness.document("foo # # ameba:disable Lint/DebugCalls\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("# ameba:disable Layout/TrailingWhitespace\nfoo # # ameba:disable Lint/DebugCalls\n")
    end

    it "doesn't extend a directive on a line above, which isn't a comment one" do
      harness = ProviderHarness.new
      document = harness.document("bar # ameba:disable Lint/DebugCalls\nfoo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("bar # ameba:disable Lint/DebugCalls\n# ameba:disable Layout/TrailingWhitespace\nfoo\n")
    end

    it "extends a directive with its action in uppercase" do
      harness = ProviderHarness.new
      document = harness.document("foo # ameba:DISABLE Lint/DebugCalls\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("foo # ameba:DISABLE Lint/DebugCalls, Layout/TrailingWhitespace\n")
    end

    it "doesn't extend an enabling directive" do
      harness = ProviderHarness.new
      document = harness.document("foo # ameba:enable Lint/DebugCalls\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("# ameba:disable Layout/TrailingWhitespace\nfoo # ameba:enable Lint/DebugCalls\n")
    end

    it "doesn't extend a directive within a string literal" do
      harness = ProviderHarness.new
      document = harness.document(%(puts "# ameba:disable Lint/DebugCalls"\n))
      harness.stub_diagnostics(document.uri, [stub_diagnostic])

      action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq(%(# ameba:disable Layout/TrailingWhitespace\nputs "# ameba:disable Lint/DebugCalls"\n))
    end

    it "ignores an issue reported on the empty line ending the document" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("foo\n# ameba:disable Layout/TrailingWhitespace\n")
    end

    it "returns nil for an issue reported past the end of the document" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 5)])

      action = harness.actions(document, lsp_range(4, 0, 4, 0)).first

      harness.provider.resolve_code_action(action, nil).should be_nil
    end

    {% for encoding in %i[utf8 utf16 utf32] %}
      it "extends a directive at the end of a line with multibyte characters in {{ encoding.id }}" do
        harness = ProviderHarness.new
        document = harness.document(%("ź😀" # ameba:disable Lint/DebugCalls\n), position_encoding: {{ encoding }})
        harness.stub_diagnostics(document.uri, [stub_diagnostic])

        action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

        apply_edits(document, harness.resolve(action))
          .should eq("\"ź😀\" # ameba:disable Lint/DebugCalls, Layout/TrailingWhitespace\n")
      end
    {% end %}

    it "extends a directive on the previous line followed by other text" do
      harness = ProviderHarness.new
      document = harness.document("  # ameba:disable Lint/DebugCalls -- legacy\n  foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("  # ameba:disable Lint/DebugCalls, Layout/TrailingWhitespace -- legacy\n  foo\n")
    end

    it "extends a directive followed by other text in a way ameba actually honours" do
      harness = ProviderHarness.new
      document = harness.open("# ameba:disable Style/VerboseBlock -- legacy\npp 1\n")

      action = harness.actions(document, lsp_range(1, 0, 1, 0))
        .find!(&.title.==("Ignore Lint/DebugCalls"))

      document.update_whole(apply_edits(document, harness.resolve(action)))
      harness.provider.on_save(document)

      harness.rule_names.should_not contain("Lint/DebugCalls")
    end

    it "adds a new directive when the existing one has no rules" do
      harness = ProviderHarness.new
      document = harness.document("# ameba:disable\nfoo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("# ameba:disable\n# ameba:disable Layout/TrailingWhitespace\nfoo\n")
    end

    it "doesn't mistake a regular comment for a directive" do
      harness = ProviderHarness.new
      document = harness.document("# a comment\nfoo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("# a comment\n# ameba:disable Layout/TrailingWhitespace\nfoo\n")
    end

    it "keeps the line endings of the document" do
      harness = ProviderHarness.new
      document = harness.document("bar\r\n  foo\r\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(line: 2)])

      action = harness.actions(document, lsp_range(1, 0, 1, 0)).first

      apply_edits(document, harness.resolve(action))
        .should eq("bar\r\n  # ameba:disable Layout/TrailingWhitespace\r\n  foo\r\n")
    end

    it "doesn't offer to ignore an issue without a location" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic(location: nil)])

      harness.actions(document, lsp_range(0, 0, 0, 0)).should be_empty
    end

    it "returns nil for an issue that can't be ignored, even when asked to" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      diagnostic = stub_diagnostic(rule: Ameba::Rule::Lint::Syntax.new)
      harness.stub_diagnostics(document.uri, [diagnostic])

      action = LSProtocol::CodeAction.new(
        title: "Ignore Lint/Syntax",
        diagnostics: [diagnostic.diagnostic],
        data: JSON::Any.new({
          "uri"     => JSON::Any.new(document.uri.to_s),
          "version" => JSON::Any.new(document.version.to_i64),
          "ignore"  => JSON::Any.new(true),
        } of String => JSON::Any),
      )
      harness.provider.resolve_code_action(action, nil).should be_nil
    end

    it "produces a directive ameba actually honours" do
      harness = ProviderHarness.new
      document = harness.open("pp 1\n")

      action = harness.actions(document, lsp_range(0, 0, 0, 0))
        .find!(&.title.==("Ignore Lint/DebugCalls"))

      document.update_whole(apply_edits(document, harness.resolve(action)))
      harness.provider.on_save(document)

      harness.rule_names.should be_empty
    end

    it "can target the blank lines at the end of a file" do
      harness = ProviderHarness.new
      document = harness.open("puts 1\n\n\n")

      action = harness.actions(document, lsp_range(0, 0, 9, 0))
        .find!(&.title.==("Ignore Layout/TrailingBlankLines"))

      apply_edits(document, harness.resolve(action))
        .should contain("# ameba:disable Layout/TrailingBlankLines\n")
    end
  end

  describe "fix all action" do
    it "corrects every correctable issue, regardless of the requested range" do
      code = "foo bar"
      harness = ProviderHarness.new
      document = harness.document(code)
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(0...3, "FOO")
          nil
        }),
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(4...7, "BAR")
          nil
        }),
      ])

      action = harness.fix_all_action(document)
      action.edit.should be_nil
      action.is_preferred.should be_falsey

      resolved = harness.resolve(action)

      resolved.title.should eq(action.title)
      resolved.kind.should eq(LSProtocol::CodeActionKind::SourceFixAll)
      resolved.diagnostics.should_not(be_nil).size.should eq(2)
      apply_edits(document, resolved).should eq("FOO BAR")
    end

    it "corrects real issues" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1   \nbar = 2  \nputs foo, bar\n")

      apply_edits(document, harness.resolve(harness.fix_all_action(document)))
        .should eq("foo = 1\nbar = 2\nputs foo, bar\n")
    end

    it "is listed after the actions of individual issues" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1   \nbar = 2  \nputs foo, bar\n")

      harness.actions(document, lsp_range(0, 0, 9, 0)).last.kind
        .should eq(LSProtocol::CodeActionKind::SourceFixAll)
    end

    it "serializes with the source.fixAll kind" do
      harness = ProviderHarness.new
      document = harness.open("foo = 1   \nbar = 2  \nputs foo, bar\n")

      JSON.parse(harness.fix_all_action(document).to_json)["kind"].should eq("source.fixAll")
    end

    it "is offered after an unsaved edit, when the issues to fix are the ones of the rules disabled on change" do
      harness = ProviderHarness.new
      document = harness.open("puts 1\n")
      document.update_whole("puts 1 \n")
      harness.provider.on_change(document)

      harness.rule_names.should be_empty
      harness.actions(document).map(&.kind)
        .should contain(LSProtocol::CodeActionKind::SourceFixAll)
    end

    it "fixes the issues of the rules disabled on change, after an unsaved edit" do
      harness = ProviderHarness.new
      document = harness.open("puts 1\n")
      document.update_whole("pp 1 \n\n")
      harness.provider.on_change(document)

      resolved = harness.resolve(harness.fix_all_action(document))

      # `Lint/Formatting` replaces the whole document, fixing the rest at once.
      resolved.diagnostics.should_not(be_nil).map(&.code)
        .should eq(["Lint/Formatting"])
      apply_edits(document, resolved).should eq("pp 1\n")
    end

    it "isn't offered after a save, when nothing can be corrected" do
      harness = ProviderHarness.new
      document = harness.open("puts 1\n")
      document.update_whole("puts 1 \n")
      harness.provider.on_change(document)
      document.update_whole("puts 2\n")
      harness.provider.on_save(document)

      harness.actions(document).map(&.kind)
        .should_not contain(LSProtocol::CodeActionKind::SourceFixAll)
    end

    it "isn't offered when nothing can be corrected" do
      harness = ProviderHarness.new
      document = harness.document("foo\n")
      harness.stub_diagnostics(document.uri, [stub_diagnostic, stub_diagnostic])

      harness.actions(document).should be_empty
    end

    it "is offered for a single correctable issue" do
      code = "foo\n"
      harness = ProviderHarness.new
      document = harness.document(code)
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(0...3, "FOO")
          nil
        }),
        stub_diagnostic(code),
      ])

      resolved = harness.resolve(harness.fix_all_action(document))
      resolved.diagnostics.should_not(be_nil).size.should eq(1)
      apply_edits(document, resolved).should eq("FOO\n")
    end

    it "leaves out issues that can't be corrected" do
      code = "foo bar\n"
      harness = ProviderHarness.new
      document = harness.document(code)
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(0...3, "FOO")
          nil
        }),
        stub_diagnostic(code),
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(4...7, "BAR")
          nil
        }),
      ])

      resolved = harness.resolve(harness.fix_all_action(document))
      resolved.diagnostics.should_not(be_nil).size.should eq(2)
      apply_edits(document, resolved).should eq("FOO BAR\n")
    end

    it "leaves out corrections conflicting with the ones applied before them" do
      code = "foo bar\n"
      harness = ProviderHarness.new
      document = harness.document(code)
      first = stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
        corrector.replace(0...7, "baz")
        nil
      })
      harness.stub_diagnostics(document.uri, [
        first,
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.replace(4...7, "BAR")
          nil
        }),
      ])

      resolved = harness.resolve(harness.fix_all_action(document))
      resolved.diagnostics.should eq([first.diagnostic])
      apply_edits(document, resolved).should eq("baz\n")
    end

    it "preserves the order of nested wraps ending at the same position" do
      code = "foo bar"
      harness = ProviderHarness.new
      document = harness.document(code)
      harness.stub_diagnostics(document.uri, [
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.wrap(0...7, "(", ")")
          nil
        }),
        stub_diagnostic(code, correction: ->(corrector : Ameba::Source::Corrector) {
          corrector.wrap(4...7, "[", "]")
          nil
        }),
      ])

      apply_edits(document, harness.resolve(harness.fix_all_action(document)))
        .should eq("(foo [bar])")
    end

    # Documents current behaviour: `Lint/Formatting` replaces the whole file,
    # which swallows any other correction made in the same pass.
    it "leaves corrections swallowed by a whole file replacement for the next pass" do
      harness = ProviderHarness.new
      document = harness.open("unless a\nb\nelse\nc\nend\n")
      harness.rule_names.should contain("Lint/Formatting")
      harness.rule_names.should contain("Style/UnlessElse")

      corrected = apply_edits(document, harness.resolve(harness.fix_all_action(document)))
      corrected.should eq("unless a\n  b\nelse\n  c\nend\n")

      document.update_whole(corrected)
      harness.provider.on_save(document)
      harness.rule_names.should eq(["Style/UnlessElse"])
    end
  end

  # `LSProtocol::CodeActionKind#to_s` only maps some of the kinds to their LSP
  # names, so this currently serializes as "QuickFix".
  pending "serializes quick fixes with the quickfix kind" do
    harness = ProviderHarness.new
    document = harness.document("foo\n")
    harness.stub_diagnostics(document.uri, [stub_diagnostic])

    action = harness.actions(document, lsp_range(0, 0, 0, 0)).first

    JSON.parse(action.to_json)["kind"].should eq("quickfix")
  end
end
