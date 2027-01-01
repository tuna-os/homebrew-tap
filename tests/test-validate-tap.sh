#!/usr/bin/env bash
# Tests for validate-tap.sh's three branches (ruby, brew fallback, neither
# present) plus its per-file failure detection. Stubs ruby/brew as fake
# executables on PATH so the suite runs without either installed, and copies
# the real script into a scratch repo tree so Formula/Casks fixtures never
# touch the actual tap contents.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/validate-tap.sh"
BASH_BIN="$(command -v bash)"

# The pairing checker needs a real ruby with Ripper. Find it before any stub is
# on PATH; the stubs hand it every call other than -c.
REAL_RUBY="$(command -v ruby || true)"
if [ -n "$REAL_RUBY" ] && ! "$REAL_RUBY" -e 'require "ripper"' >/dev/null 2>&1; then
    REAL_RUBY=""
fi
export REAL_RUBY

pass=0
fail=0

assert_exit() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$actual" -eq "$expected" ]; then
        echo "  ok: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc (expected exit $expected, got $actual)" >&2
        fail=$((fail + 1))
    fi
}

assert_contains() {
    local desc="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "  ok: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc (expected output to contain: $needle; got: $haystack)" >&2
        fail=$((fail + 1))
    fi
}

fake_bin_dir=""
setup_fake_bin() {
    fake_bin_dir="$(mktemp -d)"
}
teardown_fake_bin() {
    rm -rf "$fake_bin_dir"
    fake_bin_dir=""
}

# --- Case 1: all files valid under ruby -c ---------------------------------
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF'
#!/usr/bin/env bash
if [ "$1" != "-c" ]; then
    [ -n "$REAL_RUBY" ] || exit 1
    exec "$REAL_RUBY" "$@"
fi
echo "Syntax OK"
exit 0
EOF
chmod +x "$fake_bin_dir/ruby"

scratch="$(mktemp -d)"
mkdir -p "$scratch/Formula" "$scratch/Casks"
cat >"$scratch/Formula/foo.rb" <<'EOF'
class Foo < Formula
  url "https://github.com/tuna-os/foo/archive/refs/tags/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
end
EOF
cat >"$scratch/Casks/bar.rb" <<'EOF'
cask "bar" do
  url "https://github.com/tuna-os/bar/releases/download/v1.0.0/bar.zip"
  sha256 "1111111111111111111111111111111111111111111111111111111111111111"
end
EOF
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "all-valid: exits 0" 0 "$code"
assert_contains "all-valid: reports success" "All formulas and casks passed syntax and download validation." "$out"
rm -rf "$scratch"
teardown_fake_bin

# --- Case 2: one malformed file among several fails the whole run ----------
# Regression guard for the batching bug the script's own comments describe:
# `ruby -c a.rb b.rb` only ever checks the first argument, so a naive rewrite
# back to batched invocation would silently stop catching this.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF'
#!/usr/bin/env bash
if [ "$1" != "-c" ]; then
    [ -n "$REAL_RUBY" ] || exit 1
    exec "$REAL_RUBY" "$@"
fi
file="$2"
if grep -q BROKEN "$file"; then
    echo "syntax error" >&2
    exit 1
fi
echo "Syntax OK"
exit 0
EOF
chmod +x "$fake_bin_dir/ruby"

scratch="$(mktemp -d)"
mkdir -p "$scratch/Formula" "$scratch/Casks"
echo 'class Foo; end' >"$scratch/Formula/foo.rb"
echo 'BROKEN(' >"$scratch/Casks/bar.rb"
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "one-broken: exits 1" 1 "$code"
assert_contains "one-broken: reports the failing file" "FAIL: Casks/bar.rb" "$out"
assert_contains "one-broken: still checks the good file" "ok: Formula/foo.rb" "$out"
rm -rf "$scratch"
teardown_fake_bin

# --- Case 2a: every url needs its own sha256 --------------------------------
# A file-wide "any sha256 exists" check lets a second url (on_linux block,
# resource) through with no digest.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" != "-c" ]; then
    [ -n "$REAL_RUBY" ] || exit 1
    exec "$REAL_RUBY" "$@"
fi
echo "Syntax OK"
exit 0
EOF2
chmod +x "$fake_bin_dir/ruby"

scratch="$(mktemp -d)"
mkdir -p "$scratch/Formula" "$scratch/Casks"
cat >"$scratch/Formula/a.rb" <<'EOF2'
class A < Formula
  url "https://github.com/tuna-os/a/releases/download/v1.0.0/x.tgz"
  sha256 "3333333333333333333333333333333333333333333333333333333333333333"
  on_linux do
    url "https://github.com/tuna-os/a/releases/download/v1.0.0/y.tgz"
  end
end
EOF2
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "url-without-sha256: exits 1" 1 "$code"
assert_contains "url-without-sha256: names the file" "FAIL: Formula/a.rb" "$out"
rm -rf "$scratch"

scratch="$(mktemp -d)"
mkdir -p "$scratch/Formula" "$scratch/Casks"
cat >"$scratch/Formula/a.rb" <<'EOF2'
class A < Formula
  on_macos do
    url "https://github.com/tuna-os/a/releases/download/v1.0.0/x.tgz"
    sha256 "3333333333333333333333333333333333333333333333333333333333333333"
  end
  on_linux do
    url "https://github.com/tuna-os/a/releases/download/v1.0.0/y.tgz"
    sha256 "4444444444444444444444444444444444444444444444444444444444444444"
  end
end
EOF2
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "multi-platform-pinned: exits 0" 0 "$code"
rm -rf "$scratch"
teardown_fake_bin

# --- Case 2b: a GoReleaser-generated formula must be disabled for Renovate --
# Renovate's homebrew manager rewrites only the first url/sha256 of a formula,
# which corrupts a multi-platform generated one. The validator must reject a
# generated formula that renovate.json does not disable, and accept one that
# it does.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF'
#!/usr/bin/env bash
if [ "$1" != "-c" ]; then
    [ -n "$REAL_RUBY" ] || exit 1
    exec "$REAL_RUBY" "$@"
fi
echo "Syntax OK"
exit 0
EOF
chmod +x "$fake_bin_dir/ruby"

make_generated_tap() {
    scratch="$(mktemp -d)"
    mkdir -p "$scratch/Formula" "$scratch/Casks"
    cat >"$scratch/Formula/gen.rb" <<'EOF'
# This file was generated by GoReleaser. DO NOT EDIT.
class Gen < Formula
  url "https://github.com/tuna-os/gen/releases/download/v1.0.0/gen_1.0.0_darwin_amd64.tar.gz"
  sha256 "2222222222222222222222222222222222222222222222222222222222222222"
end
EOF
}

make_generated_tap
cat >"$scratch/renovate.json" <<'EOF'
{
  "extends": ["config:recommended"],
  "packageRules": [
    { "matchManagers": ["github-actions"], "minimumReleaseAge": "7 days" }
  ]
}
EOF
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "generated-not-excluded: exits 1" 1 "$code"
assert_contains "generated-not-excluded: names the file" "FAIL: Formula/gen.rb: generated by GoReleaser but not disabled for Renovate" "$out"
rm -rf "$scratch"

make_generated_tap
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "generated-no-renovate-json: exits 1" 1 "$code"
rm -rf "$scratch"

# A rule that names the file but leaves it enabled is not an exclusion.
make_generated_tap
cat >"$scratch/renovate.json" <<'EOF'
{
  "packageRules": [
    { "matchFileNames": ["Formula/gen.rb"], "automerge": true }
  ]
}
EOF
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "generated-named-but-enabled: exits 1" 1 "$code"
rm -rf "$scratch"

