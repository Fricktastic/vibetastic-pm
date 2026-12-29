---
version: "1.0"
---

# Model Inventory

Curated model and tier assignments for each framework role. OpenCode models use
OpenRouter slugs; provider-native Claude and Codex sessions use their own model selectors.
Mark `confirmed` only after testing a model end-to-end in a real session.

**This is the single source of truth for model selection. Do not hardcode model slugs
anywhere else in the framework.**

---

## Orchestrator (the partner session — A1 model)

There is no standalone PM session (retired 2026-06-29). The orchestrator is the partner
session running in the project's `<project>-pm/` directory. The normal Claude profile typically
uses **Opus**; issue #33 also supports a Codex partner, with the chosen provider recorded in a
single-writer lease. That is affordable because the orchestrator
**delegates**: spec-writing to the Tech Lead tier, first-pass diff review to the Reviewer
(cheap, read-only), open-ended diagnosis to read-only `standard`/`heavy` dispatches. The
measured failure mode is the partner absorbing those roles itself at Opus rates —
RULES.md operating lessons 2–3 exist because that burned a session budget in one day.

**For Claude partner sessions, the standing model is Opus (2026-07-17).** Fable is **not** an orchestrator:
it drains the Claude subscription window ~2× faster than Opus for no orchestration gain
(orchestration is coordination and judgment, not raw reasoning depth — the place Fable's
extra cost would buy something), and its security restriction disqualifies it from security
adjudication, which the orchestrator must always be able to do itself. Do not run the
partner session on Fable.

Fable's **only** sanctioned role is a deliberate, rare, **single-spawn adviser escalation**
for an exceptional **non-security** judgment call the orchestrator wants a second frontier
opinion on — spawned once, consumed, and logged as a `cost_event` (role `pm`, model
`fable`, with a one-line note on why the escalation was worth the window burn). It is never
a standing role, never the orchestrator, and never touches `security: true` work.

## Agent Roles

In a Claude session these roles may use Claude Code's native agent tool with shorthand
aliases (`opus`, `sonnet`, `haiku`, `fable`). In the Codex fallback profile,
`dispatch-role.py` stages the same role contracts through OpenCode; native Codex subagents
are outside the pilot. The effective route comes from `orchestrator-routing.py`.

Balanced cost bias (2026-06-29): the reasoning roles default to **Sonnet** and only the
Architect holds **Opus**, where peak reasoning earns its cost. Tier escalation (and re-speccing
a heavy-tier task that still fails Gate 2 on Opus) is the safety net. Telemetry
(`cost-report.sh`) drives further tuning — refine these once real data is collected.

| Role | Model | Escalate to | Notes |
|------|-------|-------------|-------|
| Designer | `sonnet` | `opus` | UI/structural reasoning; Sonnet handles most. (In Hometastic, design is frozen — Designer should not run at all.) |
| Architect | `opus` | — | Stage-2 subsystem design needs peak reasoning; invoked rarely, so low frequency = low cost |
| Tech Lead | `sonnet` | `opus` | Most frequently spawned reasoning role; a spec is cheap to redo, so default cheap. Escalate to Opus only for architecturally heavy work |
| Reviewer | opencode `standard` tier (or `sonnet` subagent) | orchestrator adjudicates | First-pass diff review runs cheap and read-only (`dispatch.sh --read-only` + `prompts/reviewer.md`); the partner reads only the verdict. **Family-diversity rule applies** (below). See VERIFY.md |
| Critic (pre-build) | codex `standard` (gpt-5.6-terra) or opencode `standard`, read-only | opencode `heavy` (glm-5.2) for `security: true` | Shift-left plan critique **before** dispatch on `risk`/`security` tasks (R1+ for legacy tasks without `risk`) (`dispatch.sh --read-only` + `prompts/critic.md`); Partner adjudicates the verdict. **Family-diverse from the plan's author** (Tech Lead Sonnet / Partner Opus) — never an Anthropic critic of an Anthropic-authored plan. See VERIFY.md § Pre-build critique |

### Reviewer family diversity (2026-07-17)

