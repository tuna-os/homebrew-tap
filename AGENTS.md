# AGENTS.md — agent guide for tuna-os/homebrew-tap

The **Homebrew tap** for TunaOS tools: what `brew tap tuna-os/tap` resolves
against. `Formula/` holds source-built formulae, `Casks/` packaged apps.

Human docs: [`README.md`](README.md), [`CONTRIBUTING.md`](CONTRIBUTING.md),
[`ROADMAP.md`](ROADMAP.md) (the admission and freshness contract).

## A green check proves less than it looks like

`scripts/validate-tap.sh` is static. Per file it runs `ruby -c`, requires every
URL literal outside comments and `homepage` to be a release asset or tag
archive under `https://github.com/tuna-os/` (or a `releases.atom` feed, or the
repository itself on `head`), and requires a pinned 64-hex `sha256` per `url`
(no `:no_check`). Pairing them block by block (`scripts/pair-downloads.rb`) needs
ruby; without it only the per-file totals are compared. With ruby, every string
`sha256` must also be a plain, unconditional literal (no `sha256 "…" if …`; use
an `if` block), and every argument of a `url`, `mirror`, `root_url` or `head`
call must be a string literal, keyword options after it aside: `url homepage` or
a constant fails. `livecheck` blocks and argument-less reads (`stable.url`) are
exempt. It never downloads anything, so a 404 URL
inside the org or a wrong-but-well-formed `sha256` still passes it.

A URL may interpolate only `version` and its accessors.
`scripts/check-version.rb` reads each file with Ripper: `version` is set as a
statement of its own (top level of the class or cask, a Homebrew `on_*` block
or an `if`) to `:latest` or one plain literal of `[A-Za-z0-9._+,~-]` with no
`..` and no lone-dot part. Every other use of the word outside comments,
including in a string with its escapes read, fails unless it is a form the
checker lists (mostly `#{version}` reads), so a new form has to be added there
with a test. That includes prose: `desc`, `name`, `homepage` and `license` may
not contain the word. A file may not redefine a name the checker relies on
(Homebrew's block methods, the version accessors, `assert_match`,
`shell_output`), or name one as a whole string or symbol. Without ruby, any file that mentions `version` fails.

The version check is a lint against unsafe `version` values, not a sandbox for
arbitrary Ruby in a formula or cask: it does not catch code that builds a name or
code at run time, and code review is the control for that.
`scripts/check-eval.rb` also refuses `eval`, `instance_eval`, `class_eval`,
`module_eval`, `instance_exec`, `class_exec`, `module_exec`, `send`, `__send__`
and `public_send` as a method or symbol name (quoted, percent-literal and label
forms too), with or without a receiver, and any symbol written with a backslash.
It needs ruby with Ripper, and is skipped without it. It does not close every
route to running code.

