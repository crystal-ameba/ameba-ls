# Finds the lines placed within multi-line string-like literals (including heredocs),
# where a comment would become a part of the literal's value.
#
# Uses AST instead of `Ameba::Tokenizer`, which doesn't lex heredocs the way the parser does.
class AmebaLS::MultilineLiterals < Crystal::Visitor
  # Returns (1-based) numbers of such lines, excluding the line each literal starts at.
  def self.lines_in(code : String) : Set(Int32)
    source = Ameba::Source.new(code)
    visitor = new(source)
    source.ast.accept(visitor)
    visitor.lines
  rescue Crystal::SyntaxException
    Set(Int32).new
  end

  getter lines = Set(Int32).new

  def initialize(@source : Ameba::Source)
  end

  def visit(node : Crystal::StringLiteral | Crystal::RegexLiteral | Crystal::SymbolLiteral)
    add_lines(node)
    true
  end

  # The lines of the code interpolated within `#{}` allow for comments, unlike the rest.
  def visit(node : Crystal::StringInterpolation)
    code_lines = interpolated_lines(node)
    add_lines(node) { |line_number| !line_number.in?(code_lines) }
    true
  end

  def visit(node : Crystal::ArrayLiteral)
    add_lines(node) if percent_literal?(node)
    true
  end

  def visit(node : Crystal::ASTNode)
    true
  end

  # `%w[]` and `%i[]`, as opposed to `[]`, which allows for comments between its elements.
  private def percent_literal?(node)
    return false unless (location = node.location)

    @source.lines[location.line_number - 1]?
      .try(&.[location.column_number - 1]?) == '%'
  end

  # Returns the numbers of the lines starting within the code interpolated in *node*.
  #
  # The literal parts of *node* have no location, so the lines are told apart by the
  # interpolated expressions: the ones they span, other than the one each starts at,
  # unless it's preceded by nothing but whitespace, which means its `#{` comes before.
  # The literal parts include the literals interpolated as such, folded in by the parser.
  private def interpolated_lines(node : Crystal::StringInterpolation) : Set(Int32)
    node.expressions.each_with_object(Set(Int32).new) do |expression, code_lines|
      next unless (location = expression.location) && (end_location = expression.end_location)

      first_line = location.line_number
      first_line += 1 unless line_start?(location)

      (first_line..end_location.line_number).each do |line_number|
        code_lines << line_number
      end
    end
  end

  # Returns `true` if nothing but whitespace precedes *location* within its line.
  private def line_start?(location : Crystal::Location) : Bool
    return false unless (line = @source.lines[location.line_number - 1]?)

    line[0, location.column_number - 1].blank?
  end

  private def add_lines(node, & : Int32 -> Bool)
    return unless (location = node.location) && (end_location = node.end_location)

    ((location.line_number + 1)..end_location.line_number).each do |line_number|
      lines << line_number if yield line_number
    end
  end

  private def add_lines(node)
    add_lines(node) { true }
  end
end
