<!-- Shared mechanics for both providers; ORCHESTRATOR.md defines harness adaptation. -->

Managed projects: pass `--role reviewer|critic --author-model <actual-model>` for gate
reviews, and `--security` when applicable. Every `--role critic|reviewer` run needs its task
(`--task T0XX`, or a `critic-T0XX.md` / `review-T0XX.md` prompt name) — round caps and the
critique gate are counted per task (§ Round caps) — and `--read-only` (exit 2 without it,
managed or not; issue #57). A build with no task id is not gated at all; in a managed project
dispatch.sh prints a `WARNING ... NO review gate applies` line — pass `--task T0XX` if the
run belongs to a PLAN task. Exit 31 stops for ownership/policy/reconciliation
without changing failure_count. The lease's session routing profile overrides normal
backend preferences for this session only. All durable changes use the state commands.

# Dispatch

## Task Dispatch Loop

```
loop:
  read PLAN.md
  ready = tasks where status == pending AND all depends_on tasks have status == done
  if no ready tasks:
    if all tasks done → project complete (report to user, stop)
    else → blocked state (investigate and report to user)
    break
  for each task in ready (parallel only if same stage and no inter-dependencies):
    if task.risk or task.security → run Pre-Build Critique first (below)
       (legacy task with no risk: field → the old rule: verify_tier in {R1,R2} or security)
    dispatch task
    on return → apply result (see state.md)
  re-evaluate ready tasks
```

---

## Designer

Invoke at Stage 1, and again mid-project for any new UI work (new screen, new component, visual design decisions). Skip for bug fixes and non-UI changes.

Read `framework/prompts/designer.md`. Substitute:
- `{{SPEC_CONTENT}}` → full body of `SPEC.md`

For mid-project invocations, also prepend a brief description of the specific UI addition so the Designer scopes to the new work only.

On Claude, spawn the native Designer and stage its result before promoting it with
`orchestrator-state.py write`. On Codex, use `scripts/dispatch-role.py --role designer
--output prompts/design-spec.md`. For a mid-project addition, stage the combined document
and replace it through the same guarded write command.

After return, append `agent_returned` + `task_completed` through the guarded TASK_LOG
append and update the task through `plan-update.py`.

---

## Architect

Read `framework/prompts/architect.md`. Substitute:
- `{{SPEC_CONTENT}}` → full body of `SPEC.md`
- `{{DESIGN_SPEC_CONTENT}}` → full contents of `prompts/design-spec.md`
- `{{TARGET_PROJECT_PATH}}` → absolute path to the target project
- `{{PROJECT_POLICY}}` → output of `python3 framework/scripts/project_policy.py --pm-dir . render`

Register each Stage-3 task's `verify_tier` and `risk` from the `Verify tier:` / `Risk:` line
at the top of its build-spec section (issue #50), and its `observation` (+ `observation_cmd`
for `test`) from the `Observation:` line (issue #35, § Merge gate).

On Claude, spawn the native Architect and stage its return. On Codex, use
`scripts/dispatch-role.py --role architect --output prompts/build-spec.md`. Parse the
`ARCHITECT_RESULT_START` metadata, resolve its selected tier/model through MODELS.md and
the session routing profile, promote the build spec through the guarded state command,
and update PLAN/TASK_LOG transactionally. Missing delimiters, malformed metadata, or an
empty artifact are role failures.

---

## Tech Lead

Invoke when new work is identified not already specced in `prompts/build-spec.md`: user-reported bugs, new requirements, Gate 2 fix-before-retry, follow-on work revealed by a completed task.

**Routing rule — always apply:**
- New screen, new UI component, or any feature with visual design decisions → **Designer first, then Tech Lead**
- Bug fix or non-UI change → **Tech Lead directly**

Do not create a PLAN.md task without first running Tech Lead (unless trivially covered by existing spec, or an inline change under `pm-scope.md` § Inline authoring gate). Do not run Tech Lead on UI work without a Designer pass first.

Read `framework/prompts/tech-lead.md`. Substitute:
- `{{ISSUE_DESCRIPTION}}` → bug/requirement as described by the user (or PM's failure analysis)
- `{{BUILD_SPEC_CONTENT}}` → full contents of `prompts/build-spec.md`
- `{{PLAN_SUMMARY}}` → one line per task: id, title, status, notes
- `{{TARGET_PROJECT_PATH}}` → absolute path to `../<project-name>/`
- `{{ERROR_OUTPUT}}` → full stderr/stdout from a failed task, or "none"
- `{{PROJECT_POLICY}}` → output of `python3 framework/scripts/project_policy.py --pm-dir . render`
  (the project's verify-tier meanings, risk triggers and round caps; `dispatch.sh` fills a
  placeholder left unrendered, a native Claude subagent does not)
- `{{SPEC_OUTPUT_PATH}}` → **absolute** path the agent must write the spec to:
  `<pm-dir>/prompts/task-T0XX.md` (use the next free id; rename after PLAN.md registration
  if it changed)

**[0g] The Tech Lead writes the spec file itself — the orchestrator never holds the body.**
Previously the agent returned the whole spec and the orchestrator re-emitted it through a
`Write`, so every spec crossed the most expensive context in the system twice (~50k tokens
in one observed session for four specs), rendered in the operator's terminal as an apparent
uncommitted Swift diff, and passed through a hand-transcription step that silently
HTML-escaped Swift generics and closure types.

After the agent returns:
1. Verify `{{SPEC_OUTPUT_PATH}}` exists and is non-empty. If not, that is a failed dispatch —
   do **not** accept an inline spec as a substitute.
2. Parse only the returned YAML block to register the task in PLAN.md.
3. Never read the spec body into context. The critic and the builder both read it from disk.

**This is now mechanical for both providers.** The managed `PreToolUse` adapter invokes
`framework/scripts/spec-body-guard.py` and **blocks** a whole-file read or `cat` of
`prompts/task-T*.md` /
`prompts/critic-T*.md` (issue #39): stated as prose alone, this rule was the single largest
line item in partner burn.

Still allowed, because steps 1–2 need them: `test -s` / `wc -c` existence checks, `grep`,
`awk`, `sed -n` YAML extraction, and `head`/`tail`/`Read limit` up to 60 lines. Deliberate
exceptions: `SPEC_BODY_GUARD_OFF=1`, justified in the TASK_LOG entry — same convention as
`DISPATCH_ALLOW_NO_VERIFY=1`.

Projects onboarded before the additive installer shipped may not have it (issue #16): rerun
`install-orchestrators.py`, then use `orchestrator-doctor.py` to verify both
`.claude/settings.json` and `.codex/hooks.json`. In Codex, review/trust the installed project
hooks with `/hooks`; an untrusted native hook cannot enforce the guard.

On Claude, spawn the native Tech Lead with its spec output directed to a staging artifact;
the lease owner promotes it with `orchestrator-state.py write`. On Codex, use
`scripts/dispatch-role.py --role tech-lead --output prompts/task-T0XX.md`; leave
`{{SPEC_OUTPUT_PATH}}` for the wrapper to replace with an isolated staging path. In both
cases the spec body stays on disk and only metadata enters the partner context.

After return, parse the YAML between `TECH_LEAD_RESULT_START` and
`TECH_LEAD_RESULT_END`, then create the task through `plan-update.py`:
   - `task_title` → `title`
   - `branch_name`, `issue_refs` → store in `notes`
   - `depends_on` → `depends_on`
   - `suggested_tier` → look up `model` and `fallback` columns in `framework/MODELS.md` for that tier; write to `model` and `fallback_model`
   - `security` → write to `security` on the task (default `false` if absent). A `security: true` task forces the review rung up at merge time (Sonnet-minimum first pass, mandatory Opus adjudication — see `framework/VERIFY.md`).
   - `verify_tier` → `verify_tier` (what evidence proves the task), `risk` → `risk` (whether
     its plan is critiqued; issue #50). Always write `risk` explicitly: a task without it is
     treated as a legacy task and critiqued at R1/R2 whatever its real risk.
   - `observation` → `observation` (`test | runtime | none`), `observation_cmd` →
     `observation_cmd` (quoted; `test` only). The merge gate keys on them (§ Merge gate). A
     task with no `observation:` field is treated as a pre-#35 legacy task; `dispatch-role.py`
     refuses Tech Lead metadata without it.
   - Assign next available task id
   - Set `status: pending`, `agent: opencode`, `failure_count: 0`

The PLAN transaction appends `tech_lead_returned` + `task_created` to TASK_LOG. The new
task then enters the normal dispatch loop.

Missing delimiter or malformed YAML → treat as parse failure.

---

## Pre-Build Critique

Run it **before dispatching any build task with `risk: true` or `security: true`**, and for a
**legacy** task (no `risk:` field) at verify tier R1/R2. `dispatch.sh` refuses the build (exit
31) until the critique is adjudicated. Nobody but the operator may override a `[BLOCKING-PLAN]`.

**The procedure is `framework/playbooks/critique.md`.** Read it whole when the step starts: it
covers rendering, dispatch, family diversity, adjudication and round caps. The PreToolUse hook
refuses `dispatch.sh --role critic` and `review_gate.py adjudicate`/`override-cap` until it has
been read in this session, and asks again after a compaction. Without the hooks, read it anyway.

## Round caps

Critique rounds (default 2) and reviewer fixup rounds (default 3) are capped per task;
`dispatch.sh` refuses the next one (exit 31). On a refusal **stop and read
`framework/playbooks/critique.md` § Round caps**: the operator chooses redesign, override or
abort. Never self-approve an override, and leave `failure_count` alone.

---

## OpenCode

Do not spawn an Agent. Execute via the dispatch wrapper.

**`framework/dispatch.sh` is read-only. Never modify it. Report issues to the user.**

OpenCode always receives a task-scoped file at `prompts/task-T0XX.md`:

- **Tech Lead tasks:** the Tech Lead wrote `prompts/task-T0XX.md` itself (§ Tech Lead [0g]). Pass it straight to dispatch.
- **Architect-generated tasks (Stage 3):** Extract the task section from `prompts/build-spec.md` with awk:

```bash
TASK_ID="<tasks[n].id>"
TASK_PROMPT="prompts/task-${TASK_ID}.md"

awk -v id="${TASK_ID}" '
BEGIN { mode = "preamble" }
/^## OpenCode Execution Notes/ { mode = "notes"; print; next }
/^## T[0-9]/ {
  if (mode == "preamble") { mode = "skip"; next }
  if (mode == "task") { exit }
  if ($0 ~ ("^## " id "( |$)")) { mode = "task"; print; next }
  mode = "skip"; next
}
mode == "preamble" || mode == "notes" || mode == "task" { print }
' prompts/build-spec.md > "${TASK_PROMPT}"
```

Look up `tasks[n].model` and `tasks[n].fallback_model` in PLAN.md, resolved from the task's
current `tier` **and current `backend`** (see Backend & Tier Escalation below). The backend
is the first entry of `builder_backends` in `PROJECT.md` (default `codex`) unless the task
has already cross-backend-escalated; resolve the tier→model mapping from that backend's
column in `framework/MODELS.md` (codex slugs may carry `@<effort>`; codex/claude backends
have no fallback model — pass `""`). Read the `Verify command` from `PROJECT.md` — the
sim-independent command that proves a task didn't break the project (e.g. the Hometastic
generic/iOS build). If `PROJECT.md` has no `Verify command`, pass an empty verifier and the
loop degrades to the legacy single-run behavior.

Dispatch:

```bash
bash framework/dispatch.sh --worktree "<branch>" <tasks[n].model> ../<project-name>/ "${TASK_PROMPT}" "<tasks[n].fallback_model>" "<verify-cmd>" 3 "<tasks[n].tier>" 2>&1
```

**Issue this through the Bash tool with `run_in_background: true`. Never `&`, `nohup`, or
`disown`.** Both forms are "a background process" in the plain-English sense, and they behave
nothing alike:

| Form | What happens when the dispatch finishes |
|---|---|
| Bash tool, `run_in_background: true` | The harness tracks the process and **re-invokes the session on exit**. The dispatch loop continues on its own. |
| Shell `&` / `nohup` / `disown` | The process is **detached and untracked**. Nothing ever wakes the session. The orchestrator parks until the operator types. |

The failure is silent and self-reinforcing: a parked orchestrator and a legitimately gated one
look identical to the operator, whose only recourse either way is to ask "is it done?". Field
symptom (gamedaytastic, 2026-08-19): the orchestrator dispatched a build and sat idle until
prompted, for a task with no gate in front of it. `CLAUDE.md` had named the goal
("background the long pole") since 2026-07-02 without ever naming the mechanism, and
`economy.md` forbids polling — so a detached dispatch left no legal way to make progress.

Corollary: if you find yourself wanting to poll for a dispatch's completion, that is the
signal the dispatch was backgrounded wrong. Fix the dispatch; do not add a monitor loop
(`.claude/rules/economy.md`).

- `--worktree <branch>`: **always pass it for build tasks.** dispatch.sh **refuses (exit 2)**
  any build (non `--read-only`) dispatch without it, managed or not (issue #15);
  `DISPATCH_ALLOW_NO_WORKTREE=1` exists for deliberate exceptions and must be justified in
  the TASK_LOG entry, same convention as `DISPATCH_ALLOW_NO_VERIFY=1`. (Managed/leased
  projects additionally stop with exit 31 before any reservation.) The builder runs in an isolated
  git worktree (`../<project-name>-worktrees/<branch-dirname>/`, e.g. `task-T0XX/` for
  branch `task/T0XX`) on `<branch>`, never in the live checkout — the human's uncommitted
  work is untouchable and parallel dispatches can't collide. The path is keyed on the
  branch, not the prompt filename (issue #45): two dispatches of one prompt on different
  branches get separate worktrees, and a path already holding another branch is refused
  (exit 2). `<branch>` is the task's `branch_name` from its notes (Tech Lead tasks), or
  `task/<task-id>` if the task has none. dispatch.sh creates the branch from current HEAD if
  it doesn't exist, reuses the worktree on a re-dispatch (tier escalation) — including when
  the branch is already checked out under a *different* prompt name, so fixup dispatches onto
  an open PR branch reuse the existing worktree instead of failing — and prints the
  path to stderr as `[dispatch] worktree: <path>`. Worktree builders run with gh
  unauthenticated and the worktree's `remote.origin.pushurl` poisoned (per-worktree config),
  so they cannot push or open PRs — that stays the PM's job. Push the branch from the **live
  checkout** (`git -C ../<project-name>/ push origin <branch>`) before `gh pr create`, or
  first `git -C <worktree> config --worktree --unset remote.origin.pushurl`. Also: a builder
  that exits non-zero after self-committing completed work (new commits, clean tree) is
  salvaged — dispatch.sh skips the fallback and sends the committed state to the verifier.
  All other post-dispatch steps (staged-change check, commit) run **in that worktree path**,
  not the live checkout; after the merge gate passes and the task is closed (§ Merge gate),
  remove it: `git -C ../<project-name>/ worktree remove <path>`. Read-only
  review/diagnosis dispatches may target either the worktree (to review its diff) or the
  live checkout, and don't need `--worktree` themselves.

- 4th arg `fallback_model`: if empty, pass `""` so the verifier stays positionally correct.
- 5th arg `verify-cmd`: the single-line verify command from `PROJECT.md` § Verify command.
  dispatch.sh runs it in the target dir after the builder writes files and, on failure, feeds
  the verifier output back into the same builder session and retries — entirely in bash,
  costing no PM tokens.
  **Mandatory. Read it from `PROJECT.md` every dispatch; never omit it, never pass `""`.**
  dispatch.sh refuses a build dispatch without it (exit 2). Without a verifier the
  self-correct loop and the exit-20 escalation ladder never run, and "did it work?" moves
  into this session at peak cost. `DISPATCH_ALLOW_NO_VERIFY=1` exists for
  deliberate exceptions and must be justified in the TASK_LOG entry.
- 6th arg: max verify attempts (default 3).
- 7th arg `tier`: the task's current tier (`fast`/`standard`/`heavy`). **It selects the
  model.** dispatch.sh resolves tier→model from `MODELS.md` for the given backend and
  **refuses (exit 2)** when the passed model contradicts the passed tier; a missing tier on a
  build dispatch is also refused (`DISPATCH_ALLOW_NO_TIER=1` overrides). Within-rung effort
  bumps still match — `heavy` accepts `sol@low`/`@medium`/`@high` — and on the claude backend
  the alias and the pinned slug are one lane (`sonnet` ≡ `claude-sonnet-*`).

  Enforced since issue #41; without it the escalation ladder never fires and
  `cost-report.sh` cannot attribute cost by tier. Also recorded in `logs/cost.jsonl`. Also
  append a `cost_event` to TASK_LOG before dispatching (see `state.md` → Cost telemetry).

- **codex + iOS/Xcode tasks** (`CODEX_EXTRA_WRITABLE_ROOTS`): on the codex backend the
  builder's in-sandbox `xcodebuild` is denied SwiftPM-cache and DerivedData writes, so it
  can't iterate against build errors. For an iOS build task, export
  `CODEX_EXTRA_WRITABLE_ROOTS` (colon-separated absolute paths — the SwiftPM cache dir e.g.
  `$HOME/Library/Caches/org.swift.swiftpm` and the DerivedData root) on the dispatch command;
  dispatch.sh adds them to codex's least-privilege `writable_roots`. Name the specific cache
  dirs, not `$HOME/Library`. Caveat: CoreSimulatorService is a Mach service and can't be
  granted under workspace-write, so simulator-dependent tests still won't run in-sandbox — the
  out-of-sandbox verify (5th arg) stays the correctness gate for those.

Capture exit code and full stdout/stderr. dispatch.sh writes the complete opencode + verifier
log to a per-run file under `logs/` and prints its path to stderr; on any non-zero exit it
echoes the last 40 lines so a failure is never silent.

**Branch on dispatch.sh exit code:**

| Exit | Meaning | PM action |
|------|---------|-----------|
| `0` | Ran and (if a verifier was set) it passed — the verify-cmd's scope only, not the task's acceptance | Proceed to the staged-change check, then PR Opening; merge only through § Merge gate |
| `20` | Code runs but the verifier never passed within the attempt budget | **Tier escalation** (below) — not a `failure_count` event |
| `22` | The verifier passed (or none was set), but the builder's report ends `ACCEPTANCE: UNMET — <why>` (issues #21, #58; printed on stderr, `acceptance: unmet` in `cost.jsonl`) | **Not green, not a failure** — no `failure_count`, no tier escalation. Read the reason and log `acceptance_unmet` with a `route`: **`merge_gate`** when the unmet item is an observation only the orchestrator can make (a simulator test run, a red-first proof) — continue as for exit 0, and the merge gate's `fail-on-base` / `observe` is where it gets made; **`fixup`** when the work itself is incomplete — re-dispatch a fixup prompt naming the unmet criterion on the same worktree and tier; **`respec`** when the spec is contradictory or unachievable — Tech Lead |
| `30` | Backend unavailable (CLI missing, bad slug, burn gate closed, or the backend refused the run for quota/rate-limit/auth) | **Backend skip** — re-dispatch same tier on the next backend in `builder_backends`; log `backend_skipped`; not a `failure_count` event |
| `31` | Ownership/routing stop, or a review gate refused the run (critique not adjudicated, spec changed since adjudication, security proceed not by Opus, round cap reached, another run on the task in flight) | Resolve per § Pre-Build Critique / § Round caps; not a `failure_count` event |
| other non-0 | builder infra/model failure (even via fallback) | Task failure — see `state.md` (`failure_count +1`) |

**Availability is live state, never handoff state (issue #51).** Always start at the first
entry of `builder_backends` (or the task's current backend) and let exit 30 move you on. Do
not skip a backend because a handoff, a TASK_LOG note or an earlier session said its quota was
exhausted — quotas reset, and the refused dispatch costs nothing. `dispatch.sh` classifies a
refusal from the backend's own diagnostics (codex `error`/`turn.failed` events, claude
`is_error` results, error-level stderr), never from the builder's report, and does not burn
the same-backend fallback or a stall retry on it.

**Exit 0 (and exit 22 routed `merge_gate`) — staged-change check before opening PR** (run in
the worktree path dispatch.sh printed, not the live checkout):

```bash
git -C <worktree-path> diff --cached --quiet
git -C <worktree-path> status --short
```

- Staged uncommitted changes → spawn a `haiku` subagent to commit with an appropriate message (mechanical — no reasoning needed), then proceed to PR Opening
- Clean working tree with commits → proceed to PR Opening
- Nothing committed at all (no new commits vs. branch base) → treat as task failure, do not open PR

---

## Backend & Tier Escalation (two axes)

The cost lever: start on the primary flat-rate backend at the cheapest reasonable tier and
climb only when the verifier proves the model couldn't do the job. **Flat-rate capacity is
exhausted before metered tokens** — that is why `builder_backends` defaults to
`codex → claude → opencode` (see `framework/MODELS.md` → Builder Backends).

**Axis 1 — tier, within the current backend.** Ladder: `fast` → `standard` → `heavy`.

- A task's **starting tier** is the Tech Lead / Architect `suggested_tier`; bias toward
  `fast` — escalation is the safety net.
- On dispatch.sh **exit 20** below `heavy`: bump `tier`, re-resolve `model` (+`fallback_model`,
  opencode only) from the current backend's column in `framework/MODELS.md`, append
  `tier_escalated` (from→to tier, verifier tail), re-dispatch. No `failure_count` change.
- On codex, tier rungs are model-size steps (luna → terra → sol@low); exit 20 at `heavy`
  gets one effort bump (sol@low → sol@medium), then one **burn-gated** bump
  (sol@medium → sol@high) before the backend counts as exhausted. The @high bump fires only
  if the current ISO-week burn proxy in `logs/cost.jsonl` is **below**
  `codex_weekly_burn_threshold` — read from `PROJECT.md` frontmatter, falling back to the
  framework default if the key is absent (`framework/MODELS.md` § Codex tier column); at/above it,
  skip @high and `backend_escalated` to the claude backend immediately. Log the skip reason
  in the escalation event. **The burn gate is enforced in dispatch.sh, not by discipline (issue #41).** It computes
  the current ISO-week codex proxy from `logs/cost.jsonl` itself, reads
  `codex_weekly_burn_threshold` from `PROJECT.md`, **exits 30** when the week is at/above the
  line (treat as `backend_escalated`), and stamps the figure into the run's own `cost.jsonl`
  row as `burn_proxy`. It also **refuses a first-attempt `@high`** — `@high` is the terminal
  rung, reachable only after a prior exit-20 on the same prompt
  (`DISPATCH_ALLOW_UNLADDERED_HIGH=1` overrides) — and refuses `@high` on any `--read-only`
  dispatch, since diagnosis is cheap-tier work. Still log `burn_proxy` in the `cost_event`
  for role attribution; the enforcement no longer depends on it. Efforts above high are never
  auto-dispatched (weekly-cliff guard — Gate 2 only).

**Axis 2 — backend, when the current backend's ladder is exhausted or unavailable.**

- Exit 20 at `heavy` (post effort-bumps on codex — sol@medium, then burn-gated sol@high):
  move to the **next backend** in `builder_backends`, re-enter at `standard`, append
  `backend_escalated` (from→to backend, verifier tail). No `failure_count` change.
- Exit **30** (backend unavailable — CLI missing, auth failure, quota exhausted): skip to
  the next backend at the **same tier**, append `backend_skipped`. No `failure_count` change.
  The skip lasts for that dispatch only: the next task starts again at the first backend.
- All backends exhausted: increment `failure_count`, write the verifier output to `error`,
  and follow `state.md` Failure Handling → Gate 2: the Tech Lead (subscription Sonnet,
  escalating to subscription Opus for genuinely architectural cases) re-specs or fixes the
  task on the Agent tool, then it re-enters at the first backend, tier `fast`. Anthropic
  API billing never enters the picture: the claude *backend* runs on subscription auth
  (dispatch.sh strips `ANTHROPIC_API_KEY`), and API Opus is never a rung.

Cap: one pass up each axis per task. Re-dispatch at the same tier+backend is not retried
automatically except via the normal `failure_count` path.

---

## PR Opening

After successful OpenCode exit, **you (the PM) run `gh pr create`**. OpenCode does not open PRs.

Read `issue_repo` from `PROJECT.md` — the GitHub repo (`org/repo`) for all PRs and issues.

```bash
gh pr create \
  --repo <issue_repo> \
  --title "<task title>" \
  --body "$(cat <<'EOF'
## Summary
<1-3 bullet points from task notes and build spec>

Closes #<issue number from task notes>

## Test plan
<bulleted checklist from build spec acceptance criteria>
EOF
)" \
  --base develop
```

- PR title from `tasks[n].title` in PLAN.md
- Issue number from `tasks[n].notes`
- Summary and test plan from the relevant section of `prompts/build-spec.md`

After PR created: append `pr_opened` (with PR URL) to TASK_LOG. The task **stays
`in_progress`** and its worktree stays in place: review, verification and the merge all run
against that worktree (§ Merge gate), and the task closes only after the merge gate passes.

If `gh pr create` fails: record the error on the task (`error`, through `plan-update.py`; the
status stays `in_progress`), append `pr_failed` with the error, and retry once the cause is
fixed. Other ready tasks keep dispatching; this task's dependents wait. `plan-update.py` refuses
to mark it `done` (issue #58): a `done` task with no PR and no merge looks shipped to every
later session. If the operator decides the task is finished without a PR, that is an
exemption: `merge_gate.py exempt-close --task T0XX --kind operator --reason "..."`.

---

## Merge gate

Nothing merges until `scripts/merge_gate.py` passes **on the commit being merged**
(`VERIFY.md` § Merge gate, issue #35). Every piece of evidence is pinned to a SHA; a commit
pushed after it (a fixup, a "test hygiene" commit, a rebase) voids all of it. Run from the PM
dir against the task's worktree, with its branch checked out and committed:

```bash
G="python3 framework/scripts/merge_gate.py --pm-dir ."
WT=<task worktree>; BASE=origin/<base>                      # e.g. origin/develop; the gate fetches it
$G verify       --task T0XX --dir "$WT"                     # PROJECT.md § Test command; --label/--cmd per extra rung
$G fail-on-base --task T0XX --dir "$WT" --base "$BASE"      # observation: test
$G observe      --task T0XX --dir "$WT" --evidence <artifact> --summary "<run, state, before vs after>"   # observation: runtime
$G adjudicate   --task T0XX --dir "$WT" --model <your model> # after the approving review; REQUIRED (Opus) for security: true
$G merge        --task T0XX --dir "$WT" --base "$BASE" --pr <n> --repo <issue_repo> -- --squash
```

- **The base (issue #58).** `fail-on-base`, `check` and `merge` fetch a remote-tracking
  `--base` themselves and refuse (exit 31) when the fetch fails (`--no-fetch` to accept the
  last fetch, recorded as a warning), and refuse a local `--base` that is behind its upstream.
  Pass `origin/<base>`.
- **Security (issue #58).** A `security: true` task needs a `merge_gate.py adjudicate` row at
  the merged commit by an Opus-class `--model` (the `security` check). A Codex partner
  records the exceptional Opus adjudication (`ORCHESTRATOR.md`) with that run's model; without
  Opus the task stays blocked, or the operator overrides `--check security`. Log
  `merge_adjudicated`.
- **Review the worktree**, not the live checkout: `dispatch.sh --role reviewer` records the
  commit it read (`head_sha`, `tree_clean`), and the gate accepts only an approving review of
  the exact commit being merged from a clean tree. A Sonnet-subagent review is recorded with
  `review_gate.py record --role reviewer --task T0XX --output <reply> --head-sha <sha> --tree-clean true`.
  An inline task (`agent: pm`, `pm-scope.md` § Inline authoring gate) is reviewed with
  `--author-model <orchestrator model>`: the orchestrator is its author.
- `merge` runs `check`, then `gh pr merge --match-head-commit <sha>`, so GitHub itself refuses
  if the PR head moved after the check. Use `check` alone when something else merges.
- **A refusal is exit 31** — a policy stop, never a `failure_count` event. Re-run the evidence
  on the new commit, re-dispatch a fixup, or take it to the operator. The operator's decision
  to merge anyway is `merge_gate.py override --task T0XX --dir "$WT" --check <name> --reason "..."`
  (lease owner; one check, this commit only) plus `merge_gate_override` in TASK_LOG.
- Append `merge_gate` to TASK_LOG with the merged `sha`, each check's status and, for a runtime
  task, the observation (`observation_recorded` when you record it). The task's closing event
  cites that SHA.
- **Then close the task** (issue #58): mark it `done` through `plan-update.py` and remove its
  worktree (`git -C ../<project-name>/ worktree remove <path>`; `--force` only once nothing in
  it is needed). `plan-update.py` refuses (exit 31) to mark a task with an `observation:`
  field `done` unless its latest `check` passed or its `merge` succeeded. The only other close
  is the operator's recorded exemption, written before the PLAN transaction:
  `$G exempt-close --task T0XX --kind gate2-skip|state-correction|operator --reason "..."`
  plus `close_exempted` in TASK_LOG — a Gate-2 *skip* (`state.md` § Failure Handling), a
  shipped-but-unrecorded task with no merge-gate row (`state.md` § Recovery Protocol, the
  reason carries the evidence), or an operator's "finished without a merge". Designer,
  architect and user tasks and legacy tasks (no `observation:` field) are not gated.
- **Legacy tasks** (no `observation:` field) skip the observation check with a warning; the
  pin, review-at-SHA and production-diff checks still apply. A review recorded before this
  change carries no `head_sha` — re-review, or override `review` with the reason.
