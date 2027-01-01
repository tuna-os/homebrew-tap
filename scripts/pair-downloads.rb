# frozen_string_literal: true

# Usage: ruby pair-downloads.rb FILE
#
# Checks that every url in a formula or cask has its own sha256. Each statement
# body (the top level, a class, a def, a block, each branch of an if, case or
# begin) must hold as many url calls as sha256 calls, and at most one of each.
# A sha256 string must be a plain 64-hex literal, however the call is spelled,
# and must not be conditional within its block.
# Every argument of a url, mirror, root_url or head call must be a string
# literal, keyword options after it aside: the URL checks read the quoted text.
# Prints one line per failure, then a completion marker that validate-tap.sh
# requires.

require "ripper"

class DownloadPairs
  # Node type => index of the child that holds a statement body.
  BODIES = {
    program: 1, class: 3, module: 2, sclass: 2, def: 3, defs: 5,
    do_block: 2, brace_block: 2, lambda: 2, bodystmt: 1, rescue: 3, ensure: 1,
    if: 2, unless: 2, elsif: 2, else: 1, when: 2, in: 2,
    while: 2, until: 2, for: 3, BEGIN: 1, END: 1
  }.freeze

  # Node type => indexes of the children that may never be evaluated, without
  # opening a scope of their own: modifiers, a ternary, the right side of a
  # boolean or ||=, and the test of a later branch.
  CONDITIONAL = {
    if_mod: [2], unless_mod: [2], while_mod: [2], until_mod: [2], rescue_mod: [2],
    ifop: [2, 3], binary: [3], opassign: [3], defined: [1],
    elsif: [1], when: [1], rescue: [1]
  }.freeze
  # A binary node is conditional only for these operators.
  SHORT_CIRCUIT = [:"&&", :"||", :and, :or].freeze

  DOWNLOAD_CALLS = %w[url mirror root_url head].freeze

  DIGEST = /\A[0-9a-f]{64}\z/.freeze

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

    walk(tree, nil, false)
    return unless @pinned.zero? && @failures.empty?

    @failures << "#{@path}: #{@urls} url(s) but 0 pinned sha256 digest(s) — every download must be digest-pinned"
  end

  private

  # conditional: node may not run even when its scope's body does.
  def walk(node, scope, conditional)
    return unless node.is_a?(Array)
    # A livecheck block's url names a page to poll, not a download.
    return if node[0] == :method_add_block && call_name(node[1]) == "livecheck"

    check_download(node)
    record(node, scope, conditional)
    body = BODIES[node[0]]
    node.each_with_index do |child, index|
      # The else of begin/rescue is a bare statement list in the fourth slot.
      bare_else = node[0] == :bodystmt && index == 3 && child.is_a?(Array) && child[0].is_a?(Array)
      if index == body || bare_else
        new_scope(child)
      else
        walk(child, scope, conditional || conditional_child?(node, index))
      end
    end
  end

  def conditional_child?(node, index)
    return false unless CONDITIONAL.fetch(node[0], []).include?(index)

    node[0] != :binary || SHORT_CIRCUIT.include?(node[2])
  end

  # A new body starts unconditional: a condition around the whole block covers
  # its url and its sha256 alike.
  def new_scope(body)
    scope = { "url" => [], "sha256" => [] }
    walk(body, scope, false)
    urls = scope["url"].length
    digests = scope["sha256"].length
    @urls += urls
    @pinned += digests
    return if urls == digests && urls <= 1

    count = urls == digests ? "#{urls} url(s) and" : "#{urls} url(s) but"
    @failures << "#{@path}:#{scope.values.flatten.min}: #{count} #{digests} pinned sha256 digest(s) " \
                 "in one block — every download must be digest-pinned"
  end

  def check_download(node)
    ident, args = call_parts(node)
    return unless ident.is_a?(Array) && DOWNLOAD_CALLS.include?(ident[1])
    return if literal_arguments?(args)

    @failures << "#{@path}:#{ident[2][0]}: #{ident[1]} argument must be a string literal"
  end

  # True for no arguments, or string literals with optional keywords after
  # them. A splat, a block pass or a forwarded argument is not a literal.
  def literal_arguments?(args)
    args = args[1] if args && args[0] == :arg_paren
    return true if args.nil? || args.empty?
    return false unless args[0] == :args_add_block && !args[2]

    list = args[1]
    # A splat makes the list a node of its own, not an array of arguments.
    return false if list[0].is_a?(Symbol)

    list = list[0...-1] if list.length > 1 && list.last[0] == :bare_assoc_hash
    list.all? { |argument| unwrap(argument)[0] == :string_literal }
  end

  # The node inside any parentheses that hold a single expression.
  def unwrap(node)
    node = node[1][0] while node[0] == :paren && node[1].is_a?(Array) && node[1].length == 1 && node[1][0].is_a?(Array)
    node
  end

  def call_parts(node)
    case node[0]
    when :command then [node[1], node[2]]
    when :command_call then [node[3], node[4]]
    when :method_add_arg then [call_ident(node[1]), node[2]]
    end
  end

  # Records the line of a url or sha256 call whose first argument is a string.
  # A sha256 that is not a digest, or is conditional, fails and pins nothing.
  def record(node, scope, conditional)
    ident, args = call_parts(node)
    return unless ident.is_a?(Array) && scope.key?(ident[1])

    argument = first_argument(args)
    return unless string?(argument)

    line = ident[2][0]
    return if ident[1] == "sha256" && !pin?(argument, line, conditional)

    scope[ident[1]] << line
  end

  def pin?(argument, line, conditional)
    text = literal(argument)
    if !text&.match?(DIGEST)
      got = text.nil? ? "another string expression" : text.inspect
      @failures << "#{@path}:#{line}: sha256 must be a plain literal of 64 lowercase hex characters, got #{got}"
    elsif conditional
      @failures << "#{@path}:#{line}: sha256 is conditional, so its url may be left unpinned; use an if block"
    else
      return true
    end
    false
  end

  # The text of a string literal with nothing interpolated, concatenated or
  # called on it, in any quoting; otherwise nil.
  def literal(node)
    node = unwrap(node)
    return unless node[0] == :string_literal && node[1][0] == :string_content

    parts = node[1].drop(1)
    return "" if parts.empty?

    parts[0][1] if parts.length == 1 && parts[0][0] == :@tstring_content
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
