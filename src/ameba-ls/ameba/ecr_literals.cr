require "ecr/lexer"

# Finds the lines of ECR templates starting and ending where a comment would become
# a part of the rendered text, or of the value of a literal, i.e. anywhere but within
# the code of a tag.
module AmebaLS::ECRLiterals
  extend self

  # Returns the lines found in the *code*, or none if it's invalid.
  def lines_in(code : String) : LiteralLines
    lines = LiteralLines.new
    # A template both starts and ends outside of the tags.
    lines.starting << 1
    lines.ending << code.count('\n') + 1

    # The code of all the tags, along with the numbers its lines have in the template.
    tags_code = String::Builder.new
    tags_line_numbers = [] of Int32

    lexer = ECR::Lexer.new(code)

    until (token = lexer.next_token).type.eof?
      last_line = token.line_number + token.value.count('\n')

      if token.type.string?
        (token.line_number...last_line).each { |line| lines.add_line_break(line) }
      else
        tags_code << token.value << '\n'
        tags_line_numbers.concat(token.line_number..last_line)
      end
    end

    literal_lines = MultilineLiterals.lines_in(tags_code.to_s)
    literal_lines.starting.each { |line| lines.starting << tags_line_numbers[line - 1] }
    literal_lines.ending.each { |line| lines.ending << tags_line_numbers[line - 1] }
    lines
  rescue ECR::Lexer::SyntaxException
    LiteralLines.new
  end
end
