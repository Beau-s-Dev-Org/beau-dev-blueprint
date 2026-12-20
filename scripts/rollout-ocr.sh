#!/usr/bin/env bash
# Roll the shared PR review workflows (Orca primary + OpenCodeReview fallback)
# out to one or more repos:
#   1. sets the exported secrets/variables on each repo (values read from YOUR
#      environment, never from arguments — they don't land in shell history
#      or `ps` output), and
#   2. opens a PR adding/updating whichever pinned caller stubs correspond to
#      the configured reviewers:
#      - templates/orca-review-caller.yml -> .github/workflows/orca-review.yml (when ORCA_* exported)
#      - templates/ocr-review-caller.yml  -> .github/workflows/ocr-review.yml (when OCR_* exported)
#
# Usage:
#   # Primary reviewer (Orca webhook):
#   export ORCA_REVIEW_WEBHOOK_URL='https://hooks.orca.dev/hooks/...'
#   export ORCA_REVIEW_WEBHOOK_SECRET='...'
#   # optional: ORCA_REVIEW_TRUSTED_AUTHORS, ORCA_REVIEW_TIMEOUT_MINUTES
#   # Automatic fallback + manual `/open-code-review` (OCR):
#   export OCR_LLM_URL='https://openrouter.ai/api/v1'
#   export OCR_LLM_AUTH_TOKEN='...'
#   export OCR_LLM_MODEL='openrouter/auto'
#   # optional fallbacks: OCR_LLM_URL_FALLBACK1/2, OCR_LLM_AUTH_TOKEN_FALLBACK1/2,
#   # OCR_LLM_MODEL_FALLBACK1/2, OCR_LLM_USE_ANTHROPIC_FALLBACK1/2, DEVIN_TRIGGER_TOKEN
#   scripts/rollout-ocr.sh Beau-s-Dev-Org/Traidient beauzone/video-grabber-src ...
#
# Idempotent: re-running updates secrets/variables in place and refreshes the
# stub branch; if a stub PR is already open it is left alone.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORCA_STUB_PATH="${SCRIPT_DIR}/../templates/orca-review-caller.yml"
OCR_STUB_PATH="${SCRIPT_DIR}/../templates/ocr-review-caller.yml"
STUB_BRANCH="chore/ocr-review-stub"
ORCA_WORKFLOW_PATH=".github/workflows/orca-review.yml"
OCR_WORKFLOW_PATH=".github/workflows/ocr-review.yml"
BLUEPRINT_REPO="Beau-s-Dev-Org/beau-dev-blueprint"
BLUEPRINT_REF="${BLUEPRINT_REF:-main}"

