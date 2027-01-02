#!/usr/bin/env node
// Fixed-seed fuzz driver for scripts/validate-tap.sh's URL/comment classifier.
// Generates random formula and cask bodies, runs the real validator on each
// with a fake ruby on PATH (so the totals fallback runs, as in the shell suite),
// and checks one oracle: when the validator exits 0, every scheme-bearing
// literal that is neither in a comment nor a homepage must be a release asset
// (or its directory), a tag archive or the release feed under
// https://github.com/tuna-os/, or, on a head call only, the repository itself,
// and must have no dot segment or %2E. The oracle restates that policy on its
// own, so weakening any one rule of the validator shows up as a violation.
//
// Usage: node tests/fuzz-validate-tap.mjs [seed] [cases]
// FUZZ_VALIDATOR=/path/to/validate-tap.sh runs another copy of the validator,
// for checking that the fuzz fails when a rule is weakened.
import { spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const seed = Number(process.argv[2] ?? 20270102);
const cases = Number(process.argv[3] ?? 600);
const PREFIX = "https://github.com/tuna-os/";
const DIGEST = "0".repeat(64);

function rng(a) {
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const rand = rng(seed);
const pick = (xs) => xs[Math.floor(rand() * xs.length)];
const chance = (p) => rand() < p;

const GOOD = [
  `${PREFIX}foo/releases/download/v1.0.0/foo.zip`,
  `${PREFIX}foo/releases/download/v1.0.0/sub/foo.tar.gz`,
  `${PREFIX}foo/archive/refs/tags/v1.0.0.tar.gz`,
  `${PREFIX}foo/archive/refs/tags/v1.0.0.zip`,
  `${PREFIX}foo/releases.atom`,
];
// Valid only as the argument of a head call.
const HEAD_ONLY = [`${PREFIX}foo`, `${PREFIX}foo.git`];
const BAD = [
  "https://example.com/foo.tar.gz",
  "http://github.com/tuna-os/foo/releases/download/v1/a.zip",
  "ftp://github.com/tuna-os/foo/releases/download/v1/a.zip",
  "https://evil.com/https://github.com/tuna-os/foo/releases/download/v1/a.zip",
  "https://github.com/tuna-osx/foo/releases/download/v1/a.zip",
  "https://github.com/other/foo/archive/refs/tags/v1.tar.gz",
  `${PREFIX}foo/releases/download/v1/../../../evil/a/raw/x.zip`,
  `${PREFIX}foo/releases/download/%2E%2E/a.zip`,
  `${PREFIX}foo/releases/download/v1/%2e%2e/a.zip`,
  `${PREFIX}../evil/foo/releases/download/v1/a.zip`,
  // Dot segments that the published-URL and repository patterns alone accept,
  // so only the dot-segment rule rejects them.
  `${PREFIX}foo/releases/download/../a.zip`,
  `${PREFIX}foo/releases/download/v1/..`,
  `${PREFIX}foo/releases/download/v1/.`,
  `${PREFIX}foo/releases/download/./a.zip`,
  `${PREFIX}foo/releases/download/v1/a.zip/..`,
  `${PREFIX}..`,
  `${PREFIX}.`,
  `${PREFIX}foo/archive/refs/tags/./v1.tar.gz`,
  `${PREFIX}foo/archive/0123456789abcdef.tar.gz`,
  `${PREFIX}foo/archive/refs/pull/1/head.tar.gz`,
  `${PREFIX}foo/raw/main/a.rb`,
  `${PREFIX}foo.git`,
  `${PREFIX}foo/releases/download/v1/a.zip?x=https://evil.com/`,
  `${PREFIX}foo/releases/download/v1/a.zip#x`,
];
const POOL = [...GOOD, ...GOOD, ...HEAD_ONLY, ...BAD];
const CALLS = ["url", "mirror", "root_url", "head", "homepage", "livecheck_url", "source"];

function literal(url) {
  const style = pick(["dq", "sq", "pct-q", "pct-Q", "paren", "paren-sq", "tab"]);
  switch (style) {
    case "dq": return `"${url}"`;
    case "sq": return `'${url}'`;
    case "pct-q": return `%q(${url})`;
    case "pct-Q": return `%Q(${url})`;
    case "paren": return `("${url}")`;
    case "paren-sq": return `('${url}')`;
    default: return `\t"${url}"`;
  }
}

// Returns the emitted lines and the literals they carry, with the oracle facts.
function statement(url, call, commented) {
  const lit = literal(url);
  const code = `  ${call}${lit.startsWith("(") || lit.startsWith("\t") ? "" : " "}${lit}`;
  const fact = { url, call, commented };
  if (commented) {
    return { lines: [pick([`  # ${code.trim()}`, `#${code}`, `    #\t${code.trim()}`])], facts: [fact] };
  }
  if (call === "url" && chance(0.3)) {
    return { lines: [`${code}${pick([" # note", "\t# note", " # see https://example.com/doc"])}`], facts: [fact] };
  }
  if (chance(0.15)) {
    const chained = pick(["mirror", "url", "head", "homepage"]);
    const second = pick(POOL);
    return {
      lines: [`${code}; ${chained} "${second}"`],
      facts: [fact, { url: second, call: chained, commented: false }],
    };
  }
  return { lines: [code], facts: [fact] };
}

function body(kind) {
  const lines = [kind === "cask" ? 'cask "foo" do' : "class Foo < Formula"];
  const facts = [];
  const n = 1 + Math.floor(rand() * 4);
  for (let i = 0; i < n; i++) {
    const call = chance(0.6) ? "url" : pick(CALLS);
    const url = chance(0.5) ? pick(GOOD) : pick(POOL);
    const st = statement(url, call, chance(0.2));
    lines.push(...st.lines);
    facts.push(...st.facts);
    // Every live url call, chained ones included, gets its own digest.
    for (const f of st.facts) {
      if (f.call === "url" && !f.commented && chance(0.95)) lines.push(`  sha256 "${DIGEST}"`);
    }
    if (chance(0.15)) lines.push(`  homepage "${pick(["https://example.com/", ...GOOD])}"`);
  }
  // Calls the generator emitted on top of the url/sha256 pairs must not unbalance totals.
  lines.push("end");
  return { text: lines.join("\n") + "\n", facts };
}

const SEGMENT = "[A-Za-z0-9._+~-]+";
const NAME = "[A-Za-z0-9._-]+";
const PUBLISHED = new RegExp(
  `^${PREFIX}${NAME}/(releases/download/${SEGMENT}(/${SEGMENT})?|archive/refs/tags/${SEGMENT}\\.(tar\\.gz|zip)|releases\\.atom)$`,
);
const REPOSITORY = new RegExp(`^${PREFIX}${NAME}$`);
const DOT_SEGMENT = /\/\.{1,2}(\/|$)|%2e/i;

// A download literal is allowed when it is published by the org (release
// asset or directory, tag archive, release feed) or, on head, the repository.
// Anything else (other hosts, commit and PR archives, raw files, query
// strings, fragments, .git outside head, dot segments) must have been refused.
function allowed({ url, call }) {
  if (DOT_SEGMENT.test(url)) return false;
  if (call === "head" && REPOSITORY.test(url.replace(/\.git$/, ""))) return true;
  return PUBLISHED.test(url);
}

function violations(facts) {
  const bad = [];
  for (const f of facts) {
    if (f.commented || f.call === "homepage" || !/^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(f.url)) continue;
    if (!allowed(f)) bad.push(`${f.call} ${f.url}`);
  }
  return bad;
}

const work = mkdtempSync(join(tmpdir(), "fuzz-validate-"));
try {
  mkdirSync(join(work, "scripts"));
  copyFileSync(process.env.FUZZ_VALIDATOR ?? join(root, "scripts/validate-tap.sh"), join(work, "scripts/validate-tap.sh"));
  mkdirSync(join(work, "bin"));
  writeFileSync(join(work, "bin/ruby"), '#!/usr/bin/env bash\n[ "$1" = "-c" ] && { echo "Syntax OK"; exit 0; }\nexit 1\n');
  chmodSync(join(work, "bin/ruby"), 0o755);
  const env = { ...process.env, PATH: `${join(work, "bin")}:${process.env.PATH}` };

  let accepted = 0;
  let rejected = 0;
  const found = [];
  for (let i = 0; i < cases; i++) {
    const kind = chance(0.5) ? "formula" : "cask";
    const { text, facts } = body(kind);
    for (const d of ["Formula", "Casks"]) {
      rmSync(join(work, d), { recursive: true, force: true });
      mkdirSync(join(work, d));
    }
    writeFileSync(join(work, kind === "cask" ? "Casks/foo.rb" : "Formula/foo.rb"), text);
    const r = spawnSync("bash", ["scripts/validate-tap.sh"], { cwd: work, env, encoding: "utf8" });
    if (r.status === 0) {
      accepted++;
      const bad = violations(facts);
      if (bad.length) found.push({ case: i, bad, text });
    } else {
      rejected++;
    }
  }

  console.log(`seed ${seed}: ${cases} cases, ${accepted} accepted, ${rejected} rejected, ${found.length} oracle violations`);
  for (const f of found) console.error(`VIOLATION case ${f.case}: ${f.bad.join(", ")}\n${f.text}`);
  if (found.length || accepted === 0 || rejected === 0) {
    if (!found.length) console.error("fuzz run is vacuous: it needs both accepted and rejected cases");
    process.exitCode = 1;
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}