Since [#81](https://github.com/tuna-os/homebrew-tap/pull/81), `ci.yml` also
has `test-formula` and `test-cask` jobs: `brew audit`, then a Linux install of
`corral-vm` (with `brew test`) and of the `tavern` cask (launched under Xvfb).
`bluefin-cli` and `bootc-migrate` are installed and tested too, and
`brew fetch --os=all --arch=all` checks every platform's URL and digest, macOS
included. `bootc-migrate` is Linux-only (it has no macOS assets), with a
top-level x86_64 Linux URL and an `on_linux`/`on_arm` aarch64 override.
Nothing *runs* on macOS, so for macOS-only behaviour say in the PR how you
checked it.

Two details of that script are load-bearing:

- **One `ruby -c` per file, deliberately.** `ruby -c a.rb b.rb` does *not*
  check both — ruby parses the first argument and passes the rest through as
  `ARGV`, printing a single `Syntax OK` and exiting 0 even when every later
  file is malformed. The earlier `find … -exec ruby -c {} +` therefore
  validated only whichever file `find` listed first. Do not re-batch it.
- **CI asserts `ruby --version` before running the script.** The script
  intentionally exits 0 with a warning when neither `ruby` nor `brew` is on
  `PATH` — right on a laptop, wrong in a gate, where it would report success
  without having checked anything.

## CI reports on every PR

`ci.yml` has no path filter on `pull_request`. A `changes` job decides from the
diff whether `Formula/**`, `Casks/**`, `scripts/**`, `tests/**`,
`renovate.json`, `.github/auto-qa-tuning.json` or the workflow changed, and the three
real jobs are skipped when none did. A skipped
job satisfies a required check of the same name, so `Validate formulas and
casks` can be a required check without blocking docs-only PRs.

Other workflows do run on a docs-only PR:

- `actions-security.yml` runs on every PR: `gh actions-lock --verify` against
  `.github/workflows/actions.lock`, and `zizmor` over the workflows. A
  workflow change that adds or moves a `uses:` pin must update `actions.lock`
  in the same PR.
- `drop-bot-review-requests.yml` removes auto-requested reviewers from
  bot-authored PRs. It is not a check on content.

There is no `codecov.yml`. Nothing here produces or uploads coverage (the
suites in `tests/`, `test-validate-tap.sh` for the validator and
`test-auto-qa-tuner.mjs` for the tuner, run in CI without coverage), so a threshold would be inert
configuration that looks like a gate. Add Codecov configuration only in the
same change that adds a job that uploads a report.

## Ownership: upstream publishes, mostly

`bluefin-cli` is published by GoReleaser from `tuna-os/bluefin-cli` (the
formula's header says `DO NOT EDIT`); the first automated update landed with
v0.11.17. Fix its formula upstream, not here.

Renovate must not edit a generated formula either. `config:recommended` turns
on Renovate's homebrew manager for every `Formula/*.rb`, and that manager
rewrites only the first `url` and `sha256` it finds. In `bluefin-cli.rb` that
is the macOS Intel binary, which it would replace with a source tarball while
the other platforms and `version` stay old. `renovate.json` therefore disables
Renovate for `Formula/bluefin-cli.rb`, and `scripts/validate-tap.sh` fails any
formula carrying the GoReleaser header that `renovate.json` does not disable
the same way (`matchFileNames` plus `"enabled": false`, with no other `match*`
or `exclude*` key and no later rule that names the file and enables it). Add that rule in the
same PR as any new generated formula.

`corral-vm` is published from `tuna-os/corral` by its `release-brew.yml`
(`mislav/bump-homebrew-formula-action`, not GoReleaser) — a hand edit to its
version or `sha256` is overwritten by the next release, so fix it upstream.
It is named `corral-vm` only to avoid clashing with homebrew/core's unrelated
`corral`; the installed command is still `corral`.

Tavern's pipeline updates only the cask version and checksums. Cask structure
and lifecycle changes belong in this repository. Its direct pushes put
v0.1.66, v0.1.67, v0.1.69 and v0.1.70 on `main` before `Test casks` could gate
them. The cask is pinned back to v0.1.65 because later releases were reported
to segfault at launch on Linux
([#100](https://github.com/tuna-os/homebrew-tap/issues/100),
[#108](https://github.com/tuna-os/homebrew-tap/issues/108)).

`bluefin-cli-pr.yml` now opens a pull request for any `tavern-cask-<version>`
branch, as it does for `bluefin-cli-<version>`, and the checks run on the
branch push. Tavern's `update-homebrew-tap.yml` still has to switch to pushing
that branch; until it does, it can still push to `main`. Merge a Tavern bump
only with `Test casks` green.

## The tavern cask's IDs are pinned to the released binary, not to Tavern's tree

The v0.1.65 AppImage contains `org.tunaos.tavern.desktop` / `.svg`; the
macOS ZIP's `Info.plist` also identifies the app as `org.tunaos.tavern`.
The cask's artifacts and cleanup paths follow those inspected release
identities. Do not infer either platform's ID from the current source tree
or assume they always match: extract each new release before updating.

The `preflight` block also patches the extracted `AppRun`: it rewrites `$0`
path resolution (broken when AppRun is reached through a symlink in
`HOMEBREW_PREFIX/bin`) and exports `TAVERN_DATADIR`/`TAVERN_LOCALEDIR` so the
Python app finds its gresource and icons inside the AppDir instead of the
hardcoded meson prefix. Both patches require the inspected AppRun strings;
preflight refuses an unrecognized launcher rather than silently leaving it
unpatched. Both launchers need the declared Homebrew Python/GTK dependencies.

## Skill: bump-the-tavern-cask

1. Find the new release and its assets:
   `Tavern-macOS.zip` and `Tavern-Linux.AppImage` under
   `https://github.com/tuna-os/Tavern/releases/download/v<version>/`.
2. Download both and take real digests — do not copy a digest from release
   notes: `curl -sSfL -o - <url> | sha256sum`.
3. Update `version`, then **both** `sha256` values — they live in separate
   `on_macos` and `on_linux` blocks and it is easy to update one.
4. Extract the AppImage and inspect its application/icon paths, AppRun,
   wrapped executable and GTK hook. Inspect `Tavern.app/Contents/Info.plist`
   in the ZIP independently. Update platform-specific artifact, desktop,
   icon and cleanup paths only to match the corresponding released bytes.
5. Exercise the actual `preflight` block in an isolated staging directory
   and temporary HOME. Launch through a bin symlink, checking data/resource,
   typelib and library lookup. Never run cleanup against a real user HOME.
6. `bash scripts/validate-tap.sh`, then note in the PR how the digests were
   obtained.

## Working alongside Hive

This repository is worked by Hive, an automated agent fleet that claims
issues labelled `stage/010-actionable` + `approved-direction`. If you are
an agent that is not Hive, feed and unblock that pipeline rather than
running a parallel one. Canonical guidance:
<https://github.com/tuna-os/.github/blob/main/AGENTS.md#working-alongside-hive>

- Don't implement or open a PR covering a `stage/010-actionable` +
  `approved-direction` issue unless James explicitly directs you to;
  skip anything with a live `hive:claim`, `stage/020-claimed`, or
  `stage/030-pr-in-progress`.
- Shape Hive-ready issues (problem, evidence, scope, acceptance
  checklist) instead of writing parallel PRs, and never add
  `approved-direction` to your own filings — that is a human signal.
- An open PR covering an issue locks Hive out of it
  (`stage/040-covered-by-pr`), even if red or abandoned: land promptly
  or close it and release the issue. Resolve review threads promptly.
- Be CI-light: never re-run a full suite to check greenness (cancelled
  ≠ failed), don't push no-op branch updates, batch related changes.
- Label honestly (`epic` is never-claim; `stage/045-needs-decision`
  parks for a maintainer ruling) and don't strip Hive's `stage/*`,
  `agent/*`, or `hive/*` labels.
- Security-sensitive work (auth, crypto, canonicalisation,
  account-recovery, sec-check findings) stays human-gated: shape the
  issue, flag the risk, and stop.
