#!/usr/bin/env bash
#
# Tests the 3-tier OCR -> Devin -> Copilot fallback chain in
# .github/workflows/ocr-review.yml and templates/ocr-review-caller.yml.
#
# Run:  bash scripts/test-ocr-fallback-chain.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORKFLOW="$ROOT/.github/workflows/ocr-review.yml"
CALLER="$ROOT/templates/ocr-review-caller.yml"
SELF_CALLER="$ROOT/.github/workflows/review.yml"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

python3 - "$WORKFLOW" "$CALLER" "$SELF_CALLER" "$WORK/devin_backup.js" <<'PY'
import sys, yaml

workflow_path, caller_path, self_caller_path, out_js = sys.argv[1:5]
wf = yaml.safe_load(open(workflow_path))
caller = yaml.safe_load(open(caller_path))
self_caller = yaml.safe_load(open(self_caller_path))

on_cfg = wf.get("on") or wf.get(True)
wf_call = on_cfg["workflow_call"]
inputs = wf_call["inputs"]
secrets = wf_call["secrets"]

assert inputs["devin_fallback"]["default"] == "true", f"devin_fallback default: {inputs['devin_fallback']}"
assert inputs["copilot_fallback"]["default"] == "true", f"copilot_fallback default: {inputs['copilot_fallback']}"
assert "DEVIN_TRIGGER_TOKEN" in secrets and secrets["DEVIN_TRIGGER_TOKEN"].get("required") is False

job = next(iter(wf["jobs"].values()))
perms = job.get("permissions") or {}
assert perms.get("statuses") == "read", f"workflow statuses permission missing: {perms}"
assert perms.get("pull-requests") == "write", f"workflow pull-requests permission missing: {perms}"

caller_perms = caller.get("permissions") or {}
assert caller_perms.get("statuses") == "read", f"caller statuses permission missing: {caller_perms}"
caller_secrets = next(iter(caller["jobs"].values())).get("secrets") or {}
assert caller_secrets.get("DEVIN_TRIGGER_TOKEN") == "${{ secrets.DEVIN_TRIGGER_TOKEN }}", caller_secrets

self_perms = self_caller.get("permissions") or {}
assert self_perms.get("statuses") == "read", f"review.yml statuses permission missing: {self_perms}"
for jname, jbody in (self_caller.get("jobs") or {}).items():
    j_secrets = jbody.get("secrets") or {}
    assert j_secrets.get("DEVIN_TRIGGER_TOKEN") == "${{ secrets.DEVIN_TRIGGER_TOKEN }}", (jname, j_secrets)

steps = job["steps"]
devin_idx = next((i for i, s in enumerate(steps) if s.get("id") == "devin-backup"), None)
copilot_idx = next(
    (i for i, s in enumerate(steps) if s.get("name") == "Request a Copilot review as a backup (advisory only)"),
    None,
)
assert devin_idx is not None, "devin-backup step missing"
assert copilot_idx is not None, "Copilot backup step missing"
assert devin_idx < copilot_idx, "devin-backup must run before Copilot backup"

devin_step = steps[devin_idx]
copilot_step = steps[copilot_idx]
assert isinstance(devin_step.get("timeout-minutes"), int), "devin-backup timeout-minutes must be int"
script_body = devin_step["with"]["script"]
assert "${{" not in script_body, "BEA-327 violation: ${{ inside actions/github-script body"

# Exact env wiring assertions (mirrors test-ocr-limits.sh / test-ocr-completeness.sh)
expected_partial = (
    "${{ steps.completeness.outcome == 'failure' && "
    "(steps.ocr-primary.outcome == 'success' || steps.ocr-fallback1.outcome == 'success' || steps.ocr-fallback2.outcome == 'success') }}"
)
want_devin_env = {
    "PR_NUMBER": "${{ github.event.pull_request.number || github.event.issue.number }}",
    "PARTIAL": expected_partial,
    "DEVIN_TRIGGER_TOKEN": "${{ secrets.DEVIN_TRIGGER_TOKEN }}",
}
devin_env = devin_step.get("env") or {}
assert devin_env == want_devin_env, f"devin-backup env mismatch: {devin_env!r}"

want_copilot_env = {
    "PR_NUMBER": "${{ github.event.pull_request.number || github.event.issue.number }}",
    "PARTIAL": expected_partial,
}
copilot_env = copilot_step.get("env") or {}
assert copilot_env == want_copilot_env, f"copilot backup env mismatch: {copilot_env!r}"

# Exact if-gate structure assertions
def norm_if(step):
    return " ".join(str(step.get("if", "")).replace("${{", "").replace("}}", "").split())

