# Critique playbook

Read when a critique starts or a round cap is reached, by both providers. It holds the full rules
for the pre-build critique and for critique and reviewer round caps. File paths are relative to
`framework/` unless a command shows otherwise.

## Procedure

The shift-left review rung — it reads the **plan** for gotchas before a builder writes code.
Run it **before dispatching any build task with `risk: true` or `security: true`**. The spec
author sets `risk` from the project's risk triggers (`PROJECT.md § Risk triggers`, rendered
into its prompt); `verify_tier` no longer decides it — a task that needs a run-and-look to
verify but carries no design risk skips critique (issue #50). A **legacy** task (no `risk:`
field) keeps the old rule: critique at R1/R2 or `security: true`. Because target-code
changes go through this dispatch flow, the rung also covers changes the Partner talked itself
into conversationally. The one other path — the Partner authoring inline
(`pm-scope.md` § Inline authoring gate) — is closed to any change that would be `risk: true`
or `security: true`. Full rules:
§ Policy below.

**It is enforced.** `dispatch.sh` refuses (exit 31) a build of a PLAN.md task that needs
critique until `logs/verdicts.jsonl` holds a `proceed`/`override` adjudication newer than the
task's latest critic verdict (issue #18). A refusal is not a failure: run the critique, or
escalate.

1. **Render** `framework/prompts/critic.md` to `prompts/critic-T0XX.md`:
   - `{{PLAN}}` → **absolute** path to the task's prompt file
     (`<pm-dir>/prompts/task-T0XX.md`, or the extracted build-spec section). **Never
     relative.** This dispatch runs from the target project directory, so a PM-relative path
     does not resolve — and the critic then reviews what it can see and returns a confident
     `REWORK`. Measured: 5 critic runs could not read their plan; all 5 returned REWORK, four
     of them the same task inside twelve minutes (issue #11).
   - `{{VERIFY_TIER}}`, `{{RISK}}`, `{{SECURITY}}` → the task's flags from PLAN.md
   - `{{PROJECT_POLICY}}` → `python3 framework/scripts/project_policy.py --pm-dir . render`
   - `{{TARGET_PROJECT_PATH}}` → absolute path to `../<project-name>/`
   - `{{PRIOR_FINDINGS}}` → on round 1, `none`. On round 2, the previous round's FINDINGS
     block verbatim plus one clause each on how the re-spec answered it.
2. **Dispatch read-only, family-diverse from the plan's author** (Tech Lead Sonnet or Partner
   Opus → route to the codex or opencode `standard` critic; `security: true` forces a capable
   rung — see § Security floor). Take the first entry of `critic_backends` in `PROJECT.md` (default
   `[codex, opencode]`) that satisfies the family-diversity rule; diversity wins over the
   configured order. Same wrapper the Reviewer uses:

   ```bash
   bash framework/dispatch.sh --read-only --role critic --author-model <plan-author-model> \
     <critic-model> ../<project-name>/ prompts/critic-T0XX.md 2>&1
   ```

   On exit 0 dispatch.sh parses the critic's `CRITIC_RESULT` block, appends the verdict to
   `logs/verdicts.jsonl` with its round number, and prints
   `[dispatch] critic verdict for T0XX: <VERDICT>` on stderr. A missing/invalid block is
   recorded as `MALFORMED` (still a round) — read the prose and re-run only if the round cap
   allows.