The first-pass Reviewer must be a **different model family than the builder backend that
produced the diff** — same-family review reproduces the builder's blind spots. Concretely:
a diff built by the **claude** backend (sonnet/opus) must **not** be reviewed by the Sonnet
subagent variant; route it to the opencode `standard` tier (deepseek). Diffs from `codex`
or `opencode` may use either reviewer variant (for an opencode-built diff, pick a reviewer
family the builder didn't use). The claude backend is the minority lane, so the cost delta
of forcing its diffs onto the opencode reviewer is ~zero. Full rule and routing table:
`VERIFY.md` § Diff review.

The same diversity principle governs the **Critic (pre-build)**, measured against the *plan's*
author rather than a builder backend: the critic must be a different family than whoever wrote
the plan — Tech Lead (Sonnet) or the Partner (Opus). Route it to codex (gpt-5.6) or opencode
`standard`; never an Anthropic critic of an Anthropic-authored plan. Full rule: `VERIFY.md`
§ Pre-build critique.

To escalate a role for one spawn (e.g. a genuinely architectural Tech Lead pass), use the
`Escalate to` model and log it in the `cost_event` (see `.claude/rules/state.md`).

---

## Project configuration keys (2026-07-31)

Per-project routing and threshold knobs live in the project's **`PROJECT.md` frontmatter**,
alongside `builder_backends`. Rationale: `framework/` is a read-only subtree in every consuming
project, so a project cannot tune a framework default by editing the framework — it must have a
writable surface of its own. `PROJECT.md` is that surface (it is already read at startup and
already holds `builder_backends`; a second config file would only add a sync burden and a way
for the two to disagree).

Values in this file are the **defaults a project inherits by omitting the key**, not overrides.

| Key | Default | Consumed by |
|---|---|---|
| `builder_backends` | `[codex, claude, opencode]` | Build dispatch + backend escalation (`.claude/rules/dispatch.md`) |
| `reviewer_backends` | `[opencode]` | First-pass Reviewer routing (`VERIFY.md` § Diff review). Flipping this to `[claude, opencode]` is issue #14 and is **deferred to the 2026-08-17 telemetry review** — see the rationale below; do not change it without that review. |
| `claude_window_burn_threshold` | `null` (ungated) | Reviewer/Critic claude routing. Symmetric to `codex_weekly_burn_threshold` but over the 5-hour window `cost-report.sh` already computes. Leave `null` until telemetry supports a number — see the deferral note below. |
| `max_concurrent` | `{codex: 2, claude_builder: 1, claude_review: 2, opencode: 4}` | Parallel dispatch fan-out (`SPEC-03`). **claude is two lanes on purpose:** a builder holds the 5-hour window for a ~295 s median (48 observed runs) and competes with the orchestrator session itself, so it stays a codex-exhausted fallback capped at 1. The separate `claude_review` cap is pre-provisioned for the issue-#14 decision — a short read-only review is a materially different claim on the same bucket than a 25-minute build — and is **unused while `reviewer_backends` stays `[opencode]`**. |
| `critic_backends` | `[codex, opencode]` | Pre-build Critic routing (`VERIFY.md` § Pre-build critique). Adding a claude rung is part of issue #14 and carries the same 2026-08-17 deferral. The **family-diversity rule wins over this order** regardless — never an Anthropic critic of an Anthropic-authored plan. |
| `codex_weekly_burn_threshold` | `4000000` | `sol@high` burn gate (§ Codex tier column) |

**Config narrows, it never overrides a hard rule.** `reviewer_backends` / `critic_backends`
express *preference order among otherwise-legal lanes*. The family-diversity rules in
`VERIFY.md` are hard gates: if the configured first choice would put the reviewer in the same
family as the builder (or the critic in the same family as the plan's author), skip it and take
the next legal entry. A config that leaves no legal lane is a misconfiguration — report it to
the user rather than silently degrading to same-family review.

**Why `reviewer_backends` defaults to `[opencode]` and not `[claude]`.** The flat-rate-first
principle (§ Builder Backends) argues the other way, and `VERIFY.md` already permits a Sonnet
reviewer for codex-built diffs — so this default is metered spend the rules do not require.
It stands deliberately: review is the highest-frequency dispatch in the framework, and the
Claude 5h window is shared with the Opus partner/orchestrator session, so defaulting review to
Sonnet risks starving the orchestrator mid-task. Revisiting this — together with a
`claude_window_burn_threshold` gate symmetric to the codex one — is deferred pending the
2026-08-17 telemetry review. See issue #14.

Field data since supports the deferral rather than the flip: ISO-week 2026-W31 alone shows
**44 claude-backend runs** on gamedaytastic, before any review traffic is added to that lane
(`cost-report.sh` § Subscription-backend weekly burn). The plumbing to *decide* this landed
2026-08 — `claude_window_burn_threshold`, the `claude_review` concurrency lane, and the
partner-session records that close the burn-proxy drift issue #14 names. The default itself
did not move.

---

## Builder Backends (2026-07-15)

Build tasks dispatch through one of three backends, in the project's `builder_backends`
preference order from `PROJECT.md` (default: `codex → claude → opencode`). Rationale:
**exhaust flat-rate subscription capacity before spending metered tokens.**

| Backend | CLI | Billing | Limits | Role |
|---------|-----|---------|--------|------|
| `codex` | `codex exec` | ChatGPT subscription | **weekly** window only | Primary builder lane |
| `claude` | `claude -p` | Claude subscription | 5-hour windows | Second flat pool |
| `opencode` | `opencode run` | OpenRouter per-token | none | Always-available overflow; wide parallel fan-out |

dispatch.sh selects the backend from the model slug (or `--backend`); exit 30 = backend
unavailable → the PM skips to the next backend in order without a `failure_count` event.

### Codex tier column

The gpt-5.6 family is a size ladder — Sol (frontier), Terra (balanced), Luna (fast/cheap)
— a direct Opus/Sonnet/Haiku analog. Reasoning effort rides on the slug as `@<effort>`
(`gpt-5.6-sol@low`); omitted = the model's default. Escalation climbs **model first,
effort second**.

| Tier | Codex model | Notes |
|------|-------------|-------|
| `fast` | `gpt-6-luna` | default effort (medium). **Adopted 2026-10-02** on the #69 field test |
| `standard` | `gpt-6.1-terra` | default effort (medium). **Provisional — review 2026-11-09** (below) |
| `heavy` | `gpt-6.1-sol@low` | **Provisional — review 2026-11-02** (below). Explicit `@low`; one retry bump to `gpt-6.1-sol@medium` counts as the heavy rung's second attempt, then one **burn-gated** bump to `gpt-6.1-sol@high` (below) before the backend counts as exhausted |

**GPT-6 field test, 2026-10-02 (issue #69).** One fixed task (`Docs/field-tests/issue-69/`),
5 runs per model, alternating, each judged by 18 hidden ground-truth checks. Every run was
correct (18/18) and passed the verifier on its first attempt.

| model | median wall | median quota-proxy tokens |
|---|---|---|
| `gpt-6-luna` | **83 s** | **41.7K** |
| `gpt-5.6-luna` | 265 s | 73.3K |
| `gpt-6.1-sol@low` | **124 s** | **48.8K** |
| `gpt-5.6-sol@low` | 221 s | 53.1K |

`fast` is a clear win (3x faster, 43% less quota). `heavy` saves wall time but only ~8% quota,
and the task is too easy to test the heavy rung's real job, so it is **provisional**: real
dispatches are the trial, the exit-20 ladder is the safety net. On 2026-11-02, compare its
`cost-report.sh` verify pass rate and attempts against `gpt-5.6-sol@low`'s 20/20 at 185 s
(§ Field results); roll back by restoring `gpt-5.6-sol@low` in the row above. Fewer tokens per
run also means `codex_weekly_burn_threshold` closes later — re-check it at the same review.
**GPT-6.1 Terra field test, 2026-10-26.** Same task and judge, `run.sh standard 5`. All 10
runs correct (18/18) and first-attempt verifier passes.

| model | median wall | median quota-proxy tokens | exit 0 |
|---|---|---|---|
| `gpt-6.1-terra` | 110 s | **35.7K** | 4/5 |
| `gpt-5.6-terra` | 95 s | 48.7K | 5/5 |

~27% less quota per run (its worst run beat 5.6's best); wall time is within noise. One 6.1
run exited 22 (`ACCEPTANCE: UNMET — the required repository self-test did not complete`) with
correct code — a builder report, not a defect, but each exit 22 costs orchestrator routing.
**Provisional:** on 2026-11-09 compare its `cost-report.sh` verify pass rate, attempts and
exit-22 rate against `gpt-5.6-terra`; roll back by restoring `gpt-5.6-terra` in the row
above. The critic default stays `gpt-5.6-terra` — this test did not measure critique.

Previous rungs, kept for rollback: `gpt-5.6-luna` (fast), `gpt-5.6-terra` (standard),
`gpt-5.6-sol@low` (heavy).

**Extended heavy rung — `sol@high`, burn-gated (2026-07-17, provisional).** Goal: preserve
the Claude subscription window (the scarcer pool) by letting the more generous codex
allowance absorb more before control falls through to the claude backend. After
the heavy rung's `@medium` fails (exit 20), dispatch attempts its `@high` **once** — but
only if the current ISO-week burn proxy is below `codex_weekly_burn_threshold` (below). If
the week's burn is at/above the threshold, **skip the @high attempt** and fall through to
the claude backend immediately (`backend_escalated`). This keeps the weekly-cliff guard —
we don't spend frontier-effort codex tokens late in a hot week — while shifting more volume
onto codex when there's headroom. `xhigh`/`max`/`ultra` efforts and prior-gen models
(gpt-5.5/5.4/5.4-mini — dominated by the 5.6 ladder) remain **not** auto-dispatched; sol
above high is a Gate 2 user decision. Codex fallback column is empty — backend order *is*
the fallback.

**Provisional — review 2026-08-17.** Mark confirmed only after `cost-report.sh` telemetry
shows the @high rung (a) actually salvages tasks that @medium failed and (b) does not blow
the weekly cliff. Until then the threshold default is conservative.

### `codex_weekly_burn_threshold` (tunable — set per project)

**Set in the project's `PROJECT.md` frontmatter, not here.** The framework value below is the
default a project inherits by omitting the key; `framework/` is a read-only subtree, so tuning
one project by editing this file is a rules violation (see § Project configuration keys).

| Key | Default | Meaning |
|-----|---------|---------|
| `codex_weekly_burn_threshold` | `4000000` quota-proxy tokens (ISO-week, partner + child Codex records) | Above this current-week proxy in `logs/cost.jsonl`, the `sol@high` attempt is skipped and control falls through to the claude backend. Fresh input plus output is counted; reasoning is already a subset of output and is not added again. |

The proxy is the normalized `quota_proxy_tokens` sum that `cost-report.sh` rolls up per
ISO-week (see Weekly-quota burn proxy below); the orchestrator reads the current week's total before
deciding the @high bump.

**Self-evidencing audit:** every `sol@high` dispatch must log the burn-proxy reading it
consulted in its `cost_event` (`burn_proxy:` field — see `.claude/rules/state.md`). An
`@high` dispatch with no burn figure in the log is an auditable violation, so the gate is
enforceable without touching read-only `dispatch.sh` and `cost-report.sh` can flag misses
mechanically.

### Claude tier column (subscription auth only)

`fast`/`standard` → `sonnet`, `heavy` → `opus`. dispatch.sh strips `ANTHROPIC_API_KEY`
from the claude backend's environment so this lane can never silently bill per-token
(the Anthropic-on-subscription-only invariant, enforced structurally).

**Candidate: `claude-haiku-5-5` at `fast`** (released 2026-10-07, on subscription). Not
adopted: Terminal-Bench 4.0 39.2% vs Sonnet 5.5's 70.6%, so a cheaper `fast` rung may cost
more window in exit-20 escalations than it saves. Adopt only on a field test (as #69 did for
`gpt-6-luna`): first-attempt verifier pass rate, escalation rate, wall time and window burn
versus `sonnet` on real `fast` tasks.

### Weekly-quota burn proxy (codex)

Codex exposes **no in-band weekly-quota figure** (probed v0.144.4). dispatch.sh records
normalized partner and child usage into `logs/cost.jsonl`; `cost-report.sh` rolls
`quota_proxy_tokens` up per ISO-week as a **burn proxy**. For Codex this is fresh input plus
output; cached input is separate, and reasoning is a subset of output.
The proxy paces; the ChatGPT usage UI is the authority — reconcile periodically.

---

## OpenCode Tiers

The Tech Lead recommends a tier (`fast` / `standard` / `heavy`) in its output metadata.
The PM maps that tier to the model below. For Stage 2 Architect-selected tasks, the
Architect classifies the task and picks a tier directly.

The PM passes `model` and `fallback_model` to dispatch.sh. If the primary exits non-zero,
dispatch.sh retries once with the fallback before returning failure to the PM.

**Hard invariant — Anthropic runs on the subscription only.** opencode is a separate process
and cannot use Claude subscription; it can only authenticate to OpenRouter (paid API).
So **no `openrouter/anthropic/*` model may ever appear in these tiers or their fallbacks** —
routing Anthropic through the API bills it at full rate, the exact opposite of "offload cheap
work." The opencode tiers are **non-Anthropic only**. The Anthropic "big gun" lives exclusively
on the subscription side (the Architect / Tech Lead / PM via the Claude Code Agent tool). When
the non-Anthropic ladder is exhausted, control returns there (Gate 2 re-spec on subscription
Opus) — it never falls through to API Opus.

**Escalation ladder:** the tiers below are ordered `fast` → `standard` → `heavy`. A task
starts at its assigned tier; when dispatch.sh's verifier loop is exhausted (exit 20) the PM
bumps to the next tier up and re-resolves `model`/`fallback` from this table. Each rung is a
**different model family** so an escalation is a genuinely fresh attempt, not the same model
retried. Above `heavy`, escalation leaves the API lane entirely → subscription (see Tier
Escalation in `.claude/rules/dispatch.md`).

| Tier | Model | Fallback | Confirmed | Use When |
|------|-------|----------|-----------|----------|
| `fast` | `openrouter/deepseek/deepseek-v4-flash-0731` | `openrouter/z-ai/glm-5.2` | **yes (bake-off 2026-08-22)** | Simple bug fix, isolated change, clear root cause, no API surface changes |
| `standard` | `openrouter/minimax/minimax-m3` | `openrouter/moonshotai/kimi-k2.6` | **yes (bake-off 2026-08-22)** | Multi-file feature, new patterns, moderate complexity |
| `heavy` | `openrouter/moonshotai/kimi-k2.6` | `openrouter/deepseek/deepseek-v4-pro-0813` | **yes (bake-off 2026-08-22)** | Complex architecture, new subsystems, large context, significant reasoning |

### Bake-off, 2026-08-22 — the first time these tiers rested on evidence

Six models, one identical task (write `scripts/models-check.sh` to a 64-line spec), each in
its own worktree, verifier `bash -n scripts/models-check.sh && bash scripts/selftest.sh`.
Correctness was judged against ground truth computed independently, not against the verifier.

| model | exit | attempts | wall | billed | output correct |
|---|---|---|---|---|---|
| `qwen/qwen3-coder-flash` *(old `fast`)* | **20 — failed** | 3 | 248s | $0.194 | no — 4 of 14 slugs |
| `deepseek/deepseek-v4-flash-0731` | 0 | 2 | 379s | **$0.075** | no — $/token vs $/Mtok unit bug |
| `deepseek/deepseek-v4-pro` *(old `standard`/`heavy`)* | 0 | 2 | 595s | $0.164 | yes |
| `deepseek/deepseek-v4-pro-0813` | 0 | 2 | 290s | $0.385 | yes |
| **`minimax/minimax-m3`** | 0 | **1** | **231s** | $0.160 | **yes** |
| **`moonshotai/kimi-k2.6`** | 0 | **1** | 348s | $0.207 | **yes** |

**Why `fast` changed.** `qwen3-coder-flash` lost on every axis: it failed the verifier after 3
attempts, cost *more* than the models that passed, and dismissed the red suite ("unrelated to
my script — my script is working properly") rather than investigating. It is also
**Alibaba-single-provider** and was unreachable for hours on 2026-08-22 under an account data
policy, a failure invisible for six weeks because the `fast` rung had never once been
dispatched. Its documented price was wrong too — tiered pricing raises it to $0.325/$1.625
above 32K prompt tokens and $0.52/$2.60 above 128K, which every real dispatch clears.
`deepseek-v4-flash-0731` replaces it: cheapest run measured, 30 providers, 79.0% SWE-V.

**Why `standard`/`heavy` changed.** The old rung, unpinned `deepseek-v4-pro`, scores **73.6%**
— the 80.6% this doc credited it with belongs to the separate `-0813` GA slug. It works, but
`minimax-m3` and `kimi-k2.6` both scored higher, ran correct on the **first attempt** (the only
two that did), and cost less than `-0813`.

**Two lessons that outrank the benchmark.** (1) `v4-flash-0731` has the *highest* SWE-bench
score of the three cheap models and shipped the buggy script; `minimax-m3` explicitly reasoned
its way around the same trap. SWE-bench did not predict this workload. (2) Provider redundancy
predicted reachability better than any capability number: the single-provider rung is the one
that broke, and `minimax-m3` lost its first run to an upstream idle timeout (passing cleanly on
retry — which is what the fallback column is for).

**Family diversity is preserved and now cheaper:** `fast` deepseek → `standard` minimax →
`heavy` moonshot, each a different family, with glm and deepseek-pro as cross-family fallbacks.
`glm-5.2` **stays** the `fast` fallback (operator decision, 2026-09-07). The earlier swap to
`glm-5` rested on a false premise — that `glm-5.2`/`5.3` were unbenchmarked. They are not: GLM's
line is scored on SWE-bench **Pro** and **FrontierSWE**, not SWE-bench Verified, and `glm-5.2`
posts **62.1 on SWE-bench Pro** (above GPT-5.5's 58.6) and **74.4% on FrontierSWE** (near Claude
Opus 4.8's 75.1%), plus 77.0 on MCP-Atlas tool use. FrontierSWE is closer to this framework's
long-horizon workload than single-shot Verified. `glm-5` is cheaper ($0.60/$1.92 vs $0.95/$3.00)
with more providers (27 vs 11), so the swap remains a live cost/capability trade — but it is a
trade, not a free win, and capability wins at these absolute prices.

**Superseded (2026-07-02 → 2026-08-22).** The prior `fast` rationale — gemini-3-flash-preview
dropped for pricing above deepseek, `qwen3-coder-flash` adopted as a cheaper *non-reasoning*
coding specialist — is retired by the bake-off above. Two of its premises did not survive:
qwen's price was the small-prompt band only, and its e2e "confirmed" status decayed silently
into unreachable. The non-reasoning preference it encoded came from the gemini-3.5-flash stall
(a reasoning model that spent its whole budget in `reasoning` and emitted no content — the
hour-long stall in `hometastic-pm/logs/task-T052-20260628-094058.log`). That concern is
**not** retired: it is why `reasoning:{effort}` is still never passed through opencode. But all
three current rungs are reasoning models and **none stalled** across 7 bake-off runs, so
"reasoning model" alone is no longer treated as disqualifying. Watch for it; don't presume it.

`deepseek-v4-flash` (the pre-0731 release) was removed earlier for failing on every run, and
scores 73.7%. `deepseek-v4-flash-0731` is a re-post-trained revision at 79.0% — a different
model, confirmed working. `gemini-3.5-flash` remains unused as a primary.

**Slug format note:** Anthropic model slugs on OpenRouter use dots for version numbers
(`claude-opus-4.8`, `claude-sonnet-4.6`). Hyphens cause "model not found" errors.

Mark `confirmed` after testing each tier end-to-end in a real session.

---

## Pricing ($/Mtok)

Used by `cost-report.sh` to turn telemetry token counts into dollar estimates, and by the
PM/you when reasoning about tier choices. **Verify against current pricing before trusting
the dollar figures** — model prices change. Claude prices confirmed 2026-06-29.

**Anthropic rows are subscription-side** (Agent tool) — the $ figures are list API rates shown
for relative reasoning only; under Anthropic plan that work is covered by the subscription, not
billed per-token. The `openrouter/...` rows are the **only** real per-token spend (the cheap
offload lane). Context/prices verified on OpenRouter 2026-06-29.

| Model slug | $ in | $ out | Ctx | Notes |
|------------|------|-------|-----|-------|
| `opus` / `claude-opus-5-6` | 4.00 | 20.00 | 1M | Subscription only (Architect; Gate-2 re-spec). **Never via API/opencode.** `opus` is a **floating alias**, like `sonnet`. |
| `claude-opus-4.8` | 5.00 | 25.00 | 1M | Subscription only. Previous generation — keep listed so historical records still validate. |
| `fable` / `claude-fable-5` | 10.00 | 50.00 | — | Adviser-escalation only (§ Orchestrator). **Policy-restricted from security work** — never review or adjudicate a `security: true` task |
| `sonnet` | 2.00 | 10.00 | 1M | Subscription only (PM + Tech Lead default). **Floating alias** — the claude CLI resolves it to the current default Sonnet, so cost.jsonl records written as `sonnet` are not pinned to a version. |
| `claude-sonnet-5-6` | 2.00 | 10.00 | 1M | Subscription only. Pinned, current generation. |
| `claude-sonnet-5` | 2.00 | 10.00 | 1M | Subscription only. Pinned. Observed 3/3 in the field 2026-08. |
| `claude-sonnet-4.6` | 3.00 | 15.00 | 1M | Subscription only. Pinned, previous generation — keep listed so historical `sonnet`-era records and any pinned dispatch still validate. |
| `haiku` / `claude-haiku-5-5` | 0.10 | 0.50 | — | Subscription only (commit subagent / mechanical steps). Released 2026-10-07, on subscription. **Tiered:** $ shown are the ≤100K-prompt rates; >100K is 0.50 / 2.50 (cache read 0.01 / 0.05, write 0.125 / 0.625). **Floating alias** like `sonnet`. Claude `fast`-tier candidate pending field test (§ Claude tier column) |
| `claude-haiku-4-5` | 1.00 | 5.00 | 200K | Subscription only. Pinned, previous generation — keep listed so historical `haiku`-era records still validate. |
| `openrouter/deepseek/deepseek-v4-pro` | 0.96 | 1.91 | 1M | **RETIRING (announced 2026-09-10, days away)** — unpinned 0423 preview. No longer in any tier (superseded by minimax-m3 / kimi-k2.6 at the 2026-08-22 bake-off). Do not add it back; use `deepseek-v4-pro-0813`. Price also rose 2.2× since it was documented |
| `openrouter/deepseek/deepseek-v4-pro-0813` | 0.66 | 1.98 | 1M | **heavy fallback** — GA release. Price *fell* ~45% since 2026-08-22 ($1.19/$3.56), now cheaper than glm-5.2 output |
| `openrouter/deepseek/deepseek-v4-flash-0731` | 0.065 | 0.18 | 1.31M | **fast** primary — 28 providers, unaffected by the 2026-09-10 DeepSeek retirements |
| `openrouter/z-ai/glm-5.2` | 0.95 | 3.00 | 1M | **heavy fallback** + reviewer/critic family-diversity rung. Demoted from heavy primary 2026-08 — see § Field results |
| `openrouter/qwen/qwen3-coder-flash` | 0.195 | 0.975 | 1M | **fast** primary — non-reasoning coder specialist (e2e confirmed 2026-07-02) |
| `gpt-6.1-sol` / `gpt-6.1-terra` / `gpt-6-luna` | — | — | — | Codex backend, ChatGPT subscription, same quota-proxy accounting as the 5.6 row below. Live `heavy`/`fast` rungs since 2026-10-02 (#69); `standard` since 2026-10-26 |
| `gpt-5.6-sol` / `-terra` / `-luna` | — | — | — | Codex backend, ChatGPT subscription — no per-token spend; tracked as weekly-quota burn proxy (tokens in cost.jsonl) |
| `openrouter/google/gemini-3-flash-preview` | 0.50 | 3.00 | 1M | Dropped 2026-07-02 (priced above deepseek; latency-only advantage) |
| `openrouter/google/gemini-3.5-flash` | 1.50 | 9.00 | 1M | Dropped (reasoning-stall on big tasks); kept for reference |

Aliases (`opus`/`sonnet`/`haiku`/`fable`) are what the Claude Code Agent tool accepts for the
subscription-side planning roles; the `openrouter/...` slugs are what dispatch.sh records for
OpenCode builds. Rows share a price across the aliases that resolve to the same model.

---

## Field results (307 dispatches, 2026-06-29 → 08-06)

Rolled up from `hometastic-pm/logs/cost.jsonl` (64) + `gamedaytastic-pm/logs/cost.jsonl` (243).
This is the evidence base the tier table above should be tuned against; re-run the roll-up in
`framework/cost-report.sh` before changing a rung.

| Primary | n | exit 0 | median duration | Reading |
|---|---|---|---|---|
| `gpt-5.6-terra` | 136 | 131 (96%) | 78–242 s | The workhorse. Cheap lane, fast, reliable. |
| `openrouter/deepseek/deepseek-v4-pro` | 75 | 69 (92%) | 273–338 s | Confirmed `standard` primary; promoted to `heavy` primary. |
| `gpt-5.6-sol@low` | 20 | 20 (100%) | 185 s | Best heavy-class rung observed. |
| `sonnet` / `claude-sonnet-5` (claude backend) | 48 | 45 (94%) | 295 s | **One model, two names** — the CLI alias `sonnet` resolves to `claude-sonnet-5` (verified 2026-08-15), so records written under both slugs are the same lane. Works well; competes with the orchestrator's own window. |
| `openrouter/z-ai/glm-5.2` | 12 | 6 (**50%**) | 1327–1607 s | **Demoted from heavy primary.** |

**Why glm-5.2 was demoted.** 50% success at a ~22–27 minute median, against `sol@low` at
100%/3 min and deepseek at 92%/5 min. It also accounts for the dataset's timeout maxima. Caveat
worth keeping: n=12 is thin and heavy-tier tasks are selected for difficulty, so part of that
rate is task hardness — but a rung that turns a failed task into a lost half-hour is a bad rung
regardless of cause. It stays in the table as the heavy *fallback* and as the non-Anthropic,
non-OpenAI rung for reviewer/critic family diversity, where slowness is tolerable and
independence is the point.

**`fast` tier — unresolved, and it cannot resolve itself.** `qwen3-coder-flash` (the configured
`fast` primary) has **zero runs in all 307 dispatches**; the whole `fast` tier has 8, and those
went to `luna` / `gemini-3-flash`. The standing plan of "let dispatches accumulate, then read
the rescue rate" will never terminate, because nothing routes there — the observed tier split is
standard 60 / heavy 17 / fast 8. Pick one and close it:

- **Sample it deliberately** — force the next 10 genuinely simple tasks to `fast` and read the
  result. This also tests the Tech Lead's tier classifier, which the 60/17/8 split suggests is
  calibrated upward.
- **Or drop `fast`** — if six weeks of real work produced nothing simple enough to route there,
  the tier is theoretical and two rungs are easier to reason about.

A tier classifier that never says "easy" is itself the finding.

**Telemetry hygiene, same dataset.** `tier` was absent on 79% of dispatches and `verify-cmd` on
86% of gamedaytastic's, so both this table and any tier-level cost attribution rest on a
minority of runs. `dispatch.sh` now refuses a build dispatch with no verifier and warns on a
missing tier; expect the next roll-up to be materially more trustworthy than this one.

---

## Candidates

Models to evaluate for future tier assignments. Move to the table above once confirmed.

| Model | Potential tier | Notes |
|-------|---------------|-------|
| `openrouter/openai/gpt-5.4` | standard | 73.9% coding score, cheaper than 5.5 — non-Anthropic alt if a tier needs swapping |
| `openrouter/qwen/qwen3.5-flash-02-23` | fast (budget floor) | $0.065/$0.26, 1M ctx — 3× cheaper than qwen3-coder-flash, but a **reasoning model** (the stall-risk class); only adopt after a stall-free e2e test |
| `openrouter/qwen/qwen3.7-plus` | standard | $0.32/$1.28, 1M ctx — newest Qwen general line; only marginally cheaper than deepseek, no reason to swap today |
| `openrouter/deepseek/deepseek-v4-flash-0731` | **fast** | **$0.08/$0.18, 1.31M ctx, 79.0% SWE-bench Verified** (2026-08-22 leaderboard). Beats the incumbent `fast` on price, context *and* measured capability — within 1.6 pts of v4-pro-0813 at a fifth of the input cost. Two flags: it is a **reasoning model** (the stall-risk class the `fast` rung was deliberately anchored away from), and an *earlier* `deepseek-v4-flash` was removed for failing on every run. `0731` is a re-post-trained revision, not that model. **Field test before adopting.** |
| `openrouter/deepseek/deepseek-v4-pro-0813` | standard / heavy | **$0.66/$1.98** (repriced down from $1.19/$3.56, checked 2026-09-10), 1.05M ctx, **80.6% SWE-bench Verified** — the GA release, 20 providers. Currently the `heavy` fallback. See the slug-drift note below. |
| `openrouter/deepseek/deepseek-v4.1-flash` | fast (watch) | **New 2026-09-10.** $0.15/$0.60, 1.05M ctx. DeepSeek claims it exceeds V4 Pro on capability and speed. But it is **2.3× the price of the incumbent `fast` rung** (`v4-flash-0731`, $0.065/$0.18), has a **smaller context** (1.05M vs 1.31M), and lists only **4 provider endpoints** vs 28 — the single-point-of-failure pattern that took out `qwen3-coder-flash`. **Do not adopt yet.** Recheck provider count in ~2 weeks; only field-test if it broadens or if `0731` is deprecated. |
| `openrouter/minimax/minimax-m3` | standard / heavy | **80.5% SWE-bench Verified**, $0.30/$1.20, 1.05M ctx, 13 providers, no tiered pricing. Near-top capability at a third of `v4-pro-0813`'s price. Non-DeepSeek, so it also restores family diversity on the ladder. **Field test 2026-08-22.** |
| `openrouter/moonshotai/kimi-k2.6` | standard / heavy | **80.2% SWE-bench Verified**, $0.54/$2.28, 262K ctx, 19 providers. Note `kimi-k3` ($3.00/$15.00) is **not** worth evaluating — K2.6 matches its tier at a sixth the price. **Field test 2026-08-22.** |
| `openrouter/thinkingmachines/inkling-small` | standard | 80.2% SWE-V, $0.45/$1.20, 1.05M ctx — but only **3 provider endpoints**. Single-point-of-failure risk; see the qwen incident below. Not tested. |
| `openrouter/z-ai/glm-5` | not in a tier | 77.8% SWE-V, $0.60/$1.92, 27 providers — cheaper than the configured `glm-5.2` fallback ($0.95/$3.00, 11 providers), but **weaker on the benchmarks GLM is actually scored on**: `glm-5.2` posts 62.1 SWE-bench **Pro** and 74.4% **FrontierSWE** (~Opus 4.8). Considered and rejected as the `fast` fallback 2026-09-07. Not tested. |

(`qwen-2.5-coder-32b-instruct` removed 2026-07-02 — obsolete: $0.66/$1.00, 128K ctx; beaten
on every axis by the qwen3.x line.)

(`deepseek-v4-pro` and `glm-5.2` were promoted into the active tiers on 2026-06-29 — see OpenCode
Tiers. `glm-5.2` actual OpenRouter price is $0.95/$3.00, 1M ctx.)

**Slug drift — `deepseek-v4-pro` is the 0423 preview, not the GA release (found 2026-08-22).**
OpenRouter resolves the unpinned `deepseek/deepseek-v4-pro` to **"DeepSeek V4 Pro 0423"**
($0.41/$0.83). The **80.6% SWE-bench Verified** figure this doc credits it with belongs to
`deepseek-v4-pro-0813`, the GA release, which is a separate slug at **$1.19/$3.56** — 3× the
price. The active `standard`/`heavy` rung has therefore been running the April preview on a
justification the GA model earned. Not necessarily wrong (the preview may be fine, and it is
far cheaper), but the stated reason was unsound. Resolve by field test, not by assumption.

**DeepSeek retirements, 2026-09-10 (verified against the live OpenRouter catalog).**
`deepseek-v4-flash` (the pre-0731 release) and `deepseek-v4-flash-vision-exp` are retired;
the unpinned `deepseek-v4-pro` (the 0423 preview) retires within days. **No active tier is
affected** — the `fast` primary is the pinned `deepseek-v4-flash-0731` (28 providers) and the
`heavy` fallback is the pinned `deepseek-v4-pro-0813` (20 providers), both alive. This is the
payoff for pinning slugs after the 2026-08-22 drift finding: an unpinned `deepseek-v4-pro`
rung would have failed mid-dispatch. Neither retired flash model was ever configured here.
`~deepseek/deepseek-v4-flash-latest` exists as a floating alias — **never configure it**;
floating slugs are exactly what the slug-drift note above warns against.

**Catalog check, 2026-08-22** (live `openrouter/api/v1/models`, 421 models, 147 released since
April): every incumbent is still listed and priced as documented, except
**`openrouter/x-ai/grok-code-fast-1`, which is delisted entirely** — it appears in field logs
as a 1-run, 2-second failure and was never in a tier. `glm-5.3` ($1.40/$4.40) is newer than the
configured `glm-5.2` ($0.95/$3.00) but pricier, and its SWE-bench Pro / FrontierSWE numbers are
not yet published — no reason to move. (It is **absent from SWE-bench Verified**, which is not
the same as unbenchmarked: the GLM line reports on Pro and FrontierSWE. Ranking this catalog on
Verified alone is how the 2026-08-22 review mis-called `glm-5.2` — see § Bake-off.) `gemini-3.7-flash` has fallen to $0.38/$1.88 (from 3.5-flash's $1.50/$9.00) but
is the same reasoning family whose stall cost an hour in hometastic.

**Standing caveat on this whole table.** `MODELS.md` says "cheapest model that clears the bar;
escalate on proof". Per issue #41 the escalation ladder fired **zero** times in 307+ field
dispatches, and the opencode lane ran **15 builder dispatches (~$2)** in gamedaytastic's entire
history — the `fast` rung has *never* been dispatched at all. These tiers are untested opinion
regardless of which models occupy them. Weight benchmark evidence accordingly, and prefer a
real e2e run.

---

## Previous Tier Models (pre-May 2026)

Retained for reference and rollback. Tag `pre-fallback-models` points to the last commit using these.

| Tier | Model |
|------|-------|
| `fast` | `openrouter/google/gemini-2.5-flash` |
| `standard` | `openrouter/google/gemini-2.5-pro` |
| `heavy` | `openrouter/anthropic/claude-sonnet-4.6` |
