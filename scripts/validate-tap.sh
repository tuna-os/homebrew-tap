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
# Only the version may be interpolated: its value is checked below.
SEGMENT_RE='([A-Za-z0-9._+~-]|#\{version(\.[a-z0-9_]+)*\})+'
REPO_RE="^${ALLOWED_URL_PREFIX}[A-Za-z0-9._-]+(\\.git)?\$"
PUBLISHED_RE="^${ALLOWED_URL_PREFIX}[A-Za-z0-9._-]+/(releases/download/${SEGMENT_RE}(/${SEGMENT_RE})?"
PUBLISHED_RE+="|archive/refs/tags/${SEGMENT_RE}\\.(tar\\.gz|zip)|releases\\.atom)\$"
DOT_SEGMENT_RE='/\.{1,2}(/|$)|%2[Ee]'
download_status=0

# A url that interpolates the version is only as safe as its value: "../" there
# leaves the org while the url text still looks right. Ruby can set it from too
# many places to list, so it is the other way round: the forms below are removed
# from a copy of the file, and any "version" left over fails.
#
# The one way to set it: a line of its own holding a literal with no two dots
# in a row, or :latest, optionally under a platform condition.
SAFE_CHARS='[A-Za-z0-9_+,~-]+'
SAFE_VERSION="(\\.|(\\.?${SAFE_CHARS})+\\.?)"
SAFE_VERSION_ARG="(\"${SAFE_VERSION}\"|'${SAFE_VERSION}'|:latest)"
PLATFORM_RE='(OS\.(mac|linux)|Hardware::CPU\.(arm|intel))\?'
SET_RE="^[[:space:]]*version([[:space:]]*\\([[:space:]]*${SAFE_VERSION_ARG}[[:space:]]*\\)|[[:space:]]*${SAFE_VERSION_ARG})"
SET_RE+="([[:space:]]+(if|unless)[[:space:]]+${PLATFORM_RE})?[[:space:]]*(#([^{].*)?)?\$"
# Accessors an interpolation may read: none can add a slash or a dot.
ACCESSOR_RE='\.(major_minor_patch|major_minor|major|minor|patch|before_comma|after_comma|csv|first|last|second|third|to_s|no_dots)'

# Prints <line>:<text> for each line that uses "version" any other way.
unsafe_version_lines() {
    local number
    while IFS= read -r number; do
        printf '%s:%s\n' "$number" "$(sed -n "${number}p" "$1")"
    done < <(
        # Whole-line comments are blanked, but not a "#{" line: inside a
        # multi-line string that is code. In order: the statement above,
        # interpolated reads, a test's assert_match version.to_s (elsewhere
        # to_s can hand out the stored string, to be changed in place), a
        # shell_output command ending in --version or " version", a Go -X
        # ldflag, a plain text field.
        sed -E \
            -e 's/^[[:space:]]*#([^{].*)?$//' \
            -e "s/${SET_RE}/@set/" \
            -e "s/#\\{version(${ACCESSOR_RE})*\\}/@/g" \
            -e 's/#\{bin\}/@/g' \
            -e 's/(assert_match[[:space:](]+)version\.to_s,/\1@,/g' \
            -e "s/shell_output\\(\"[^\"'\\\\#{}]*[ /-]version\"\\)/@/g" \
            -e 's#(-X [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+\.)version=#\1@=#g' \
            -e 's/^[[:space:]]*(desc|name|homepage|license)[[:space:]]+"([^"\\#]|#[^{"\\])*"[[:space:]]*$//' \
            "$1" |
            awk '
                # A leading .method continues the statement before it.
                /^@set$/ { set = 1; next }
                /^[[:space:]]*$/ { next }
                (set && /^[[:space:]]*&?\./) || /(^|[^A-Za-z0-9_])version([^A-Za-z0-9_]|$)/ { print NR }
                { set = 0 }'
    )
}

# Where a sha256 statement can start: at the start of a line or after ; or {.
SHA256_START_RE='(^|[;{])[[:space:]]*sha256'

fail() {
    echo "  FAIL: $1" >&2
    download_status=1
}

