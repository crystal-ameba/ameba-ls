require "../../spec_helper"

describe URI do
  describe "#file_path?" do
    it "returns the decoded path of a file URI" do
      URI.parse("file:///some%20dir/subject.cr").file_path?(windows: false)
        .should eq(Path.posix("/some dir/subject.cr"))
    end

    it "normalizes the path" do
      URI.parse("file:///some//dir/./other/../subject.cr").file_path?(windows: false)
        .should eq(Path.posix("/some/dir/subject.cr"))
    end

    it "returns nil for other schemes" do
      URI.parse("untitled:Untitled-1").file_path?.should be_nil
    end

    it "returns the native path by default" do
      # Normalizing uses the native separators, which `Path#to_native` keeps as they are.
      URI.parse("file:///some/dir/subject.cr").file_path?
        .should eq(Path["/some/dir/subject.cr"].normalize)
    end

    context "on Windows" do
      it "drops the slash preceding a drive, spelling it in uppercase" do
        URI.parse("file:///c%3A/some%20dir/subject.cr").file_path?(windows: true)
          .should eq(Path.windows("C:\\some dir\\subject.cr"))
      end

      it "treats the localhost as no host" do
        URI.parse("file://localhost/C:/subject.cr").file_path?(windows: true)
          .should eq(Path.windows("C:\\subject.cr"))
      end

      it "keeps the host of a UNC path" do
        URI.parse("file://server/share/subject.cr").file_path?(windows: true)
          .should eq(Path.windows("\\\\server\\share\\subject.cr"))
      end

      it "normalizes the path" do
        URI.parse("file:///C:/some//dir/./other/../subject.cr").file_path?(windows: true)
          .should eq(Path.windows("C:\\some\\dir\\subject.cr"))
      end
    end
  end
end

describe Path do
  describe "#to_file_uri" do
    it "percent-encodes the path" do
      Path.posix("/some dir/#1.cr").to_file_uri.to_s
        .should eq("file:///some%20dir/%231.cr")
    end

    it "forms the URI of a Windows drive path" do
      Path.windows("C:\\some dir\\subject.cr").to_file_uri.to_s
        .should eq("file:///C%3A/some%20dir/subject.cr")
    end

    it "forms the URI of a Windows UNC path" do
      Path.windows("\\\\server\\share\\subject.cr").to_file_uri.to_s
        .should eq("file://server/share/subject.cr")
    end

    it "round-trips with `URI#file_path?`" do
      {
        Path.posix("/some dir/#1.cr")                 => false,
        Path.windows("C:\\some dir\\#1.cr")           => true,
        Path.windows("\\\\server\\share\\subject.cr") => true,
      }.each do |path, windows|
        path.to_file_uri.file_path?(windows: windows).should eq(path)
      end
    end

    it "raises for a relative path" do
      expect_raises(Path::Error) { Path.posix("some/dir").to_file_uri }
    end
  end
end
