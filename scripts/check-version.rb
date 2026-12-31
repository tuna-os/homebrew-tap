# frozen_string_literal: true

# Usage: ruby check-version.rb FILE
#
# A url may interpolate version, so its value decides what gets downloaded.
# Ruby can set or change it from too many places to list, so it is the other
# way round: every "version" outside comments fails unless the syntax tree
# shows it in one of the forms allowed below.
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
  TEXT_FIELDS = %w[desc name homepage license].freeze
  LDFLAG = %r{-X [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+\.version=}.freeze
  # The end of a command that asks an installed tool for its version.
  VERSION_COMMAND = %r{\A[^"'\\\#{}]*[ /-]version\z}.freeze

  def initialize(path)
    @path = path
    @source = File.read(path, encoding: "UTF-8")
    # [line, column] of each token that may hold the word.
    @allowed = {}
  end

  def failures
    tree = Ripper.sexp(@source)
    return ["#{@path}: Ruby syntax error, cannot check how version is used"] if tree.nil?

    statements(tree[1])
    expressions(tree)
    lines = @source.lines
    refused.map do |line|
      "#{@path}:#{line}: version must be a plain literal of [A-Za-z0-9._+,~-] without two dots in a row, " \
        "as a statement of its own, and otherwise only read: #{lines[line - 1].chomp}"
    end
  end

  private

  def refused
    Ripper.lex(@source).filter_map do |position, event, text|
      next if %i[on_comment on_embdoc_beg on_embdoc on_embdoc_end].include?(event)

      position[0] if text.scrub.match?(WORD) && !@allowed[position]
    end.uniq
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
      else
        setter(node)
        text_field(node)
      end
    end
  end

  def block(call, body)
    name, = command(call)
    return unless name && (name == "cask" || name.start_with?("on_"))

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

  def text_field(node)
    name, args, = command(node)
    return unless TEXT_FIELDS.include?(name) && args.length == 1 && literal(args[0])

    allow(args[0][1][1])
  end

  # Forms allowed wherever they stand.
  def expressions(node)
    return unless node.is_a?(Array)

    case node[0]
    when :string_embexpr then node[1].each { |expression| read(expression) }
    when :@tstring_content
      allow(node) unless node[1].scrub.gsub(LDFLAG, "").gsub(READ_TEXT, "").match?(WORD)
    when :command, :method_add_arg then call(node)
    end
    node.each { |child| expressions(child) }
  end

  # version, or a chain of accessors on it, inside an interpolation.
  def read(node)
    node = node[1] while node[0] == :call && ACCESSORS.include?(node[3][1])
    allow(node[1]) if node[0] == :vcall && node[1][1] == "version"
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