# Pairing each url with its own sha256 block by block takes a Ruby parser.
# Without one (a brew-only machine) only the file-wide totals are compared.
# No dirname here: this line also runs with an empty PATH.
script_dir="${BASH_SOURCE[0]%/*}"
[ "$script_dir" != "${BASH_SOURCE[0]}" ] || script_dir="."
PAIR_CHECKER="$script_dir/pair-downloads.rb"
PAIR_DONE="pair-downloads: done"
pair_with_ruby=0
if command -v ruby >/dev/null 2>&1 && ruby -e 'require "ripper"' >/dev/null 2>&1; then
    pair_with_ruby=1
else
    echo "WARNING: no ruby with ripper; comparing url and sha256 totals per file, not per block." >&2
fi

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

    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: version must be a plain literal of [A-Za-z0-9._+,~-] without two dots in a row, on a line of its own, and otherwise only read: ${entry#*:}"
    done < <(unsafe_version_lines "$file")

    # sha256 :no_check turns off download verification entirely.
    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: sha256 :no_check disables download verification"
    done < <(grep -nE ':no_check' <<<"$code" || true)

    # A plain sha256 "<digest>" pins the url before it. The legacy bottle
    # spelling sha256 "<digest>" => :sonoma pins a bottle, which has no url,
    # so it is not counted here; the scan below checks it.
    sha_count=0
    while IFS= read -r entry; do
        sha_count=$((sha_count + 1))
        digest="${entry##*[\"\']}"
        if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
            fail "$file:${entry%%:*}: sha256 must be 64 lowercase hex characters: $digest"
        fi
    done < <(sed -E "s/(sha256[[:space:](]*)[\"'][^\"']*[\"'][[:space:]]*=>/\\1=>/g" <<<"$code" |
        grep -noE "${SHA256_START_RE}[[:space:](]*[\"'][^\"']*" || true)

    # A bottle digest is a hash that brew verifies like any other download:
    #   sha256 [cellar: ..., ]<platform>: "<digest>"
    #   sha256 [cellar: ..., ]"<digest>" => :<platform>
    #   sha256 [cellar: ..., ]:<platform> => "<digest>"
    # Check every quoted digest, but leave it out of sha_count: a bottle has
    # no url to pair it with. The awk joins one sha256 statement, which runs
    # to a ; or } or an unmatched ), and continues past a line end while a
    # ( is open or the line ends in a comma, colon or =>. An unquoted # starts
    # a comment: the rest of the line is not read, and a sha256 named after
    # it is not a statement. It prints
    # <line the statement starts on>:<quoted string> for each quoted string
    # that is not a digest-less part of the hash: a platform key ("p" =>,
    # "p":) or a cellar: path.
    while IFS= read -r entry; do
        digest="${entry#*:}"
        if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
            fail "$file:${entry%%:*}: sha256 must be 64 lowercase hex characters: $digest"
        fi
    done < <(START_RE="$SHA256_START_RE" awk '
        function analyze(   rest, pre, q, post, seen) {
            rest = buf; seen = ""
            while (match(rest, /["\047][^"\047]*["\047]/)) {
                q = substr(rest, RSTART + 1, RLENGTH - 2)
                pre = seen substr(rest, 1, RSTART - 1)
                post = substr(rest, RSTART + RLENGTH)
                seen = pre substr(rest, RSTART, RLENGTH)
                rest = post
                if (post ~ /^:/ || post ~ /^[[:space:]]*=>[[:space:]]*["\047]/) continue
                if (pre ~ /cellar["\047]?[[:space:]]*(:|=>)[[:space:]]*$/) continue
                print start ":" q
            }
            active = 0
        }
        function comment(p,   i, n, c, q) {
            n = length(p)
            for (i = 1; i <= n; i++) {
                c = substr(p, i, 1)
                if (q != "") { if (c == q) q = "" }
                else if (c == "\"" || c == "\047") q = c
                else if (c == "#") return 1
            }
            return 0
        }
        function consume(s,   i, n, c) {
            n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (inq != "") { if (c == inq) inq = "" }
                else if (c == "#") break
                else if (c == "\"" || c == "\047") inq = c
                else if (c == "(") depth++
                else if (c == ")") { if (depth == 0) return i; depth-- }
                else if ((c == ";" || c == "}") && depth == 0) return i
                buf = buf c
            }
            buf = buf " "
            return 0
        }
        function run(s,   t, r) {
            while (s != "") {
                if (!active) {
                    if (!match(s, START_RE)) return
                    if (comment(substr(s, 1, RSTART - 1))) return
                    t = substr(s, RSTART + RLENGTH)
                    if (t != "" && t !~ /^[[:space:](]/) { s = t; continue }
                    if (t ~ /^[[:space:](]*["\047][^"\047]*["\047]/ &&
                        t !~ /^[[:space:](]*["\047][^"\047]*["\047][[:space:]]*=>/) { s = t; continue }
                    active = 1; buf = ""; depth = 0; inq = ""; start = NR; s = t
                }
                r = consume(s)
                if (r) { analyze(); s = substr(s, r + 1); continue }
                if (inq == "" && (depth > 0 || buf ~ /(,|:|=>|\\)[[:space:]]*$/)) return
                analyze(); return
            }
        }
        BEGIN { START_RE = ENVIRON["START_RE"] }
        { run($0) }
        END { if (active) analyze() }' <<<"$code")

    # Every url needs a digest of its own; one sha256 anywhere in the file, or
    # a second one beside another url, must not cover it.
    if [ "$pair_with_ruby" -eq 1 ]; then
        pair_status=0
        pair_out="$(ruby "$PAIR_CHECKER" "$file" 2>&1)" || pair_status=$?
        pair_done=0
        pair_failed=0
        while IFS= read -r line; do
            if [ "$line" = "$PAIR_DONE" ]; then
                pair_done=1
            elif [ -n "$line" ]; then
                fail "$line"
                pair_failed=1
            fi
        done <<<"$pair_out"
        # A crash, or a failure that says nothing, must not read as a pass.
        if [ "$pair_done" -ne 1 ] || { [ "$pair_status" -ne 0 ] && [ "$pair_failed" -eq 0 ]; }; then
            fail "$file: url/sha256 pairing check did not complete"
        fi
    else
        # A livecheck block's url names a page to poll, not a download.
        url_count="$(awk '
        /^[[:space:]]*livecheck[[:space:]]+do/ { skip = 1; next }
        skip && /^[[:space:]]*end[[:space:]]*$/ { skip = 0; next }
        !skip { n += gsub(/(^|[^A-Za-z0-9_])url[[:space:](]*["\047][A-Za-z]+:\/\//, "") }
        END { print n + 0 }' <<<"$code")"
        if [ "$sha_count" -eq 0 ] || [ "$url_count" -ne "$sha_count" ]; then
            fail "$file: $url_count url(s) but $sha_count pinned sha256 digest(s) — every download must be digest-pinned"
        fi
    fi

    # A launcher that extends LD_LIBRARY_PATH with a bare "$LD_LIBRARY_PATH"
    # leaves an empty entry when the variable is unset, and the loader reads
    # an empty entry as the current working directory.
    while IFS= read -r entry; do
        fail "$file:${entry%%:*}: LD_LIBRARY_PATH is extended without a guard (an unset variable puts the working directory on the library path); use \${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
    done < <(grep -nE '(^|[^+]):\$\{?LD_LIBRARY_PATH\}?|\$\{?LD_LIBRARY_PATH\}?:([^+}-]|$)|\$\{LD_LIBRARY_PATH:?-\}:' "$file" || true)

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

# Succeed if renovate.json leaves the file disabled. The awk walks the whole
# JSON, so braces inside strings and nested objects do not split or hide a
# rule. Only the entries of the top-level packageRules array are rules.
#   - A rule disables the file if its own matchFileNames lists it, its own
#     "enabled" is false, and it has no other matcher: every matcher in a rule
#     must match, so another one narrows the exclusion.
#   - A later rule overrides an earlier one, so a later rule that names the
#     file and has "enabled": true at any depth undoes the exclusion.
# Anything but plain JSON (trailing commas aside), such as a comment or an
# unquoted key, fails: the check does not pass what it cannot read.
renovate_disables() {
    [ -f renovate.json ] || return 1
    RULE_FILE="$1" awk '
        function scalar(v, quoted) {
            if (!in_rule) return
            if (quoted && v == file) {
                named = 1
                if (depth == 4 && type[4] == "[" && key[3] == "matchFileNames") listed = 1
            }
            # A "!" entry takes files back out of the rule.
            if (depth == 4 && key[3] == "matchFileNames" && v ~ /^!/) narrowed = 1
            if (quoted || type[depth] != "{" || key[depth] != "enabled") return
            if (v == "true") reenabled = 1
            if (depth == 3) enabled = v
        }
        function object_key(k) {
            key[depth] = k
            if (depth == 1 && k == "packageRules" && seen_rules++) bad = 1
            if (!in_rule || depth != 3) return
            if (k == "matchFileNames") listed = 0
            else if (k ~ /^(match|exclude)/ || (k in legacy)) narrowed = 1
        }
        function open_group(c) {
            if (c == "{" && depth == 2 && type[2] == "[" && key[1] == "packageRules") {
                in_rule = 1
                named = listed = reenabled = narrowed = 0
                enabled = ""
            }
            type[++depth] = c
            key[depth] = ""
            want_key = (c == "{")
        }
        function close_group(c) {
            if (depth == 0 || type[depth] != (c == "}" ? "{" : "[")) { bad = 1; return }
            if (in_rule && depth == 3) {
                if (named && reenabled) disabled = 0
                else if (listed && enabled == "false" && !narrowed) disabled = 1
                in_rule = 0
            }
            if (--depth == 0) closed++
            want_key = 0
        }
        { text = text $0 "\n" }
        END {
            file = ENVIRON["RULE_FILE"]
            # Matcher names from before Renovate added the match prefix; it
            # still migrates and applies them.
            split("paths languages baseBranchList managers datasources depTypeList " \
                "packageNames packagePatterns sourceUrlPrefixes updateTypes", names, " ")
            for (i in names) legacy[names[i]] = 1
            n = length(text)
            for (i = 1; i <= n && !bad; i++) {
                c = substr(text, i, 1)
                if (index(" \t\r\n", c)) continue
                if (c == "{" || c == "[") open_group(c)
                else if (c == "}" || c == "]") close_group(c)
                else if (c == ":") want_key = 0
                else if (c == ",") want_key = (type[depth] == "{")
                else if (c == "\"") {
                    s = ""
                    for (i++; i <= n; i++) {
                        c = substr(text, i, 1)
                        if (c == "\"") break
                        if (c == "\\") {
                            c = substr(text, ++i, 1)
                            # \u could spell a key or a file name unseen.
                            if (c == "u") bad = 1
                            if (!index("\"\\/", c)) c = "\\" c
                        }
                        s = s c
                    }
                    if (i > n) bad = 1
                    else if (want_key) object_key(s)
                    else scalar(s, 1)
                } else if (c ~ /[A-Za-z0-9.+-]/ && !want_key) {
                    s = c
                    while (substr(text, i + 1, 1) ~ /[A-Za-z0-9.+-]/) s = s substr(text, ++i, 1)
                    scalar(s, 0)
                } else bad = 1
            }
            exit !(disabled && !bad && depth == 0 && closed == 1)
        }' renovate.json
}

while IFS= read -r -d '' file; do
    grep -q 'generated by GoReleaser' "$file" || continue
    if renovate_disables "$file"; then
        echo "  ok: $file"
    else
        fail "$file: generated by GoReleaser but not disabled for Renovate; add a renovate.json packageRules entry with \"matchFileNames\": [\"$file\"] and \"enabled\": false, no other match* or exclude* key, and no later rule that enables it (renovate.json must be plain JSON)"
    fi
done < <(find Formula -name "*.rb" -type f -print0)

if [ "$download_status" -ne 0 ]; then
    echo "Download or Renovate-scope validation failed." >&2
    exit 1
fi

echo "All formulas and casks passed syntax and download validation."
