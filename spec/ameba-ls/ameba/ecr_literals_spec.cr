require "../../spec_helper"

describe AmebaLS::ECRLiterals do
  describe ".lines_in" do
    it "finds lines of the text" do
      AmebaLS::ECRLiterals.lines_in("<p>\n  foo\n</p>\n")
        .starting.should eq(Set{1, 2, 3, 4})
    end

    it "finds lines starting with a tag" do
      AmebaLS::ECRLiterals.lines_in("<%= foo %>\n<%- bar -%>\n")
        .starting.should eq(Set{1, 2, 3})
    end

    it "skips the lines of the code within a tag" do
      AmebaLS::ECRLiterals.lines_in("<p>\n<%\n  foo\n  bar\n%>\n</p>")
        .starting.should eq(Set{1, 2, 6})
    end

    it "skips the lines of the code within an output tag" do
      AmebaLS::ECRLiterals.lines_in("<%=\n  foo\n%> a\nb")
        .starting.should eq(Set{1, 4})
    end

    it "finds lines of an escaped tag" do
      AmebaLS::ECRLiterals.lines_in("a\n<%% foo\n  bar %>\nb")
        .starting.should eq(Set{1, 2, 3, 4})
    end

    it "finds lines of a literal within a tag" do
      AmebaLS::ECRLiterals.lines_in(%(<p>\n<%\n  foo\n  x = "a\n  b"\n  bar\n%>\n</p>))
        .starting.should eq(Set{1, 2, 5, 8})
    end

    it "finds lines of a literal within a block spanning many tags" do
      AmebaLS::ECRLiterals.lines_in(%(<% 3.times do %>\n  <%=\n    "a\n    b"\n  %>\n<% end %>\n))
        .starting.should eq(Set{1, 2, 4, 6, 7})
    end

    it "finds lines ending within the text, or a literal within a tag" do
      AmebaLS::ECRLiterals.lines_in(%(a\n<%\n  x = "a\n  b"\n%> b\nc)).ending
        .should eq(Set{1, 3, 5, 6})
    end

    it "doesn't fail on an unterminated tag" do
      AmebaLS::ECRLiterals.lines_in("a\n<%= foo\n").starting.should be_empty
    end

    it "finds lines of the text even if the code within the tags is invalid" do
      AmebaLS::ECRLiterals.lines_in("a\n<% ( %>").starting.should eq(Set{1, 2})
    end
  end
end
