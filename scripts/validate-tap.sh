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

# Where a sha256 statement can start: at the start of a line or after ; or {.
SHA256_START_RE='(^|[;{])[[:space:]]*sha256'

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

    # Plain sha256 "<digest>" format checking and per-block url/sha256 pairing
    # are handled together by the structural Ruby block scanner below.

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
    bottle_ok=0
    if ! bottle_out="$(START_RE="$SHA256_START_RE" awk '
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
        END { if (active) analyze(); print "DONE" }' <<<"$code")"; then
        fail "$file: bottle sha256 scanner failed"
    else
        while IFS= read -r entry; do
            if [ "$entry" = "DONE" ]; then
                bottle_ok=1
                continue
            fi
            [ -n "$entry" ] || continue
            digest="${entry#*:}"
            if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
                fail "$file:${entry%%:*}: sha256 must be 64 lowercase hex characters: $digest"
            fi
        done <<<"$bottle_out"
        if [ "$bottle_ok" -ne 1 ]; then
            fail "$file: bottle sha256 scanner did not complete"
        fi
    fi

    # Every url needs a digest of its own within the same enclosing block
    # (top level, class/cask, resource, patch, on_macos, on_linux, if/elsif/else,
    # etc.). Pairing per block prevents a surplus digest in one block from
    # hiding a missing digest in another, regardless of statement order within a
    # block. Livecheck blocks poll a feed URL (not a download) and bottle
    # digests have no url, so both are excluded from pairing.
    scanner_ok=0
    if ! scanner_out="$(awk '
        function tok_state(e, k, d, cmd) {
            expect_expr = e; last_tok_cont = k; after_dot = d; had_space = 0
            after_cmd = cmd; in_class_header = 0
        }
        function switch_branch(kind) {
            check_block(sp)
            blk_kind[sp] = kind; blk_line[sp] = NR; blk_url[sp] = 0; blk_sha[sp] = 0
        }
        function push_block(kind, ln, live) {
            sp++
            blk_kind[sp] = kind; blk_line[sp] = ln; blk_url[sp] = 0; blk_sha[sp] = 0
            blk_live[sp] = (live || blk_live[sp - 1]) ? 1 : 0
            if (kind == "class" || kind == "module" || kind == "def") {
                var_sp++; var_scope[var_sp] = next_scope_id++; blk_new_scope[sp] = 1
            } else {
                blk_new_scope[sp] = 0
            }
        }
        function check_block(idx) {
            if (blk_url[idx] > 1) {
                printf "PAIR:%d:%d:%d:multi\n", blk_line[idx], blk_url[idx], blk_sha[idx]
                pair_failed = 1
            } else if (blk_url[idx] != blk_sha[idx]) {
                printf "PAIR:%d:%d:%d:mismatch\n", blk_line[idx], blk_url[idx], blk_sha[idx]
                pair_failed = 1
            }
        }
        function is_keyword(tok) {
            return (tok == "class" || tok == "module" || tok == "def" || tok == "begin" ||
                tok == "if" || tok == "unless" || tok == "case" || tok == "while" ||
                tok == "until" || tok == "for" || tok == "do" || tok == "elsif" ||
                tok == "when" || tok == "else" || tok == "end" || tok == "then" ||
                tok == "rescue" || tok == "ensure" || tok == "and" || tok == "or" ||
                tok == "not" || tok == "in" || tok == "return" || tok == "yield" ||
                tok == "break" || tok == "next" || tok == "redo" || tok == "retry" ||
                tok == "super" || tok == "self" || tok == "nil" || tok == "true" ||
                tok == "false" || tok == "__FILE__" || tok == "__LINE__" || tok == "__ENCODING__")
        }
        function mark_local(name) {
            if (name !~ /^[a-z_]/ || name ~ /[?!]$/ || is_keyword(name)) return
            locals[var_scope[var_sp], name] = 1
        }
        function finalize_sha256(   bad_val) {
            blk_sha[sp]++; total_shas++
            if (cand_sha_val !~ /^[0-9a-f]{64}$/) {
                bad_val = cand_sha_val
                gsub(/\r/, "\\r", bad_val)
                gsub(/\n/, "\\n", bad_val)
                printf "BAD_SHA:%d:%s\n", cand_sha_line, bad_val
            }
            pending_call = ""
        }
        function on_string_closed(was_quote) {
            if (was_quote && pending_call == "url") {
                if (!blk_live[sp]) { blk_url[sp]++; total_urls++ }
                pending_call = ""
            } else if (was_quote && pending_call == "sha256") {
                pending_call = "sha256_after_str"
                cand_sha_val = str_buf; cand_sha_line = pending_call_line
            }
            tok_state(0, 0, 0, 0)
        }
        function enter_interp() {
            interp_sp++
            saved_mode[interp_sp] = str_mode; saved_popen[interp_sp] = pct_open
            saved_pclose[interp_sp] = pct_close; saved_pdepth[interp_sp] = pct_depth
            saved_pinterp[interp_sp] = pct_interp; saved_sbuf[interp_sp] = str_buf "#{"
            saved_sline[interp_sp] = str_start_line; saved_pcall[interp_sp] = pending_call
            saved_pparen[interp_sp] = pending_paren; saved_pline[interp_sp] = pending_call_line
            saved_plive[interp_sp] = pending_live
            brace_is_interp[brace_sp] = 1; brace_sp++
            str_mode = ""; pending_call = ""; pending_paren = 0; pending_live = 0
            tok_state(1, 1, 0, 0)
        }
        function exit_interp() {
            str_mode = saved_mode[interp_sp]; pct_open = saved_popen[interp_sp]
            pct_close = saved_pclose[interp_sp]; pct_depth = saved_pdepth[interp_sp]
            pct_interp = saved_pinterp[interp_sp]; str_buf = saved_sbuf[interp_sp] "}"
            str_start_line = saved_sline[interp_sp]; pending_call = saved_pcall[interp_sp]
            pending_paren = saved_pparen[interp_sp]; pending_call_line = saved_pline[interp_sp]
            pending_live = saved_plive[interp_sp]; interp_sp--
        }
        function pct_close_for(d) {
            if (d == "{") return "}"
            if (d == "(") return ")"
            if (d == "[") return "]"
            if (d == "<") return ">"
            return d
        }
        function start_pct(t, d) {
            pct_interp = (t == "Q" || t == "W" || t == "I" || t == "r" || t == "x") ? 1 : 0
            pct_open = d; pct_close = pct_close_for(d); pct_depth = 1
            str_mode = "%"; str_buf = ""; str_start_line = NR; had_space = 0
        }
        function scan_str(line, pos, n,   c, interp_ok, was_quote) {
            c = substr(line, pos, 1)
            if (c == "\\") {
                if (pos + 1 <= n) { str_buf = str_buf substr(line, pos, 2); return pos + 2 }
                str_buf = str_buf c; return pos + 1
            }
            if (str_mode != "\047") {
                interp_ok = (str_mode == "\"" || str_mode == "`" || str_mode == "/" || (str_mode == "%" && pct_interp))
                if (interp_ok && c == "#" && substr(line, pos + 1, 1) == "{") {
                    enter_interp(); return pos + 2
                }
            }
            if (str_mode == "%") {
                if (pct_open != pct_close && c == pct_open) pct_depth++
                else if (c == pct_close && --pct_depth == 0) {
                    str_mode = ""; on_string_closed(0); return pos + 1
                }
                str_buf = str_buf c; return pos + 1
            }
            if (c == str_mode) {
                was_quote = (str_mode == "\"" || str_mode == "\047")
                str_mode = ""; pos++
                if (!was_quote && c == "/") {
                    while (pos <= n && substr(line, pos, 1) ~ /[a-z]/) pos++
                }
                on_string_closed(was_quote); return pos
            }
            str_buf = str_buf c; return pos + 1
        }
        function handle_ident(tok,   is_cmd) {
            if (tok == "class" || tok == "module") {
                push_block(tok, NR, 0); tok_state(1, 1, 0, 0)
                if (tok == "class") in_class_header = 1
            } else if (tok == "begin") {
                push_block(tok, NR, 0); tok_state(1, 1, 0, 0)
            } else if (tok == "def") {
                push_block("def", NR, 0); tok_state(1, 1, 1, 0); in_def_header = 1
            } else if (tok == "if" || tok == "unless" || tok == "case") {
                if (expect_expr) push_block(tok, NR, 0)
                tok_state(1, 1, 0, 0)
            } else if (tok == "while" || tok == "until" || tok == "for") {
                if (expect_expr || tok == "for") { push_block(tok, NR, 0); skip_next_do = 1 }
                tok_state(1, 1, 0, 0)
            } else if (tok == "do") {
                if (skip_next_do) skip_next_do = 0
                else { push_block("do", NR, pending_live); expect_block_params = 1 }
                pending_live = 0; tok_state(1, 1, 0, 0)
            } else if (tok == "elsif") {
                if (sp > 0 && (blk_kind[sp] == "if" || blk_kind[sp] == "elsif" || blk_kind[sp] == "unless")) switch_branch("elsif")
                tok_state(1, 1, 0, 0)
            } else if (tok == "when") {
                if (sp > 0 && (blk_kind[sp] == "case" || blk_kind[sp] == "when")) switch_branch("when")
                tok_state(1, 1, 0, 0)
            } else if (tok == "else") {
                if (sp > 0 && (blk_kind[sp] == "if" || blk_kind[sp] == "elsif" || blk_kind[sp] == "unless" || blk_kind[sp] == "case" || blk_kind[sp] == "when" || blk_kind[sp] == "begin")) switch_branch("else")
                tok_state(1, 1, 0, 0)
            } else if (tok == "end") {
                if (sp > 0 && blk_kind[sp] != "brace") {
                    check_block(sp)
                    if (blk_new_scope[sp] && var_sp > 0) var_sp--
                    if (blk_kind[sp] == "def") { in_def_header = 0; in_def_parens = 0; in_def_default = 0 }
                    sp--
                }
                in_block_params = 0; expect_block_params = 0
                tok_state(0, 0, 0, 0)
            } else if (tok == "then" || tok == "rescue" || tok == "ensure" || tok == "and" || tok == "or" || tok == "not" || tok == "in") {
                tok_state(1, 1, 0, 0)
            } else if (tok == "return" || tok == "yield" || tok == "break" || tok == "next" || tok == "super") {
                tok_state(0, 0, 0, 1)
            } else if (tok == "self" || tok == "nil" || tok == "true" || tok == "false" || tok == "redo" || tok == "retry" ||
                       tok == "__FILE__" || tok == "__LINE__" || tok == "__ENCODING__") {
                tok_state(0, 0, 0, 0)
            } else if (tok == "livecheck") {
                pending_live = 1; tok_state(0, 0, 0, 1)
            } else if (tok == "url" || tok == "sha256") {
                pending_call = tok; pending_paren = 0; pending_call_line = NR; tok_state(0, 0, 0, 1)
            } else {
                is_cmd = (tok ~ /^[A-Z]/ || (var_scope[var_sp], tok) in locals) ? 0 : 1
                tok_state(0, 0, 0, is_cmd)
            }
        }
        function scan_line(line,   n, pos, c, rest, hd_raw, hd_q, hd_i, tok, ahead) {
            n = length(line); pos = 1; had_space = 1; backslash_cont = 0
            while (pos <= n) {
                if (str_mode != "") { pos = scan_str(line, pos, n); continue }
                rest = substr(line, pos)
                if (match(rest, /^[ \t]+/)) { pos += RLENGTH; had_space = 1; continue }
                c = substr(line, pos, 1)
                if (c == "#") break
                if (c == "\\") {
                    if (substr(line, pos + 1) ~ /^[ \t]*$/) { backslash_cont = 1; break }
                    pos++; had_space = 0; continue
                }
                if (expect_block_params) {
                    expect_block_params = 0
                    if (c == "|") { in_block_params = 1; pos++; tok_state(1, 1, 0, 0); continue }
                }
                if (in_block_params && c == "|") {
                    in_block_params = 0; pos++; tok_state(1, 1, 0, 0); continue
                }
                if (pending_call == "sha256_after_str") {
                    if (substr(line, pos, 2) == "=>" || (c == ":" && substr(line, pos, 2) != "::")) pending_call = ""
                    else finalize_sha256()
                }
                if (pending_call == "url" || pending_call == "sha256") {
                    if (c == "(" && pending_paren == 0) {
                        pending_paren = 1; paren_depth++; pos++; tok_state(1, 1, 0, 0); continue
                    }
                    if (c != "\"" && c != "\047") pending_call = ""
                }
                if (pending_live && !(c == "{" || rest ~ /^do([^A-Za-z0-9_?!]|$)/)) pending_live = 0
                if (c == "\"" || c == "\047" || c == "`") {
                    str_mode = c; str_buf = ""; str_start_line = NR; pos++; had_space = 0; continue
                }
                if (substr(line, pos, 2) == "<<") {
                    if (substr(line, pos, 3) != "<<=" &&
                        !in_class_header &&
                        (expect_expr || (after_cmd && had_space)) &&
                        match(substr(line, pos + 2), /^[-~]?([A-Za-z_][A-Za-z0-9_]*|"[^"]*"|\047[^\047]*\047|`[^`]*`)/)) {
                        hd_raw = substr(line, pos + 2, RLENGTH)
                        hd_i = (substr(hd_raw, 1, 1) == "-" || substr(hd_raw, 1, 1) == "~") ? 1 : 0
                        if (hd_i) hd_raw = substr(hd_raw, 2)
                        hd_q = substr(hd_raw, 1, 1)
                        if (hd_q == "\"" || hd_q == "\047" || hd_q == "`") hd_raw = substr(hd_raw, 2, length(hd_raw) - 2)
                        hd_count++; hd_delim[hd_count] = hd_raw; hd_indent[hd_count] = hd_i; hd_start_line[hd_count] = NR
                        pos += 2 + RLENGTH; tok_state(0, 0, 0, 0); continue
                    }
                    pos += (substr(line, pos, 3) == "<<=") ? 3 : 2; tok_state(1, 1, 0, 0); continue
                }
                if (c == "%") {
                    if (substr(line, pos, 2) == "%=") { pos += 2; tok_state(1, 1, 0, 0); continue }
                    if ((expect_expr || (after_cmd && had_space)) && match(substr(line, pos + 1), /^[qQwWrxiIs][^A-Za-z0-9_ \t]/)) {
                        start_pct(substr(line, pos + 1, 1), substr(line, pos + 2, 1)); pos += 3; continue
                    }
                    if ((expect_expr || (after_cmd && had_space)) && substr(line, pos + 1, 1) ~ /^[^A-Za-z0-9_ \t]/) {
                        start_pct("Q", substr(line, pos + 1, 1)); pos += 2; continue
                    }
                    pos++; tok_state(1, 1, 0, 0); continue
                }
                if (c == "/") {
                    if (substr(line, pos, 2) == "/=") { pos += 2; tok_state(1, 1, 0, 0); continue }
                    if (expect_expr || (after_cmd && had_space && substr(line, pos + 1, 1) ~ /^[^ \t=]/)) {
                        str_mode = "/"; str_buf = ""; str_start_line = NR; pos++; had_space = 0; continue
                    }
                    pos++; tok_state(1, 1, 0, 0); continue
                }
                if (c == "?" && (expect_expr || (after_cmd && had_space)) && substr(line, pos + 1, 1) ~ /^[^ \t]$/) {
                    pos += (substr(line, pos + 1, 1) == "\\" && pos + 2 <= n) ? 3 : 2
                    tok_state(0, 0, 0, 0); continue
                }
                if (c == "{") {
                    brace_is_interp[brace_sp] = 0; brace_sp++
                    push_block("brace", NR, pending_live); pending_live = 0
                    pos++; tok_state(1, 1, 0, 0); expect_block_params = 1; continue
                }
                if (c == "}") {
                    if (brace_sp > 0) {
                        brace_sp--
                        if (brace_is_interp[brace_sp]) { exit_interp(); pos++; had_space = 0; continue }
                        if (sp > 0 && blk_kind[sp] == "brace") { check_block(sp); sp-- }
                    }
                    in_block_params = 0; expect_block_params = 0
                    pos++; tok_state(0, 0, 0, 0); continue
                }
                if (c == "(" || c == "[") {
                    paren_depth++
                    if (c == "(" && in_def_header == 2) {
                        in_def_header = 0; in_def_parens = 1; def_paren_depth = paren_depth; in_def_default = 0
                    }
                    pos++; tok_state(1, 1, 0, 0); continue
                }
                if (c == ")" || c == "]") {
                    if (paren_depth > 0) paren_depth--
                    if (c == ")" && in_def_parens && paren_depth < def_paren_depth) {
                        in_def_parens = 0; in_def_default = 0
                    }
                    pos++; tok_state(0, 0, 0, 0); continue
                }
                if (c == ";") {
                    skip_next_do = 0; in_block_params = 0; in_def_header = 0; in_def_default = 0
                    pos++; tok_state(1, 0, 0, 0); continue
                }
                if (c == ",") {
                    if (in_def_parens && paren_depth == def_paren_depth) in_def_default = 0
                    else if (in_def_header == 2 && paren_depth == 0) in_def_default = 0
                    pos++; tok_state(1, 1, 0, 0); continue
                }
                if (match(rest, /^\.\.\.?/)) { pos += RLENGTH; tok_state(1, 1, 0, 0); continue }
                if (substr(line, pos, 2) == "::") { pos += 2; tok_state(1, 1, 1, 0); continue }
                if (c == ".") { pos++; tok_state(1, 1, 1, 0); continue }
                if (c == ":") {
                    if (match(rest, /^:[A-Za-z_][A-Za-z0-9_]*[?!]?/)) { pos += RLENGTH; tok_state(0, 0, 0, 0) }
                    else { pos++; tok_state(1, 1, 0, 0) }
                    continue
                }
                if (match(rest, /^(\$([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[^ \t])|@@?[A-Za-z_][A-Za-z0-9_]*)/) ||
                    match(rest, /^(0[xXbBoOdD][0-9A-Fa-f_]+|[0-9][0-9_]*(\.[0-9][0-9_]*)?([eE][+-]?[0-9_]+)?)/)) {
                    pos += RLENGTH; tok_state(0, 0, 0, 0); continue
                }
                if (match(rest, /^[A-Za-z_][A-Za-z0-9_]*[?!]?/)) {
                    tok = substr(rest, 1, RLENGTH); pos += RLENGTH
                    if (substr(line, pos, 1) == ":" && substr(line, pos, 2) != "::") {
                        if ((in_def_parens && paren_depth == def_paren_depth && !in_def_default) ||
                            (in_def_header == 2 && paren_depth == 0 && !in_def_default)) {
                            mark_local(tok)
                        }
                        pos++; tok_state(1, 1, 0, 0); continue
                    }
                    if (in_def_header == 1) {
                        if (substr(line, pos, 1) == "=" && substr(line, pos, 2) != "==" && substr(line, pos, 2) != "=>" && substr(line, pos, 2) != "=~") {
                            pos++
                        }
                        if (substr(line, pos, 1) != "." && substr(line, pos, 2) != "&.") {
                            in_def_header = 2; in_def_default = 0
                        }
                        tok_state(0, 0, 0, 0); continue
                    }
                    if (in_block_params) {
                        mark_local(tok); tok_state(0, 0, 0, 0); continue
                    }
                    if (in_def_parens && paren_depth == def_paren_depth && !in_def_default) {
                        mark_local(tok); tok_state(0, 0, 0, 0); continue
                    }
                    if (in_def_header == 2 && paren_depth == 0 && !in_def_default) {
                        mark_local(tok); tok_state(0, 0, 0, 0); continue
                    }
                    if (after_dot) {
                        if (tok == "url" || tok == "sha256" || tok == "livecheck") {
                            handle_ident(tok); continue
                        }
                        tok_state(0, 0, 0, (tok ~ /^[A-Z]/) ? 0 : 1); continue
                    }
                    ahead = substr(line, pos)
                    if (ahead ~ /^[ \t]*(\+=|-=|\*=|\/=|%=|\*\*=|&=|\|=|\^=|<<=|>>=|&&=|\|\|=|=([^=>~]|$))/ ||
                        ahead ~ /^[ \t]*,[A-Za-z0-9_ \t,*]*=([^=>~]|$)/) {
                        mark_local(tok)
                    }
                    handle_ident(tok); continue
                }
                if (substr(line, pos, 2) == "&.") { pos += 2; tok_state(1, 1, 1, 0); continue }
                if (match(rest, /^(===|==|=~|=>|!=|!~|<=>|<=|>=|&&|\|\||\*\*=|\*\*|[+\-*&=|^]=|>>=|>>)/)) {
                    pos += RLENGTH; tok_state(1, 1, 0, 0); continue
                }
                if (c == "=") {
                    if (in_def_parens && paren_depth == def_paren_depth) in_def_default = 1
                    else if (in_def_header == 2 && paren_depth == 0) in_def_default = 1
                }
                pos++; tok_state(1, 1, 0, 0)
            }
        }
        BEGIN {
            sp = 0
            brace_sp = 0
            interp_sp = 0
            paren_depth = 0
            hd_count = 0
            hd_cur = 0
            in_hd = 0
            total_urls = 0
            total_shas = 0
            pair_failed = 0
            pending_live = 0
            pending_paren = 0
            skip_next_do = 0
            after_dot = 0
            last_tok_cont = 0
            after_cmd = 0
            in_class_header = 0
            expect_block_params = 0
            in_block_params = 0
            in_def_header = 0
            in_def_parens = 0
            def_paren_depth = 0
            in_def_default = 0
            var_sp = 0
            next_scope_id = 1
            var_scope[0] = 0
            blk_kind[0] = "top"
            blk_line[0] = 1
            blk_url[0] = 0
            blk_sha[0] = 0
            blk_live[0] = 0
            blk_new_scope[0] = 0
            expect_expr = 1
        }
        {
            if (in_hd) {
                hd_ln = $0
                sub(/\r$/, "", hd_ln)
                if (hd_indent[hd_cur]) sub(/^[ \t]+/, "", hd_ln)
                if (hd_ln == hd_delim[hd_cur]) {
                    hd_cur++
                    if (hd_cur > hd_count) {
                        in_hd = 0
                        hd_count = 0
                        hd_cur = 0
                    }
                }
                next
            }
            scan_line($0)
            if (str_mode == "") {
                if (pending_call == "sha256_after_str" && paren_depth == 0 && !backslash_cont) {
                    finalize_sha256()
                }
                if (!last_tok_cont && !backslash_cont) {
                    expect_expr = 1
                    skip_next_do = 0
                    after_dot = 0
                    after_cmd = 0
                    in_class_header = 0
                    in_def_header = 0
                    in_def_default = 0
                    pending_live = 0
                }
                if (paren_depth == 0 && !backslash_cont) {
                    pending_call = ""
                    pending_paren = 0
                }
                if (hd_count > 0) {
                    in_hd = 1
                    hd_cur = 1
                }
            } else {
                str_buf = str_buf "\n"
            }
        }
        END {
            if (pending_call == "sha256_after_str") {
                finalize_sha256()
            }
            if (in_hd) {
                printf "UNTERM:%d:unterminated heredoc (%s)\n", hd_start_line[hd_cur], hd_delim[hd_cur]
                pair_failed = 1
            } else if (str_mode != "") {
                printf "UNTERM:%d:unterminated string or literal (%s)\n", str_start_line, str_mode
                pair_failed = 1
            } else if (interp_sp > 0) {
                printf "UNTERM:%d:unterminated string interpolation\n", saved_sline[interp_sp]
                pair_failed = 1
            }
            while (sp > 0) {
                check_block(sp)
                sp--
            }
            check_block(0)
            if (total_shas == 0 && !pair_failed) {
                printf "PAIR:0:%d:%d:empty\n", total_urls, total_shas
            }
            print "DONE"
        }' "$file")"; then
        fail "$file: url/sha256 block scanner failed"
    else
        while IFS=: read -r kind line rest; do
            case "$kind" in
                BAD_SHA)
                    fail "$file:$line: sha256 must be 64 lowercase hex characters: $rest"
                    ;;
                PAIR)
                    IFS=: read -r u_cnt s_cnt reason <<<"$rest"
                    case "$reason" in
                        multi)
                            fail "$file:$line: $u_cnt url(s) and $s_cnt pinned sha256 digest(s) in one block — every download must be digest-pinned"
                            ;;
                        mismatch)
                            fail "$file:$line: $u_cnt url(s) but $s_cnt pinned sha256 digest(s) — every download must be digest-pinned"
                            ;;
                        empty)
                            fail "$file: $u_cnt url(s) but $s_cnt pinned sha256 digest(s) — every download must be digest-pinned"
                            ;;
                    esac
                    ;;
                UNTERM)
                    fail "$file:$line: $rest"
                    ;;
                DONE)
                    scanner_ok=1
                    ;;
            esac
        done <<<"$scanner_out"
        if [ "$scanner_ok" -ne 1 ]; then
            fail "$file: url/sha256 block scanner did not complete"
        fi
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
