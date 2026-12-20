#!/usr/bin/env bash
#
# Negative and positive tests for .github/workflows/orca-review.yml, its callers,
# and BEA-327 hygiene (no ${{ }} interpolations inside run: or script: bodies).
#
# Extracts the real `Send signed webhook` and `Poll for completion marker` step
# scripts via PyYAML so the tested logic is identical to what runs in CI.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORKFLOW="$ROOT/.github/workflows/orca-review.yml"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# 1. Validate YAML structure, job invariants, BEA-327 hygiene, and extract steps.
python3 - "$ROOT" "$WORKFLOW" "$WORK/req.sh" "$WORK/verdict.sh" <<'PY'
import pathlib, re, sys, yaml

root = pathlib.Path(sys.argv[1])
workflow_path, req_out, verdict_out = sys.argv[2], sys.argv[3], sys.argv[4]

targets = [
    root / ".github/workflows/orca-review.yml",
    root / ".github/workflows/ocr-review.yml",
    root / ".github/workflows/review.yml",
    root / ".github/workflows/test.yml",
    root / "templates/orca-review-caller.yml",
    root / "templates/ocr-review-caller.yml",
]

expr_re = re.compile(r"\$\{\{.*?\}\}")

for path in targets:
    doc = yaml.safe_load(path.read_text(encoding="utf-8"))
    if not isinstance(doc, dict) or "jobs" not in doc:
        sys.exit(f"FAIL: {path} missing jobs")
    for job_name, job in (doc.get("jobs") or {}).items():
        for idx, step in enumerate(job.get("steps") or []):
            body = step.get("run")
            if isinstance(body, str) and expr_re.search(body):
                sys.exit(f"FAIL: BEA-327 inline ${{ }} in {path}:{job_name}:step[{idx}].run")
            script = ((step.get("with") or {}).get("script"))
            if isinstance(script, str) and expr_re.search(script):
                sys.exit(f"FAIL: BEA-327 inline ${{ }} in {path}:{job_name}:step[{idx}].with.script")

doc = yaml.safe_load(open(workflow_path, encoding="utf-8"))
jobs = doc["jobs"]
assert jobs["review"]["timeout-minutes"] > 75, f"review timeout-minutes ({jobs['review']['timeout-minutes']}) must exceed max TIMEOUT_VAL clamp (75)"
for jname in ("fallback", "fallback_unconfigured"):
    cond = jobs[jname]["if"]
    assert "needs.review.result != 'cancelled'" in cond, f"{jname} missing review cancellation guard"

req_steps = [s for s in jobs["review"]["steps"] if s.get("name") == "Send signed webhook"]
verdict_steps = [s for s in jobs["review"]["steps"] if s.get("name") == "Poll for completion marker"]
if len(req_steps) != 1 or len(verdict_steps) != 1:
    sys.exit("expected exact Send signed webhook and Poll for completion marker steps")

open(req_out, "w", encoding="utf-8").write("#!/usr/bin/env bash\n" + req_steps[0]["run"])
open(verdict_out, "w", encoding="utf-8").write("#!/usr/bin/env bash\n" + verdict_steps[0]["run"])
PY
if [ $? -ne 0 ] || [ ! -s "$WORK/req.sh" ] || [ ! -s "$WORK/verdict.sh" ]; then
  echo "FAIL: workflow validation / step extraction failed"
  exit 1
fi
chmod +x "$WORK/req.sh" "$WORK/verdict.sh"

# 2. Fake `gh` and `curl` binaries for hermetic request + verdict testing.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
if [ -n "${ORCA_TEST_GH_FAIL:-}" ]; then
  exit 1