devin_if = norm_if(devin_step)
want_devin_if = (
    "!cancelled() && steps.limits.outcome == 'success' && inputs.devin_fallback != 'false' && "
    "( steps.completeness.outcome == 'failure' || ( steps.ocr-primary.outcome != 'success' "
    "&& steps.ocr-fallback1.outcome != 'success' && steps.ocr-fallback2.outcome != 'success' ) )"
)
assert devin_if == want_devin_if, f"devin-backup if mismatch:\n  got:  {devin_if}\n  want: {want_devin_if}"

copilot_if = norm_if(copilot_step)
want_copilot_if = (
    "!cancelled() && steps.limits.outcome == 'success' && inputs.copilot_fallback != 'false' "
    "&& steps.devin-backup.outputs.picked_up != 'true' && "
    "( steps.completeness.outcome == 'failure' || ( steps.ocr-primary.outcome != 'success' "
    "&& steps.ocr-fallback1.outcome != 'success' && steps.ocr-fallback2.outcome != 'success' ) )"
)
assert copilot_if == want_copilot_if, f"copilot backup if mismatch:\n  got:  {copilot_if}\n  want: {want_copilot_if}"

open(out_js, "w").write(script_body)
PY

node - "$WORK/devin_backup.js" <<'NODE'
const fs = require("fs");
const assert = require("assert");

const scriptSrc = fs.readFileSync(process.argv[2], "utf8");
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const fn = new AsyncFunction("github", "context", "core", scriptSrc);

async function runScenario({
  prNumber = "42",
  partial = "false",
  triggerToken = "",
  statusSequence = [],
  existingComments = [],
  fetchImpl = null,
  pullsGetImpl = null,
}) {
  const outputs = {};
  const createdComments = [];
  let statusIdx = 0;

  process.env.PR_NUMBER = String(prNumber);
  process.env.PARTIAL = String(partial);
  process.env.DEVIN_TRIGGER_TOKEN = triggerToken;
  process.env.DEVIN_POLL_INTERVAL_MS = "1";
  process.env.DEVIN_POLL_MAX_ATTEMPTS = "2";
  process.env.GITHUB_API_URL = "https://api.example.test";

  if (fetchImpl) {
    globalThis.fetch = fetchImpl;
  } else {
    globalThis.fetch = async () => {
      throw new Error("unexpected fetch call");
    };
  }

  const core = {
    infos: [],
    warnings: [],
    info(m) { this.infos.push(m); },
    warning(m) { this.warnings.push(m); },
    setOutput(k, v) { outputs[k] = String(v); },
  };
  const context = { repo: { owner: "o", repo: "r" } };
  const github = {
    rest: {
      pulls: {
        async get() {
          if (pullsGetImpl) return pullsGetImpl();
          return { data: { head: { sha: "deadbeef" } } };
        },
      },
      repos: {
        async getCombinedStatusForRef() {
          const val = statusSequence[Math.min(statusIdx, statusSequence.length - 1)] ?? [];
          statusIdx++;
          return { data: { statuses: val } };
        },
      },
      issues: {
        listComments: "listComments",
        async createComment({ body }) {
          createdComments.push(body);
          return { data: { id: 1 } };
        },
      },
    },
    async paginate() {
      return existingComments;
    },
  };

  await fn(github, context, core);
  return { outputs, createdComments, core };
}

