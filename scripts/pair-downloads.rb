# frozen_string_literal: true

# Usage: ruby pair-downloads.rb FILE
#
# Checks that every url in a formula or cask has its own sha256. Each statement
# body (the top level, a class, a def, a block, each branch of an if, case or
# begin) must hold as many url calls as sha256 calls, and at most one of each.
# Prints one line per failure, then a completion marker that validate-tap.sh
# requires.

require "ripper"

class DownloadPairs
  # Node type => index of the child that holds a statement body.
  BODIES = {
    program: 1, class: 3, module: 2, sclass: 2, def: 3, defs: 5,
    do_block: 2, brace_block: 2, lambda: 2, bodystmt: 1, rescue: 3, ensure: 1,
    if: 2, unless: 2, elsif: 2, else: 1, when: 2, in: 2,
    while: 2, until: 2, for: 3
  }.freeze

  attr_reader :failures

  def initialize(path)
    @path = path
    @failures = []
    @pinned = 0
    @urls = 0
  end

  def check
    tree = Ripper.sexp(File.read(@path, encoding: "UTF-8"))
    return @failures << "#{@path}: Ruby syntax error, cannot pair url and sha256" if tree.nil?

    walk(tree, nil)
    return unless @pinned.zero? && @failures.empty?

    @failures << "#{@path}: #{@urls} url(s) but 0 pinned sha256 digest(s) — every download must be digest-pinned"
  end

  private

  def walk(node, scope)
    return unless node.is_a?(Array)
    # A livecheck block's url names a page to poll, not a download.
    return if node[0] == :method_add_block && call_name(node[1]) == "livecheck"

    record(node, scope)
    body = BODIES[node[0]]
    node.each_with_index do |child, index|
      # The else of begin/rescue is a bare statement list in the fourth slot.
      bare_else = node[0] == :bodystmt && index == 3 && child.is_a?(Array) && child[0].is_a?(Array)
      if index == body || bare_else
        new_scope(child)
      else
        walk(child, scope)
      end
    end
  end

  def new_scope(body)
    scope = { "url" => [], "sha256" => [] }
    walk(body, scope)
    urls = scope["url"].length
    digests = scope["sha256"].length
    @urls += urls
    @pinned += digests
    return if urls == digests && urls <= 1

    count = urls == digests ? "#{urls} url(s) and" : "#{urls} url(s) but"
    @failures << "#{@path}:#{scope.values.flatten.min}: #{count} #{digests} pinned sha256 digest(s) " \
                 "in one block — every download must be digest-pinned"
  end

  # Records the line of a url or sha256 call whose first argument is a string.
  def record(node, scope)
    ident, args =
      case node[0]
      when :command then [node[1], node[2]]
      when :command_call then [node[3], node[4]]
      when :method_add_arg then [call_ident(node[1]), node[2]]
      end
    return unless ident.is_a?(Array) && scope.key?(ident[1])

    scope[ident[1]] << ident[2][0] if string?(first_argument(args))
  end

  def call_ident(node)
    case node[0]
    when :fcall, :vcall, :command then node[1]
    when :call, :command_call then node[3]
    when :method_add_arg then call_ident(node[1])
    end
  end

  def call_name(node)
    ident = call_ident(node)
    ident[1] if ident.is_a?(Array)
  end

  def first_argument(args)
    args = args[1] if args && args[0] == :arg_paren
    args = args[1] if args && args[0] == :args_add_block
    args = args[1] while args && args[0] == :args_add_star
    args && args[0]
  end

  # A literal, interpolated or concatenated string, or an expression that
  # starts with one, such as "a" + b or "a".freeze.
  def string?(node)
    return false unless node.is_a?(Array)

    case node[0]
    when :string_literal, :string_concat then true
    when :binary, :call, :method_add_arg then string?(node[1])
    when :paren then string?(node[1].is_a?(Array) && node[1][0].is_a?(Array) ? node[1].last : node[1])
    else false
    end
  end
end

checker = DownloadPairs.new(ARGV.fetch(0))
checker.check
puts checker.failures
puts "pair-downloads: done"
exit(checker.failures.empty? ? 0 : 1)