fi
case "$*" in
  *pulls/*/files*)
    printf 'src/a.ts\nsrc/b.ts\n'
    ;;
  *)
    cat "$ORCA_TEST_COMMENTS"
    ;;
esac
GHEOF
cat > "$WORK/bin/curl" <<'CURLEOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ORCA_TEST_CURL_ARGS"
data_file=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--data-binary" ]; then
    data_file="${a#@}"
  fi
  prev="$a"
done
if [ -n "$data_file" ] && [ -f "$data_file" ]; then
  cp "$data_file" "$ORCA_TEST_CURL_BODY"
fi
printf '%s' "${ORCA_TEST_CURL_HTTP:-200}"
CURLEOF
chmod +x "$WORK/bin/gh" "$WORK/bin/curl"

PASS=0
FAIL=0
SHA="1111111111111111111111111111111111111111"
OTHER_SHA="2222222222222222222222222222222222222222"

run_verdict_case() {
  local name="$1" expect_rc="$2" expect_verdict="$3" expect_fallback="$4" comments_json="$5" trusted="${6:-}" timeout="${7:-45}" gh_fail="${8:-}"
  local out_file="$WORK/out.txt"
  printf '%s' "$comments_json" > "$WORK/comments.json"
  local rc=0
  PATH="$WORK/bin:$PATH" \
    GITHUB_OUTPUT="$out_file" \
    ORCA_TEST_COMMENTS="$WORK/comments.json" \
    ORCA_TEST_GH_FAIL="$gh_fail" \
    ORCA_POLL_ONCE="1" \
    GH_TOKEN="fake" \
    REPO="Beau-s-Dev-Org/Traidient" \
    REPO_OWNER="Beau-s-Dev-Org" \
    PR_NUMBER="187" \
    HEAD_SHA="$SHA" \
    TRUSTED_AUTHORS="$trusted" \
    TIMEOUT_MIN="$timeout" \
    POLL_INTERVAL_SEC="0" \
    bash -c ": > \"$out_file\"; bash \"$WORK/verdict.sh\"" >/dev/null 2>&1 || rc=$?

  local got_verdict="" got_fallback=""
  got_verdict=$(grep '^verdict=' "$out_file" | tail -n1 | cut -d= -f2 || true)
  got_fallback=$(grep '^fallback=' "$out_file" | tail -n1 | cut -d= -f2 || true)

  if [ "$rc" -ne "$expect_rc" ] || [ "$got_verdict" != "$expect_verdict" ] || [ "$got_fallback" != "$expect_fallback" ]; then
    echo "FAIL: $name (rc=$rc expected $expect_rc; verdict=$got_verdict expected $expect_verdict; fallback=$got_fallback expected $expect_fallback)"
    FAIL=$((FAIL + 1))
  else
    echo "PASS: $name"
    PASS=$((PASS + 1))
  fi
}

run_request_case() {
  local name="$1" expect_sent="$2" url="$3" secret="$4" http_code="${5:-200}"
  local out_file="$WORK/req-out.txt"
  local args_file="$WORK/curl-args.txt"
  local body_file="$WORK/curl-body.json"
  rm -f "$args_file" "$body_file"
  local rc=0
  PATH="$WORK/bin:$PATH" \
    GITHUB_OUTPUT="$out_file" \
    ORCA_TEST_CURL_ARGS="$args_file" \
    ORCA_TEST_CURL_BODY="$body_file" \
    ORCA_TEST_CURL_HTTP="$http_code" \
    GH_TOKEN="fake" \
    WEBHOOK_URL="$url" \
    WEBHOOK_SECRET="$secret" \
    REPO="Beau-s-Dev-Org/Traidient" \
    PR_NUMBER="187" \
    HEAD_SHA="$SHA" \
    BASE_REF="main" \
    RUN_URL="https://github.com/Beau-s-Dev-Org/Traidient/actions/runs/1" \
    bash -c ": > \"$out_file\"; bash \"$WORK/req.sh\"" >/dev/null 2>&1 || rc=$?

  local got_sent=""
  got_sent=$(grep '^sent=' "$out_file" | tail -n1 | cut -d= -f2 || true)
  if [ "$rc" -ne 0 ] || [ "$got_sent" != "$expect_sent" ]; then
    echo "FAIL: $name (rc=$rc, sent=$got_sent expected $expect_sent)"
    FAIL=$((FAIL + 1))
    return
  fi
  if [ "$expect_sent" = "true" ]; then
    if ! SECRET="$secret" BODY_F="$body_file" ARGS_F="$args_file" python3 - <<'PY'; then
import hashlib, hmac, json, os
body = open(os.environ["BODY_F"], "rb").read()
doc = json.loads(body.decode("utf-8"))
assert doc["changed_files"] == ["src/a.ts", "src/b.ts"]
assert doc["pr_number"] == 187
args = open(os.environ["ARGS_F"], "r", encoding="utf-8").read()
sig = hmac.new(os.environ["SECRET"].strip("\r\n").encode(), body, hashlib.sha256).hexdigest()
assert f"X-Hub-Signature-256: sha256={sig}" in args
assert "X-GitHub-Event: orca_review_request" in args
PY
      echo "FAIL: $name (HMAC/payload check failed)"
      FAIL=$((FAIL + 1))
      return
    fi
  fi
  echo "PASS: $name"
  PASS=$((PASS + 1))
}

# Request job tests
run_request_case "webhook signs payload with valid HMAC and sets sent=true" "true" \
  "https://hooks.orca.dev/hooks/wh_abc123/tok456" "super-secret" "202"
run_request_case "whitespace-only webhook secret safely returns sent=false" "false" \
  "https://hooks.orca.dev/hooks/wh_abc123/tok456" $'  \r\n' "200"
run_request_case "non-https webhook URL safely returns sent=false" "false" \
  "http://hooks.orca.dev/hooks/wh_abc123/tok456" "super-secret" "200"
run_request_case "non-2xx webhook response cleanly triggers OCR fallback" "false" \
  "https://hooks.orca.dev/hooks/wh_abc123/tok456" "super-secret" "502"

# Rollout script tests (P0 render_stub exit code + P1 OCR-only protection + dual-stub write)
mkdir -p "$WORK/rollout-bin"
cat > "$WORK/rollout-bin/gh" <<'RGH'
#!/usr/bin/env bash
args="$*"
echo "$args" >> "$ROLLOUT_GH_LOG"
case "$args" in
  "api repos/Beau-s-Dev-Org/beau-dev-blueprint/commits/main --jq .sha")
    echo "1111111111111111111111111111111111111111" ;;
  "api repos/Beau-s-Dev-Org/beau-dev-blueprint/commits/1111111111111111111111111111111111111111 --jq .commit.committer.date[0:10]")
    echo "2026-12-20" ;;
  "api repos/Beau-s-Dev-Org/beau-dev-blueprint/commits/1111111111111111111111111111111111111111 --jq .sha")
    echo "1111111111111111111111111111111111111111" ;;
  "api repos/Beau-s-Dev-Org/beau-dev-blueprint/tags"*)
    echo "" ;;
  "api repos/org/repo --jq .default_branch")
    echo "main" ;;
  "api repos/org/repo/git/ref/heads/main --jq .object.sha")
    echo "2222222222222222222222222222222222222222" ;;
  *"contents/.github/workflows/orca-review.yml"*)
    if [ "${ROLLOUT_HAS_ORCA:-0}" = "1" ]; then echo "existing-orca-sha"; fi ;;
  *"contents/.github/workflows/ocr-review.yml"*)
    echo "existing-ocr-sha" ;;
esac
exit 0
RGH
chmod +x "$WORK/rollout-bin/gh"

if PATH="$WORK/rollout-bin:$PATH" ROLLOUT_GH_LOG="$WORK/rgh1.log" ROLLOUT_HAS_ORCA=0 \
  OCR_LLM_URL="https://llm.example/v1" OCR_LLM_AUTH_TOKEN="tok" OCR_LLM_MODEL="m" \
  bash "$ROOT/scripts/rollout-ocr.sh" org/repo >/dev/null 2>&1; then
  echo "FAIL: OCR-only rollout should fail when repo lacks orca-review.yml"
  FAIL=$((FAIL + 1))
else
  echo "PASS: OCR-only rollout refuses repo missing orca-review.yml"
  PASS=$((PASS + 1))
fi

: > "$WORK/rgh2.log"
if PATH="$WORK/rollout-bin:$PATH" ROLLOUT_GH_LOG="$WORK/rgh2.log" ROLLOUT_HAS_ORCA=0 \
  ORCA_REVIEW_WEBHOOK_URL="https://hooks.orca.dev/hooks/wh_a/b" ORCA_REVIEW_WEBHOOK_SECRET="sec" \
  OCR_LLM_URL="https://llm.example/v1" OCR_LLM_AUTH_TOKEN="tok" OCR_LLM_MODEL="m" \
  bash "$ROOT/scripts/rollout-ocr.sh" org/repo >/dev/null 2>&1 \
  && grep -q "contents/.github/workflows/orca-review.yml" "$WORK/rgh2.log" \
  && grep -q "contents/.github/workflows/ocr-review.yml" "$WORK/rgh2.log"; then
  echo "PASS: rollout-ocr.sh stamps both orca-review.yml and ocr-review.yml cleanly"
  PASS=$((PASS + 1))
else
  echo "FAIL: dual rollout-ocr.sh failed"
  FAIL=$((FAIL + 1))
fi

# Verdict positive, org-OWNER, CRLF, and multi-page --slurp tests
run_verdict_case "org OWNER author passes without explicit trusted list" 0 "CLEAN" "false" \
  "[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"OWNER\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CLEAN -->\nLooks good\"}]"

run_verdict_case "multi-page slurp array ([[page1],[page2]]) flattens cleanly" 0 "CLEAN" "false" \
  "[[{\"user\":{\"login\":\"someone\"},\"author_association\":\"NONE\",\"body\":\"ignored\"}],[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"MEMBER\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CLEAN -->\"}]]"

run_verdict_case "CRLF and case-insensitive explicit trusted allowlist work" 0 "CLEAN" "false" \
  "[{\"user\":{\"login\":\"Orca-Bot[bot]\"},\"author_association\":\"NONE\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CLEAN model=codex -->\r\nOk\"}]" \
  "alice, orca-bot[bot]"

run_verdict_case "CHANGES_REQUESTED fails without OCR fallback" 1 "CHANGES_REQUESTED" "false" \
  "[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"OWNER\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CHANGES_REQUESTED -->\n1 P0\"}]"

run_verdict_case "INCOMPLETE triggers fallback cleanly" 0 "INCOMPLETE" "true" \
  "[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"OWNER\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=INCOMPLETE reason=quota -->\nRetry\"}]"

# Verdict negative / spoofing cases
run_verdict_case "rejects untrusted NONE author spoofing CLEAN" 0 "TIMEOUT" "true" \
  "[{\"user\":{\"login\":\"evil-fork-author\"},\"author_association\":\"NONE\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CLEAN -->\"}]"

run_verdict_case "rejects unlisted OWNER when explicit allowlist is configured" 0 "TIMEOUT" "true" \
  "[{\"user\":{\"login\":\"unlisted-owner\"},\"author_association\":\"OWNER\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CLEAN -->\"}]" \
  "orca-bot[bot]"

run_verdict_case "rejects marker for different head SHA" 0 "TIMEOUT" "true" \
  "[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"OWNER\",\"body\":\"<!-- orca-review:sha=${OTHER_SHA} verdict=CLEAN -->\"}]"

run_verdict_case "rejects marker quoted on line 2 instead of line 1" 0 "TIMEOUT" "true" \
  "[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"OWNER\",\"body\":\"Quoting earlier note:\n<!-- orca-review:sha=${SHA} verdict=CLEAN -->\"}]"

run_verdict_case "handles malformed timeout cleanly without crashing" 0 "CLEAN" "false" \
  "[{\"user\":{\"login\":\"beauzone\"},\"author_association\":\"OWNER\",\"body\":\"<!-- orca-review:sha=${SHA} verdict=CLEAN -->\"}]" \
  "" "not-a-number"

run_verdict_case "gh API failure yields TIMEOUT fallback cleanly" 0 "TIMEOUT" "true" \
  "[]" "" "45" "1"

echo "Orca verdict tests: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
