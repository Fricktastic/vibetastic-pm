# Upgrading an existing project

For a `<project>-pm/` directory set up before PRs #52, #53, #55, #56 and #59 (issues #15,
#18, #35, #45, #50, #51), the issue #57 review-gate follow-ups (step 10) and the issue #58
merge-gate follow-ups (step 11). Those changes turned the critique gate, the round caps, the
worktree rule and the merge gate from prose into refusals, so an unmigrated project will hit
exit 2 / exit 31 stops it did not see before. Work through the steps in order, at a quiet
point with no build dispatch running.

Everything below edits project-owned files. `framework/` stays a read-only subtree. PLAN
changes go through `plan-update.py` and HANDOFF/TASK_LOG changes through
`orchestrator-state.py` (`ORCHESTRATOR.md` § Durable state mutations), from the lease owner.

## 1. Pull the framework and reinstall the adapters

```sh
git add PLAN.md TASK_LOG.md SPEC.md prompts/
git diff --staged --quiet || git commit -m "Checkpoint project state before framework update"
git subtree pull --prefix framework framework main --squash
python3 framework/scripts/install-orchestrators.py --pm-dir . --framework-dir framework
python3 framework/scripts/orchestrator-doctor.py --pm-dir . --framework-dir framework
```

- [ ] `install-orchestrators.py` is idempotent and additive. It adds the `SessionStart` hook
      (`scripts/handoff-volatile-hook.py`) to `.claude/settings.json` and `.codex/hooks.json`.
- [ ] The doctor passes. It checks both SessionStart hooks, exercises the volatile banner,
      and validates the policy in `PROJECT.md` (step 2).
- [ ] In Codex, review and trust the new hook with `/hooks`. An untrusted hook does not run.
- [ ] Run this step from a terminal, or relaunch through `python3 framework/orchestrate.py`
      straight after it. Once the hooks are installed, a session without a lease can still
      Read but every Bash, Write and Edit call is blocked.
- [ ] A `CLAUDE.md` or `AGENTS.md` that was a symlink into `framework/` is replaced by a
      project entry file plus the harness block. Review it before committing.

## 2. Declare project policy in PROJECT.md (optional)

Every part is optional; whatever is absent uses the generic defaults in
`framework/scripts/project_policy.py`. What each part means: `VERIFY.md` § Project policy.

- [ ] Frontmatter: `critic_round_cap` (default 2), `reviewer_fixup_round_cap` (default 3).
- [ ] `## Verify tiers` — one bullet per tier, `- R0: ...`, all of R0–R2.
- [ ] `## Risk triggers` — one bullet per kind of change that sets `risk: true`.
- [ ] `## Observations`, `## Test paths`, `## Non-production paths` — used by the merge gate
      (step 9).
- [ ] `## Test command` — a fenced block holding the single command that runs the suite on
      the real target. `merge_gate.py verify` runs it unless given `--cmd`. Projects set up
      with a test command already have it.

`framework/Docs/examples/policy-ios.md` is a worked iOS starting point: copy its frontmatter
keys and sections, then edit. Check the result:

```sh
python3 framework/scripts/project_policy.py --pm-dir . validate
python3 framework/scripts/project_policy.py --pm-dir . show
```

## 3. Re-tier open PLAN tasks with an explicit `risk`

Pre-build critique is now keyed on `risk: true` or `security: true`, not the verify tier.
A task with no `risk:` field (or `risk: null`) is a legacy task and keeps the old rule:
critiqued at R1/R2 or `security: true`. `dispatch.sh` refuses (exit 31) the build of any task
that needs critique until its critique has been adjudicated (step 4).

- [ ] For every `pending` / `in_progress` task, set `risk: true|false` from the project's risk
      triggers. `risk: false` is the explicit opt-out for an R1/R2 task with no design risk.
- [ ] Optionally add `observation: test|runtime|none` (+ `observation_cmd` for `test`) — see
      step 9. Do not add `observation: null`: an undecided field is refused at merge, while an
      absent one is treated as legacy.
- [ ] plan-lint reports a bad `risk`, `security` or `observation` value as vocabulary drift
      (exit 3), not structural corruption.

## 4. Tasks critiqued before the upgrade

The gate reads `logs/verdicts.jsonl`, and a critique run under the old framework left no
record there. A risk/security (or legacy R1/R2) task critiqued before the upgrade therefore
looks uncritiqued. For each, either:

- [ ] re-run the critic (step 5) and adjudicate its verdict:
      `python3 framework/scripts/review_gate.py --pm-dir . adjudicate --task T0XX --outcome proceed`, or
- [ ] record the operator's decision to accept the earlier critique:
      `python3 framework/scripts/review_gate.py --pm-dir . adjudicate --task T0XX --outcome override --reason "<prior critique + operator decision>"`,
      plus `critic_override` in TASK_LOG.

