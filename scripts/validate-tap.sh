#!/usr/bin/env bash
set -euo pipefail

if command -v ruby >/dev/null 2>&1; then
    echo "Checking Ruby syntax for formulas and casks using ruby -c..."
    # One ruby -c per file, deliberately. `ruby -c a.rb b.rb` does NOT check
    # both: ruby parses the first argument and passes the rest through as
    # ARGV, so it prints a single "Syntax OK" and exits 0 even when every
    # later file is malformed. Batching with `-exec ... +` therefore validated
    # only whichever file find happened to list first.
    status=0
    while IFS= read -r -d '' file; do
        if ruby -c "$file" >/dev/null; then
            echo "  ok: $file"
        else
            echo "  FAIL: $file" >&2
            status=1
        fi
    done < <(find Formula Casks -name "*.rb" -type f -print0)

    if [ "$status" -ne 0 ]; then
        echo "Syntax validation failed." >&2
        exit 1
    fi
elif command -v brew >/dev/null 2>&1; then
    echo "Checking formulas and casks using brew readall..."
    brew readall --aliases
else
    echo "WARNING: Neither ruby nor brew found; skipping syntax check." >&2
fi

# Syntax is not the part of a tap that carries security weight: every url and
# sha256 here decides what a `brew install` downloads and runs. These checks
# need no ruby or brew, so they run even when the syntax check above was
# skipped.
echo "Checking download URLs and digests..."

ALLOWED_URL_PREFIX="https://github.com/tuna-os/"
download_status=0

fail() {
    echo "  FAIL: $1" >&2
    download_status=1
}

while IFS= read -r -d '' file; do
    file_status="$download_status"

    # Every URL literal names something Homebrew can fetch: url, head, mirror,
    # a bottle's root_url. Keeping them inside the org means a repointed
    # download cannot pass review as a digest bump. The check reads the
    # literals, not the call that carries them, so url '...', url("...") and
    # a second statement on the line are covered too. Two kinds of line are
    # skipped: a comment, and a line that holds only `homepage "..."`, which
    # is never fetched.
    while IFS= read -r entry; do
        line_number="${entry%%:*}"
        while IFS= read -r url; do
            case "$url" in
                # curl removes dot segments before it sends the request, so
                # .../tuna-os/../other/... starts with the prefix and still
                # downloads from another owner.
                */../*|*/./*|*/..|*/.|*%2[eE]*)
                    fail "$file:$line_number: download URL has a dot segment, so its prefix does not name the owner: $url" ;;
                "$ALLOWED_URL_PREFIX"*)
                    if ! printf '%s' "${url#"$ALLOWED_URL_PREFIX"}" | grep -qE \
                        '^[A-Za-z0-9._-]+(\.git|/releases\.atom|/releases/download/.+/[^/]+|/archive/refs/tags/.+\.(tar\.gz|zip))$'; then
                        fail "$file:$line_number: download URL is not a release asset or a tag archive (GitHub serves pull request commits under the same prefix): $url"
                    fi ;;
                *) fail "$file:$line_number: download URL is not under $ALLOWED_URL_PREFIX: $url" ;;
            esac
            case "$url" in
                *.git)
                    if ! printf '%s' "${entry#*:}" | grep -qE '^[[:space:]]*head[[:space:]]'; then
                        fail "$file:$line_number: git download cannot be digest-pinned; use a release or tag archive: $url"
                    fi ;;
            esac
        done < <(printf '%s\n' "${entry#*:}" | grep -oE "[A-Za-z][A-Za-z0-9+.-]*://[^\"' )]*")
    done < <(grep -nE '[A-Za-z][A-Za-z0-9+.-]*://' "$file" \
        | grep -vE '^[0-9]+:[[:space:]]*(#|homepage[[:space:]]+"[^"]*"[[:space:]]*$)' || true)

    # sha256 :no_check turns off download verification entirely, wherever on
    # the line it stands.
    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: sha256 :no_check disables download verification"
    done < <(grep -nE ':no_check' "$file" | grep -vE '^[0-9]+:[[:space:]]*#' || true)

    while IFS= read -r entry; do
        digest="$(printf '%s' "${entry#*:}" | grep -oE '"[^"]*"' | head -n 1 | tr -d '"')"
        if ! printf '%s' "$digest" | grep -qE '^[0-9a-f]{64}$'; then
            fail "$file:${entry%%:*}: sha256 must be 64 lowercase hex characters: $digest"
        fi
    done < <(grep -nE '^[[:space:]]*sha256[[:space:]]+"' "$file" || true)

    if ! grep -qE '^[[:space:]]*sha256[[:space:]]+"' "$file"; then
        fail "$file: no pinned sha256 — every download must be digest-pinned"
    fi

    if [ "$download_status" -eq "$file_status" ]; then
        echo "  ok: $file"
    fi
done < <(find Formula Casks -name "*.rb" -type f -print0)

# A formula that GoReleaser generates has one publisher: the upstream release.
# config:recommended turns on Renovate's homebrew manager for every
# Formula/*.rb, and that manager rewrites only the first url and sha256 in a
# file. In a multi-platform generated formula that is one platform's binary,
# which it would replace with a source tarball. Each generated formula must
# therefore be disabled for Renovate by a packageRules entry in renovate.json.
echo "Checking that Renovate cannot edit generated formulae..."
renovate_rules=""
if [ -f renovate.json ]; then
    # Rule objects hold no nested objects, so the innermost {...} groups of the
    # file with its newlines removed are the rules.
    renovate_rules="$(tr -d '\n' <renovate.json | grep -oE '\{[^{}]*\}' || true)"
fi

while IFS= read -r -d '' file; do
    grep -q 'generated by GoReleaser' "$file" || continue
    if printf '%s\n' "$renovate_rules" |
        grep -F "\"$file\"" |
        grep -F '"matchFileNames"' |
        grep -qE '"enabled"[[:space:]]*:[[:space:]]*false'; then
        echo "  ok: $file"
    else
        fail "$file: generated by GoReleaser but not disabled for Renovate; add a renovate.json packageRules entry with \"matchFileNames\": [\"$file\"] and \"enabled\": false"
    fi
done < <(find Formula -name "*.rb" -type f -print0)

if [ "$download_status" -ne 0 ]; then
    echo "Download or Renovate-scope validation failed." >&2
    exit 1
fi

echo "All formulas and casks passed syntax and download validation."
