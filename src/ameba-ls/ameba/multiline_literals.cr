# Finds the lines starting and ending within multi-line string-like literals (including
# heredocs), where a comment would become a part of the literal's value, along with the
# ones continued with a `\`, which allow for no comment in between either.
#
# Records the line breaks the parser itself lexes as a part of a literal, since AST lacks
# the locations of some of them (e.g. the literal parts of an interpolated string), while
# `Ameba::Tokenizer` doesn't lex heredocs the way the parser does.
#
# The lines are told by the offsets within the code, as the lexer of Crystal v1.22 and below
# doesn't count the line breaks within quoted symbols, so its line numbers are off from there on.
#
# NOTE: Literals within the bodies of macros aren't found, as these are lexed as plain text.
class AmebaLS::MultilineLiterals < Crystal::Parser
  # Returns the lines found in the *code*, or none if it's invalid.
  def self.lines_in(code : String) : LiteralLines
    parser = new(code)
    parser.parse
    parser.literal_lines
  rescue Crystal::SyntaxException | InvalidByteSequenceError
    LiteralLines.new
  end

  getter literal_lines = LiteralLines.new

  # Byte offsets of the line breaks.
  private getter line_breaks : Array(Int32) do
    offsets = [] of Int32
    string.each_byte.with_index do |byte, offset|
      offsets << offset if byte === '\n'
    end
    offsets
  end

  # Lexes the next part of a literal, other than the code interpolated within `#{}`.
  def next_string_token(delimiter_state)
    start_pos = current_pos
    super.tap { add_line_breaks_since(start_pos) }
  end

  # Lexes the next token of the code, i.e. anything outside of the literals,
  # except for the quoted symbols, which are lexed at once.
  def next_token
    start_pos = current_pos
    super.tap do
      if @token.type.symbol? || @token.passed_backslash_newline
        add_line_breaks_since(start_pos)
      end
    end
  end

  # The line break before the first line of a heredoc isn't a part of it.
  def consume_heredoc(delimiter_state, node)
    literal_lines.starting << line_breaks_before(current_pos) + 1
    super
  end

  private def add_line_breaks_since(start_pos : Int32) : Nil
    (line_breaks_before(start_pos)...line_breaks_before(current_pos)).each do |index|
      literal_lines.add_line_break(index + 1)
    end
  end

  private def line_breaks_before(pos : Int32) : Int32
    line_breaks.bsearch_index { |offset| offset >= pos } || line_breaks.size
  end
end
