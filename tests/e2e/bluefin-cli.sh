#!/usr/bin/env bash
set -euo pipefail

formula=tuna-os/tap/bluefin-cli
brew install --formula "$formula"

prefix=$(brew --prefix)
keg=$(brew --prefix "$formula")
if [[ ! "$prefix/bin/bluefin-cli" -ef "$keg/bin/bluefin-cli" ]]; then
  echo "Expected $prefix/bin/bluefin-cli to link to the installed formula" >&2
  exit 1
fi

# The formula's test block compares the CLI's version with the formula version.
brew test "$formula"
