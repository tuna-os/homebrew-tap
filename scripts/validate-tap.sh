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

    # url and head both name something Homebrew fetches. Keeping them inside
    # the org means a repointed download cannot pass review as a digest bump.
    while IFS= read -r entry; do
        line_number="${entry%%:*}"
        url="$(printf '%s' "${entry#*:}" | grep -oE '[a-z]+://[^"]+' | head -n 1 || true)"
        case "$url" in
            "$ALLOWED_URL_PREFIX"*) ;;
            *) fail "$file:$line_number: download URL is not under $ALLOWED_URL_PREFIX: ${url:-<unparsed>}" ;;
        esac
    done < <(grep -nE '^[[:space:]]*(url|head)[[:space:]]+"' "$file" || true)

    # sha256 :no_check turns off download verification entirely.
    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: sha256 :no_check disables download verification"
    done < <(grep -nE '^[[:space:]]*sha256[[:space:]]+:no_check' "$file" || true)

    while IFS= read -r entry; do
        digest="$(printf '%s' "${entry#*:}" | grep -oE '"[^"]*"' | head -n 1 | tr -d '"')"
        if ! printf '%s' "$digest" | grep -qE '^[0-9a-f]{64}$'; then
            fail "$file:${entry%%:*}: sha256 must be 64 lowercase hex characters: $digest"
        fi
    done < <(grep -nE '^[[:space:]]*sha256[[:space:]]+"' "$file" || true)

    # Every url needs a digest of its own; one sha256 anywhere in the file
    # must not cover a second url.
    # A livecheck block's url names a page to poll, not a download.
    url_count="$(awk '
        /^[[:space:]]*livecheck[[:space:]]+do/ { skip = 1; next }
        skip && /^[[:space:]]*end[[:space:]]*$/ { skip = 0; next }
        !skip && /^[[:space:]]*url[[:space:]]+"/ { n++ }
        END { print n + 0 }' "$file")"
    sha_count="$(grep -cE '^[[:space:]]*sha256[[:space:]]+"' "$file" || true)"
    if [ "$sha_count" -eq 0 ] || [ "$url_count" -ne "$sha_count" ]; then
        fail "$file: $url_count url line(s) but $sha_count pinned sha256 line(s) — every download must be digest-pinned"
    fi

    # A launcher that extends LD_LIBRARY_PATH with a bare "$LD_LIBRARY_PATH"
    # leaves an empty entry when the variable is unset, and the loader reads
    # an empty entry as the current working directory.
    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: LD_LIBRARY_PATH is extended without a guard (an unset variable puts the working directory on the library path); use \${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
    done < <(grep -nE '(^|[^+]):\$\{?LD_LIBRARY_PATH\}?|\$\{?LD_LIBRARY_PATH\}?:([^+}-]|$)' "$file" || true)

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
