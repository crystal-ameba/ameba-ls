class URI
  # Returns the normalized path of a `file` URI, or `nil` for other schemes,
  # which (like `untitled:` or `git:`) have no meaningful path on disk.
  def file_path? : Path?
    Path[URI.decode(path)].normalize if scheme == "file"
  end
end
