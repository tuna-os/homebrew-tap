# AGENTS.md — agent guide for tuna-os/homebrew-tap

The **Homebrew tap** for TunaOS tools: what `brew tap tuna-os/tap` resolves
against. `Formula/` holds source-built formulae, `Casks/` packaged apps.

Human docs: [`README.md`](README.md), [`CONTRIBUTING.md`](CONTRIBUTING.md),
[`ROADMAP.md`](ROADMAP.md) (the admission and freshness contract).

## A green check proves less than it looks like

`scripts/validate-tap.sh` is static. Per file it runs `ruby -c`, requires every
download URL literal, however spelled (`url`, `head`, `mirror`, `root_url`,
any quoting), to name a release asset, tag archive, release feed or git head
under `https://github.com/tuna-os/`, and requires a pinned
64-hex `sha256` (no `:no_check`). It never downloads anything, so a 404 URL
inside the org or a wrong-but-well-formed `sha256` still passes it.

Since [#81](https://github.com/tuna-os/homebrew-tap/pull/81), `ci.yml` also
has `test-formula` and `test-cask` jobs: `brew audit`, then a Linux install of
`corral-vm` (with `brew test`) and of the `tavern` cask (launched under Xvfb).
Nothing installs `bluefin-cli`, and nothing runs on macOS. For those, verify
URLs and digests by hand and say in the PR how you did it.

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
diff whether `Formula/**`, `Casks/**`, `scripts/**` or the workflow changed, and
the three real jobs are skipped when none did. A skipped job satisfies a
required check of the same name, so `Validate formulas and casks` can be a
required check without blocking docs-only PRs.

Other workflows do run on a docs-only PR:

- `ste.yml` ("Prose") runs on `**.md`, `**.mdx`, `.ste-budget` and itself. It
  calls the shared `tuna-os/.github` STE linter, which checks `README.md`,
  `CONTRIBUTING.md` and any `docs/`/`blog/` tree (not `AGENTS.md` or
  `ROADMAP.md`) against `.ste-budget`. The budget is `0`, so any new finding
  in those files fails the PR. Reproduce from this repo's root with a
  `tuna-os/.github` checkout:
  `node <path-to-.github>/.github/actions/ste-lint/ste-lint.mjs --summary`.
- `actions-security.yml` runs on every PR: `gh actions-lock --verify` against
  `.github/workflows/actions.lock`, and `zizmor` over the workflows. A
  workflow change that adds or moves a `uses:` pin must update `actions.lock`
  in the same PR.
- `drop-bot-review-requests.yml` removes auto-requested reviewers from
  bot-authored PRs. It is not a check on content.

There is no `codecov.yml`. Nothing here produces or uploads coverage (the only
suite is `scripts/test-validate-tap.sh`, a bash regression suite for the
validator that CI runs without coverage), so a threshold would be inert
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
the same way (`matchFileNames` plus `"enabled": false`). Add that rule in the
same PR as any new generated formula.

`corral-vm` is published from `tuna-os/corral` by its `release-brew.yml`
(`mislav/bump-homebrew-formula-action`, not GoReleaser) — a hand edit to its
version or `sha256` is overwritten by the next release, so fix it upstream.
It is named `corral-vm` only to avoid clashing with homebrew/core's unrelated
`corral`; the installed command is still `corral`.

Tavern's pipeline updates only the cask version and checksums. It can now
write here: `github-actions[bot]` pushed the v0.1.66 bump (3760176,
2026-12-01) with no pull request, and no workflow in this repository touches
the cask. Version bumps no longer need a manual PR. Cask structure and
lifecycle changes belong in this repository.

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
