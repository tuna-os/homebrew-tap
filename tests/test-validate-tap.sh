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
[ "$1" = "-c" ] || exit 1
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
[ "$1" = "-c" ] || exit 1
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
[ "$1" = "-c" ] || exit 1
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
[ "$1" = "-c" ] || exit 1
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
teardown_fake_bin

# --- Case 2c: LD_LIBRARY_PATH extended without a guard ---------------------
# An unset variable leaves an empty entry, which the loader reads as the
# current working directory. Only the ${VAR:+...} forms may pass.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-c" ] || exit 1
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
out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
assert_exit "unguarded-library-path: exits 1" 1 "$code"
assert_contains "unguarded-library-path: reports the append" "FAIL: Casks/append.rb:5: LD_LIBRARY_PATH is extended without a guard" "$out"
assert_contains "unguarded-library-path: reports the prepend" "FAIL: Casks/prepend.rb:5: LD_LIBRARY_PATH is extended without a guard" "$out"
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
[ "$1" = "-c" ] || exit 1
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
expect_reject "single-quoted url without its own digest" ":4: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  resource(\"r\") { url 'https://github.com/tuna-os/foo/releases/download/v1/r.bin' }"
expect_reject "duplicate sha256 hides digest-less resource url" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "digest-less self.url inside resource block" ":4: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do
    self.url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "duplicate sha256 hides digest-less self.url resource" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    self.url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "duplicate sha256 hides digest-less stable.url resource" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    stable.url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "duplicate sha256 hides digest-less safe-nav self&.url resource" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    self&.url(\"https://github.com/tuna-os/foo/releases/download/v1/r.bin\")
  end"
expect_reject "duplicate sha256 hides digest-less chained receiver url" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource \"r\" do
    (self).url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "duplicate self.sha256 on a single url" ":1: 1 url(s) but 2 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  self.$GOOD_SHA"
expect_reject "duplicate sha256 on a single url" ":1: 1 url(s) but 2 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA"
expect_reject "duplicate sha256 in if branch hides digest-less else branch" ":6: 1 url(s) but 0 pinned sha256" "  if Hardware::CPU.intel?
    $GOOD_URL
    $GOOD_SHA
    $GOOD_SHA
  else
    url \"https://github.com/tuna-os/foo/releases/download/v1/arm.bin\"
  end"
expect_reject "duplicate sha256 hides digest-less patch url" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  patch do
    url \"https://github.com/tuna-os/foo/releases/download/v1/fix.patch\"
  end"
expect_reject "two urls and two digests in the same block" ":1: 2 url(s) and 2 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  url \"https://github.com/tuna-os/foo/releases/download/v1/other.tgz\""
expect_reject "sha256 outside on_linux block" ":3: 1 url(s) but 0 pinned sha256" "  $GOOD_SHA
  on_linux do
    $GOOD_URL
  end"
expect_reject "duplicate sha256 hides digest-less braced resource" ":5: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  $GOOD_SHA
  resource(\"r\") { url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\" }"
expect_reject "malformed digest in a block" ":4: sha256 must be 64 lowercase hex characters: abc" "  $GOOD_URL
  $GOOD_SHA
  resource(\"r\") { $GOOD_URL; sha256('abc') }"
expect_reject "malformed self.sha256 digest in a block" ":4: sha256 must be 64 lowercase hex characters: abc" "  $GOOD_URL
  $GOOD_SHA
  resource(\"r\") { self.url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"; self.sha256('abc') }"
expect_reject "append without space before << hides digest-less resource" ":8: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    args = []
    args<<\"--x\"
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "append with space before << on local var hides digest-less resource" ":8: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    args = []
    args <<\"--x\"
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "append identifier without space before << hides digest-less resource" ":8: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    args = []
    args<<foo
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "append without space before << (method call) hides digest-less resource" ":7: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    args<<\"--x\"
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "division without space after / on local var hides digest-less resource" ":8: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    a = 10
    x = a /2
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "division without space after / on number hides digest-less resource" ":7: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    x = 10 /2
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "modulo without space after % on local var hides digest-less resource" ":8: 1 url(s) but 0 pinned sha256" "  $GOOD_URL
  $GOOD_SHA
  def install
    a = 10
    x = a %i+2
  end
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
  end"
expect_reject "unterminated heredoc fails closed" ":5: unterminated heredoc (EOS)" "  $GOOD_URL
  $GOOD_SHA
  def install
    puts <<~EOS
      never closed
  end"
expect_reject "unterminated string fails closed" ":5: unterminated string or literal" "  $GOOD_URL
  $GOOD_SHA
  def install
    x = \"never closed
  end"
expect_reject "unterminated interpolation fails closed" ":5: unterminated string interpolation" "  $GOOD_URL
  $GOOD_SHA
  def install
    x = \"hello #{1 + 2
  end"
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
  resource("r") { url('"'https://github.com/tuna-os/foo/releases/download/v#{version}/r.bin'"'); '"$GOOD_SHA"' }'
assert_exit "comment, homepage, git head, feed, bottle, block resource: exits 0" 0 "$code"

run_fixture "  $GOOD_URL
  $GOOD_SHA
  resource \"r\" do
    url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
    $GOOD_SHA
  end
  patch do
    url \"https://github.com/tuna-os/foo/releases/download/v1/fix.patch\"
    $GOOD_SHA
  end
  on_macos do
    if Hardware::CPU.intel?
      $GOOD_SHA
      url \"https://github.com/tuna-os/foo/releases/download/v1/darwin-amd64.tgz\"
    elsif Hardware::CPU.arm?
      $GOOD_SHA
      url \"https://github.com/tuna-os/foo/releases/download/v1/darwin-arm64.tgz\"
    end
  end
  livecheck do
    url \"https://github.com/tuna-os/foo/releases.atom\"
  end"
assert_exit "resource, patch, sha256-first if/elsif, and livecheck each paired: exits 0" 0 "$code"

run_fixture "  self.$GOOD_URL
  self.$GOOD_SHA
  resource \"r\" do
    stable.url \"https://github.com/tuna-os/foo/releases/download/v1/r.bin\"
    stable.$GOOD_SHA
  end
  patch do
    self&.url(\"https://github.com/tuna-os/foo/releases/download/v1/fix.patch\")
    self&.sha256(\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\")
  end
  self.livecheck do
    self.url \"https://github.com/tuna-os/foo/releases.atom\"
  end
  def self.url
    \"ignored\"
  end
  def install
    puts stable.url
  end"
assert_exit "receiver url, sha256, livecheck, getter, and def self.url: exits 0" 0 "$code"

# shellcheck disable=SC2016
run_fixture '  '"$GOOD_URL"'
  '"$GOOD_SHA"'
  livecheck { url "https://github.com/tuna-os/foo/releases.atom" }
  def install
    bin.install "foo" if OS.linux?
    rm "tmp" unless File.exist?("keep")
    x = bin/"foo"
    y = x.gsub(%r{#keep}, "ok")
  end
  caveats <<~EOS
    if true
      url "https://github.com/tuna-os/foo/releases/download/v1/example.tgz"
      sha256 "bad"
    end
  EOS'
assert_exit "braced livecheck, postfix if/unless, %r{#}, division, and heredoc keywords: exits 0" 0 "$code"

# shellcheck disable=SC2016
run_fixture '  '"$GOOD_URL"'
  '"$GOOD_SHA"'
  class << self
    def helper(args)
      args <<"--x"
    end
  end
  class <<self
  end
  def install
    args = []
    args<<"--x"
    args <<"--x"
    args<<foo
    n = 10
    q = n /2
    r = n %i+2
    return <<~EOS
      url "https://github.com/tuna-os/foo/releases/download/v1/ignored.tgz"
    EOS
  end
  puts %(hello #{name})'
assert_exit "shift/append, compact division/modulo, singleton class, return heredoc, and cmd %(): exits 0" 0 "$code"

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
teardown_fake_bin

# --- Case 5a: awk scanner failures must fail closed -------------------------
# A failing, missing, or truncated awk invocation must never leave a file
# marked ok; both the bottle sha256 scanner and the structural url/sha256
# block scanner must fail closed with exit 1 and an error message.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-c" ] || exit 1
echo "Syntax OK"
exit 0
EOF
chmod +x "$fake_bin_dir/ruby"
REAL_AWK="$(command -v awk)"

run_with_awk_stub() {
    local stub_body="$1" formula_body="$2"
    printf '%s\n' "$stub_body" >"$fake_bin_dir/awk"
    chmod +x "$fake_bin_dir/awk"
    run_fixture "$formula_body"
}

run_with_awk_stub '#!/usr/bin/env bash
exit 2' "  $GOOD_URL
  url \"https://github.com/tuna-os/foo/releases/download/v1/other.tgz\""
assert_exit "failing awk stub (exit 2): exits 1" 1 "$code"
assert_contains "failing awk stub (exit 2): reports failure" "FAIL: Formula/foo.rb:" "$out"

run_with_awk_stub '#!/usr/bin/env bash
exit 0' "  $GOOD_URL
  url \"https://github.com/tuna-os/foo/releases/download/v1/other.tgz\""
assert_exit "silent awk stub (exit 0 without output): exits 1" 1 "$code"
assert_contains "silent awk stub (exit 0 without output): reports failure" "FAIL: Formula/foo.rb:" "$out"

run_with_awk_stub "#!/usr/bin/env bash
if [ -n \"\${START_RE:-}\" ]; then
    exec \"$REAL_AWK\" \"\$@\"
fi
exit 2" "  $GOOD_URL
  url \"https://github.com/tuna-os/foo/releases/download/v1/other.tgz\""
assert_exit "failing structural awk stub only: exits 1" 1 "$code"
assert_contains "failing structural awk stub only: names scanner failure" "FAIL: Formula/foo.rb: url/sha256 block scanner failed" "$out"

run_with_awk_stub "#!/usr/bin/env bash
if [ -n \"\${START_RE:-}\" ]; then
    exit 2
fi
exec \"$REAL_AWK\" \"\$@\"" "  $GOOD_URL
  $GOOD_SHA
  bottle do
    root_url \"https://github.com/tuna-os/foo/releases/download/v1\"
    sha256 sonoma: \"zzz\"
  end"
assert_exit "failing bottle awk stub only: exits 1" 1 "$code"
assert_contains "failing bottle awk stub only: names bottle scanner failure" "FAIL: Formula/foo.rb: bottle sha256 scanner failed" "$out"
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
