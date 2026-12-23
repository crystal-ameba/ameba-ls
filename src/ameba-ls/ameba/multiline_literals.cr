# Finds the lines starting within multi-line string-like literals (including heredocs),
# where a comment would become a part of the literal's value.
#
# Records the lines the parser itself lexes as a part of a literal, since AST lacks the
# locations of some of them (e.g. the literal parts of an interpolated string), while
# `Ameba::Tokenizer` doesn't lex heredocs the way the parser does.
#
# NOTE: Literals within the bodies of macros aren't found, as these are lexed as plain
#       text, nor are the quoted symbols, whose line breaks the lexer doesn't count.
class AmebaLS::MultilineLiterals < Crystal::Parser
  # Returns (1-based) numbers of such lines, or none if the *code* is invalid.
  def self.lines_in(code : String) : Set(Int32)
    parser = new(code)
    parser.parse
    parser.literal_lines
  rescue Crystal::SyntaxException | InvalidByteSequenceError
    Set(Int32).new
  end

  getter literal_lines = Set(Int32).new

  # Lexes the next part of a literal, other than the code interpolated within `#{}`.
  def next_string_token(delimiter_state)
    first_line = @line_number + 1

    super.tap do
      (first_line..@line_number).each { |line_number| literal_lines << line_number }
    end
  end

  # The line break before the first line of a heredoc isn't a part of it.
  def consume_heredoc(delimiter_state, node)
    literal_lines << @line_number
    super
  end

  # A string might be continued on the next line after a `\`, which can't be
  # followed by a comment.
  def consume_delimiter(pieces, delimiter_state)
    super.tap do
      literal_lines << @line_number if @token.passed_backslash_newline
    end
  end
end
