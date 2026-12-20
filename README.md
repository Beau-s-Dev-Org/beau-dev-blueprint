# beau-dev-blueprint

Shared reusable CI workflows plus the project template used across Beau's
repos. v2 of this repo is in progress — see the design doc,
[`docs/blueprint-v2-design.md`](docs/blueprint-v2-design.md), for the full plan.
This PR (BEA-508) is step one: pruning retired material and moving
machine-bootstrap files out to
[`beau-dev-machine`](https://github.com/Beau-s-Dev-Org/beau-dev-machine).

## PR review architecture: Orca Primary + OpenCodeReview Fallback

PR reviews run in two tiers across consuming repositories:

1. **Primary — `.github/workflows/orca-review.yml` (Orca PR Reviewer):**
   A **reusable workflow** (`on: workflow_call`) that triggers the Orca PR
   Reviewer automation webhook on `opened`, `synchronize`, `reopened`, and
   `ready_for_review` (non-draft PRs) and polls for a trusted completion marker
   on line 1 (`<!-- orca-review:sha=<sha> verdict=CLEAN|CHANGES_REQUESTED|INCOMPLETE -->`).
   Orca routes each PR to a cross-author model family on subscription capacity
   and fails the check on `CHANGES_REQUESTED` (`P0`/`P1` findings).
2. **Fallback & Manual — `.github/workflows/ocr-review.yml` (OpenCodeReview):**
   Called automatically by `orca-review.yml` **only** when Orca could not be
   triggered, returned `INCOMPLETE`, timed out, or errored. Runs [Alibaba Open
   Code Review](https://github.com/alibaba/open-code-review) with up to two
   backup LLM backends, plus optional Devin Review (`devin_fallback`, default
   `'true'`) and GitHub Copilot backup (`copilot_fallback`, default `'true'`).
   Consuming repos also keep a manual-only `templates/ocr-review-caller.yml`
   stub so `/open-code-review` / `@open-code-review` comments run on demand
   without duplicate push runs.

**Orca primary config:** `ORCA_REVIEW_WEBHOOK_URL` + `ORCA_REVIEW_WEBHOOK_SECRET`
(secrets), plus optional `ORCA_REVIEW_TRUSTED_AUTHORS` (defaults to repo owner
or `OWNER`/`MEMBER` association) and `ORCA_REVIEW_TIMEOUT_MINUTES` (1–75,
default `'45'`) variables.

**OCR fallback config:** `llm_model` / `OCR_LLM_URL` + `OCR_LLM_AUTH_TOKEN`,
optional `llm_model_fallback1`/`llm_model_fallback2`, `llm_use_anthropic_fallback1`/`2`
(`'true'` only for Anthropic's API), `devin_fallback`, `copilot_fallback`, and
optional `DEVIN_TRIGGER_TOKEN`. Both caller stubs require `contents: read`,
`pull-requests: write`, and `statuses: read`.

**Adopting in a repo:** consuming repos pin both workflows to a full 40-char
commit SHA — never a branch — because the workflows handle credentials and run
with `pull-requests: write`. Run the rollout script (which stamps both
`templates/orca-review-caller.yml` and manual `templates/ocr-review-caller.yml`):

```bash
# Primary reviewer (Orca webhook):
export ORCA_REVIEW_WEBHOOK_URL='https://hooks.orca.dev/hooks/...'
export ORCA_REVIEW_WEBHOOK_SECRET='...'
# Automatic fallback + manual `/open-code-review` (OCR):
export OCR_LLM_URL='https://openrouter.ai/api/v1'
export OCR_LLM_AUTH_TOKEN='...'
export OCR_LLM_MODEL='openrouter/auto'
# optional: OCR_LLM_URL_FALLBACK1/2, OCR_LLM_AUTH_TOKEN_FALLBACK1/2, OCR_LLM_MODEL_FALLBACK1/2, DEVIN_TRIGGER_TOKEN
scripts/rollout-ocr.sh owner/repo [owner/repo ...]
```

Or manually: copy `templates/orca-review-caller.yml` to `.github/workflows/orca-review.yml`
and `templates/ocr-review-caller.yml` to `.github/workflows/ocr-review.yml`,
stamp in the commit SHA pin, and set secrets/variables in Settings → Secrets
and variables → Actions. Re-run `scripts/rollout-ocr.sh` after merging changes
here to advance consuming repos' SHA pins.

This repo is currently **public** because the reusable workflow is called from
repos under a different owner (`beauzone/*`); private reusable workflows only
work within a single owner. Per the design doc (§14), it becomes private with
organization-wide workflow access once the consuming repos live under
`Beau-s-Dev-Org`.

## Local review before the PR (BEA-591)

Most review rounds run on Beau's Mac before a PR exists, orchestrated by
Orca, on paid agent subscriptions. OCR above is the final
gate. Flow and rules: [`.skills/local-review/SKILL.md`](.skills/local-review/SKILL.md).

- **Cross-family.** A branch is reviewed only by a model family other than the
  one that wrote it. Families and reviewers live in
  [`scripts/local-review/reviewers.yaml`](scripts/local-review/reviewers.yaml),
  the only place model names appear.
- **Deterministic gate.** `scripts/local-review/local_review.py` decides who may
  review (`route`) and whether the head commit is clean (`verdict`), and fails
  closed on anything it cannot read. Tests:
  `python3 -m unittest discover -s scripts/local-review -v`.
- **Clean** means no P1/P2 on the head commit from one non-author family, or two
  on hold-for-Beau paths. A repo adds its own hold-for-Beau paths in a root
  `.local-review-hold-paths` file (one regex per line); the blueprint's holds all
  of `scripts/`.
- **No local OpenRouter fallback.** If no subscription reviewer can run, the PR
  opens anyway and OCR runs the rounds.

Install the skill for each agent that will open PRs:

```bash
ln -s "$HOME/dev/beau-dev-blueprint/.skills/local-review" "$HOME/.claude/skills/local-review"
```

PR body template: [`templates/PULL_REQUEST_TEMPLATE.md`](templates/PULL_REQUEST_TEMPLATE.md).

## Consuming repos

`beauzone/marketing-as-code`, `mac-engine`, `mac-cli`, `mac-client`,
`mac-contract`, `mac-mcp-server`, `mac-registry`.

## Machine setup

Laptop bootstrap (Homebrew, VS Code profile, AntiGravity config, git safety
defaults) lives in [`beau-dev-machine`](https://github.com/Beau-s-Dev-Org/beau-dev-machine),
not here.
