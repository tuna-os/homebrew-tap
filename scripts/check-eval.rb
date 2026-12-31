# frozen_string_literal: true

# Usage: ruby check-eval.rb FILE
#
# Formulae and casks have no need to run a string, or a method picked at run
# time, so the names that do are refused wherever Ruby reads them as a name:
# calls with or without a receiver, &:name and :name. Comments and string text
# are not names. This is a lint, not a sandbox: other ways to run arbitrary
# Ruby remain, and code review is the control for them.
# Prints one line per failure, then a completion marker that validate-tap.sh
# requires.

require "ripper"

REFUSED = %w[
  eval instance_eval class_eval module_eval instance_exec class_exec
  module_exec send __send__ public_send
].freeze

path = ARGV.fetch(0)
source = File.read(path, encoding: "UTF-8")
lines = source.lines

Ripper.lex(source).each do |(line, _), event, text|
  next unless event == :on_ident && REFUSED.include?(text)

  puts "#{path}:#{line}: #{text} calls are not allowed in a formula or cask: #{lines[line - 1].chomp}"
end
puts "check-eval: done"
