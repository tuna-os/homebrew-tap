#!/usr/bin/env node
/**
 * Tests for auto-qa-tuner.mjs and .github/auto-qa-tuning.json
 * (tuna-os/homebrew-tap#25).
 *
 * Dependency-free: uses only the node:test runner and node:assert/strict.
 * Run with: `node --test tests/test-auto-qa-tuner.mjs`
 */
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  EXIT_ATTENTION,
  EXIT_ERROR,
  EXIT_STEADY,
  formatReport,
  loadJson,
  tune,
  tuneGate,
  validateConfig,
} from "../scripts/auto-qa-tuner.mjs";

const REPO_ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const TUNER = join(REPO_ROOT, "scripts", "auto-qa-tuner.mjs");
const REPO_CONFIG = join(REPO_ROOT, ".github", "auto-qa-tuning.json");

function gate(overrides = {}) {
  return {
    name: "example",
    workflow: "example-check.yml",
    alert_threshold: 0.2,
    min_threshold: 0.05,
    max_threshold: 0.5,
    ...overrides,
  };
}

function config(gates = [gate()]) {
  return { version: 1, window_days: 30, min_sample_runs: 5, step: 0.05, gates };
}

describe("repository .github/auto-qa-tuning.json", () => {
  it("passes validateConfig and references existing workflows", () => {
    const cfg = loadJson(REPO_CONFIG);
    assert.doesNotThrow(() => validateConfig(cfg));
    for (const g of cfg.gates) {
      const workflowPath = join(REPO_ROOT, ".github", "workflows", g.workflow);
      assert.equal(existsSync(workflowPath), true, `missing workflow ${g.workflow}`);
    }
  });
});

