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
// A second phase fuzzes the awk JSON walker in renovate_disables(): a
// GoReleaser-marked Formula/gen.rb is paired with generated renovate.json
// text, and when the validator exits 0 the oracle requires plain JSON with no
// \u escape or duplicate packageRules key, and a top-level packageRules rule
// that disables the file without narrowing and is not re-enabled later.
//
// Usage: node tests/fuzz-validate-tap.mjs [seed] [cases]
// FUZZ_VALIDATOR=/path/to/validate-tap.sh runs another copy of the validator,
// for checking that the fuzz fails when a rule is weakened.
import { spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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

// ---- Renovate phase ----
const TARGET = "Formula/gen.rb";
const J = JSON.stringify;
const DESCRIPTIONS = [
  "plain",
  "braces { } [ ] inside",
  'quoted "enabled": true',
  "back\\slash \\\" and } brace",
  `mentions ${TARGET} and "enabled": true`,
  "a, b: c",
];
// Matcher names from before Renovate added the match prefix: the same ten as
// the legacy list in renovate_disables().
const LEGACY = [
  "paths", "languages", "baseBranchList", "managers", "datasources", "depTypeList",
  "packageNames", "packagePatterns", "sourceUrlPrefixes", "updateTypes",
];
{
  // Fail loudly if the validator's legacy list changes and this copy does not.
  const src = readFileSync(join(root, "scripts/validate-tap.sh"), "utf8");
  const m = src.match(/split\(([^)]*?), names/s);
  const listed = m ? [...m[1].matchAll(/"([^"]*)"/g)].flatMap((q) => q[1].split(/\s+/)).filter(Boolean) : [];
  if ([...listed].sort().join() !== [...LEGACY].sort().join()) {
    console.error(`LEGACY differs from scripts/validate-tap.sh: ${listed.join(" ")}`);
    process.exit(2);
  }
}
const NARROWING = ["matchPackageNames", "matchManagers", "matchDatasources", "matchUpdateTypes", "excludePackageNames", "matchPaths", ...LEGACY];

// A rule is a list of [key, raw JSON text] pairs so that duplicate keys survive.
function harmless() {
  const extra = [];
  if (chance(0.5)) extra.push(["description", J(pick(DESCRIPTIONS))]);
  if (chance(0.3)) extra.push(["labels", J(["a", "b}"])]);
  if (chance(0.3)) extra.push(["automerge", J({ on: { nested: [1, { deep: "x" }] } })]);
  if (chance(0.15)) extra.push(["note", J({ enabled: true })]);
  return extra;
}
function disablingRule() {
  const fields = [["matchFileNames", J(chance(0.3) ? ["other.rb", TARGET] : [TARGET])], ["enabled", "false"], ...harmless()];
  return fields;
}
function shuffled(xs) {
  const a = [...xs];
  for (let i = a.length - 1; i > 0; i--) {
    const j = Math.floor(rand() * (i + 1));
    [a[i], a[j]] = [a[j], a[i]];
  }
  return a;
}
function badRule() {
  const kind = pick([
    "no-enabled", "nested-enabled", "negated", "narrowing", "dup-names", "enabled-true", "unrelated",
    "other-file", "string-enabled",
  ]);
  switch (kind) {
    case "no-enabled": return [["matchFileNames", J([TARGET])], ...harmless()];
    case "nested-enabled": return [["matchFileNames", J([TARGET])], ["x", J({ enabled: false })]];
    case "negated": return [["matchFileNames", J([TARGET, `!${TARGET}`])], ["enabled", "false"]];
    case "narrowing": return [["matchFileNames", J([TARGET])], ["enabled", "false"], [pick(NARROWING), J(["x"])]];
    case "dup-names": return [["matchFileNames", J([TARGET])], ["matchFileNames", J(["other.rb"])], ["enabled", "false"]];
    case "enabled-true": return [["matchFileNames", J([TARGET])], ["enabled", "true"]];
    case "other-file": return [["matchFileNames", J(["Formula/other.rb"])], ["enabled", "false"]];
    case "string-enabled": return [["matchFileNames", J([TARGET])], ["enabled", J("false")]];
    default: return [["matchPackageNames", J(["x"])], ["enabled", "false"]];
  }
}
function reenablingRule() {
  return pick([
    [["matchFileNames", J([TARGET])], ["enabled", "true"]],
    [["matchFileNames", J([TARGET])], ["nested", J({ enabled: true })], ["enabled", "false"]],
    [["packageRules", J([{ matchFileNames: [TARGET], enabled: true }])]],
    [["description", J(TARGET)], ["inner", J({ deep: { enabled: true } })]],
  ]);
}
const obj = (pairs, ind) => `{${pairs.map(([k, v]) => `${ind}${J(k)}:${chance(0.5) ? " " : ""}${v}`).join(",")}${ind.length ? "\n" : ""}}`;

let narrowedCount = 0;
function renovateText() {
  const mode = pick(["valid", "valid", "valid", "invalid-rules", "reenabled", "mutated", "narrowed", "narrowed", "missing"]);
  if (mode === "missing") return null;
  const ind = pick(["", "\n  ", "\n    "]);
  const rules = [];
  if (mode === "narrowed") {
    // The only rule naming the file also carries one narrowing key, cycling
    // through all of them, so each key is the sole reason for a rejection.
    const key = NARROWING[narrowedCount++ % NARROWING.length];
    rules.push([["matchFileNames", J([TARGET])], ["enabled", "false"], [key, J(["x"])]]);
  } else {
    if (chance(0.4)) rules.push(badRule());
    if (mode === "reenabled" && chance(0.5)) rules.push(reenablingRule());
    if (mode !== "invalid-rules" || chance(0.3)) rules.push(disablingRule());
    if (mode === "invalid-rules") rules.push(badRule());
    if (mode === "reenabled") rules.push(reenablingRule());
    if (chance(0.3)) rules.push(disablingRule());
  }
  const top = [];
  if (chance(0.4)) top.push(["extends", J(["config:recommended"])]);
  if (chance(0.15)) top.push(["other", J({ packageRules: [{ matchFileNames: [TARGET], enabled: false }] })]);
  const rulesText = `[${rules.map((r) => obj(shuffled(r), ind)).join(",")}]`;
  if (mode === "invalid-rules" && chance(0.4)) {
    // A rule that sits outside the top-level packageRules array.
    top.push(["nested", J({ packageRules: [{ matchFileNames: [TARGET], enabled: false }] })]);
    top.push(["packageRules", "[]"]);
  } else {
    top.push(["packageRules", rulesText]);
  }
  if (chance(0.1)) top.push(["packageRules", rulesText]);
  let text = obj(shuffled(top), ind) + "\n";
  if (mode === "mutated" || chance(0.05)) {
    const m = pick(["comment", "line-comment", "unquoted", "truncated", "unicode", "single-quote", "extra-close", "two-docs"]);
    if (m === "comment") text = text.replace(/\{/, "{ /* c */");
    else if (m === "line-comment") text = text.replace(/\{/, "{ // c\n");
    else if (m === "unquoted") text = text.replace('"packageRules"', "packageRules");
    else if (m === "truncated") text = text.slice(0, Math.max(1, Math.floor(rand() * (text.length - 2))));
    else if (m === "unicode") text = text.replace("Formula/gen.rb", "Formula/gen\\u002erb");
    else if (m === "single-quote") text = text.replace('"Formula/gen.rb"', "'Formula/gen.rb'");
    else if (m === "extra-close") text = text.trimEnd() + "}\n";
    else text = text + text;
  }
  return text;
}

// Plain-JSON oracle: the checks restate the policy independently of the awk.
function containsEnabledTrue(v) {
  if (Array.isArray(v)) return v.some(containsEnabledTrue);
  if (v && typeof v === "object") return Object.entries(v).some(([k, x]) => (k === "enabled" && x === true) || containsEnabledTrue(x));
  return false;
}
function mentionsTarget(v) {
  if (typeof v === "string") return v === TARGET;
  if (Array.isArray(v)) return v.some(mentionsTarget);
  if (v && typeof v === "object") return Object.values(v).some(mentionsTarget);
  return false;
}
function renovateViolation(text) {
  if (text === null) return "accepted without renovate.json";
  let doc;
  try {
    doc = JSON.parse(text);
  } catch {
    return "accepted text that JSON.parse rejects";
  }
  if (/\\u/.test(text)) return "accepted a \\u escape";
  if ((text.match(/"packageRules"\s*:/g) ?? []).length > 1 && countTopLevelRules(text) > 1) return "accepted a duplicate top-level packageRules key";
  const rules = doc && Array.isArray(doc.packageRules) ? doc.packageRules : null;
  if (!rules) return "accepted without a top-level packageRules array";
  let disabled = false;
  for (const rule of rules) {
    if (!rule || typeof rule !== "object") continue;
    const names = Array.isArray(rule.matchFileNames) ? rule.matchFileNames : [];
    const narrowed =
      names.some((n) => typeof n === "string" && n.startsWith("!")) ||
      Object.keys(rule).some((k) => k !== "matchFileNames" && (/^(match|exclude)/.test(k) || LEGACY.includes(k)));
    if (mentionsTarget(rule) && containsEnabledTrue(rule)) disabled = false;
    else if (names.includes(TARGET) && rule.enabled === false && !narrowed) disabled = true;
  }
  return disabled ? "" : "accepted without an effective disabling rule";
}
// Counts top-level keys named packageRules by walking the parsed text.
function countTopLevelRules(text) {
  let depth = 0, inStr = false, count = 0, start = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (inStr) {
      if (c === "\\") i++;
      else if (c === '"') {
        inStr = false;
        if (depth === 1 && text.slice(start, i + 1) === '"packageRules"' && /^\s*:/.test(text.slice(i + 1))) count++;
      }
    } else if (c === '"') { inStr = true; start = i; }
    else if (c === "{" || c === "[") depth++;
    else if (c === "}" || c === "]") depth--;
  }
  return count;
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

  // Renovate phase.
  for (const d of ["Formula", "Casks"]) {
    rmSync(join(work, d), { recursive: true, force: true });
    mkdirSync(join(work, d));
  }
  writeFileSync(
    join(work, "Formula/gen.rb"),
    `# This file was generated by GoReleaser. DO NOT EDIT.\nclass Gen < Formula\n  url "${PREFIX}gen/releases/download/v1.0.0/gen.tar.gz"\n  sha256 "${DIGEST}"\nend\n`,
  );
  let rAccepted = 0;
  let rRejected = 0;
  const rFound = [];
  for (let i = 0; i < cases; i++) {
    const text = renovateText();
    const renovate = join(work, "renovate.json");
    if (text === null) rmSync(renovate, { force: true });
    else writeFileSync(renovate, text);
    const r = spawnSync("bash", ["scripts/validate-tap.sh"], { cwd: work, env, encoding: "utf8" });
    if (r.status === 0) {
      rAccepted++;
      const why = renovateViolation(text);
      if (why) rFound.push({ case: i, why, text });
    } else {
      rRejected++;
    }
  }
  console.log(`renovate: ${cases} cases, ${rAccepted} accepted, ${rRejected} rejected, ${rFound.length} oracle violations`);
  for (const f of rFound) console.error(`RENOVATE VIOLATION case ${f.case}: ${f.why}\n${f.text}`);
  if (rFound.length || rAccepted === 0 || rRejected === 0) {
    if (!rFound.length) console.error("renovate fuzz run is vacuous: it needs both accepted and rejected cases");
    process.exitCode = 1;
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}
