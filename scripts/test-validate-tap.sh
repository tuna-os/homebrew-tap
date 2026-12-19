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
        echo "  FAIL: $desc (expected output to contain: $needle)" >&2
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
  url "https://github.com/tuna-os/a/x.tgz"
  sha256 "3333333333333333333333333333333333333333333333333333333333333333"
  on_linux do
    url "https://github.com/tuna-os/a/y.tgz"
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
    url "https://github.com/tuna-os/a/x.tgz"
    sha256 "3333333333333333333333333333333333333333333333333333333333333333"
  end
  on_linux do
    url "https://github.com/tuna-os/a/y.tgz"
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

# --- Case 2c: every download must be in the org and digest-pinned -----------
# These checks decide what `brew install` fetches and runs, and they need no
# ruby, so none of the cases above reached them. Each fixture breaks exactly
# one rule and sits beside a valid file, so a pass cannot come from the loop
# giving up early and a failure cannot be blamed on the wrong file.
setup_fake_bin
cat >"$fake_bin_dir/ruby" <<'EOF2'
#!/usr/bin/env bash
[ "$1" = "-c" ] || exit 1
echo "Syntax OK"
exit 0
EOF2
chmod +x "$fake_bin_dir/ruby"

run_download_case() {
    # $1 = body of Formula/bad.rb. Sets $out and $code.
    scratch="$(mktemp -d)"
    mkdir -p "$scratch/Formula" "$scratch/Casks"
    cat >"$scratch/Formula/good.rb" <<'EOF2'
class Good < Formula
  url "https://github.com/tuna-os/good/archive/refs/tags/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
end
EOF2
    printf '%s\n' "$1" >"$scratch/Formula/bad.rb"
    out="$(cd "$scratch" && PATH="$fake_bin_dir:$PATH" bash "$SCRIPT" 2>&1)"; code=$?
    rm -rf "$scratch"
}

run_download_case 'class Bad < Formula
  url "https://example.com/bad/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
end'
assert_exit "url-outside-org: exits 1" 1 "$code"
assert_contains "url-outside-org: names file and line" "FAIL: Formula/bad.rb:2: download URL is not under https://github.com/tuna-os/: https://example.com/bad/v1.0.0.tar.gz" "$out"
assert_contains "url-outside-org: still passes the good file" "ok: Formula/good.rb" "$out"

# A prefix match must not be fooled by a lookalike owner.
run_download_case 'class Bad < Formula
  url "https://github.com/tuna-os-evil/bad/archive/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
end'
assert_exit "url-lookalike-org: exits 1" 1 "$code"
assert_contains "url-lookalike-org: reports the URL" "download URL is not under" "$out"

run_download_case 'class Bad < Formula
  url "https://github.com/tuna-os/bad/archive/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  head "https://example.com/bad.git"
end'
assert_exit "head-outside-org: exits 1" 1 "$code"
assert_contains "head-outside-org: names the head line" "Formula/bad.rb:4: download URL is not under" "$out"

run_download_case 'class Bad < Formula
  url "https://github.com/tuna-os/bad/archive/v1.0.0.tar.gz"
  sha256 :no_check
end'
assert_exit "no-check: exits 1" 1 "$code"
assert_contains "no-check: says verification is disabled" "Formula/bad.rb:3: sha256 :no_check disables download verification" "$out"
assert_contains "no-check: also reports no pinned digest" "no pinned sha256" "$out"

run_download_case 'class Bad < Formula
  url "https://github.com/tuna-os/bad/archive/v1.0.0.tar.gz"
  sha256 "abc123"
end'
assert_exit "short-digest: exits 1" 1 "$code"
assert_contains "short-digest: says 64 hex characters" "Formula/bad.rb:3: sha256 must be 64 lowercase hex characters: abc123" "$out"

run_download_case 'class Bad < Formula
  url "https://github.com/tuna-os/bad/archive/v1.0.0.tar.gz"
  sha256 "ABCDEF0000000000000000000000000000000000000000000000000000000000"
end'
assert_exit "uppercase-digest: exits 1" 1 "$code"
assert_contains "uppercase-digest: rejected" "sha256 must be 64 lowercase hex characters" "$out"

run_download_case 'class Bad < Formula
  url "https://github.com/tuna-os/bad/archive/v1.0.0.tar.gz"
end'
assert_exit "missing-digest: exits 1" 1 "$code"
assert_contains "missing-digest: reports the file" "FAIL: Formula/bad.rb: no pinned sha256" "$out"

# The good file alone must not be reported as failed by a neighbour's error.
case "$out" in
    *"FAIL: Formula/good.rb"*)
        echo "  FAIL: missing-digest: good file wrongly reported" >&2
        fail=$((fail + 1)) ;;
    *)
        echo "  ok: missing-digest: good file not reported as failed"
        pass=$((pass + 1)) ;;
esac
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
assert_contains "missing sha256: message" "no pinned sha256" "$out"
teardown_fake_bin

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
