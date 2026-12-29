# Model history: why the tiers are what they are

Evidence behind `MODELS.md`, moved here so sessions do not load it at startup. **This is
rationale, not rules:** where it disagrees with `MODELS.md`, `MODELS.md` wins. Read it before
changing a tier or evaluating a model, and add new field results here. Prices and "current"
statements are as of the dates given.

## Bake-off, 2026-08-22 — the first time these tiers rested on evidence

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

---

## Field results (307 dispatches, 2026-06-29 → 08-06)

Rolled up from `hometastic-pm/logs/cost.jsonl` (64) + `gamedaytastic-pm/logs/cost.jsonl` (243).
This is the evidence base the tier tables in `MODELS.md` should be tuned against; re-run the roll-up in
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

Models to evaluate for future tier assignments. Move to the tier table in `MODELS.md` once confirmed. A slug must
also be listed in `MODELS.md` for `dispatch.sh` to accept it.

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