[ $# -ge 1 ] || { echo "usage: $0 owner/repo [owner/repo ...]" >&2; exit 2; }
[ -f "$ORCA_STUB_PATH" ] || { echo "stub not found: $ORCA_STUB_PATH" >&2; exit 2; }
[ -f "$OCR_STUB_PATH" ] || { echo "stub not found: $OCR_STUB_PATH" >&2; exit 2; }

HAS_ORCA=false
if [ -n "${ORCA_REVIEW_WEBHOOK_URL:-}" ] || [ -n "${ORCA_REVIEW_WEBHOOK_SECRET:-}" ] || [ -n "${ORCA_REVIEW_TRUSTED_AUTHORS:-}" ] || [ -n "${ORCA_REVIEW_TIMEOUT_MINUTES:-}" ]; then
  : "${ORCA_REVIEW_WEBHOOK_URL:?Orca config requires both ORCA_REVIEW_WEBHOOK_URL and ORCA_REVIEW_WEBHOOK_SECRET}"
  : "${ORCA_REVIEW_WEBHOOK_SECRET:?Orca config requires both ORCA_REVIEW_WEBHOOK_URL and ORCA_REVIEW_WEBHOOK_SECRET}"
  HAS_ORCA=true
fi

HAS_OCR=false
if [ -n "${OCR_LLM_URL:-}" ] || [ -n "${OCR_LLM_AUTH_TOKEN:-}" ] || [ -n "${OCR_LLM_MODEL:-}" ] || [ -n "${OCR_LLM_URL_FALLBACK1:-}" ] || [ -n "${OCR_LLM_AUTH_TOKEN_FALLBACK1:-}" ] || [ -n "${OCR_LLM_MODEL_FALLBACK1:-}" ] || [ -n "${OCR_LLM_URL_FALLBACK2:-}" ] || [ -n "${OCR_LLM_AUTH_TOKEN_FALLBACK2:-}" ] || [ -n "${OCR_LLM_MODEL_FALLBACK2:-}" ]; then
  : "${OCR_LLM_URL:?OCR config requires OCR_LLM_URL, OCR_LLM_AUTH_TOKEN, and OCR_LLM_MODEL}"
  : "${OCR_LLM_AUTH_TOKEN:?OCR config requires OCR_LLM_URL, OCR_LLM_AUTH_TOKEN, and OCR_LLM_MODEL}"
  : "${OCR_LLM_MODEL:?OCR config requires OCR_LLM_URL, OCR_LLM_AUTH_TOKEN, and OCR_LLM_MODEL}"
  HAS_OCR=true
fi

for n in 1 2; do
  url_var="OCR_LLM_URL_FALLBACK${n}"
  tok_var="OCR_LLM_AUTH_TOKEN_FALLBACK${n}"
  mdl_var="OCR_LLM_MODEL_FALLBACK${n}"
  ant_var="OCR_LLM_USE_ANTHROPIC_FALLBACK${n}"
  if [ -n "${!url_var:-}" ] || [ -n "${!tok_var:-}" ] || [ -n "${!mdl_var:-}" ] || [ -n "${!ant_var:-}" ]; then
    : "${!url_var:?fallback ${n} requires ${url_var}, ${tok_var}, and ${mdl_var}}"
    : "${!tok_var:?fallback ${n} requires ${url_var}, ${tok_var}, and ${mdl_var}}"
    : "${!mdl_var:?fallback ${n} requires ${url_var}, ${tok_var}, and ${mdl_var}}"
  fi
done

if [ "$HAS_ORCA" != "true" ] && [ "$HAS_OCR" != "true" ]; then
  echo "error: export ORCA_REVIEW_WEBHOOK_* and/or OCR_LLM_* first" >&2
  exit 2
fi

# Resolve the blueprint ref to an immutable SHA and stamp it into configured stubs.
BLUEPRINT_SHA="$(gh api "repos/${BLUEPRINT_REPO}/commits/${BLUEPRINT_REF}" --jq .sha)"
[ ${#BLUEPRINT_SHA} -eq 40 ] || { echo "could not resolve ${BLUEPRINT_REF} to a full SHA" >&2; exit 1; }
BLUEPRINT_LABEL="$(gh api "repos/${BLUEPRINT_REPO}/tags" --jq \
  --arg sha "$BLUEPRINT_SHA" 'map(select(.commit.sha == $sha)) | .[0].name // empty' 2>/dev/null || true)"
if [ -z "$BLUEPRINT_LABEL" ]; then
  BLUEPRINT_LABEL="$(gh api "repos/${BLUEPRINT_REPO}/commits/${BLUEPRINT_SHA}" --jq '.commit.committer.date[0:10]')"
fi

render_stub() {
  local src="$1" dst="$2" workflow_name="$3"
  sed -E \
    -e "s|(${workflow_name})@[0-9a-fA-F]{40}.*$|\1@${BLUEPRINT_SHA}  # ${BLUEPRINT_LABEL}|" \
    -e '/^# NOTE for manual copies:/,/^# keeping the trailing/d' \
    "$src" > "$dst"
  grep -q "@${BLUEPRINT_SHA}" "$dst" || { echo "stub pin substitution failed for ${workflow_name}" >&2; exit 1; }
  if grep -q 'NOTE for manual copies' "$dst"; then
    echo "manual-copy note survived stamping for ${workflow_name}" >&2
    exit 1
  fi
  return 0
}

ORCA_STUB_RENDERED="$(mktemp)"
OCR_STUB_RENDERED="$(mktemp)"
trap 'rm -f "$ORCA_STUB_RENDERED" "$OCR_STUB_RENDERED"' EXIT
render_stub "$ORCA_STUB_PATH" "$ORCA_STUB_RENDERED" "orca-review\.yml"
render_stub "$OCR_STUB_PATH" "$OCR_STUB_RENDERED" "ocr-review\.yml"

gh api "repos/${BLUEPRINT_REPO}/commits/${BLUEPRINT_SHA}" --jq .sha >/dev/null \
  || { echo "pinned SHA ${BLUEPRINT_SHA} does not resolve in ${BLUEPRINT_REPO}" >&2; exit 1; }
echo "pinning stubs to ${BLUEPRINT_REPO}@${BLUEPRINT_SHA} (${BLUEPRINT_LABEL})"

set_secret()   { printf %s "$2" | gh secret set "$1" -R "$3"; }
set_variable() { gh variable set "$1" -R "$3" --body "$2"; }

for REPO in "$@"; do
  echo "== ${REPO}"

  if [ "$HAS_ORCA" = "true" ]; then
    set_secret ORCA_REVIEW_WEBHOOK_URL    "$ORCA_REVIEW_WEBHOOK_URL"    "$REPO"
    set_secret ORCA_REVIEW_WEBHOOK_SECRET "$ORCA_REVIEW_WEBHOOK_SECRET" "$REPO"
    [ -n "${ORCA_REVIEW_TRUSTED_AUTHORS:-}" ] && set_variable ORCA_REVIEW_TRUSTED_AUTHORS "$ORCA_REVIEW_TRUSTED_AUTHORS" "$REPO"
    [ -n "${ORCA_REVIEW_TIMEOUT_MINUTES:-}" ] && set_variable ORCA_REVIEW_TIMEOUT_MINUTES "$ORCA_REVIEW_TIMEOUT_MINUTES" "$REPO"
    echo "   orca primary: configured"
  fi

  if [ "$HAS_OCR" = "true" ]; then
    set_secret   OCR_LLM_URL        "$OCR_LLM_URL"        "$REPO"
    set_secret   OCR_LLM_AUTH_TOKEN "$OCR_LLM_AUTH_TOKEN" "$REPO"
    set_variable OCR_LLM_MODEL      "$OCR_LLM_MODEL"      "$REPO"
    echo "   ocr fallback: configured"
  fi

  [ -n "${DEVIN_TRIGGER_TOKEN:-}" ] && set_secret DEVIN_TRIGGER_TOKEN "$DEVIN_TRIGGER_TOKEN" "$REPO"

  for n in 1 2; do
    url_var="OCR_LLM_URL_FALLBACK${n}"
    tok_var="OCR_LLM_AUTH_TOKEN_FALLBACK${n}"
    mdl_var="OCR_LLM_MODEL_FALLBACK${n}"
    ant_var="OCR_LLM_USE_ANTHROPIC_FALLBACK${n}"
    if [ -n "${!url_var:-}" ]; then
      set_secret   "$url_var" "${!url_var}" "$REPO"
      set_secret   "$tok_var" "${!tok_var}" "$REPO"
      set_variable "$mdl_var" "${!mdl_var}" "$REPO"
      [ -n "${!ant_var:-}" ] && set_variable "$ant_var" "${!ant_var}" "$REPO"
      echo "   ocr backup ${n}: configured"
    fi
  done

  # --- caller stubs via PR ---------------------------------------------------
  DEFAULT_BRANCH="$(gh api "repos/${REPO}" --jq .default_branch)"
  BASE_SHA="$(gh api "repos/${REPO}/git/ref/heads/${DEFAULT_BRANCH}" --jq .object.sha)"

  HAS_ORCA_STUB_ALREADY="$(gh api "repos/${REPO}/contents/${ORCA_WORKFLOW_PATH}?ref=${DEFAULT_BRANCH}" --jq .sha 2>/dev/null || true)"
  HAS_OCR_STUB_ALREADY="$(gh api "repos/${REPO}/contents/${OCR_WORKFLOW_PATH}?ref=${DEFAULT_BRANCH}" --jq .sha 2>/dev/null || true)"

  if [ "$HAS_ORCA" != "true" ] && [ "$HAS_OCR" = "true" ] && [ -z "$HAS_ORCA_STUB_ALREADY" ]; then
    echo "error: ${REPO} does not have ${ORCA_WORKFLOW_PATH} yet; overwriting ${OCR_WORKFLOW_PATH} with the manual-only stub without Orca primary would remove automatic PR review. Export ORCA_REVIEW_WEBHOOK_URL and ORCA_REVIEW_WEBHOOK_SECRET alongside OCR_LLM_*." >&2
    exit 1
  fi

  if [ "$HAS_ORCA" = "true" ] && [ "$HAS_OCR" != "true" ] && [ -n "$HAS_OCR_STUB_ALREADY" ]; then
    echo "   warning: ${OCR_WORKFLOW_PATH} already exists on ${DEFAULT_BRANCH}; re-run with OCR_LLM_* exported as well to downgrade it to manual-only /open-code-review."
  fi

  NEED_ORCA=false
  if [ "$HAS_ORCA" = "true" ]; then
    BLOB_ORCA="$(git hash-object "$ORCA_STUB_RENDERED")"
    [ "$HAS_ORCA_STUB_ALREADY" != "$BLOB_ORCA" ] && NEED_ORCA=true
  fi

  NEED_OCR=false
  if [ "$HAS_OCR" = "true" ]; then
    BLOB_OCR="$(git hash-object "$OCR_STUB_RENDERED")"
    [ "$HAS_OCR_STUB_ALREADY" != "$BLOB_OCR" ] && NEED_OCR=true
  fi

  if [ "$NEED_ORCA" != "true" ] && [ "$NEED_OCR" != "true" ]; then
    echo "   stubs: already up to date on ${DEFAULT_BRANCH}, nothing to do"
    continue
  fi

  gh api "repos/${REPO}/git/refs" -f ref="refs/heads/${STUB_BRANCH}" -f sha="$BASE_SHA" >/dev/null 2>&1 \
    || echo "   stub branch already exists, updating files on it"

  if [ "$NEED_ORCA" = "true" ]; then
    EX_ORCA="$(gh api "repos/${REPO}/contents/${ORCA_WORKFLOW_PATH}?ref=${STUB_BRANCH}" --jq .sha 2>/dev/null || true)"
    gh api "repos/${REPO}/contents/${ORCA_WORKFLOW_PATH}" --method PUT \
      -f message="ci: add Orca primary PR review caller stub (beau-dev-blueprint)" \
      -f branch="$STUB_BRANCH" \
      -f content="$(base64 -i "$ORCA_STUB_RENDERED")" \
      ${EX_ORCA:+-f sha="$EX_ORCA"} >/dev/null
    echo "   orca stub: committed to ${STUB_BRANCH}"
  fi

  if [ "$NEED_OCR" = "true" ]; then
    EX_OCR="$(gh api "repos/${REPO}/contents/${OCR_WORKFLOW_PATH}?ref=${STUB_BRANCH}" --jq .sha 2>/dev/null || true)"
    gh api "repos/${REPO}/contents/${OCR_WORKFLOW_PATH}" --method PUT \
      -f message="ci: update OCR manual PR review caller stub (beau-dev-blueprint)" \
      -f branch="$STUB_BRANCH" \
      -f content="$(base64 -i "$OCR_STUB_RENDERED")" \
      ${EX_OCR:+-f sha="$EX_OCR"} >/dev/null
    echo "   ocr stub: committed to ${STUB_BRANCH}"
  fi

  if gh pr create -R "$REPO" --head "$STUB_BRANCH" --base "$DEFAULT_BRANCH" \
      --title "ci: update shared PR review workflows (beau-dev-blueprint)" \
      --body "Updates pinned PR review workflow caller stubs from \`Beau-s-Dev-Org/beau-dev-blueprint\` (Orca PR Reviewer primary + OpenCodeReview fallback/manual)." 2>/dev/null; then
    echo "   stub: PR opened"
  else
    echo "   stub: PR already open (or creation failed) — check ${REPO} manually"
  fi
done