3. **Adjudicate (Partner):** read the verdict.
   - **`ERROR`** → the critic could not read the plan. This is a **configuration failure, not
     a finding**: fix the `{{PLAN}}` path and re-run. It does not count as a round and must
     never be treated as REWORK.
   - **`REWORK` / any `[BLOCKING-PLAN]` finding** → resolve before dispatch: re-spec via the
     Tech Lead and re-run the critic, or record an explicit user override:
     `python3 framework/scripts/review_gate.py --pm-dir . adjudicate --task T0XX --outcome override --reason "<finding + operator decision>"`
     plus `critic_override` in TASK_LOG. `--outcome proceed` is refused while the latest
     verdict has `blocking_plan > 0` — an unresolved `[BLOCKING-PLAN]` cannot be dispatched.
   - **`[BLOCKING-PREEXISTENT]`** → a real defect that this plan neither causes nor worsens.
     **Register it as its own PLAN.md task** (pending, same read-write-cycle discipline) and
     **proceed with this one.** It is not this task's blocker.
   - **`[ADVISORY]`** findings → log; fold in at discretion.
   - `RECOMMENDED_VERIFY_TIER` higher than the stated tier → raise `verify_tier` on the task.
   - Clear the gate: `python3 framework/scripts/review_gate.py --pm-dir . adjudicate --task T0XX --outcome proceed --model <your model>`
     (lease-owner only in a managed project), append `critic_returned` to TASK_LOG, and only
     then proceed to the build dispatch below.
   - **`security: true`** → `--outcome proceed` needs an Opus-class `--model` (issue #57);
     the build gate refuses the task otherwise. A Codex partner records the exceptional Opus
     adjudication's model. Without Opus, the task stays blocked or the operator overrides.
   - **Settle the spec first.** The adjudication pins the SHA-256 of `prompts/task-T0XX.md`
     (or `--spec <path>` for a spec kept elsewhere); editing it afterwards makes the build
     gate refuse until you re-critique or re-adjudicate. Fold advisory findings in before
     adjudicating. `review_gate.py --pm-dir . status --task T0XX`
     shows rounds, caps and gate state.

## Round caps

**[0e] Critique rounds — the project's cap (default 2), then the operator.** A critic with no
stopping rule does not converge — later rounds surface pre-existing defects rather than plan
defects. `dispatch.sh --role critic` **refuses** round cap+1 (exit 31). Count: every recorded critic verdict except `ERROR`. Only one critic (and
one reviewer) run per task is in flight at a time: dispatch.sh holds a round lock from the cap
check to the verdict record, and refuses a concurrent run on the same task (exit 31, "in
flight") — wait for the first, do not re-dispatch it.

**Reviewer fixup rounds — the project's cap (default 3), then the operator.**
A fixup round is a recorded review that did not approve (`REJECT`, any blocker, or
`MALFORMED`). With cap 3: review 1 → fixup 1 → … → fixup 3 → review 4 is allowed; if review 4
also rejects, both the fourth fixup build and a fifth review are refused (exit 31). Dispatch
the reviewer as `dispatch.sh --read-only --role reviewer --author-model <builder-model>
<reviewer-model> <diff-dir> prompts/review-T0XX.md`; name fixup prompts `fixup-T0XX*.md` (or
pass `--task T0XX`) so the build gate knows the task.

Caps live in `PROJECT.md` frontmatter (`critic_round_cap`, `reviewer_fixup_round_cap`) —
project policy, validated by `orchestrator-doctor.py`, defaults in
`scripts/project_policy.py`.

**On a cap refusal — escalate, Gate-2 style.** Stop, and present to the operator: the task,
every round's findings (from `logs/verdicts.jsonl` and the run logs), and your
recommendation. Offer exactly three choices and wait for one:

- **redesign** — re-spec the change via the Tech Lead. A materially different plan is
  registered as a **new task** (the old one `superseded`), which starts with fresh rounds.
- **override** — the operator accepts the current state. Record it:
  `review_gate.py --pm-dir . override-cap --task T0XX --role critic|reviewer --extra <n> --reason "<decision>"`
  for more rounds, or `review_gate.py --pm-dir . adjudicate --task T0XX --outcome override --reason "<decision>"`
  to build over unresolved critique findings. Also log `round_cap_override` in TASK_LOG.
- **abort** — leave the task blocked for manual inspection.

Log `critic_escalated` / `review_escalated` with `rounds:` and the unresolved findings. Never
self-approve an override; `failure_count` is untouched throughout.

**[0h] Collapsing rounds — evidence type, not confidence.** A well-diagnosed bug should not pay
the full toll, but "I already know the root cause" is self-certifying and must never be the
gate. Type the evidence instead:

- **Observed runtime evidence** — a device/console log, an instrumentation dispatch, or a
  failing test that pins the branch taken *and* the values it was taken on. Either the artifact
  exists and is cited in the task spec, or it does not.
- **Reasoning from source** — however convincing, and regardless of how confident the author is.
  This never qualifies. It is what cost four sessions on one defect (RULES.md lesson 4).

With observed evidence in hand, the spec **skips re-deriving the root cause**: state it in one
paragraph, cite the artifact, and move to the change. Do not commission a diagnosis dispatch to
confirm what the log already proves.

**What never collapses:** the pre-build critique's placement and blast-radius pass. It answers a
different question than diagnosis — *given the right root cause, is this the right edit, and what
working behavior does it endanger?* Field evidence (gamedaytastic T073, a one-line fix on a
shared audio path): round 1 caught that the plan's acceptance criteria required no regression
test and that Apple Music's pause-time snapshot was at risk; round 2 caught that the guard as
specified would land in the shared writer `updateProgress(seconds:)` and break that snapshot plus
trim-relative `seek(to:)`, and that an existing test would go red. The root cause was never in
doubt in either round. A one-line diff is not a small change when the line sits in shared state.

**Corollary — diff size is not a process input.** It is unknowable when the spec is written and
uncorrelated with blast radius. Route on `risk` and `security`, as the gates already do.

The round cap (§ Round caps) is what makes the critique gate safe to treat as a hard
precondition for dispatch (including under parallel fan-out, where an unbounded critic stalls a
task indefinitely instead of blocking it).

---

## Policy — shift-left review (risk / security; decoupled from the tier, issue #50)

Diff review reacts: it runs *after* the builder has already burned budget, and it can only
find the gotcha once it is in the diff. The **pre-build critique** is the mirror rung — it
reads the **plan** for blast radius, lost behavior, and underspecification **before** dispatch,
which is the cheapest place to fix a design-level gotcha. It exists to catch the "just talk to
the Partner and let it go" failure: a technically-correct diff that passes verify and still
does the wrong thing or breaks something adjacent.

**Applies to** any build task with **`risk: true` or `security: true`** — whatever its origin
(a Tech Lead task spec, an Architect Stage-2 task, or a change the Partner talked itself into
conversationally). The spec author sets `risk: true` when any of the **project's risk
triggers** applies (`PROJECT.md § Risk triggers`; generic defaults: shared state or
invariants, a persisted format / contract / API, concurrency or timing, an open design
decision). `risk: false` tasks skip it **whatever their verify tier**. Every target-code
change flows through `dispatch.sh` except one the Partner authors inline, and that is allowed
only for a change that would be `risk: false` and not `security`
(`.claude/rules/pm-scope.md` § Inline authoring gate), so wiring the rung to the dispatch
boundary still catches the conversational path for free — see
§ Procedure above.

**Why not the tier any more.** Critique used to run on every R1/R2 task. With R2 defined as
"UI / user-visible data path", nearly every task in an app was R2, so a layout tweak that
needed a device check dragged a critic in with it. The gamedaytastic tier trial (issue #50):
T228 ran as R0 plus a device check with 0 escapes; on T144 the diff reviewer caught every
defect that mattered and critique caught none. Evidence and design risk are different axes.

**Legacy tasks** (no `risk:` field — every task written before #50) keep the old rule:
critique when `verify_tier` is R1/R2 or `security: true`. Upgrading the framework therefore
never silently drops a critique a task was planned under; set `risk: false` explicitly to
opt a legacy task out.

**Enforced, not advised (issue #18).** `dispatch.sh` refuses (exit 31) a build dispatch for a
PLAN.md task that needs critique until `logs/verdicts.jsonl` holds a `proceed` or `override`
adjudication newer than the task's latest critic verdict. Critic runs record their verdict
there themselves (a structured `CRITIC_RESULT` block, never parsed from prose); the Partner
records its decision with `scripts/review_gate.py adjudicate --model <its model>`.

The adjudication is bound to what it decided on (issue #57). It records the SHA-256 of the
task spec (`prompts/task-T0XX.md`, or `--spec <path>`), and the build gate refuses once that
file has changed or disappeared: re-critique the changed spec, or re-adjudicate it. It
records the adjudicating model, and for a `security: true` task the build gate accepts only an
Opus-class `proceed` (`VERIFY.md` § Security-sensitive tasks) or the operator's `override`. A critic
never runs as a build turn (`--role critic` without `--read-only` is exit 2), and only one
critic run per task is in flight at a time, so concurrent runs cannot share a round.

**Defect fixes carry their evidence (issue #46).** A Tech Lead defect-fix spec names
**Symptom**, **Mechanism** and **Evidence**, and the Evidence is an observed artifact cited by
path, never reasoning from source (`RULES.md` § Operating lessons, lesson 4). With only
reasoning, the Tech Lead specs an instrumentation task instead of the fix. The critic returns
`[BLOCKING-PLAN]` for a defect fix whose Evidence is missing, reasoning-only, or shows only the
symptom, so the existing gate holds it. The check rides on the critique, so it covers
`risk`/`security` tasks only; a `risk: false` defect fix carries the fields but nothing
checks them.

Cost structure — identical cheap-first / Opus-adjudicates split as diff review:

1. **The critique runs on a cheap read-only tier.** Dispatch `dispatch.sh --read-only --role
   critic` with `prompts/critic.md` rendered for the task. The critic returns a verdict +
   findings + a machine-readable result block, and changes nothing.
2. **The Partner adjudicates only.** It reads the findings against SPEC and decides
   dispatch / rework / escalate — it does not perform the plan critique itself at Opus rates.

### Critic family diversity (hard rule)

**The critic must be a different model family than whoever authored the plan** — the Tech Lead
(Sonnet) or the Partner (Opus). Same-family critique reproduces the author's blind spots, the
same failure the Reviewer's diversity rule guards against. Route the critique to the **codex**
backend (gpt-5.6-terra, `standard`) or **opencode** `standard` — never an Anthropic critic of an
Anthropic-authored plan. (This is the genuinely good use of the flat-rate codex lane in a review
role.)

Lane selection follows `critic_backends` in `PROJECT.md` frontmatter (default
`[codex, opencode]`), with the same precedence as the Reviewer: diversity is the hard gate,
config only orders the legal choices.

### Security floor

For `security: true` the critique runs at a **capable rung**, not the cheap tier: a non-Anthropic
reviewer at or above Sonnet capability (opencode `heavy`, glm-5.2) or a family-diverse Sonnet
subagent. **Fable is never used** (policy-restricted from security work — MODELS.md § Orchestrator).

### Adjudication

The Partner reads the critic's output:

- **BLOCKING findings must be resolved before dispatch** — fold them into the spec / re-plan via
  the Tech Lead and re-run the critic, or record an explicit **user override**
  (`review_gate.py adjudicate --outcome override --reason ...`, plus `critic_override` in
  TASK_LOG with the finding and the reason). `adjudicate --outcome proceed` is refused while
  the latest verdict carries a `[BLOCKING-PLAN]` finding. No silent proceed.
- **ADVISORY findings** are logged (`critic_returned`); fold in at the Partner's discretion.
- **`RECOMMENDED_VERIFY_TIER`**, if higher than the task's stated `verify_tier`, **raises it**
  (bias up) before dispatch.

**A risk/security task dispatched to a builder with an unresolved BLOCKING finding is a gate
violation**, exactly as a diff merged without the diff-review rung is — and `dispatch.sh` now
refuses it.

### What counts as a round (issue #50)

Neither rung converges on its own: T211 ran **5** critique rounds and **10** reviewer fixup
rounds. Both are capped per task, counted from the verdict ledger (never from prose):

| Rung | Counts as a round | Default cap | Project key |
|---|---|---|---|
| Pre-build critique | every recorded critic verdict except `ERROR` (could not read the plan) | 2 | `critic_round_cap` |
| Reviewer fixup | every recorded review that did not approve (`REJECT`, any blocker, or `MALFORMED`) | 3 | `reviewer_fixup_round_cap` |

`dispatch.sh --role critic` refuses round cap+1; `--role reviewer` and the fixup build refuse
once non-approving reviews exceed the cap (the review of the last allowed fixup still runs).
A per-task round lock (`logs/locks/`, issue #57) is held from the cap check to the verdict
record, so a second concurrent critic/reviewer run on the same task is refused rather than
sharing a round; the lock dies with the dispatch, so there is nothing stale to clear.
All refusals are exit 31 — a policy stop, never a `failure_count` event. The Partner then
escalates to the operator with a Gate-2-style choice (§ Round caps above): **redesign** (re-spec, usually as a new task), **override** (a logged
`review_gate.py override-cap --reason ...` or `adjudicate --outcome override`), or **abort**.
