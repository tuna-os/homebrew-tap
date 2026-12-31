# frozen_string_literal: true

# Usage: ruby check-version.rb FILE
#
# A url may interpolate version, so its value decides what gets downloaded.
# This is a lint against unsafe version values, not a sandbox for arbitrary
# Ruby: code that builds a name or code at run time can get past it, and code
# review is the control for that.
# Ruby can set or change version from too many places to list, so it is the
# other way round: a "version" the lexer finds outside comments fails unless
# the syntax tree shows it in one of the forms allowed below. The names those
# forms rely on may not be redefined.
# Prints one line per failure, then a completion marker that validate-tap.sh
# requires.

require "ripper"

class VersionUses
  WORD = /(?<![A-Za-z0-9_])version(?![A-Za-z0-9_])/.freeze
  SAFE_CHARS = /\A[A-Za-z0-9._+,~-]+\z/.freeze
  # Methods an interpolation may read through: none can add a slash or a dot.
  ACCESSORS = %w[
    major_minor_patch major_minor major minor patch before_comma after_comma
    csv first last second third to_s no_dots
  ].freeze
  # A read spelled out in a string that does not interpolate, such as '...'.
  READ_TEXT = /\#\{version(\.(#{ACCESSORS.join("|")}))*\}/.freeze
  # A Go linker flag at the end of a string, waiting for an interpolated version.
  # "self" is kept out: evaluated as Ruby, the flag would set this version.
  LDFLAG = %r{-X github\.com/tuna-os/(?:(?!self)[A-Za-z0-9_./-])+\.version=v?\z}.freeze
  # The end of a command that asks an installed tool for its version.
  VERSION_COMMAND = %r{\A[^"'\\\#{}]*[ /-]version\z}.freeze
  # Homebrew's own blocks, which drop whatever their last statement returns.
  BLOCKS = %w[
    cask on_macos on_linux on_arm on_intel on_system on_golden_gate on_tahoe
    on_sequoia on_sonoma on_ventura on_monterey on_big_sur on_catalina
    on_mojave on_high_sierra on_sierra on_el_capitan
  ].freeze
  # What the checks take on trust, by name.
  TRUSTED = (BLOCKS + ACCESSORS + %w[assert_match shell_output]).freeze
  # A definition of a trusted name written inside a string, for eval.
  DEFINITION = /(?<![A-Za-z0-9_])(?:def|alias)\s+(?:self\.)?(#{TRUSTED.join("|")})(?![A-Za-z0-9_])/.freeze
  ESCAPE = /\\((?:c|C-|M-)(?:\\(?:c|C-|M-))*\\?.|u\{[\h\s]*\}|u\h{4}|x\h{1,2}|[0-7]{1,3}|\r?\n|.)/m.freeze

  def initialize(path)
    @path = path
    @source = File.read(path, encoding: "UTF-8")
    # [line, column] of each token that may hold the word.
    @allowed = {}
    # Lines where the word is split between the pieces of one string.
    @split = []
    # [line, name] of each new meaning given to a trusted name.
    @redefined = []
  end

  def failures
    tree = Ripper.sexp(@source)
    return ["#{@path}: Ruby syntax error, cannot check how version is used"] if tree.nil?

    statements(tree[1])
    expressions(tree)
    report
  end

  private

  def report
    lines = @source.lines
    versions = (refused + @split).uniq.sort.map do |line|
      "#{@path}:#{line}: version must be a plain literal of [A-Za-z0-9._+,~-] without two dots in a row, " \
        "as a statement of its own, and otherwise only read: #{lines[line - 1].chomp}"
    end
    versions + @redefined.uniq.map do |line, name|
      "#{@path}:#{line}: #{name} must not be redefined or named as a whole string or symbol, " \
        "the version check relies on it: #{lines[line - 1].chomp}"
    end
  end

  def refused
    Ripper.lex(@source).filter_map do |position, event, text|
      next if %i[on_comment on_embdoc_beg on_embdoc on_embdoc_end].include?(event)

      text = event == :on_tstring_content ? decode(text) : text.scrub
      position[0] if text.match?(WORD) && !@allowed[position]
    end
  end

  # What the text of a literal means once its escapes are read. Every literal is
  # read as double-quoted, which can only refuse more. A character that cannot
  # be part of the word becomes a space.
  def decode(text)
    text.scrub.gsub(ESCAPE) do
      escape = Regexp.last_match(1)
      case escape
      when /\A(c|C-|M-)./m then " "
      when /\Au\{(.*)\}/m then Regexp.last_match(1).split.map { |code| character(code.hex) }.join
      when /\A[ux](\h+)/ then character(Regexp.last_match(1).hex)
      when /\A[0-7]/ then character(escape.oct)
      when /\A\r?\n/ then ""
      when /\A[abefnrstv]/ then " "
      else escape
      end
    end
  end

  def character(code)
    code < 128 ? code.chr : " "
  end

  def allow(token)
    @allowed[token[2]] = true
  end

  # Statements whose value nothing takes: the file, a class, a cask or on_*
  # block, and the branches of an if. Only here may version be set, because
  # the value handed back is the stored string, open to change in place.
  def statements(list)
    list.each do |node|
      case node[0]
      when :class then statements(node[3][1])
      when :method_add_block then block(node[1], node[2])
      when :if, :unless, :elsif then branches(node)
      when :if_mod, :unless_mod then statements([node[2]])
      else setter(node)
      end
    end
  end

  def block(call, body)
    name, = command(call)
    return unless BLOCKS.include?(name)

    inner = body[2]
    statements(inner[0] == :bodystmt ? inner[1] : inner)
  end

  def branches(node)
    return statements(node[1]) if node[0] == :else

    statements(node[2])
    branches(node[3]) if node[3]
  end

  # The name and arguments of a call without a receiver.
  def command(node)
    ident, args =
      case node[0]
      when :command then [node[1], node[2]]
      when :method_add_arg then [node[1][0] == :fcall && node[1][1], node[2]]
      end
    return unless ident

    args = args[1] if args && args[0] == :arg_paren
    return [ident[1], [], ident] unless args && args[0] == :args_add_block && args[2] == false

    [ident[1], args[1], ident]
  end

  def setter(node)
    name, args, ident = command(node)
    return unless name == "version" && args.length == 1

    allow(ident) if latest?(args[0]) || safe_value?(literal(args[0]))
  end

  def latest?(node)
    node[0] == :symbol_literal && node[1][0] == :symbol && node[1][1][1] == "latest"
  end

  # No ".." anywhere, and no part that is a lone dot: an accessor, or the
  # whole value, could put it between two slashes of a url.
  def safe_value?(value)
    !value.nil? && value.match?(SAFE_CHARS) && !value.include?("..") &&
      value.split(",").none? { |part| part == "." } && value.count(",") < value.length
  end

  # The text of a string literal with nothing interpolated; otherwise nil.
  def literal(node)
    return unless node[0] == :string_literal

    parts = node[1].drop(1)
    parts[0][1] if parts.length == 1 && parts[0][0] == :@tstring_content
  end

  # Forms allowed wherever they stand.
  def expressions(node)
    return unless node.is_a?(Array)

    case node[0]
    when :string_content then ldflag(node.drop(1))
    when :string_embexpr then node[1].each { |expression| read(expression) }
    when :@tstring_content then content(node)
    when :command, :method_add_arg then call(node)
    when :def then define(node[1])
    when :defs then define(node[3])
    when :alias then define(node[1][1])
    when :symbol_literal then define(node[1][0] == :symbol ? node[1][1] : node[1])
    when :string_concat then joined(pieces(node))
    end
    joined(node) if node.any? { |child| content?(child) }
    # &:to_s calls the method, it does not define one.
    return expressions(node[1]) if node[0] == :args_add_block && symbol?(node[2])

    node.each { |child| expressions(child) }
  end

  def content?(node)
    node.is_a?(Array) && node[0] == :@tstring_content
  end

  def symbol?(node)
    node.is_a?(Array) && node[0] == :symbol_literal
  end

  def content(node)
    text = decode(node[1])
    allow(node) unless text.gsub(READ_TEXT, "").match?(WORD)
    # A whole string that names a trusted method can be used to define it.
    define([:@tstring_content, text, node[2]])
    text.scan(DEFINITION) { |name,| @redefined << [node[2][0], name] }
  end

  def define(token)
    name = token[1].to_s.chomp("=")
    @redefined << [token[2][0], name] if TRUSTED.include?(name)
  end

  # The string tokens under a node, with nil where code is interpolated.
  def pieces(node)
    return [] unless node.is_a?(Array)
    return [node] if content?(node)
    return [nil] if node[0] == :string_embexpr

    node.flat_map { |child| pieces(child) }
  end

  # Adjacent literals and continued lines make one string out of several tokens.
  def joined(nodes)
    nodes.chunk { |node| content?(node) }.each do |text, run|
      next unless text && decode(run.map { |node| node[1] }.join).match?(WORD)

      @split << run.first[2][0] if run.none? { |node| decode(node[1]).match?(WORD) }
    end
  end

  # An ldflags string whose version comes from the interpolation that follows.
  def ldflag(parts)
    parts.each_cons(2) do |text, code|
      next unless content?(text) && code[0] == :string_embexpr && code[1].length == 1
      next unless version_read?(code[1][0]) && text[1].match?(LDFLAG)

      allow(text) unless decode(text[1].sub(LDFLAG, "")).match?(WORD)
    end
  end

  # version, or a chain of accessors on it, inside an interpolation.
  def read(node)
    node = receiver(node)
    allow(node[1]) if version_read?(node)
  end

  def receiver(node)
    node = node[1] while node[0] == :call && ACCESSORS.include?(node[3][1])
    node
  end

  def version_read?(node)
    node = receiver(node)
    node[0] == :vcall && node[1][1] == "version"
  end

  def call(node)
    name, args, = command(node)
    case name
    when "assert_match" then asserted(args.first)
    when "shell_output" then version_command(args.first)
    end
  end

  # assert_match version.to_s, ...
  def asserted(node)
    return unless node && node[0] == :call && node[3][1] == "to_s"

    target = node[1]
    allow(target[1]) if target[0] == :vcall && target[1][1] == "version"
  end

  def version_command(node)
    return unless node && node[0] == :string_literal

    last = node[1].last
    allow(last) if last.is_a?(Array) && last[0] == :@tstring_content && last[1].match?(VERSION_COMMAND)
  end
end

puts VersionUses.new(ARGV.fetch(0)).failures
puts "check-version: done"
