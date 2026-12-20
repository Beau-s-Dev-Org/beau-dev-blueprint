# beau-dev-blueprint — AI Agent Instructions

## What this repo is

Blueprint holds the **shared review and automation machinery every other repo depends on**:

- `.github/workflows/orca-review.yml` — the reusable **primary** Orca PR-review workflow (calls `ocr-review.yml` automatically on `INCOMPLETE`, timeout, or webhook error).
- `.github/workflows/ocr-review.yml` — the reusable OpenCodeReview fallback and manual `/open-code-review` workflow. Consuming repos pin both caller stubs (`templates/orca-review-caller.yml`, `templates/ocr-review-caller.yml`) by commit SHA. **Review logic is edited here, not in the consumers.**
- `CLAUDE-template.md` — a template for *consuming* projects. Not this repo's instructions; this file is.

Consuming repos: `beauzone/marketing-as-code`, `mac-engine`, `mac-cli`, `mac-client`, `mac-contract`, `mac-mcp-server`, `mac-registry`.

## Merge policy

Branch + PR for every change. **Never commit directly to `main`.**

Self-merge is authorised only when **all** of the following hold:

1. CI is green on the final commit.
2. The automated review pipeline completed, every review thread is resolved, and no P1/P2 finding is unresolved.
3. No commits were pushed after the final review approval.

**A review that did not run is not approval.** A green check is not sufficient evidence on its own — read the review output. One known way a check reports green with no review behind it: OCR reports `Review skipped: no items were selected` for a diff it cannot select, e.g. Markdown-only (BEA-446).

**Never merge over a red review check.** A red review check means the gate did not run — treat it as blocking, not as noise.

### Hold-for-Beau — do not self-merge; leave the PR open and notify

The standing categories are: auth/RBAC/identity, governance enforcement paths, security scanning and the quarantine pipeline, GitHub Actions / workflow / CI configuration, secrets or credential handling, LICENSE changes, database schema or migrations, customer-facing copy, **and any change to the review or merge pipeline itself**.

Note what that last category means here: **almost everything in this repo is the review or merge pipeline.** Changes to `.agents/scripts/**` and `.github/workflows/**` are hold-for-Beau by default. Self-merge in blueprint should be rare and deliberate — a README typo, not a workflow edit.

A change here propagates to every consuming repo that pins it, so the blast radius of a bad merge is the whole fleet.

## Review rounds

Real round counts on substantial PRs in the consuming repos: 24 (marketing-as-code PR #224), 23 (BEA-374), 13 (BEA-413), 9 (BEA-304).

**Repeated-patch discipline.** If the same function or region gets a fix in **two consecutive** review rounds, stop taking the next narrow fix: enumerate every state and input shape that code must handle, then make one change covering all of them. Nine of PR #224's 24 rounds re-patched the same ~30 lines, and a defect introduced by one of those patches survived an extra full round.

**Severity triage and PR sizing.** Keep PRs focused and extract cross-cutting infrastructure early rather than letting diffs grow into multi-thousand-line monoliths. Once CI checks and primary Orca review (`CLEAN` / no unresolved P0–P1 findings) pass cleanly, do not push additional fix-loop commits for speculative low-severity hypotheticals or style nits — acknowledge or track non-blocking follow-ups separately instead of restarting full-PR bot scans.

## GitHub Actions conventions

**No untrusted context value inline in a `run:` or `script:` body.** A `${{ }}` expression is substituted textually before the shell or JS parses the line, so a value containing a quote, backtick, or `$(...)` executes as code on the runner. Route every such value — `steps.*.outputs.*`, `inputs.*`, event fields — through a step's `env:` block and reference it as `"$VAR"` (bash) or `process.env.VAR` (JS). This is the BEA-327 class; `conductor.yml` carried two instances of it.

## Working conventions

- Verify claims against the actual state, not against prior documents or a model list.
- When a fix is reported, say what proves it — a live call, a test run, a re-read of the file. "Should work" is not a result.
- Conventional commits. Reference the driving issue (`Refs BEA-XX`).
