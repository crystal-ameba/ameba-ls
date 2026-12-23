require "../../spec_helper"

describe AmebaLS::MultilineLiterals do
  describe ".lines_in" do
    it "finds lines of a heredoc" do
      AmebaLS::MultilineLiterals.lines_in("x = <<-TXT\n  a\n  TXT\nputs x\n")
        .starting.should eq(Set{2, 3})
    end

    it "finds lines of a heredoc opened along with other code" do
      AmebaLS::MultilineLiterals.lines_in("foo(<<-A, 1) # c\n  a\n  A\nputs 2\n")
        .starting.should eq(Set{2, 3})
    end

    it "finds lines of every heredoc opened on the same line" do
      AmebaLS::MultilineLiterals.lines_in("foo(<<-A, <<-B)\n  a\n  A\n  b\n  B\nputs 2\n")
        .starting.should eq(Set{2, 3, 4, 5})
    end

    it "finds lines of a string" do
      AmebaLS::MultilineLiterals.lines_in(%(x = "a\n  b"\nputs x\n))
        .starting.should eq(Set{2})
    end

    it "skips the lines of the code interpolated within a string" do
      AmebaLS::MultilineLiterals.lines_in(%(puts "a\n\#{\n  pp 1,\n    2\n} b\n c"\n))
        .starting.should eq(Set{2, 6})
    end

    it "skips the lines of the code interpolated within a heredoc" do
      AmebaLS::MultilineLiterals.lines_in("x = <<-TXT\n  a\n  \#{\n    pp 1\n  }\n  TXT\n")
        .starting.should eq(Set{2, 3, 6})
    end

    it "finds the line an interpolated expression starts at after the literal" do
      AmebaLS::MultilineLiterals.lines_in(%(puts "a\nb \#{pp 1}"\n))
        .starting.should eq(Set{2})
    end

    it "finds the lines of a literal nested within the interpolated code" do
      AmebaLS::MultilineLiterals.lines_in(%(puts "\#{\n  foo("a\n  b")\n}"\n))
        .starting.should eq(Set{3})
    end

    it "finds lines of a percent array" do
      AmebaLS::MultilineLiterals.lines_in("x = %w[\n  a\n  b\n]\ny = %i[\n  a\n]\n")
        .starting.should eq(Set{2, 3, 4, 6, 7})
    end

    it "finds lines of a regex" do
      AmebaLS::MultilineLiterals.lines_in("x = /a\n  b/\n")
        .starting.should eq(Set{2})
    end

    it "skips the lines of the code interpolated within a regex" do
      AmebaLS::MultilineLiterals.lines_in("x = /a\n\#{\n  foo\n}\nb/\n")
        .starting.should eq(Set{2, 5})
    end

    it "skips comments and strings within the interpolated code" do
      AmebaLS::MultilineLiterals.lines_in(%(x = "\#{\n  # foo\n  "a"\n}"\n))
        .starting.should be_empty
    end

    it "finds lines of a command" do
      AmebaLS::MultilineLiterals.lines_in("x = `a\n  b`\n")
        .starting.should eq(Set{2})
    end

    it "finds lines of a string continued after a backslash" do
      AmebaLS::MultilineLiterals.lines_in(%(x = "a" \\\n  "b"\nputs x\n))
        .starting.should eq(Set{2})
    end

    it "finds lines of the code continued after a backslash" do
      AmebaLS::MultilineLiterals.lines_in("foo \\\n  1\nputs x\n")
        .starting.should eq(Set{2})
    end

    it "finds every line of the code continued after consecutive backslashes" do
      AmebaLS::MultilineLiterals.lines_in("foo \\\n  \\\n  1\nputs x\n")
        .starting.should eq(Set{2, 3})
    end

    {
      "a named tuple key"          => %(x = {"a\n b": 1}\n),
      "a named argument"           => %(foo("a\n b": 1)\n),
      "an external parameter name" => %(def foo("a\n b" x)\nend\n),
      "a required path"            => %(require "a\n b"\n),
      "an asm text"                => %(asm("a\n b")\n),
    }.each do |name, code|
      it "finds lines of a string being #{name}" do
        AmebaLS::MultilineLiterals.lines_in(code).starting.should eq(Set{2})
      end
    end

    it "finds lines of a string being a lib function name" do
      AmebaLS::MultilineLiterals.lines_in(%(lib A\n  fun a = "a\n b"\nend\n))
        .starting.should eq(Set{3})
    end

    it "finds lines of a quoted symbol, and of the literals following it" do
      AmebaLS::MultilineLiterals.lines_in(%(x = :"a\nb"\ny = "a\nb"\n)).starting
        .should eq(Set{2, 4})
    end

    it "finds lines ending within a literal" do
      AmebaLS::MultilineLiterals.lines_in(%(x = "a\nb\nc"\n)).ending
        .should eq(Set{1, 2})
    end

    it "skips the line a heredoc is opened at when finding the ones ending within a literal" do
      AmebaLS::MultilineLiterals.lines_in("x = <<-TXT\n  a\n  TXT\nputs x\n").ending
        .should eq(Set{2})
    end

    it "handles multibyte characters and CRLF line breaks" do
      AmebaLS::MultilineLiterals.lines_in(%(ł = 1\r\nx = "ąę\r\nb"\r\n)).starting
        .should eq(Set{3})
    end

    it "skips arrays, which allow for comments" do
      AmebaLS::MultilineLiterals.lines_in("x = [\n  1,\n  2,\n]\n")
        .starting.should be_empty
    end

    it "doesn't fail on invalid code" do
      AmebaLS::MultilineLiterals.lines_in("x = (\n").starting.should be_empty
    end

    it "doesn't fail on invalid UTF-8" do
      AmebaLS::MultilineLiterals.lines_in(%(x = "\xFF\n"\n)).starting.should be_empty
    end
  end
end
