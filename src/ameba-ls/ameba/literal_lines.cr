# The (1-based) numbers of the lines starting and ending within literals, i.e. the ones
# a comment can be placed neither above, nor at the end of, respectively.
#
# These are kept separately, since the line a heredoc is opened at doesn't end within it.
struct AmebaLS::LiteralLines
  getter starting = Set(Int32).new
  getter ending = Set(Int32).new

  # Adds a line break placed within a literal, ending the line of the given number.
  def add_line_break(line_number : Int32) : Nil
    ending << line_number
    starting << line_number + 1
  end
end
