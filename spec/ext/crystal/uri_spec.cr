require "../../spec_helper"

describe URI do
  describe "#file_path?" do
    it "returns the decoded path of a file URI" do
      URI.parse("file:///some%20dir/subject.cr").file_path?
        .should eq(Path["/some dir/subject.cr"])
    end

    it "normalizes the path" do
      URI.parse("file:///some//dir/./other/../subject.cr").file_path?
        .should eq(Path["/some/dir/subject.cr"])
    end

    it "returns nil for other schemes" do
      URI.parse("untitled:Untitled-1").file_path?.should be_nil
    end
  end
end
