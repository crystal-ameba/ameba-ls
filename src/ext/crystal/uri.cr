class URI
  # Returns the normalized path of a `file` URI, or `nil` for other schemes,
  # which (like `untitled:` or `git:`) have no meaningful path on disk.
  #
  # On Windows, the path of a drive (`file:///c%3A/dir`) loses its leading slash,
  # with the drive letter in uppercase, the way `Path.home` and `Dir.current`
  # spell it, while the host of a UNC path (`file://server/share`), other than
  # `localhost`, becomes its part.
  def file_path?(*, windows : Bool = {{ flag?(:windows) }}) : Path?
    return unless scheme == "file"

    path = URI.decode(self.path)

    return Path.posix(path).normalize unless windows

    path =
      case
      when (host = self.host.presence) && host != "localhost"
        "//#{host}#{path}"
      when path.matches?(%r{\A/[a-zA-Z]:})
        path[1].upcase + path[2..]
      else
        path
      end

    Path.windows(path).normalize
  end
end

struct Path
  # Returns a `file` URI of this absolute path, the way LSP clients form them:
  # with forward slashes, percent-encoded, and with the host of a Windows UNC path.
  #
  # Unlike `#to_uri`, which leaves the path as is.
  def to_file_uri : URI
    raise Error.new("Cannot create a URI from relative path") unless absolute?

    path = to_posix.to_s
    host = ""

    if windows?
      if path.starts_with?("//")
        host, _, path = path.lchop("//").partition('/')
      end
      path = "/#{path.lchop('/')}"
    end

    URI.new(scheme: "file", host: host, path: URI.encode_path(path))
  end
end
