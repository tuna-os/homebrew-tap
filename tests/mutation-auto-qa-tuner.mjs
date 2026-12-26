#!/usr/bin/env node
/**
 * Mutation check for scripts/auto-qa-tuner.mjs: apply one mutant at a time to
 * a temporary copy of the tuner and require its test suite to fail for each.
 *
 * Dependency-free. Run with: `node tests/mutation-auto-qa-tuner.mjs`
 */
import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const REPO_ROOT = dirname(dirname(fileURLToPath(import.meta.url)));

// [original, mutant]; each original must occur exactly once in the tuner, so
// that an edit to the tuner cannot silently turn a mutant into a no-op.
const MUTANTS = [
  ["runs < minSampleRuns", "runs <= minSampleRuns"],
  ["rate > gate.alert_threshold", "rate >= gate.alert_threshold"],
  ["proposed < gate.alert_threshold", "proposed <= gate.alert_threshold"],
  ["obs.failures > obs.runs", "obs.failures >= obs.runs"],
  ["obs[key] < 0", "obs[key] <= 0"],
  ["config[key] <= 0", "config[key] < 0"],
  ["config.step <= 0", "config.step < 0"],
  ["config.step > 1", "config.step >= 1"],
  ["gate[key] < 0", "gate[key] <= 0"],
  ["gate[key] > 1", "gate[key] >= 1"],
  [" || gate[key] > 1", ""],
  ["gate.min_threshold <= gate.alert_threshold", "gate.min_threshold < gate.alert_threshold"],
  ["gate.alert_threshold <= gate.max_threshold", "gate.alert_threshold < gate.max_threshold"],
  ["Math.max(lo, x)", "x"],
  ["!args.config || !args.observations", "!args.config"],
  ["!args.config || !args.observations", "!args.observations"],
];

const dir = mkdtempSync(join(tmpdir(), "auto-qa-mutation-"));
try {
  for (const path of ["scripts", "tests", ".github"]) {
    cpSync(join(REPO_ROOT, path), join(dir, path), { recursive: true });
  }
  const tuner = join(dir, "scripts", "auto-qa-tuner.mjs");
  const source = readFileSync(tuner, "utf8");
  const env = { ...process.env };
  // Set when this runs under `node --test`; it would change the child's output.
  delete env.NODE_TEST_CONTEXT;
  const runTests = () =>
    spawnSync(process.execPath, ["--test", join("tests", "test-auto-qa-tuner.mjs")], {
      cwd: dir,
      env,
      encoding: "utf8",
      timeout: 60_000,
    });

  // A copy that fails unmutated would report every mutant as killed.
  const baseline = runTests();
  if (baseline.status !== 0) {
    throw new Error(`tests fail on the unmutated tuner:\n${baseline.stdout}${baseline.stderr}`);
  }

  let survived = 0;
  for (const [original, mutant] of MUTANTS) {
    if (source.split(original).length !== 2) {
      throw new Error(`expected exactly one occurrence of \`${original}\` in the tuner`);
    }
    writeFileSync(tuner, source.replace(original, () => mutant));
    const passed = runTests().status === 0;
    if (passed) survived++;
    console.log(`${passed ? "SURVIVED" : "killed  "}  \`${original}\` -> \`${mutant}\``);
  }
  console.log(`${MUTANTS.length - survived}/${MUTANTS.length} mutants killed`);
  process.exitCode = survived === 0 ? 0 : 1;
} finally {
  rmSync(dir, { recursive: true, force: true });
}