make_generated_tap
cat >"$scratch/renovate.json" <<'EOF'
{
  "extends": ["config:recommended"],
  "packageRules": [
    { "matchManagers": ["github-actions"], "minimumReleaseAge": "7 days" },
    {
      "matchFileNames": [
        "Formula/gen.rb"
      ],
      "enabled": false
    }
  ]
}
EOF
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "generated-excluded: exits 0" 0 "$code"
assert_contains "generated-excluded: reports the file ok" "ok: Formula/gen.rb" "$out"
rm -rf "$scratch"

# Every matcher in a rule must match, so another match* key narrows the
# exclusion and leaves the other updates enabled.
make_generated_tap
cat >"$scratch/renovate.json" <<'EOF'
{
  "packageRules": [
    { "matchFileNames": ["Formula/gen.rb"], "matchUpdateTypes": ["major"], "enabled": false }
  ]
}
EOF
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "generated-narrowed-exclusion: exits 1" 1 "$code"
rm -rf "$scratch"

# A later matching rule overrides an earlier one.
make_generated_tap
cat >"$scratch/renovate.json" <<'EOF'
{
  "packageRules": [
    { "matchFileNames": ["Formula/gen.rb"], "enabled": false },
    { "matchFileNames": ["Formula/gen.rb"], "enabled": true }
  ]
}
EOF
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "generated-reenabled: exits 1" 1 "$code"
rm -rf "$scratch"

# run_rules NAME EXPECTED JSON: validate the generated tap with JSON as
# renovate.json.
run_rules() {
    make_generated_tap
    printf '%s\n' "$3" >"$scratch/renovate.json"
    out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
    assert_exit "$1: exits $2" "$2" "$code"
    rm -rf "$scratch"
}

off='{ "matchFileNames": ["Formula/gen.rb"], "enabled": false }'
on='"matchFileNames": ["Formula/gen.rb"], "enabled": true'

# A later rule counts whatever its shape: braces in strings, nested objects.
run_rules reenabled-template 1 "{\"packageRules\": [$off, {$on, \"commitMessageTopic\": \"{{depName}}\"}]}"
run_rules reenabled-nested 1 "{\"packageRules\": [$off, {$on, \"major\": {\"automerge\": false}}]}"
run_rules reenabled-braced-description 1 "{\"packageRules\": [$off, {\"matchFileNames\": [\"Formula/gen.rb\"], \"description\": \"undo {x}\", \"enabled\": true}]}"
run_rules reenabled-nested-enabled 1 "{\"packageRules\": [$off, {\"matchFileNames\": [\"Formula/gen.rb\"], \"major\": {\"enabled\": true}}]}"
run_rules reenabled-legacy-paths 1 "{\"packageRules\": [$off, {\"matchPaths\": [\"Formula/gen.rb\"], \"enabled\": true}]}"

# exclude* keys and Renovate's old matcher names narrow a rule too.
for key in excludeDepNames excludePackageNames excludePackagePatterns \
    paths languages baseBranchList managers datasources depTypeList \
    packageNames packagePatterns sourceUrlPrefixes updateTypes; do
    run_rules "narrowed-by-$key" 1 "{\"packageRules\": [{\"matchFileNames\": [\"Formula/gen.rb\"], \"$key\": [\"x\"], \"enabled\": false}]}"
done

run_rules narrowed-by-negated-file-name 1 '{"packageRules": [{"matchFileNames": ["Formula/gen.rb", "!Formula/**"], "enabled": false}]}'

# Only a packageRules entry's own keys disable the file.
run_rules disabled-nested-only 1 '{"packageRules": [{"matchFileNames": ["Formula/gen.rb"], "major": {"enabled": false}}]}'
run_rules file-named-outside-matcher 1 '{"packageRules": [{"matchFileNames": ["Formula/other.rb"], "description": "Formula/gen.rb", "enabled": false}]}'
run_rules rule-outside-package-rules 1 "{\"vulnerabilityAlerts\": $off}"
run_rules package-rules-repeated 1 "{\"packageRules\": [$off], \"packageRules\": []}"

# What the check cannot read, it does not pass.
run_rules renovate-json-comment 1 "{\"packageRules\": [$off /* {$on} */]}"
run_rules renovate-json-unquoted-key 1 "{\"packageRules\": [$off, {matchFileNames: [\"Formula/gen.rb\"], enabled: true}]}"
run_rules renovate-json-truncated 1 "{\"packageRules\": [$off"

# Braces, quotes and nesting do not hide a sound exclusion.
run_rules excluded-complex-rule 0 '{"packageRules": [{"matchFileNames": ["Formula/gen.rb"], "description": "a \"{quoted}\" } note", "major": {"automerge": false}, "enabled": false}]}'
run_rules excluded-after-enable 0 "{\"packageRules\": [{$on}, $off]}"
teardown_fake_bin

# --- Case 2c: LD_LIBRARY_PATH extended without a guard ---------------------
# An unset variable leaves an empty entry, which the loader reads as the
# current working directory. Only the ${VAR:+...} forms may pass.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF'
#!/usr/bin/env bash
if [ "$1" != "-c" ]; then
    [ -n "$REAL_RUBY" ] || exit 1
    exec "$REAL_RUBY" "$@"
fi
echo "Syntax OK"
exit 0
EOF
chmod +x "$fake_bin_dir/ruby"

scratch="$(mktemp -d)"
mkdir -p "$scratch/Formula" "$scratch/Casks"
write_launcher_cask() {
    cat >"$scratch/Casks/$1.rb" <<EOF
cask "$1" do
  url "https://github.com/tuna-os/$1/releases/download/v1.0.0/$1.AppImage"
  sha256 "1111111111111111111111111111111111111111111111111111111111111111"
  preflight do
    apprun.sub!("exec", "export LD_LIBRARY_PATH=\\"$2\\"\\nexec")
  end
end
EOF
}
# shellcheck disable=SC2016
write_launcher_cask guarded-append '$this_dir/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}'
# shellcheck disable=SC2016
write_launcher_cask guarded-prepend '${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$this_dir/usr/lib'
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "guarded-library-path: exits 0" 0 "$code"

# shellcheck disable=SC2016
write_launcher_cask append '$this_dir/usr/lib:$LD_LIBRARY_PATH'
# shellcheck disable=SC2016
write_launcher_cask prepend '${LD_LIBRARY_PATH}:$this_dir/usr/lib'
# shellcheck disable=SC2016
write_launcher_cask empty-default-prepend '${LD_LIBRARY_PATH:-}:$this_dir/usr/lib'
# shellcheck disable=SC2016
write_launcher_cask unset-default-prepend '${LD_LIBRARY_PATH-}:$this_dir/usr/lib'
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "unguarded-library-path: exits 1" 1 "$code"
assert_contains "unguarded-library-path: reports the append" "FAIL: Casks/append.rb:5: LD_LIBRARY_PATH is extended without a guard" "$out"
assert_contains "unguarded-library-path: reports the prepend" "FAIL: Casks/prepend.rb:5: LD_LIBRARY_PATH is extended without a guard" "$out"
assert_contains "unguarded-library-path: reports the :- prepend" "FAIL: Casks/empty-default-prepend.rb:5: LD_LIBRARY_PATH is extended without a guard" "$out"
assert_contains "unguarded-library-path: reports the - prepend" "FAIL: Casks/unset-default-prepend.rb:5: LD_LIBRARY_PATH is extended without a guard" "$out"
rm -rf "$scratch"
teardown_fake_bin

