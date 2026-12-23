require "ecr/processor"

# Finds the lines of ECR templates where a comment would become a part of the rendered
# text, or of the value of a literal, i.e. anywhere but within the code of a tag.
module AmebaLS::ECRLiterals
  extend self

  # Returns (1-based) numbers of such lines, or none if the *code* is invalid.
  def lines_in(code : String) : Set(Int32)
    # The generated code keeps the locations of the tags, so the line numbers match.
    text_lines_in(code) + MultilineLiterals.lines_in(ECR.process_string(code, "ecr"))
  rescue ECR::Lexer::SyntaxException
    Set(Int32).new
  end

  # Returns the numbers of the lines starting outside of the tags.
  private def text_lines_in(code : String) : Set(Int32)
    lines = Set{1}
    lexer = ECR::Lexer.new(code)

    until (token = lexer.next_token).type.eof?
      next unless token.type.string?

      token.value.count('\n').times do |index|
        lines << token.line_number + index + 1
      end
    end
    lines
  end
end
