# frozen_string_literal: true

# Usage: ruby check-eval.rb FILE
#
# Formulae and casks have no need to run a string, or a method picked at run
# time, so the names that do are refused wherever Ruby reads them as a name:
# calls with or without a receiver, &:name, :name, quoted and percent-literal
# symbols, and labels. An escape in a symbol could spell any of them, so it is
# refused too. Comments and plain string text are not names. This is a lint,
# not a sandbox: other ways to run arbitrary Ruby remain, and code review is
# the control for them.
# Prints one line per failure, then a completion marker that validate-tap.sh
# requires.

require "ripper"

REFUSED = %w[
  eval instance_eval class_eval module_eval instance_exec class_exec
  module_exec send __send__ public_send
].freeze

# The string tokens that make up each :"name", %s(name), "name": label and
# %i or %I element. The lexer gives them the same event as plain string text,
# so the parser has to tell them apart. An element with interpolation is built
# at run time and left out.
def symbols(node, &block)
  return unless node.is_a?(Array)

  case node[0]
  when :dyna_symbol then yield tokens(node[1])
  when :qsymbols_add then yield [node[2]]
  when :symbols_add then yield tokens(node[2])
  end
  node.each { |child| symbols(child, &block) }
end

# The string tokens directly in a literal, or none if code is interpolated.
def tokens(node)
  parts = []
  while node.is_a?(Array) && %i[string_add xstring_add word_add].include?(node[0])
    parts.unshift(node[2])
    node = node[1]
  end
  parts.all? { |part| part[0] == :@tstring_content } ? parts : []
end

path = ARGV.fetch(0)
source = File.read(path, encoding: "UTF-8")
lines = source.lines
# [line, what is wrong] of each failure.
found = []
refuse = ->(line, name) { found << [line, "#{name} calls are not allowed"] if REFUSED.include?(name) }

Ripper.lex(source).each do |(line, _), event, text|
  case event
  when :on_ident then refuse.call(line, text)
  when :on_label then refuse.call(line, text.chomp(":"))
  end
end

symbols(Ripper::SexpBuilder.new(source).parse) do |parts|
  next if parts.empty?

  line = parts[0][2][0]
  name = parts.map { |part| part[1] }.join.scrub
  if name.include?("\\")
    found << [line, "escaped symbol names are not allowed"]
  else
    refuse.call(line, name)
  end
end

found.uniq.sort.each do |line, problem|
  puts "#{path}:#{line}: #{problem} in a formula or cask: #{lines[line - 1].chomp}"
end
puts "check-eval: done"