(async () => {
  // 1. Existing Devin Review pending (mixed case + unrelated statuses) -> no comment posted, picked_up=true
  let res = await runScenario({
    statusSequence: [[
      { context: "ci/build", state: "success" },
      { context: "devin review", state: "pending" },
    ]],
  });
  assert.strictEqual(res.outputs.picked_up, "true");
  assert.strictEqual(res.createdComments.length, 0);

  // 2. Existing Devin Review success (real completed review) -> no comment posted, picked_up=true
  res = await runScenario({
    statusSequence: [[{ context: "Devin Review", state: "success", description: "Completed analysis in 2m 18s" }]],
  });
  assert.strictEqual(res.outputs.picked_up, "true");
  assert.strictEqual(res.createdComments.length, 0);

  // 2b. Existing Devin Review skipped-success (trial expired / no credits) -> no comment posted, warns, picked_up=false
  res = await runScenario({
    statusSequence: [[{
      context: "Devin Review",
      state: "success",
      description: "Full review skipped: trial expired and no credits remaining.",
    }]],
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 0);
  assert(res.core.warnings.some((w) => w.includes("without reviewing")));

  // 2c. Polled Devin Review skipped-success -> exits poll early, warns, picked_up=false
  res = await runScenario({
    statusSequence: [[], [{
      context: "Devin Review",
      state: "success",
      description: "Full review skipped: trial expired and no credits remaining.",
    }]],
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 1);
  assert(res.core.warnings.some((w) => w.includes("without reviewing")));

  // 3. No status + whitespace trigger token -> falls back to GITHUB_TOKEN, posts /devin review, poll sees pending -> picked_up=true
  res = await runScenario({
    triggerToken: "   \n ",
    statusSequence: [[], [], [{ context: "Devin Review", state: "pending" }]],
  });
  assert.strictEqual(res.outputs.picked_up, "true");
  assert.strictEqual(res.createdComments.length, 1);
  assert(res.createdComments[0].startsWith("/devin review\n<!-- ocr-devin-backup:sha=deadbeef -->\n"));
  assert(res.createdComments[0].includes("no OpenCodeReview attempt succeeded"));

  // 4. DEVIN_TRIGGER_TOKEN set + PARTIAL=true -> uses fetch Bearer header and partial wording -> picked_up=true
  const fetchCalls = [];
  res = await runScenario({
    partial: "true",
    triggerToken: "pat_secret",
    statusSequence: [[], [{ context: "Devin Review", state: "pending" }]],
    fetchImpl: async (url, init) => {
      fetchCalls.push({ url, init });
      return { ok: true, status: 201, text: async () => "{}" };
    },
  });
  assert.strictEqual(res.outputs.picked_up, "true");
  assert.strictEqual(res.createdComments.length, 0);
  assert.strictEqual(fetchCalls.length, 1);
  assert.strictEqual(fetchCalls[0].url, "https://api.example.test/repos/o/r/issues/42/comments");
  assert.strictEqual(fetchCalls[0].init.headers.Authorization, "Bearer pat_secret");
  const sentBody = JSON.parse(fetchCalls[0].init.body).body;
  assert(sentBody.startsWith("/devin review\n<!-- ocr-devin-backup:sha=deadbeef -->\n"));
  assert(sentBody.includes("finished only part of the files it selected"));

  // 5a. Poll times out with no status -> picked_up=false
  res = await runScenario({
    statusSequence: [[], [], []],
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 1);

  // 5b. Devin reports failure during polling -> picked_up=false
  res = await runScenario({
    statusSequence: [[], [{ context: "Devin Review", state: "failure" }]],
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 1);

  // 5c. Pre-existing Devin failure status before commenting -> skips posting comment, picked_up=false
  res = await runScenario({
    statusSequence: [[{ context: "Devin Review", state: "error" }]],
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 0);
  assert(res.core.warnings.some((w) => w.includes("already reported error")));

  // 6a. Prior bot marker comment for current SHA -> no duplicate comment, picked_up=false
  res = await runScenario({
    statusSequence: [[]],
    existingComments: [{
      user: { type: "Bot" },
      author_association: "NONE",
      body: "/devin review\n<!-- ocr-devin-backup:sha=deadbeef -->\nprior",
    }],
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 0);

  // 6b. Untrusted/quoted comment containing marker OR prior marker for DIFFERENT SHA -> still triggers cleanly
  res = await runScenario({
    statusSequence: [[], [{ context: "Devin Review", state: "pending" }]],
    existingComments: [
      {
        user: { type: "User" },
        author_association: "NONE",
        body: "/devin review\n<!-- ocr-devin-backup:sha=deadbeef -->\nspoof",
      },
      {
        user: { type: "Bot" },
        author_association: "NONE",
        body: "/devin review\n<!-- ocr-devin-backup:sha=cafebabe -->\nolder commit",
      },
    ],
  });
  assert.strictEqual(res.outputs.picked_up, "true");
  assert.strictEqual(res.createdComments.length, 1);

  // 7. Non-2xx fetch response with DEVIN_TRIGGER_TOKEN -> warns, no createComment fallback, no poll, picked_up=false
  res = await runScenario({
    triggerToken: "bad_pat",
    statusSequence: [[]],
    fetchImpl: async () => ({ ok: false, status: 403, text: async () => "Resource not accessible" }),
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.createdComments.length, 0);
  assert(res.core.warnings.some((w) => w.includes("HTTP 403")));

  // 8. API exception caught cleanly -> warns, does not throw, picked_up=false
  res = await runScenario({
    pullsGetImpl: async () => { throw new Error("network down"); },
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert(res.core.warnings.some((w) => w.includes("network down")));

  // 9. Missing/empty PR_NUMBER -> returns early, no API calls, picked_up=false
  res = await runScenario({
    prNumber: "",
    pullsGetImpl: async () => { throw new Error("should not be called"); },
  });
  assert.strictEqual(res.outputs.picked_up, "false");
  assert.strictEqual(res.core.warnings.length, 0);

  console.log("9 scenarios passed (14 subchecks)");
})();
NODE