# --- Case 3: no ruby, brew present -> falls back to brew readall -----------
setup_fake_bin
cat >"$fake_bin_dir/brew" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "readall" ] && [ "$2" = "--aliases" ] || exit 1
echo "brew readall ran"
exit 0
EOF
chmod +x "$fake_bin_dir/brew"

scratch="$(mktemp -d)"
mkdir -p "$scratch/Formula" "$scratch/Casks"
out="$(cd "$scratch" && PATH="$fake_bin_dir:/usr/bin:/bin" bash -c '
    hash -r
    exec bash "'"$SCRIPT"'"
' 2>&1)"; code=$?
if command -v ruby >/dev/null 2>&1; then
    echo "  skip: brew-fallback case (real ruby present on PATH, cannot isolate)"
else
    assert_exit "brew-fallback: exits 0" 0 "$code"
    assert_contains "brew-fallback: uses brew readall" "brew readall ran" "$out"
fi
rm -rf "$scratch"
teardown_fake_bin

# --- Case 4: neither ruby nor brew -> warns and exits 0 ---------------------
if command -v ruby >/dev/null 2>&1 || command -v brew >/dev/null 2>&1; then
    echo "  skip: neither-present case (ruby or brew installed on this host, cannot isolate)"
else
    scratch="$(mktemp -d)"
    mkdir -p "$scratch/Formula" "$scratch/Casks"
    out="$(cd "$scratch" && PATH="/nonexistent" "$BASH_BIN" "$SCRIPT" 2>&1)"; code=$?
    assert_exit "neither-present: exits 0" 0 "$code"
    assert_contains "neither-present: warns" "WARNING: Neither ruby nor brew found" "$out"
    rm -rf "$scratch"
fi

# --- Case 5: download URL / digest checks -----------------------------------
# Each fixture is one formula; the checks need no ruby or brew, but a stub
# ruby keeps the syntax step out of the way.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" != "-c" ]; then
    [ -n "$REAL_RUBY" ] || exit 1
    exec "$REAL_RUBY" "$@"
fi
echo "Syntax OK"
exit 0
EOF2
chmod +x "$fake_bin_dir/ruby"

GOOD_URL='url "https://github.com/tuna-os/foo/archive/refs/tags/v1.0.0.tar.gz"'
GOOD_SHA='sha256 "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"'

# run_fixture <body>: writes Formula/foo.rb with the body, sets out and code.
run_fixture() {
    scratch="$(mktemp -d)"
    mkdir -p "$scratch/Formula" "$scratch/Casks"
    printf 'class Foo < Formula\n%s\nend\n' "$1" >"$scratch/Formula/foo.rb"
    out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
    rm -rf "$scratch"
}

run_fixture "  $GOOD_URL
  $GOOD_SHA"
assert_exit "in-org fixture: exits 0" 0 "$code"
assert_contains "in-org fixture: reports ok" "ok: Formula/foo.rb" "$out"

run_fixture "  url \"https://example.com/foo.tar.gz\"
  $GOOD_SHA"
assert_exit "url outside org: exits 1" 1 "$code"
assert_contains "url outside org: message" "download URL is not under https://github.com/tuna-os/" "$out"

run_fixture "  url \"github.com/tuna-os/foo/archive/refs/tags/v1.0.0.tar.gz\"
  url \"https://example.com/also-invalid.tar.gz\"
  $GOOD_SHA"
assert_exit "scheme-less url: exits 1" 1 "$code"
assert_contains "scheme-less url: names the file and reports the prefix failure" "FAIL: Formula/foo.rb:2: download URL is not under https://github.com/tuna-os/" "$out"
assert_contains "scheme-less url: still checks the following URL" "FAIL: Formula/foo.rb:3: download URL is not under https://github.com/tuna-os/" "$out"

run_fixture "  $GOOD_URL
  head \"https://github.com/evil/foo.git\"
  $GOOD_SHA"
assert_exit "head outside org: exits 1" 1 "$code"
assert_contains "head outside org: message" "download URL is not under https://github.com/tuna-os/" "$out"

run_fixture "  $GOOD_URL
  sha256 :no_check"
assert_exit "sha256 :no_check: exits 1" 1 "$code"
assert_contains "sha256 :no_check: message" "sha256 :no_check disables download verification" "$out"

run_fixture "  $GOOD_URL
  sha256 \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde\""
assert_exit "63-char digest: exits 1" 1 "$code"
assert_contains "63-char digest: message" "sha256 must be 64 lowercase hex characters" "$out"

run_fixture "  $GOOD_URL
  sha256 \"0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF\""
assert_exit "uppercase digest: exits 1" 1 "$code"
assert_contains "uppercase digest: message" "sha256 must be 64 lowercase hex characters" "$out"

run_fixture "  $GOOD_URL"
assert_exit "missing sha256: exits 1" 1 "$code"
assert_contains "missing sha256: message" "every download must be digest-pinned" "$out"

# Every spelling of a download is checked, not only a line that starts with
# `url "`. expect_reject <desc> <message> <body>
expect_reject() {
    run_fixture "$3"
    assert_exit "$1: exits 1" 1 "$code"
    assert_contains "$1: message" "FAIL: Formula/foo.rb$2" "$out"
}
OUTSIDE='download URL is not under https://github.com/tuna-os/: https://evil.example/'
UNPUBLISHED='download URL is not a release asset or tag archive'

expect_reject "single-quoted url" ":2: ${OUTSIDE}x.tar.gz" "  url 'https://evil.example/x.tar.gz'
  $GOOD_SHA"
expect_reject "url with parentheses" ":2: ${OUTSIDE}x.tar.gz" "  url(\"https://evil.example/x.tar.gz\")
  $GOOD_SHA"
expect_reject "url after another statement" ":2: ${OUTSIDE}x.tar.gz" "  desc \"x\"; url \"https://evil.example/x.tar.gz\"
  $GOOD_SHA"
expect_reject "url after homepage" ":2: ${OUTSIDE}x.tar.gz" "  homepage \"https://tunaos.org\"; url \"https://evil.example/x.tar.gz\"
  $GOOD_SHA"
expect_reject "url argument on the next line" ":3: ${OUTSIDE}x.tar.gz" "  url(
    \"https://evil.example/x.tar.gz\")
  $GOOD_SHA"
expect_reject "scheme-less single-quoted url" ":2: download URL is not under" "  url 'evil.example/x.tar.gz'
  $GOOD_SHA"
expect_reject "mirror" ":3: ${OUTSIDE}x.tar.gz" "  $GOOD_URL
  mirror \"https://evil.example/x.tar.gz\"
  $GOOD_SHA"
expect_reject "bottle root_url" ":5: ${OUTSIDE}bottles" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://evil.example/bottles\"
  end"
expect_reject "dot segment" ":2: download URL has a dot segment" "  url \"https://github.com/tuna-os/../evil-org/x/releases/download/v1/x.tar.gz\"
  $GOOD_SHA"
expect_reject "encoded dot segment" ":2: download URL has a dot segment" "  url \"https://github.com/tuna-os/%2E%2e/evil-org/x/releases/download/v1/x.tar.gz\"
  $GOOD_SHA"