`adjudicate` needs the lease. `--outcome proceed` is refused when there is no recorded verdict
or while the latest one carries a `[BLOCKING-PLAN]` finding. Never self-approve an override.

## 5. Re-render in-flight critic and reviewer prompts

- [ ] Re-render any `prompts/critic-T0XX.md` / `prompts/review-T0XX.md` not yet dispatched
      from the new `framework/prompts/critic.md` / `reviewer.md`. Old renders have no
      `CRITIC_RESULT` / `REVIEWER_RESULT` block, so their run is recorded as `MALFORMED` —
      which still counts as a round.
- [ ] Defect-fix specs not yet critiqued (issue #46): the new critic returns `[BLOCKING-PLAN]`
      when a defect fix has no **Symptom / Mechanism / Evidence**, or its Evidence is
      reasoning from source rather than an observed artifact cited by path. Before rendering
      the critic, have the Tech Lead add the fields, or spec an instrumentation task first
      (`VERIFY.md` § Pre-build critique). Otherwise the finding costs a critique round.
- [ ] Name role prompts `critic-T0XX.md` / `review-T0XX.md` and fixup prompts
      `fixup-T0XX*.md`, or pass `--task T0XX`. The gates find the task from the name; a
      prompt they cannot attribute is not gated or counted.
- [ ] Gate reviews pass `--role critic|reviewer --author-model <actual-model>` (plus
      `--security` when applicable) — `playbooks/critique.md` § Procedure.

## 6. Every build dispatch needs `--worktree`

- [ ] `dispatch.sh` refuses (exit 2) any build (non `--read-only`) dispatch without
      `--worktree <branch>`. `DISPATCH_ALLOW_NO_WORKTREE=1` is the deliberate exception;
      justify it in the TASK_LOG entry.
- [ ] Worktree paths are keyed on the branch (`task/T012` → `../<project>-worktrees/task-T012`),
      not the prompt filename. A branch already checked out in an existing worktree —
      including an old prompt-named one — is still found and reused. A new dispatch on a
      branch checked out nowhere gets the branch-named path; if that path exists holding a
      different branch, dispatch refuses (exit 2). Remove stale worktrees rather than renaming.
- [ ] Build dispatches also need the verify command (5th arg) and the tier (7th arg) —
      `.claude/rules/dispatch.md` § OpenCode.

## 7. Move volatile claims in HANDOFF.md

- [ ] Put every time-bound claim — a branch head, a PR's state, what build is on a device,
      whether a run is still going — in one section with exactly this heading (tooling
      matches the string), one claim per line with an as-of date and a check command.
      Remove them from prose and headers. Format: `RULES.md` § Session Handoff.

      ```markdown
      ## Volatile — re-verify before use
      - PR #88 open, awaiting review | as-of 2026-09-24 | check: `gh pr view 88 --json state -q .state`
      ```
- [ ] Drop backend availability or quota lines entirely. Backends are chosen live: dispatch
      and branch on exit 30.
- [ ] Rewrite HANDOFF.md through `orchestrator-state.py write --path HANDOFF.md`.

The SessionStart hook prints that section, and only it, under a "claims, not facts" banner,
flagging lines missing a date or check. It is silent when the file or section is absent. A
project running an interim `scripts/volatile-shim.sh` of its own: the shim detects the heading
string under `framework/` and prints its own removal steps once the pulled framework has it.

## 8. Codex: Tech Lead metadata

- [ ] `scripts/dispatch-role.py --role tech-lead` now rejects a result missing `verify_tier`,
      `risk` or `observation` (and `observation_cmd` when `observation: test`). Re-run any Tech
      Lead dispatch that returns the old shape; do not register it by hand.

## 9. Merge through `merge_gate.py`

Merges go through `framework/scripts/merge_gate.py`, never a plain `gh pr merge`. Every piece
of evidence is pinned to the commit being merged; a later commit voids it. Procedure:
`.claude/rules/dispatch.md` § Merge gate; rationale: `VERIFY.md` § Merge gate.

```sh
G="python3 framework/scripts/merge_gate.py --pm-dir ."
WT=<task worktree>; git -C "$WT" fetch origin develop; BASE=origin/develop
$G verify       --task T0XX --dir "$WT"
$G fail-on-base --task T0XX --dir "$WT" --base "$BASE"          # observation: test
$G observe      --task T0XX --dir "$WT" --evidence <artifact> --summary "..."   # observation: runtime
$G merge        --task T0XX --dir "$WT" --base "$BASE" --pr <n> --repo <org/repo> -- --squash
```

- [ ] `merge` runs `check`, then `gh pr merge --match-head-commit <sha>`. `--repo` is required.
      Pass a freshly fetched `origin/<base>` as `--base`, never a possibly stale local branch.
- [ ] Review the task worktree, not the live checkout: the gate accepts only an approving
      review of the exact commit, read from a clean tree.
- [ ] Reviewer verdicts recorded before the upgrade carry no `head_sha`. Re-review the commit,
      or record the operator's waiver:
      `$G override --task T0XX --dir "$WT" --check review --reason "..."` (lease owner; this
      commit only) plus `merge_gate_override` in TASK_LOG.
- [ ] Tasks carry `observation: test|runtime|none` (+ `observation_cmd` for `test`). A legacy
      task with no `observation:` field skips the observation check with a warning; the
      pin, review-at-SHA and production-diff checks still apply, so a test-only or
      net-reverted diff is still refused.
- [ ] Path classes come from `## Test paths` / `## Non-production paths` (step 2).

## 10. Adjudications record the model and the spec (issue #57)

- [ ] Pass `--model <your session's model>` to every `review_gate.py adjudicate`. A
      `security: true` task's `--outcome proceed` is refused unless it is Opus-class
      (`opus`, `claude-opus-*`), and the build gate refuses a security task whose clearing
      `proceed` names another model. The operator's `--outcome override --reason ...` stands
      whatever model records it. A Codex partner records the exceptional Opus adjudication
      (`ORCHESTRATOR.md`) with that run's model.
- [ ] Adjudications written before this change carry no `model` field and are **accepted as
      legacy** (the build gate warns on a security task). Nothing to migrate.
- [ ] `adjudicate` now records the SHA-256 of `prompts/task-T0XX.md` (or `--spec <path>`, for
      an extracted build-spec section kept elsewhere). Editing that file afterwards voids the
      adjudication: re-run the critic, or re-adjudicate the changed spec. Fold advisory
      findings into the spec **before** adjudicating. An adjudication with no spec file on
      disk pins nothing.
- [ ] `dispatch.sh --role critic|reviewer` without `--read-only` is now refused (exit 2) in
      unmanaged projects too. A second critic/reviewer run on a task while one is in flight is
      refused (exit 31); lock files live in `logs/locks/` and need no cleanup.
- [ ] A managed build dispatch with no resolvable task id (no `--task`, prompt not
      `task-`/`fixup-T0XX*.md`) prints a `WARNING ... NO review gate applies` line. Treat it
      as a mistake unless the run is deliberately ad hoc.

## 11. Merge-gate follow-ups (issue #58)

- [ ] **Tasks close after the merge gate, not at PR open.** `plan-update.py` refuses (exit 31)
      to mark a task that has an `observation:` field `done` unless its latest
      `merge_gate.py check` passed or its `merge` succeeded. After `gh pr create` the task
      stays `in_progress` and keeps its worktree; close it and remove the worktree after the
      merge. A failed `gh pr create` no longer means "mark it done anyway": record the error
      and retry. Legacy tasks (no `observation:` field) and designer / architect / user tasks
      are not affected.
- [ ] **Closes without a merge are recorded operator decisions**, written before the PLAN
      transaction: `merge_gate.py exempt-close --task T0XX --kind gate2-skip|state-correction|operator
      --reason "..."` (lease owner) plus `close_exempted` in TASK_LOG. That covers a Gate-2
      *skip* and a #29 state correction for a task merged outside the gate.
- [ ] **Open tasks already `done` at PR-open time** (the old rule) are not re-judged: only a
      transition *into* `done` is checked. Nothing to migrate.
- [ ] **Security merges need an Opus adjudication at the merged commit.** After the approving
      review, record `merge_gate.py adjudicate --task T0XX --dir "$WT" --model <opus model>`
      (refused for a `security: true` task unless Opus-class). `check` now has a `security`
      check (skipped for other tasks). An in-flight security task needs that one call, or the
      operator's `override --check security`, before it merges — there is no legacy form.
- [ ] **The gate fetches the base.** Pass `--base origin/<base>`; `fail-on-base`, `check` and
      `merge` fetch it themselves and refuse when the fetch fails (`--no-fetch` to accept the
      last fetch, recorded). A local `--base` behind its upstream is refused.
- [ ] **Test wiring in production files** (e.g. Xcode `*.pbxproj`) can be declared under
      `## Test support paths` in PROJECT.md (see `Docs/examples/policy-ios.md`); fail-on-base
      then overlays it with the tests. Optional; `project_policy.py validate` checks it.
- [ ] **Exit 22 from dispatch.sh**: the verify command passed, but the builder's report ends
      `ACCEPTANCE: UNMET — <why>`. Not green and not a failure; route it per
      `.claude/rules/dispatch.md` (exit table) and log `acceptance_unmet`. Builders are told
      to write the line by the injected preamble — no prompt changes needed. `cost.jsonl` rows
      gain `verify_scope` and `acceptance`; old rows lack them.

## 12. New TASK_LOG events

| Event | When | Required fields |
|---|---|---|
| `state_correction` | PLAN disagreed with the evidence (e.g. a shipped task left `in_progress`) | `field`, `from`, `to`, **`evidence`** — one without it is an auditable violation |
| `critic_escalated` / `review_escalated` | a critique / reviewer-fixup round cap was reached | `rounds`, unresolved findings |
| `round_cap_override` | the operator granted extra rounds (`review_gate.py override-cap`) | `role`, `extra`, `reason` |
| `observation_recorded` | a runtime observation was recorded (`merge_gate.py observe`) | `sha`, `kind`, `evidence`, `summary` |
| `merge_gate` | `merge_gate.py check`/`merge` ran | `sha`, `base_sha`, `allowed`, `checks`, `pr` |
| `merge_gate_override` | the operator waived one check for one commit | `sha`, `check`, `reason` |
| `inline_authored` | the orchestrator authored a change itself (`.claude/rules/pm-scope.md` § Inline authoring gate, #23) | `model`, `file`, `branch`, `observation`, `conditions` |
| `merge_adjudicated` | the partner adjudicated a commit's approving review (`merge_gate.py adjudicate`, #58) | `sha`, `model`, `review_model` |
| `close_exempted` | the operator let a merge-gated task close without the gate (`merge_gate.py exempt-close`, #58) | `kind`, `reason` |
| `pr_failed` | `gh pr create` failed; the task stays `in_progress` (#58) | `error` |
| `acceptance_unmet` | dispatch.sh exited 22 (#58) | `reason`, `route` (`merge_gate` / `fixup` / `respec`) |

The full vocabulary is in the `TASK_LOG.md` template header (also `critic_returned`,
`critic_override`, `lessons_consolidated`).

## 13. Critique rules load on demand (pilot)

The critique and round-cap rules moved to `playbooks/critique.md`. The first `dispatch.sh --role
critic`, `review_gate.py adjudicate` or `review_gate.py override-cap` in a session is refused
once by the PreToolUse hook, which names the file to read; run it again after reading. It asks
again after a compaction or `/clear`. The hook configuration is unchanged from step 1.

- [ ] To turn the check off, launch the session with `PLAYBOOK_GATE_OFF=1`.
- [ ] `logs/orchestrator-hooks.jsonl` rows carry `playbook: critique:blocked|read|allowed`.

## Exit codes you'll now see

| Exit | From | Meaning | Action |
|---|---|---|---|
| `0` | all | ran; for a build, the verify command passed (its scope only) | continue |
| `2` | dispatch.sh, gate scripts | invalid invocation — no `--worktree`, no verify command or tier on a build, model contradicts tier, worktree path holds another branch, a critic or reviewer run without `--read-only` | fix the call |
| `20` | dispatch.sh | verifier never passed | tier / backend escalation, not a failure |
| `21` | dispatch.sh `--read-only` | the run modified the tree | inspect; changes are left in place |
| `22` | dispatch.sh (build) | the verify command passed, but the builder reported `ACCEPTANCE: UNMET` | route per `dispatch.md` exit table (merge gate / fixup / re-spec); not a failure, not green |
| `30` | dispatch.sh | backend unavailable (quota, auth, burn gate, CLI missing) | next backend, same tier |
| `31` | dispatch.sh, `review_gate.py`, `merge_gate.py` | ownership/routing stop or gate refusal: critique not adjudicated, spec changed since adjudication, security proceed not by Opus, round cap reached, another critic/reviewer run in flight on the task, merge evidence not pinned to this commit, security merge without Opus adjudication, stale or unfetchable base, a gated task closed without merge-gate evidence (`plan-update.py`) | resolve or escalate to the operator; **never** a `failure_count` event |

`merge_gate.py verify` / `fail-on-base` also exit 1 when the command they ran failed (the
result is recorded).

`logs/verdicts.jsonl` is gate state, not telemetry: the critique gate, the round caps and the
merge gate are computed from it. Never edit or truncate it; write to it only through
`review_gate.py` and `merge_gate.py`.

## Check the upgrade

```sh
python3 framework/scripts/orchestrator-doctor.py --pm-dir . --framework-dir framework
python3 framework/scripts/project_policy.py --pm-dir . validate
bash framework/scripts/plan-lint.sh PLAN.md                         # 0 or 3
python3 framework/scripts/review_gate.py --pm-dir . status --task T0XX      # per open task
python3 framework/scripts/review_gate.py --pm-dir . build-gate --task T0XX  # 0 = buildable
python3 framework/scripts/merge_gate.py --pm-dir . status --task T0XX       # per task awaiting merge
```

- [ ] Start a fresh session: with a volatile section in HANDOFF.md, the banner prints first.
- [ ] `build-gate` exits 0 for every task you intend to dispatch next, or 31 with the reason.