describe("tuneGate", () => {
  it("tightens one step when the gate is comfortably healthy", () => {
    const out = tuneGate(gate(), { runs: 20, failures: 0 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "tighten");
    assert.equal(out.proposed, 0.15);
    assert.equal(out.rate, 0);
  });

  it("never tightens by more than one step per run", () => {
    const out = tuneGate(
      gate({ alert_threshold: 0.5 }),
      { runs: 100, failures: 0 },
      { minSampleRuns: 5, step: 0.05 },
    );
    assert.equal(out.status, "tighten");
    assert.equal(out.proposed, 0.45);
  });

  it("tightens by a step finer than 0.01", () => {
    const out = tuneGate(gate(), { runs: 100, failures: 0 }, { minSampleRuns: 5, step: 0.004 });
    assert.equal(out.status, "tighten");
    assert.equal(out.proposed, 0.196);
  });

  it("does not overshoot a step with more than 2 decimals", () => {
    const out = tuneGate(gate(), { runs: 100, failures: 0 }, { minSampleRuns: 5, step: 0.016 });
    assert.equal(out.proposed, 0.184);
  });

  it("never proposes a threshold below the observed rate", () => {
    const out = tuneGate(
      gate({ alert_threshold: 0.145 }),
      { runs: 1000, failures: 144 },
      { minSampleRuns: 5, step: 0.001 },
    );
    assert.ok(out.proposed >= 0.144, `proposed ${out.proposed}`);
    assert.equal(out.status, "steady");
  });

  it("is steady when the observed rate sits at the threshold headroom", () => {
    // rate + step == threshold -> candidate == threshold -> no change.
    const out = tuneGate(gate(), { runs: 20, failures: 3 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.rate, 0.15);
    assert.equal(out.status, "steady");
    assert.equal(out.proposed, 0.2);
  });

  it("holds the threshold and reports a breach when the rate exceeds it", () => {
    const out = tuneGate(gate(), { runs: 10, failures: 5 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "breach");
    assert.equal(out.proposed, 0.2);
  });

  it("treats a rate exactly at the threshold as steady, not a breach", () => {
    const out = tuneGate(gate(), { runs: 10, failures: 2 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "steady");
  });

  it("reports a breach when the raw rate exceeds the threshold but rounds onto it", () => {
    const opts = { minSampleRuns: 5, step: 0.05 };
    const out = tuneGate(gate(), { runs: 1000, failures: 204 }, opts);
    assert.equal(out.status, "breach");
    assert.equal(out.proposed, 0.2);
    assert.equal(out.rate, 0.2); // the reported rate stays rounded
    assert.equal(tuneGate(gate(), { runs: 1000, failures: 200 }, opts).status, "steady");
  });

  it("is steady when the raw rate is below the threshold but rounds above it", () => {
    const out = tuneGate(
      gate({ alert_threshold: 0.207 }),
      { runs: 1000, failures: 206 },
      { minSampleRuns: 5, step: 0.05 },
    );
    assert.equal(out.rate, 0.21);
    assert.equal(out.status, "steady");
    assert.equal(out.proposed, 0.207);
  });

  it("never tightens below min_threshold", () => {
    const g = gate({ alert_threshold: 0.06, min_threshold: 0.05 });
    const out = tuneGate(g, { runs: 20, failures: 0 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "tighten");
    assert.equal(out.proposed, 0.05);
    const again = tuneGate(
      { ...g, alert_threshold: out.proposed },
      { runs: 20, failures: 0 },
      { minSampleRuns: 5, step: 0.05 },
    );
    assert.equal(again.status, "steady");
    assert.equal(again.proposed, 0.05);
  });

  it("reports insufficient-data below the sample minimum", () => {
    const out = tuneGate(gate(), { runs: 4, failures: 4 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "insufficient-data");
    assert.equal(out.proposed, 0.2);
  });

  it("judges a gate with exactly min_sample_runs runs", () => {
    const out = tuneGate(gate(), { runs: 5, failures: 0 }, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "tighten");
  });

  it("never proposes below min_threshold when min_threshold exceeds step", () => {
    const out = tuneGate(
      gate({ alert_threshold: 0.18, min_threshold: 0.15 }),
      { runs: 20, failures: 0 },
      { minSampleRuns: 5, step: 0.05 },
    );
    assert.equal(out.proposed, 0.15);
  });

  it("treats a missing observation as zero runs", () => {
    const out = tuneGate(gate(), undefined, { minSampleRuns: 5, step: 0.05 });
    assert.equal(out.status, "insufficient-data");
    assert.equal(out.rate, 0);
  });
});

describe("tune", () => {
  it("ignores observations for gates the config no longer tracks", () => {
    const result = tune(config(), {
      example: { runs: 10, failures: 0 },
      retired: { runs: 10, failures: 10 },
    });
    assert.equal(result.gates.length, 1);
  });

  it("flags needsAttention on breach or tighten, but not when steady", () => {
    assert.equal(tune(config(), { example: { runs: 10, failures: 5 } }).needsAttention, true);
    assert.equal(tune(config(), { example: { runs: 10, failures: 0 } }).needsAttention, true);
    assert.equal(tune(config(), { example: { runs: 2, failures: 0 } }).needsAttention, false);
  });

  it("rejects configs with inverted bounds", () => {
    assert.throws(
      () => validateConfig(config([gate({ alert_threshold: 0.6, max_threshold: 0.5 })])),
      /min_threshold <= alert_threshold <= max_threshold/,
    );
  });

  it("rejects duplicate gate names", () => {
    assert.throws(() => validateConfig(config([gate(), gate()])), /duplicate gate name/);
  });

  it("rejects invalid step or non-integer window_days", () => {
    assert.throws(() => validateConfig({ ...config(), step: 1.5 }), /config\.step/);
    assert.throws(() => validateConfig({ ...config(), window_days: 7.5 }), /window_days/);
  });

  it("accepts step exactly 1 and rejects step 0", () => {
    assert.doesNotThrow(() => validateConfig({ ...config(), step: 1 }));
    assert.throws(() => validateConfig({ ...config(), step: 0 }), /config\.step/);
  });

  it("rejects zero window_days and min_sample_runs", () => {
    assert.throws(() => validateConfig({ ...config(), window_days: 0 }), /window_days/);
    assert.throws(() => validateConfig({ ...config(), min_sample_runs: 0 }), /min_sample_runs/);
  });

  it("accepts thresholds of exactly 0 and 1", () => {
    const g = gate({ alert_threshold: 0.5, min_threshold: 0, max_threshold: 1 });
    assert.doesNotThrow(() => validateConfig(config([g])));
  });

  it("rejects a threshold above 1", () => {
    assert.throws(() => validateConfig(config([gate({ max_threshold: 1.5 })])), /max_threshold must be/);
  });

  it("accepts an alert_threshold equal to either bound", () => {
    assert.doesNotThrow(() => validateConfig(config([gate({ alert_threshold: 0.05 })])));
    assert.doesNotThrow(() => validateConfig(config([gate({ alert_threshold: 0.5 })])));
  });

  it("reports a breach when every run failed", () => {
    const result = tune(config(), { example: { runs: 5, failures: 5 } });
    assert.equal(result.gates[0].rate, 1);
    assert.equal(result.gates[0].status, "breach");
  });

  it("rejects observations where failures exceed runs", () => {
    assert.throws(() => tune(config(), { example: { runs: 1, failures: 2 } }), /cannot exceed runs/);
  });

  it("rejects non-object observations", () => {
    assert.throws(() => tune(config(), []), /must be a JSON object/);
  });
});

describe("formatReport", () => {
  it("renders a markdown table with one row per gate", () => {
    const result = tune(config([gate(), gate({ name: "other" })]), {
      example: { runs: 10, failures: 0 },
      other: { runs: 1, failures: 0 },
    });
    const report = formatReport(result, config());
    assert.match(report, /\| example \| 10 \| 0 \| 0\.00 \| 0\.20 \| 0\.15 \| tighten \|/);
    assert.match(report, /\| other \| 1 \| 0 .*\| insufficient-data \|/);
  });
});

describe("formatReport precision", () => {
  it("shows a change smaller than 0.01", () => {
    const cfg = { ...config(), step: 0.004 };
    const report = formatReport(tune(cfg, { example: { runs: 100, failures: 0 } }), cfg);
    assert.match(report, /\| 0\.00 \| 0\.20 \| 0\.196 \| tighten \|/);
  });
});

describe("CLI", () => {
  function runCli({ cfg, obs, extra = [] }) {
    const dir = mkdtempSync(join(tmpdir(), "auto-qa-"));
    try {
      const cfgPath = join(dir, "tuning.json");
      const obsPath = join(dir, "observations.json");
      writeFileSync(cfgPath, JSON.stringify(cfg));
      writeFileSync(obsPath, JSON.stringify(obs));
      const proc = spawnSync(
        process.execPath,
        [TUNER, "--config", cfgPath, "--observations", obsPath, ...extra],
        { encoding: "utf8" },
      );
      const updated = loadJson(cfgPath);
      return { proc, updated };
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }

  it("exits steady with no changes when all gates are quiet", () => {
    const { proc } = runCli({ cfg: config(), obs: { example: { runs: 2, failures: 0 } } });
    assert.equal(proc.status, EXIT_STEADY);
    assert.match(proc.stdout, /no tuning change proposed/);
  });

  it("exits attention and --apply rewrites thresholds in place", () => {
    const { proc, updated } = runCli({
      cfg: config(),
      obs: { example: { runs: 20, failures: 0 } },
      extra: ["--apply"],
    });
    assert.equal(proc.status, EXIT_ATTENTION);
    assert.equal(updated.gates[0].alert_threshold, 0.15);
    assert.match(proc.stdout, /updated example: 0\.20 -> 0\.15/);
    assert.doesNotThrow(() => validateConfig(updated));
  });

  it("--apply writes and logs a change smaller than 0.01", () => {
    const { proc, updated } = runCli({
      cfg: { ...config(), step: 0.004 },
      obs: { example: { runs: 100, failures: 0 } },
      extra: ["--apply"],
    });
    assert.equal(updated.gates[0].alert_threshold, 0.196);
    assert.match(proc.stdout, /updated example: 0\.20 -> 0\.196\n/);
  });

  it("exits error on missing input files", () => {
    const proc = spawnSync(
      process.execPath,
      [TUNER, "--config", "/nonexistent/a.json", "--observations", "/nonexistent/b.json"],
      { encoding: "utf8" },
    );
    assert.equal(proc.status, EXIT_ERROR);
    assert.match(proc.stderr, /cannot read JSON/);
  });

  it("exits error on unknown flags or missing option values", () => {
    const unknown = spawnSync(process.execPath, [TUNER, "--frobnicate"], { encoding: "utf8" });
    assert.equal(unknown.status, EXIT_ERROR);

    const missingVal = spawnSync(process.execPath, [TUNER, "--config"], { encoding: "utf8" });
    assert.equal(missingVal.status, EXIT_ERROR);
    assert.match(missingVal.stderr, /missing value for --config/);
  });

  it("exits with usage when --config or --observations is absent", () => {
    for (const flag of ["--config", "--observations"]) {
      const proc = spawnSync(process.execPath, [TUNER, flag, REPO_CONFIG], { encoding: "utf8" });
      assert.equal(proc.status, EXIT_ERROR);
      assert.match(proc.stderr, /usage:/);
    }
  });

  it("writes a --report file matching stdout", () => {
    const dir = mkdtempSync(join(tmpdir(), "auto-qa-"));
    try {
      const reportPath = join(dir, "report.md");
      const { proc } = runCli({
        cfg: config(),
        obs: { example: { runs: 10, failures: 5 } },
        extra: ["--report", reportPath],
      });
      assert.equal(proc.status, EXIT_ATTENTION);
      assert.equal(readFileSync(reportPath, "utf8"), proc.stdout);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