expect_reject ":no_check inside a block" ":4: sha256 :no_check disables download verification" "  $GOOD_URL
  $GOOD_SHA
  resource(\"r\") { $GOOD_URL; sha256 :no_check }"
expect_reject "git url" ":2: git download cannot be digest-pinned" "  url \"https://github.com/tuna-os/x.git\", branch: \"main\"
  $GOOD_SHA"
expect_reject "git url after a git head" ":2: git download cannot be digest-pinned" "  head \"https://github.com/tuna-os/x.git\"; url \"https://github.com/tuna-os/x.git\"
  $GOOD_SHA"
if [ -n "$REAL_RUBY" ]; then
    unpaired=":4: 1 url(s) but 0 pinned sha256"
else
    unpaired=": 2 url(s) but 1 pinned sha256"
fi
expect_reject "single-quoted url without its own digest" "$unpaired" "  $GOOD_URL
  $GOOD_SHA
  resource(\"r\") { url 'https://github.com/tuna-os/foo/releases/download/v1/r.bin' }"
expect_reject "malformed digest in a block" ":4: sha256 must be 64 lowercase hex characters: abc" "  $GOOD_URL
  $GOOD_SHA
  resource(\"r\") { $GOOD_URL; sha256('abc') }"
# A bottle is a download that brew verifies against its digest, so its
# hash-style sha256 lines are format-checked like any other.
BAD_BOTTLE_DIGEST='sha256 cellar: :any, arm64_sonoma: "zzz"'
expect_reject "bottle digest, cellar and platform" ":6: sha256 must be 64 lowercase hex characters: zzz" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    $BAD_BOTTLE_DIGEST
  end"
expect_reject "bottle digest, platform only" ":6: sha256 must be 64 lowercase hex characters: A" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 sonoma: \"A\"
  end"
expect_reject "bottle digest after a quoted cellar" ":6: sha256 must be 64 lowercase hex characters: abc" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: \"/opt/homebrew\", arm64_sonoma: \"abc\"
  end"
expect_reject "bottle digest in parentheses" ":6: sha256 must be 64 lowercase hex characters: abc" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256(cellar: :any, arm64_sonoma: 'abc')
  end"
expect_reject "bottle digest continued on the next line" ":6: sha256 must be 64 lowercase hex characters: abc" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: :any,
           arm64_sonoma: \"abc\"
  end"
expect_reject "bottle :no_check" ":6: sha256 :no_check disables download verification" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 :no_check
  end"

# The same digest in the other hash spellings: a hash-rocket digest, a
# hash-rocket platform, a quoted platform, and a call split across lines.
BOTTLE_OPEN="  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\""
BAD_DIGEST_MSG="sha256 must be 64 lowercase hex characters"
expect_reject "bottle rocket digest after cellar" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 cellar: :any, \"zzz\" => :sonoma
  end"
expect_reject "bottle rocket digest, no cellar" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 \"zzz\" => :sonoma
  end"
expect_reject "bottle rocket platform symbol" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 cellar: :any, :arm64_sonoma => \"zzz\"
  end"
expect_reject "bottle rocket platform string" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 cellar: :any, \"arm64_sonoma\" => \"zzz\"
  end"
expect_reject "bottle quoted platform key" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 cellar: :any, \"arm64_sonoma\": \"zzz\"
  end"
expect_reject "bottle digest on the line after the key" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 cellar: :any, arm64_sonoma:
      \"zzz\"
  end"
expect_reject "bottle digest on the line after a rocket" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256 cellar: :any, :arm64_sonoma =>
      \"zzz\"
  end"
expect_reject "bottle sha256( opening a multi-line call" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    sha256(
      cellar: :any,
      arm64_sonoma: \"zzz\"
    )
  end"
expect_reject "bottle second digest of a multi-line call" ":6: $BAD_DIGEST_MSG: A" "$BOTTLE_OPEN
    sha256 cellar: :any,
           arm64_sonoma: \"$(printf 'a%.0s' {1..64})\",
           sonoma: \"A\"
  end"
expect_reject "bottle digest after another statement" ":6: $BAD_DIGEST_MSG: zzz" "$BOTTLE_OPEN
    cellar :any; sha256 sonoma: \"zzz\"
  end"
expect_reject "second bottle sha256 on one line" ":4: $BAD_DIGEST_MSG: zzz" "  $GOOD_URL
  $GOOD_SHA
  bottle do { sha256 sonoma: \"$(printf 'a%.0s' {1..64})\"; sha256 ventura: \"zzz\" } end"

# GitHub serves unmerged pull request commits under the org prefix too.
expect_reject "commit archive" ":2: $UNPUBLISHED" "  url \"https://github.com/tuna-os/foo/archive/0123456789abcdef0123456789abcdef01234567.tar.gz\"
  $GOOD_SHA"
expect_reject "pull request archive" ":2: $UNPUBLISHED" "  url \"https://github.com/tuna-os/foo/archive/refs/pull/7/head.tar.gz\"
  $GOOD_SHA"
expect_reject "raw file at a commit" ":2: $UNPUBLISHED" "  url \"https://github.com/tuna-os/foo/raw/0123456789abcdef0123456789abcdef01234567/foo.rb\"
  $GOOD_SHA"

# shellcheck disable=SC2016
run_fixture '  # Docs: https://docs.brew.sh/Formula-Cookbook, never sha256 :no_check
  homepage "https://tunaos.org/foo"
  '"$GOOD_URL"' # see https://docs.brew.sh/
  '"$GOOD_SHA"'
  head "https://github.com/tuna-os/foo.git", branch: "main"
  livecheck do
    url "https://github.com/tuna-os/foo/releases.atom"
  end
  bottle do
    root_url "https://github.com/tuna-os/foo/releases/download/v1.0.0"
  end
  resource("r") { url('"'https://github.com/tuna-os/foo/releases/download/v1.0.0/r.bin'"'); '"$GOOD_SHA"' }'
assert_exit "comment, homepage, git head, feed, bottle, block resource: exits 0" 0 "$code"

HEX_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEX_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
run_fixture "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: :any, arm64_sonoma: \"$HEX_A\"
    sha256 cellar: :any_skip_relocation, sonoma: \"$HEX_B\"
    sha256 cellar: \"/opt/homebrew\", ventura: \"$HEX_A\"
    sha256 x86_64_linux: \"$HEX_B\"
  end"
assert_exit "bottle block with 64-hex digests: exits 0" 0 "$code"

# The other spellings of a valid bottle, a multi-line call, and a statement
# that ends before the next line, which must not be read as part of it.
run_fixture "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: :any, \"$HEX_A\" => :sonoma
    sha256 \"$HEX_B\" => :ventura
    sha256 cellar: :any, :arm64_sonoma => \"$HEX_A\"
    sha256 cellar: :any, \"arm64_ventura\" => \"$HEX_B\"
    sha256 cellar: \"/opt/homebrew\", \"arm64_monterey\": \"$HEX_A\"
    sha256 cellar: :any,
           arm64_big_sur: \"$HEX_B\"
    sha256 cellar: :any, catalina:
      \"$HEX_A\"
    sha256(
      cellar: :any,
      big_sur: \"$HEX_B\"
    )
    sha256 x86_64_linux: \"$HEX_A\"
  end
  desc \"not a digest\""
assert_exit "bottle block in every hash spelling with 64-hex digests: exits 0" 0 "$code"

# Several legacy statements on one line are all bottle digests: none of them
# pairs with the url, and none may raise a url/sha256 count mismatch.
run_fixture "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 \"$HEX_A\" => :sonoma; sha256 \"$HEX_B\" => :ventura; sha256 \"$HEX_A\" => :monterey
  end"
assert_exit "several legacy bottle digests on one line: exits 0" 0 "$code"

# Valid digests in braced and semicolon one-liners.
run_fixture "  $GOOD_URL
  $GOOD_SHA
  bottle { sha256 sonoma: \"$HEX_A\" }
  bottle { cellar :any; sha256 cellar: :any, \"$HEX_B\" => :ventura }
  resource(\"r\") { url 'https://github.com/tuna-os/foo/releases/download/v1/r.bin'; sha256 \"$HEX_A\" }
  resource(\"s\") do |x| url 'https://github.com/tuna-os/foo/releases/download/v1/s.bin'
    sha256 \"$HEX_B\"
  end"
assert_exit "digests in braced and semicolon one-liners with 64-hex digests: exits 0" 0 "$code"

# Prose containing sha256 "..." or sha256 key: "..." after do/then inside
# desc strings, test assertions, and caveats heredocs must be accepted.
run_fixture "  $GOOD_URL
  $GOOD_SHA
  desc \"Verify then sha256 \\\"x\\\" things\""
assert_exit "desc with quoted sha256 after then: exits 0" 0 "$code"

run_fixture "  $GOOD_URL
  $GOOD_SHA
  desc \"Run to do sha256 sonoma: \\\"zzz\\\"\""
assert_exit "desc with hash sha256 after do: exits 0" 0 "$code"

run_fixture "  $GOOD_URL
  $GOOD_SHA
  desc \"Steps: do sha256 \\\"x\\\" and then sha256 sonoma: \\\"zzz\\\"\""
assert_exit "desc with quoted and hash sha256 after do and then: exits 0" 0 "$code"

run_fixture "  $GOOD_URL
  $GOOD_SHA
  test do
    assert_match \"do sha256 \\\"x\\\"\", shell_output(\"foo\")
    assert_match \"then sha256 sonoma: \\\"zzz\\\"\", shell_output(\"foo\")
  end"
assert_exit "test do assert_match with sha256 after do and then: exits 0" 0 "$code"

run_fixture "  $GOOD_URL
  $GOOD_SHA
  caveats <<~EOS
    Run do sha256 \"abc\" or do sha256 sonoma: \"zzz\" to check.
    Then then sha256 \"abc\" or then sha256 sonoma: \"zzz\" to verify.
  EOS"
assert_exit "caveats heredoc with sha256 after do and then: exits 0" 0 "$code"

# A trailing comment ends the statement, whatever quote characters it holds:
# its words are not digests, and a sha256 named in it is not a statement.
run_fixture "  $GOOD_URL
  $GOOD_SHA
  desc \"x\" # it's: do sha256 sonoma: \"zzz\"
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: :any, sonoma: \"$HEX_A\" # it's what isn't wrong
    sha256 cellar: :any, ventura: \"$HEX_B\" # see \"foo\"
    sha256 \"$HEX_A\" => :monterey # it's \"quoted\"
    sha256 cellar: :any, # it's continued
           big_sur: \"$HEX_B\" # see \"bar\"
    sha256 cellar: \"/opt/#{HOMEBREW_PREFIX}\", catalina: \"$HEX_A\" # it's
  end
  bottle { sha256 sonoma: \"$HEX_A\" } # it's \"fine\"
  bottle { sha256 sonoma: \"$HEX_B\"; } # it's \"fine\""
assert_exit "bottle digests with quoted trailing comments: exits 0" 0 "$code"

# A comment hides nothing: the bad digest before it is still reported, and
# only the digest is named, not the comment's words.
expect_reject "bad bottle digest before a quoted comment" ":6: $BAD_DIGEST_MSG: zzz" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: :any, sonoma: \"zzz\" # it's \"quoted\"
  end"
expect_reject "bad bottle digest in a braced one-liner before a quoted comment" ":4: $BAD_DIGEST_MSG: zzz" "  $GOOD_URL
  $GOOD_SHA
  bottle { sha256 sonoma: \"zzz\" } # it's \"quoted\""
# A # inside a string is not a comment.
expect_reject "bad bottle digest after a # inside a string" ":6: $BAD_DIGEST_MSG: zzz" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 cellar: \"/opt/#{HOMEBREW_PREFIX}\", sonoma: \"zzz\" # it's
  end"
# A url interpolates the version, so a "../" in the version line repoints the
# download without touching the url (#175).
# shellcheck disable=SC2016
VERSION_URL='url "https://github.com/tuna-os/foo/releases/download/v#{version}/foo.tar.gz"'
BAD_VERSION="version must be a plain literal"
TRAVERSAL='1/../../../../../evil-org/x/releases/download/v1'
if [ -z "$REAL_RUBY" ]; then
    echo "  skip: version cases (no real ruby with ripper on PATH)"
else

for bad in "version \"$TRAVERSAL\"" "version '$TRAVERSAL'" \
    "version(\"$TRAVERSAL\")" "version ('$TRAVERSAL')" "version\"$TRAVERSAL\"" \
    'version ".."' 'version "1..2"' 'version "%2e%2e"' 'version "1/2"' 'version "1;/.."' \
    'version "1#{x}"' 'version "1" + "/.."' 'version "1" "/.."' 'version("1") + "/.."' \
    'version %q(../..)' 'version DIR' $'version(\n    "../..")' \
    'self.version "../.."' 'version "1"; version "../.."' 'on_linux { version "../.." }'; do
    expect_reject "unsafe version ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

for good in 'version "1.2.3"' "version '1.2.3'" 'version("1.2.3")' 'version "1.2,45+a~b_c-d"' \
    'version :latest' 'version "1.2.3" # it'\''s pinned' 'version "1.2.3" if OS.mac?'; do
    run_fixture "  $good
  $VERSION_URL
  $GOOD_SHA"
    assert_exit "safe version ($good): exits 0" 0 "$code"
done

# Every other use of the word is refused, wherever it stands: a list of the
# places a call can start always misses one.
T="\"$TRAVERSAL\""
for bad in "version=$T" "version, _ = $T" "version ||= $T" "version+=$T" "_, version = $T" \
    "x, version=$T" "@version = $T" "on_linux { |x| version $T }" "on_linux do |x| version $T end" \
    "begin version $T; end" "x = version $T" "arch = 1 && version($T)" "true ? version($T) : 0" \
    "send(:version, $T)" "public_send :version, $T" "send(\"version\", $T)" "def version; $T; end" \
    "url \"x\", version: $T" 'version "1" unless version "x/." + "./y"' \
    'version "1" unless version "%2e%2e/%2e%2e/evil"' 'version "1" if version("%2e%2e/%2e%2e/evil")' \
 "version.concat($T)" "version << $T" "version.replace $T" \
    "v = version" "\"#{version $T}\"" "x = \"#{version %q(../..)}\"" \
    'version.dots_to_slashes' \
    'system "x", "y version=1"' \
    'x = version.to_s' 'version.to_s << "/.."' 'version.to_s.concat("/..")' 'assert_match version.to_s << "/..", "x"' \
    'f("(", version(")/../x"))'; do
    expect_reject "version used unsafely ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

# A use further down is reported on its own line.
while IFS='|' read -r line bad; do
    bad="$(printf '%b' "$bad")"
    expect_reject "version used unsafely ($bad)" ":$line: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done <<'EOF'
3|x = "\n#{version %q(../..)}"
2|version "1"\n  .concat("/../..")
2|version "1"\n  # c\n  &.concat("/../..")
EOF

for good in 'assert_match(version.to_s, shell_output("#{bin}/foo --version"))' 'assert_match "v#{version}", shell_output("#{bin}/foo version")' \
    'assert_match version.to_s, shell_output("#{bin}/foo --version")' \
    'ldflags = "-s -X github.com/tuna-os/foo/cmd.version=v#{version}"' 'version_scheme 1' \
    'version "1.2.3" unless Hardware::CPU.arm?' 'version "1" if x'; do
    run_fixture "  $good
  $VERSION_URL
  $GOOD_SHA"
    assert_exit "harmless version use ($good): exits 0" 0 "$code"
done

# Removing text line by line cannot tell code from the inside of a string, so
# each of these once passed. Format: reported line|fixture lines.
while IFS='|' read -r line bad; do
    bad="$(printf '%b' "$bad")"
    bad="${bad//TRAVERSAL/$TRAVERSAL}"
    expect_reject "version hidden from a line filter ($bad)" ":$line: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done <<'EOF'
2|desc "##{version %q(TRAVERSAL)}"
2|homepage "##{version %q(TRAVERSAL)}"
2|name "##{version %q(TRAVERSAL)}"
2|license "##{version %q(TRAVERSAL)}"
3|x = "\n# #{version %q(TRAVERSAL)}"
3|x = <<~EOS\n# #{version %q(TRAVERSAL)}\nEOS
3|x = "\n#"; version "TRAVERSAL"
3|x = %(\n#); version "TRAVERSAL"
3|x = "\ndesc "; version 'TRAVERSAL' # y"
3|x = "\nversion '1' # #{version %q(../..)}"
3|x = "\nversion '1' # x"; version "../.."
3|x = %q/\nshell_output("#{bin}/;version ")\n/../.."
3|x = %q/\n-X a/;self.version="../.."
3|x = "\nshell_output("; version ")\n/../.."
EOF

# What a statement's value is used for matters: brew hands back the stored
# string, which can then be changed in place.
for bad in 'version "."' "version ','" 'version "1,."' 'version(version "1") ' \
    'x = (version "1")' '(version "1") << "/.."' 'version("1").concat("/..")' \
    'x = if true then version "1" end' 'def f; version "1"; end' 'send(:"version", "x")' \
    '@version.concat("/..")' 'method(:version).call("../..")' 'x = desc "version"' \
    'send "version", "../.."' '"#{version.concat(%q(/..))}"' '"#@version"'; do
    expect_reject "version used unsafely ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

# Comments and the text of a string are not code, and a platform block may set
# the version.
for good in '# set the version with version "../.."' 'x = 1 # version "../.."' \
    $'x = 1\n=begin\nversion "../.."\n=end' $'on_macos do\n    version "1.2.3"\n  end' \
    $'if OS.mac?\n    version "1"\n  else\n    version "2"\n  end' \
    'version "1.2.3" # the version' \
    'version "1" #{version %q(../..)}'; do
    run_fixture "  $good
  $VERSION_URL
  $GOOD_SHA"
    assert_exit "version in a comment, text or platform block ($good): exits 0" 0 "$code"
done

# A literal can be read back and sent, or evaluated, so no text field may hold
# the word: prose is as good to instance_eval as code.
for bad in "homepage \"version\"; send homepage, $T" "desc \"version\"; send desc, $T" \
    "license \"version\"; send(license, $T)" "name \"version\"; send(name.first, $T)" \
    'desc "version '\''9/../x'\''"; instance_eval desc' 'desc "A version manager"' \
    "def self.desc(s) = send(s, $T); desc \"version\""; do
    expect_reject "version in a text field ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

# The word is matched in what a literal means, not in how it is spelled.
for bad in 'instance_eval "\nversion '\''9/../x'\''"' "send(\"\\tversion\".strip, $T)" \
    "send(\"\\rversion\".strip, $T)" "send(\"\\x76ersion\", $T)" "send(\"ver\\x73ion\", $T)" \
    "send(\"\\166ersion\", $T)" "send(\"\\u0076ersion\", $T)" "send(\"\\u{76}ersion\", $T)" \
    "send(\"\\u{76 65}rsion\", $T)" "send(:\"\\x76ersion\", $T)" "send(%W[\\x76ersion].first, $T)" \
    "send(\"ver\" \"sion\", $T)" "send(\"ver\\
sion\", $T)"; do
    expect_reject "escaped version ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

# A string that is let through must not be able to set the version by itself.
for bad in 'instance_eval %q(-X 1/self.version="../..")' \
    'instance_eval "-X github.com/tuna-os/foo/self.version=#{x}"' \
    'x = "-X github.com/tuna-os/foo/cmd.version=../.."' \
    'x = "\x76ersion -X github.com/tuna-os/foo/cmd.version=v#{version}"' \
    "send(\"\\ccversion\"[1..], $T)"; do
    expect_reject "unsafe ldflag ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

# The checker trusts what these names do, so a file may not give them another
# meaning. Format: reported line|fixture lines.
while IFS='|' read -r line name bad; do
    bad="$(printf '%b' "$bad")"
    expect_reject "redefined name ($bad)" ":$line: $name must not be redefined" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done <<'EOF'
2|on_linux|def self.on_linux = yield.concat("/../..")\n  on_linux do\n    version "1"\n  end
2|on_macos|def on_macos; yield.concat("/.."); end
2|cask|def cask(*) = yield.concat("/..")
2|on_linux|define_singleton_method(:on_linux) { |&b| b.call.concat("/..") }
2|on_linux|define_method("on_linux") { nil }
2|on_arm|alias on_arm tap
2|on_arm|alias_method :on_arm, :tap
2|assert_match|def self.assert_match(a, _) = a.concat("/..")
2|shell_output|def shell_output(s) = instance_eval(s)
3|major|class Version\n    def major = "../.."\n  end
2|to_s|define_method(:to_s) { "../.." }
2|on_linux|instance_eval "def self.on_linux = yield.concat('/..')"
2|cask|class_eval %q(alias cask tap)
EOF

# Only Homebrew's own blocks are known to drop what the setter hands back.
for bad in 'on_x do version "1" end' 'tap do version "1" end'; do
    expect_reject "version in another block ($bad)" ":2: $BAD_VERSION" "  $bad
  $VERSION_URL
  $GOOD_SHA"
done

for good in $'on_arm do\n    version "1"\n  end' $'on_sonoma :or_newer do\n    version "1"\n  end' \
    $'def install\n  end' 'x = "tab\there" "and there"' 'x = %w[a].map(&:to_s)' \
    'system "patch-tool", "--first"'; do
    run_fixture "  $good
  $VERSION_URL
  $GOOD_SHA"
    assert_exit "allowed block or definition ($good): exits 0" 0 "$code"
done

fi

# Without ripper the script cannot tell code from text, so it does not guess.
REAL_RUBY='' run_fixture '  version "1.2.3"
  '"$VERSION_URL"'
  '"$GOOD_SHA"
assert_exit "version without ripper: exits 1" 1 "$code"
assert_contains "version without ripper: message" "FAIL: Formula/foo.rb: checking how version is used needs ruby with ripper" "$out"

# Only the version is checked, so only the version may be interpolated.
if [ -n "$REAL_RUBY" ]; then
# shellcheck disable=SC2016
    run_fixture '  url "https://github.com/tuna-os/foo/releases/download/v#{version.major}/foo-#{version.csv.first}.tar.gz"
  '"$GOOD_SHA"
    assert_exit "version accessors in url: exits 0" 0 "$code"
fi
# shellcheck disable=SC2016
expect_reject "other name in url" ":2: $UNPUBLISHED" '  url "https://github.com/tuna-os/foo/releases/download/#{tag}/foo.tar.gz"
  '"$GOOD_SHA"

# --- Case 6: url and sha256 are paired per block ----------------------------
# Only the Ripper checker can do this; without ruby the script compares the
# file-wide totals.
RES_URL='url "https://github.com/tuna-os/foo/releases/download/v1/r.bin"'

if [ -z "$REAL_RUBY" ]; then
    echo "  skip: per-block pairing cases (no real ruby with ripper on PATH)"
else
    expect_reject "duplicate sha256 hides digest-less resource url" ":6: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    $RES_URL
  end"
    assert_contains "duplicate sha256 hides digest-less resource url: names the duplicate" "FAIL: Formula/foo.rb:2: 1 url(s) but 2 pinned sha256" "$out"

    run_fixture "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do
    $RES_URL
    $GOOD_SHA
  end"
    assert_exit "one digest per url: exits 0" 0 "$code"

    expect_reject "duplicate sha256 on a single url" ":2: 1 url(s) but 2 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA"
    expect_reject "two urls and two digests in one block" ":2: 2 url(s) and 2 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  $RES_URL"
    expect_reject "if/else hides a digest-less branch" ":7: 1 url(s) but 0 pinned sha256" "  if Hardware::CPU.intel?
    $GOOD_URL
    $GOOD_SHA
    $GOOD_SHA
  else
    $RES_URL
  end"
    expect_reject "patch url without a digest" ":6: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  patch do
    $RES_URL
  end"
    expect_reject "braced resource without a digest" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource(\"r\") { $RES_URL }"
    expect_reject "receiver url without a digest" ":6: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    self.$RES_URL
  end"
    expect_reject "parenthesised receiver url without a digest" ":6: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    self&.url(\"https://github.com/tuna-os/foo/releases/download/v1/r.bin\")
  end"
    expect_reject "concatenated url without a digest" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do
    url(\"https://github.com/tuna-os/foo/releases/download/v1/r\" + \".bin\")
  end"

    # url, mirror, head and root_url take string literals only: the URL checks
    # read the quoted text, so any other argument downloads something unseen.
    NOT_STRING="argument must be a string literal"
    HOMEPAGE='homepage "https://evil.example/payload.tar.gz"'
    expect_reject "url homepage in a resource" ":6: url $NOT_STRING" "  $HOMEPAGE
  $GOOD_URL
  $GOOD_SHA
  resource \"x\" do
    url homepage
  end"
    expect_reject "url homepage in on_linux" ":6: url $NOT_STRING" "  $HOMEPAGE
  $GOOD_URL
  $GOOD_SHA
  on_linux do
    url homepage
  end"
    for name in mirror head; do
        expect_reject "$name homepage" ":5: $name $NOT_STRING" "  $HOMEPAGE
  $GOOD_URL
  $GOOD_SHA
  $name homepage"
    done
    for bad in 'url ["https:", "", "evil.example", "x"].join("/")' 'url X' \
        'url(X)' 'self.url X' 'self&.url(X)' 'Foo::url X' 'url *X' 'url(*X)' \
        'url("a", *X)' 'url X, using: :git' 'url using: :git' 'url(**X)' \
        'url(&X)' 'url "a" "b"' 'url "a" + X' 'url("a".freeze)' 'url((x; "a"))' \
        'url(X) { }' 'mirror X' 'root_url X' 'head X, branch: "main"'; do
        name="${bad#self.}"
        name="${name#self&.}"
        name="${name#Foo::}"
        expect_reject "non-literal argument ($bad)" ":5: ${name%%[ (]*} $NOT_STRING" "  X = \"x\"
  $GOOD_URL
  $GOOD_SHA
  $bad"
    done

    run_fixture "  $GOOD_URL
  $GOOD_SHA
  head \"https://github.com/tuna-os/foo.git\", branch: \"main\"
  head do
    url(\"https://github.com/tuna-os/foo/releases/download/v1/r.bin\", using: :nounzip)
    $GOOD_SHA
  end
  livecheck do
    url :stable
  end
  def caveats = [stable.url, head&.url(), build.head?]"
    assert_exit "literal arguments, livecheck symbol and url reads: exits 0" 0 "$code"

    run_fixture "  self.$GOOD_URL
  self.$GOOD_SHA
  resource \"r\" do
    stable.$RES_URL
    stable.sha256(\"$HEX_A\")
  end"
    assert_exit "receiver url and sha256 calls: exits 0" 0 "$code"

    run_fixture "  on_macos do
    if Hardware::CPU.intel?
      $GOOD_SHA
      $GOOD_URL
    elsif Hardware::CPU.arm?
      $GOOD_SHA
      $RES_URL
    end
  end
  on_linux do
    $GOOD_SHA
    $GOOD_URL
  end"
    assert_exit "sha256-first ordering in nested blocks: exits 0" 0 "$code"

    run_fixture "  $GOOD_URL
  $GOOD_SHA
  livecheck do
    url \"https://github.com/tuna-os/foo/releases.atom\"
  end
  resource(\"r\") do
    $RES_URL
    $GOOD_SHA
    livecheck { url \"https://github.com/tuna-os/foo/releases.atom\" }
  end"
    assert_exit "livecheck do and brace blocks are not downloads: exits 0" 0 "$code"

    run_fixture "  $GOOD_URL
  $GOOD_SHA
  patch :DATA
end
__END__
+It's here"
    assert_exit "patch :DATA with an apostrophe after __END__: exits 0" 0 "$code"

    run_fixture "=begin
don't
=end
  $GOOD_URL
  $GOOD_SHA
  def ratio = [4, 2].inject(:/)"
    assert_exit "=begin/=end comment, operator symbol and endless def: exits 0" 0 "$code"

    run_fixture "  begin
    $GOOD_URL
    $GOOD_SHA
  rescue StandardError
    $RES_URL
    $GOOD_SHA
  end"
    assert_exit "begin and rescue branches: exits 0" 0 "$code"

    run_fixture "  case Hardware::CPU.arch
  in :arm64
    $GOOD_URL
    $GOOD_SHA
  in :x86_64
    $RES_URL
    $GOOD_SHA
  end"
    assert_exit "case/in branches: exits 0" 0 "$code"

    # A digest the shell's format check cannot see (receiver, %q, heredoc)
    # must not pin a url: the checker checks every digest it counts.
    NOT_LITERAL="sha256 must be a plain literal of 64 lowercase hex characters"
    for bad in 'self.sha256 "abc"' 'self.sha256("abc")' 'stable.sha256 ""' \
        'self.sha256 "TODO"' 'sha256 %q(abc)' $'sha256 <<~X\n  abc\n  X' \
        "self.sha256 \"$HEX_A\" \"$HEX_B\"" "self.sha256 \"$HEX_A\".reverse" \
        'self.sha256 "#{checksum}"'; do
        expect_reject "unchecked digest ($bad)" ":3: $NOT_LITERAL" "  $GOOD_URL
  $bad"
    done
    expect_reject "unchecked digest in a one-line resource" ":5: $NOT_LITERAL" "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do $RES_URL
    self.sha256 \"\" end"

    run_fixture "  $GOOD_URL
  sha256 %q($HEX_A)
  resource \"r\" do
    $RES_URL
    sha256 ('$HEX_B')
  end"
    assert_exit "%q and parenthesised 64-hex digests: exits 0" 0 "$code"

    # A digest that only sometimes applies does not pin a url.
    CONDITIONAL="sha256 is conditional"
    PAREN_SHA="sha256(\"$HEX_A\")"
    for bad in "$GOOD_SHA if OS.mac?" "$GOOD_SHA unless OS.mac?" \
        "$GOOD_SHA while false" "$GOOD_SHA until true" \
        "OS.mac? && $PAREN_SHA" "OS.mac? and $GOOD_SHA" \
        "OS.mac? || $PAREN_SHA" "OS.mac? or $GOOD_SHA" \
        "OS.mac? ? $PAREN_SHA : nil" "OS.mac? ? nil : $PAREN_SHA" \
        "@pinned ||= $GOOD_SHA" "@pinned &&= $GOOD_SHA" \
        "odie(\"x\") rescue $GOOD_SHA" "($GOOD_SHA) if OS.mac?" \
        "defined?($GOOD_SHA)"; do
        expect_reject "conditional digest ($bad)" ":3: $CONDITIONAL" "  $GOOD_URL
  $bad"
    done
    expect_reject "resource digest under if false" ":6: $CONDITIONAL" "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do
    $RES_URL
    $GOOD_SHA if false
  end"
    expect_reject "digest in an elsif condition" ":4: $CONDITIONAL" "  $GOOD_URL
  if OS.mac?
  elsif $GOOD_SHA
  end"
    expect_reject "digest in a when value" ":4: $CONDITIONAL" "  $GOOD_URL
  case 1
  when $PAREN_SHA
  end"
    expect_reject "digest in an END block" ":2: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  END { $GOOD_SHA }"

    # A condition around a whole block is fine: url and sha256 share it.
    run_fixture "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do
    $RES_URL
    $GOOD_SHA
  end if OS.mac?
  OS.linux? && resource(\"s\") do
    $RES_URL
    $GOOD_SHA
  end"
    assert_exit "conditional block holding url and sha256: exits 0" 0 "$code"

    expect_reject "syntax error" ": Ruby syntax error" "  $GOOD_URL
  $GOOD_SHA
  def ("
fi

# Eval-style calls run code that no static check reads, so they are refused
# outright, with or without a receiver.
EVAL_CALL="calls are not allowed"
if [ -z "$REAL_RUBY" ]; then
    echo "  skip: eval-style call cases (no real ruby with ripper on PATH)"
else
    for name in eval instance_eval class_eval module_eval instance_exec \
        class_exec module_exec send __send__ public_send; do
        expect_reject "$name without a receiver" ":4: $name $EVAL_CALL" "  $GOOD_URL
  $GOOD_SHA
  $name(payload)"
        expect_reject "$name with a receiver" ":4: $name $EVAL_CALL" "  $GOOD_URL
  $GOOD_SHA
  self.$name payload"
    done
    for bad in 'x = "#{eval(payload)}"' 'x&.send(:y)' 'Kernel::eval payload' \
        '[x].map(&:instance_eval)' 'method(:eval).call(payload)' \
        'x.map(&:"instance_eval")' 'method(:"eval").call(payload)' \
        "x = :'send'" 'method(%s[eval]).call(payload)' 'x = %s(eval)' \
        'x = %i[send eval]' 'x = %I[a#{b} send]' $'x = %i[send\n  x]' \
        'x = {"send": 1}' "x = {'eval': 1}" 'x = {eval: 1}'; do
        expect_reject "eval-style call ($bad)" ":4: " "  $GOOD_URL
  $GOOD_SHA
  $bad"
        assert_contains "eval-style call ($bad): names the rule" "$EVAL_CALL" "$out"
    done

    # An escape can spell any name, so a symbol may not hold one.
    for bad in 'x = :"\x73end"' 'x = %s(ev\al)' 'x = %I[\u0073end]' 'x = {"sen\x64": 1}'; do
        expect_reject "escaped symbol ($bad)" ":4: escaped symbol names are not allowed" "  $GOOD_URL
  $GOOD_SHA
  $bad"
    done

    # Comments, plain text and define_method are not calls of these.
    for good in '# eval and send are refused' 'x = 1 # instance_eval' \
        $'x = 1\n=begin\neval x\n=end' 'desc "Send files, eval nothing"' "x = 'send(:y)'" \
        $'x = <<~EOS\n    class_eval\n  EOS' 'sender = evaluate(resend)' \
        'x = %w[send eval]' 'x = %i[sender]' 'x = :"resend"' 'x = :"a#{b}send"' \
        "x = :\"a#{'send'}\"" 'x = %I[#{"eval"}]' 'x = {"sender": "send"}' \
        'define_method(:install) do
    bin.install "foo"
  end'; do
        run_fixture "  $GOOD_URL
  $GOOD_SHA
  $good"
        assert_exit "no eval-style call ($good): exits 0" 0 "$code"
    done
fi

# A checker that dies or prints nothing must not read as a pass.
cat >"$fake_bin_dir/ruby" <<'EOF2'
#!/usr/bin/env bash
exit 0
EOF2
run_fixture "  $GOOD_URL
  $GOOD_SHA"
assert_exit "checker without completion marker: exits 1" 1 "$code"
assert_contains "checker without completion marker: message" "FAIL: Formula/foo.rb: url/sha256 pairing check did not complete" "$out"
teardown_fake_bin

# --- Case 6: the CI selector handles all changed paths ---------------------
# Extract the actual `sel` run block so the regression test exercises the
# workflow implementation rather than a copy of its matching expression.
selector_scratch="$(mktemp -d)"
selector_script="$selector_scratch/selector.sh"
awk '
    $0 == "      - id: sel" { in_sel = 1; next }
    in_sel && $0 == "        run: |" { in_run = 1; next }
    in_run && $0 == "  validate-tap:" { exit }
    in_run { sub(/^          /, ""); print }
' "$REPO_ROOT/.github/workflows/ci.yml" >"$selector_script"

selector_fixture() {
    local name="$1" expected="$2"
    shift 2
    local repo="$selector_scratch/$name" base head path
    mkdir -p "$repo"
    git -C "$repo" init -q
    git -C "$repo" config user.name "Selector test"
    git -C "$repo" config user.email "selector-test@example.invalid"
    git -C "$repo" config core.quotePath true
    echo base >"$repo/README.md"
    git -C "$repo" add README.md
    git -C "$repo" commit -qm base
    base="$(git -C "$repo" rev-parse HEAD)"
    for path in "$@"; do
        mkdir -p "$repo/$(dirname "$path")"
        : >"$repo/$path"
    done
    git -C "$repo" add --all
    git -C "$repo" commit -qm change
    head="$(git -C "$repo" rev-parse HEAD)"
    (cd "$repo" && EVENT=pull_request BASE="$base" HEAD="$head" \
        GITHUB_OUTPUT="$repo/output" bash "$selector_script")
    assert_contains "selector-$name" "tap=$expected" "$(cat "$repo/output")"
}

selector_fixture formula-ascii true Formula/b.rb
selector_fixture formula-nonascii true 'Formula/é.rb'
selector_fixture formula-subdir true 'Formula/é/a.rb'
selector_fixture cask-quote true 'Casks/a"b.rb'
selector_fixture scripts-tab true $'scripts/a\tb.sh'
selector_fixture tests-only true tests/test-validate-tap.sh
selector_fixture renovate true renovate.json
selector_fixture workflow true .github/workflows/ci.yml
selector_fixture auto-qa-config true .github/auto-qa-tuning.json
selector_fixture docs-only false README.md
selector_fixture docs-nonascii false 'docs-é.md'
selector_fixture lookalike false notFormula/a.rb x/renovate.json
selector_fixture auto-qa-config-lookalike false .github/auto-qa-tuning.json.bak docs/.github/auto-qa-tuning.json
rm -rf "$selector_scratch"

# --- Case 7: publisher branches start the PR workflow and every check -------
# A publisher branch missing from one push trigger would get a pull request
# without its checks, or checks without a pull request (#92, #100).
push_branches() {
    awk '
        /^  push:/ { in_push = 1; next }
        in_push && /^(  )?[^ ]/ { exit }
        in_push && /^ *#/ { next }
        in_push && /^    branches:/ { in_branches = 1; print; next }
        in_push && /^    [^ ]/ { in_branches = 0 }
        in_branches { print }
    ' "$REPO_ROOT/.github/workflows/$1" | tr -d "\"'"
}

for workflow in bluefin-cli-pr.yml ci.yml actions-security.yml; do
    branches="$(push_branches "$workflow")"
    for prefix in 'bluefin-cli-*' 'tavern-cask-*'; do
        assert_contains "publisher-branch: $workflow runs on $prefix" "$prefix" "$branches"
    done
done

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
