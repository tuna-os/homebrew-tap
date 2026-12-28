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

# A URL literal with the call that carries it, if any; or a download call
# whose quoted argument has no scheme.
SCHEME_RE='[A-Za-z][A-Za-z0-9+.-]*://'
URL_RE="((^|[^A-Za-z0-9_])[a-z_]+[[:space:](]*[\"'])?${SCHEME_RE}[^\"'[:space:]]*"
URL_RE+="|(^|[^A-Za-z0-9_])(url|mirror|root_url|head)[[:space:](]+[\"'][^\"']*"
CALL_RE="^[^A-Za-z0-9_]?([a-z_]+)[[:space:](]*[\"'](.*)\$"

# The org prefix alone is not enough: GitHub also serves unmerged pull request
# commits under it (/archive/<commit>, /raw/<commit>, /archive/refs/pull/<n>).
# Release assets (or their directory, for a bottle root_url), tag archives and
# the release feed a livecheck polls all need write access to the repository.
SEGMENT_RE='([A-Za-z0-9._+~-]|#\{[a-z_.]+\})+'
REPO_RE="^${ALLOWED_URL_PREFIX}[A-Za-z0-9._-]+(\\.git)?\$"
PUBLISHED_RE="^${ALLOWED_URL_PREFIX}[A-Za-z0-9._-]+/(releases/download/${SEGMENT_RE}(/${SEGMENT_RE})?"
PUBLISHED_RE+="|archive/refs/tags/${SEGMENT_RE}\\.(tar\\.gz|zip)|releases\\.atom)\$"
DOT_SEGMENT_RE='/\.{1,2}(/|$)|%2[Ee]'
download_status=0

fail() {
    echo "  FAIL: $1" >&2
    download_status=1
}

while IFS= read -r -d '' file; do
    file_status="$download_status"

    # Comments download nothing. Blank them but keep the line numbers. After
    # code, only a quote-free comment is removed, so a "#" inside a string
    # cannot hide the rest of its line.
    code="$(sed -E -e 's/^[[:space:]]*#.*//' -e "s/[[:space:]]#[[:space:]][^\"']*\$//" "$file")"

    # Read every URL literal, whatever call or quoting carries it (url, head,
    # mirror, root_url, ...), plus download calls whose argument has no scheme.
    # Keeping them inside the org means a repointed download cannot pass
    # review as a digest bump. Only homepage may point elsewhere.
    while IFS= read -r entry; do
        line_number="${entry%%:*}"
        url="${entry#*:}"
        call=""
        if [[ "$url" =~ $CALL_RE ]]; then
            call="${BASH_REMATCH[1]}"
            url="${BASH_REMATCH[2]}"
        fi
        [ "$call" != "homepage" ] || continue

        if [[ "$url" != "$ALLOWED_URL_PREFIX"* ]]; then
            fail "$file:$line_number: download URL is not under $ALLOWED_URL_PREFIX: ${url:-<unparsed>}"
        elif [[ "$url" =~ $DOT_SEGMENT_RE ]]; then
            fail "$file:$line_number: download URL has a dot segment: $url"
        elif [[ "$url" =~ $REPO_RE ]] && [ "$call" = "head" ]; then
            : # a head build follows a branch by design
        elif [[ "$url" == *.git ]]; then
            fail "$file:$line_number: git download cannot be digest-pinned: $url"
        elif ! [[ "$url" =~ $PUBLISHED_RE ]]; then
            fail "$file:$line_number: download URL is not a release asset or tag archive: $url"
        fi
    done < <(grep -noE "$URL_RE" <<<"$code" || true)

    # sha256 :no_check turns off download verification entirely.
    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: sha256 :no_check disables download verification"
    done < <(grep -nE ':no_check' <<<"$code" || true)

    sha_count=0
    while IFS= read -r entry; do
        sha_count=$((sha_count + 1))
        digest="${entry##*[\"\']}"
        if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
            fail "$file:${entry%%:*}: sha256 must be 64 lowercase hex characters: $digest"
        fi
    done < <(grep -noE "(^|[;{])[[:space:]]*sha256[[:space:](]*[\"'][^\"']*" <<<"$code" || true)

    # A bottle digest is a hash, sha256 [cellar: ..., ]<platform>: "<digest>",
    # which brew verifies like any other download. Check every quoted digest
    # but leave it out of sha_count: a bottle has no url to pair it with. A
    # quoted cellar: path is not a digest. A trailing comma continues the hash
    # on the next line, and the finding keeps the line the sha256 starts on.
    while IFS= read -r entry; do
        line_number="${entry%%:*}"
        entry="${entry#*:}"
        while IFS= read -r pair; do
            digest="${pair#*[\"\']}"
            digest="${digest%[\"\']}"
            if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
                fail "$file:$line_number: sha256 must be 64 lowercase hex characters: $digest"
            fi
        done < <(grep -oE "[A-Za-z_][A-Za-z0-9_]*:[[:space:]]*[\"'][^\"']*[\"']" <<<"sha256${entry#*sha256}" |
            grep -vE '^cellar:' || true)
    done < <(awk '
        pending { buf = buf " " $0; if ($0 !~ /,[[:space:]]*$/) { print start ":" buf; pending = 0 }; next }
        /(^|[;{])[[:space:]]*sha256[[:space:](]*[A-Za-z_][A-Za-z0-9_]*:/ {
            if ($0 ~ /,[[:space:]]*$/) { pending = 1; start = NR; buf = $0 } else print NR ":" $0
        }
        END { if (pending) print start ":" buf }' <<<"$code")

    # Every url needs a digest of its own; one sha256 anywhere in the file
    # must not cover a second url.
    # A livecheck block's url names a page to poll, not a download.
    url_count="$(awk '
        /^[[:space:]]*livecheck[[:space:]]+do/ { skip = 1; next }
        skip && /^[[:space:]]*end[[:space:]]*$/ { skip = 0; next }
        !skip { n += gsub(/(^|[^A-Za-z0-9_])url[[:space:](]*["\047][A-Za-z]+:\/\//, "") }
        END { print n + 0 }' <<<"$code")"
    if [ "$sha_count" -eq 0 ] || [ "$url_count" -ne "$sha_count" ]; then
        fail "$file: $url_count url(s) but $sha_count pinned sha256 digest(s) — every download must be digest-pinned"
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
