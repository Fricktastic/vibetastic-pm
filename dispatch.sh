#!/bin/bash
# PM dispatch wrapper — called by PM orchestrator to avoid shell substitution in Claude Code permission checks.
#
# Usage:
#   bash dispatch.sh [--read-only] [--worktree <branch>] [--backend <codex|claude|opencode>] \
#     [--role <role>] [--author-model <m>] [--task <T0XX>] \
#     <model> <project-dir> <prompt-file> [fallback-model] [verify-cmd] [max-attempts] [tier]
#
# --task <T0XX>: the PLAN.md task this run belongs to. Defaults to the id in the prompt name
#   (task-/fixup-/critic-/review-/reviewer-T0XX*.md). It keys the review gates below.
#
# Review gates (issues #18, #50 — scripts/review_gate.py, ledger logs/verdicts.jsonl):
#   --role critic|reviewer  refused (exit 31) once the task has used its critique rounds /
#                           reviewer fixup rounds (caps from the project policy in PROJECT.md);
#                           on exit 0 the run's structured verdict block is recorded.
#   build (non --read-only) refused (exit 31) when the PLAN.md task needs pre-build critique
#                           (risk/security, or legacy R1/R2) and has no proceed/override
#                           adjudication newer than its latest critic verdict, or when its
#                           reviewer fixups exceed the cap.
#   Recorded verdicts carry the commit the role read (head_sha, tree_clean — issue #35); the
#   merge gate (scripts/merge_gate.py) accepts a review only for the exact commit it merges.
#   [issue #57] --role critic|reviewer requires --read-only (exit 2 without it, managed or not).
#   One critic/reviewer run per task+role at a time: the round lock (logs/locks/) is held from
#   the cap check through the verdict record; a second concurrent run is refused (exit 31).
#   The build gate also refuses a task whose spec changed since its adjudication, and a
#   security: true task whose proceed was not recorded by an Opus-class model.
#
# [issue #58] Build runs exit 22 when the verify-cmd passed (or none was set) but the builder's
#   report ends with `ACCEPTANCE: UNMET — <why>`: not green, not a failure. cost.jsonl records
#   `verify_scope` (verify_cmd | none) and `acceptance` (met | unmet | null) on every run.
#
# --backend: which builder CLI runs the task. Default is inferred from the model slug:
#   gpt-* → codex; claude-*/sonnet/opus/haiku → claude; anything else (openrouter/*) → opencode.
#   codex model slugs may carry a reasoning effort suffix: `gpt-5.6-sol@low` (default: the
#   model's own default effort). The claude backend always runs on subscription auth —
#   ANTHROPIC_API_KEY is stripped from its environment (MODELS.md hard invariant).
#
# --read-only: for diagnosis/review dispatches (RULES.md lesson 2, VERIFY.md diff review).
#   The model is expected to investigate and report, changing nothing. Enforced structurally:
#   if the target git tree differs after the run (status, content of tracked files — including
#   files that were already dirty — or content of untracked, non-ignored files), dispatch exits
#   21 (changes left in place for inspection — never auto-reverted). Ignored files are excluded
#   from the snapshot for practicality, so mutating a gitignored file is the one unenforced edge.
#   The verify loop is skipped in this mode.
#
# --worktree <branch>: run the builder in an isolated git worktree instead of the live
#   checkout. REQUIRED for build (non --read-only) dispatches: without it dispatch exits 2
#   unless DISPATCH_ALLOW_NO_WORKTREE=1 (issue #15). The worktree is created at <project-dir>/../<project>-worktrees/<branch-dirname>
#   (the branch with every character outside [A-Za-z0-9._-] replaced by '-', so task/T012 ->
#   task-T012) on <branch> (created from the current HEAD if it doesn't exist; reused on a
#   re-dispatch of the same branch, e.g. a tier-escalation re-run). The path is keyed on the
#   branch, never the prompt filename (issue #45); an existing path holding a different branch
#   is refused (exit 2), never silently reused.
#   If <branch> is already checked out in ANY existing worktree (e.g. a fixup dispatch with a
#   different prompt name onto the same PR branch), that worktree is reused instead of
#   attempting a colliding `worktree add`.
#   Builder credential stripping: every dispatch (read-only included) runs its CLI with
#   GH_TOKEN/GITHUB_TOKEN unset and GH_CONFIG_DIR pointed at an empty dir; a worktree dispatch
#   also has the worktree's remote.origin.pushurl set (per-worktree config) to an invalid URL — builders cannot push or open PRs; the PM
#   pushes from the live checkout, or unsets the worktree pushurl first.
#   opencode and the verifier both run inside the worktree, so the human's working tree and
#   any uncommitted work are untouchable, parallel dispatches can't collide, and opencode's
#   per-directory session store makes --continue unambiguous per task. The worktree is left
#   in place — the PM inspects it, opens the PR from its branch, runs the merge gate in it, and
#   removes it with `git worktree remove <path>` once the task is closed (issue #58). The
#   worktree path is printed to stderr as "[dispatch] worktree: <path>".
#
# Runs opencode on the task. If <verify-cmd> is given, it then verifies the working tree
# and self-corrects: on a failed verify it continues the SAME opencode session with the
# verifier output appended and re-verifies, up to <max-attempts> verify checks (default 3).
# This inner correction loop runs entirely in bash — no PM tokens are spent per iteration.
#
# Salvage: a builder exiting non-zero after self-committing completed work (clean tree, new
# commits since dispatch start) is NOT treated as a failure — the fallback is skipped and the
# committed state goes straight to the verifier.
#
# Exit codes (the PM branches on these):
#   0   success — the builder ran and, if a verifier was given, it passed
#   1   builder infra/model failure — could not produce a run even via the fallback model
#   20  verify never passed within max-attempts — code runs but is wrong -> PM escalates tier
#   21  --read-only violated — the run modified the target tree (changes left for inspection)
#   31  managed session state/policy blocked, or a review gate / round cap refused the run —
#       resolve or escalate to the operator; never increment failure_count
#   30  backend unavailable — CLI not installed, bad model slug, burn gate closed, or the
#       backend itself refused a turn for quota/rate-limit/auth (issue #51); PM skips to the
#       next backend in PROJECT.md builder_backends (no failure_count increment). This is the
#       ONLY availability signal: never route on a handoff sentence about quota.
#
# Output capture: every builder's assistant output stays on stdout and is also recorded in the
# per-run human-readable logfile. Backend diagnostics and verifier output go there too. On any
# non-zero exit the log tail is echoed to stderr so failures are never silent.
# Managed PM dispatch policy options are additive; legacy callers remain unchanged.
DISPATCH_HERE="$(cd "$(dirname "$0")" && pwd)"
PM_ROLE=""
PM_AUTHOR_MODEL=""
PM_SECURITY=false
PM_EXCEPTIONAL=false
PM_RESERVED=false
PM_MANAGED=false
PM_TASK=""
RUN_VERDICT=""
READ_ONLY=false
WORKTREE_BRANCH=""
BACKEND=""
while true; do
  case "$1" in
    --role) PM_ROLE="$2"; shift 2 ;;
    --author-model) PM_AUTHOR_MODEL="$2"; shift 2 ;;
    --security) PM_SECURITY=true; shift ;;
    --exceptional-adjudication) PM_EXCEPTIONAL=true; shift ;;
    --task) PM_TASK="$2"; shift 2 ;;
    --read-only) READ_ONLY=true; shift ;;
    --worktree)  WORKTREE_BRANCH="$2"; shift 2 ;;
    --backend)   BACKEND="$2"; shift 2 ;;
    *) break ;;
  esac
done

MODEL="$1"
DIR="$2"
PROMPT_FILE="$3"
FALLBACK_MODEL="${4:-}"
VERIFY_CMD="${5:-}"
MAX_ATTEMPTS="${6:-3}"
TIER="${7:-}"   # optional: task tier (fast|standard|heavy), recorded in cost telemetry only

# --- Run lifecycle telemetry -------------------------------------------------------------
# cost.jsonl stays completion-only and schema-stable.  This separate stream makes an
# invocation visible while running and joins it to its log, including validation failures.
RUN_START_EPOCH="$(date +%s)"
RUN_TS_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
RUN_PROMPT="$(basename "${PROMPT_FILE:-unknown}")"
RUN_ROLE=build; $READ_ONLY && RUN_ROLE=read-only
RUN_TASK_ID=""
case "$RUN_PROMPT" in task-T[0-9]*) RUN_TASK_ID="$(printf '%s\n' "$RUN_PROMPT" | sed -n 's/^task-\(T[0-9][0-9]*\).*$/\1/p')" ;; esac
# The task the review gates key on: --task, else the id in any task-scoped prompt name.
# (RUN_TASK_ID above keeps its narrower meaning — it is the reservation key.)
GATE_TASK_ID="$PM_TASK"
[ -n "$GATE_TASK_ID" ] || GATE_TASK_ID="$(printf '%s\n' "$RUN_PROMPT" | sed -nE 's/^(task|fixup|critic|review|reviewer)-(T[0-9]+[A-Za-z0-9]*)([._-].*)?$/\2/p')"
if [ -z "$BACKEND" ]; then
  case "$MODEL" in
    gpt-*|codex-*) RUN_BACKEND=codex ;;
    claude-*|sonnet|opus|haiku|fable) RUN_BACKEND=claude ;;
    *) RUN_BACKEND=opencode ;;
  esac
else RUN_BACKEND="$BACKEND"; fi
RUN_DIR="$(cd "$DIR" 2>/dev/null && pwd || printf '%s' "$DIR")"
RUN_BRANCH="$WORKTREE_BRANCH"
[ -n "$RUN_BRANCH" ] || RUN_BRANCH="$(git -C "$RUN_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
# [issue #45] The worktree directory is keyed on the BRANCH, never the prompt filename: two
# dispatches of the same prompt on different branches used to share one worktree (and one
# branch), silently. `task/T012` -> `task-T012`; anything outside [A-Za-z0-9._-] becomes '-'.
worktree_dirname() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-'; }
RUN_WORKTREE=""
if [ -n "$WORKTREE_BRANCH" ]; then
  RUN_WORKTREE="$(git -C "$RUN_DIR" worktree list --porcelain 2>/dev/null | awk -v b="branch refs/heads/${WORKTREE_BRANCH}" '/^worktree /{p=substr($0,10)} $0==b{print p; exit}')"
  [ -n "$RUN_WORKTREE" ] || RUN_WORKTREE="$(dirname "$RUN_DIR")/$(basename "$RUN_DIR")-worktrees/$(worktree_dirname "$WORKTREE_BRANCH")"
fi
RUN_REPO_PATH="$RUN_DIR"
RUN_BASE_SHA="$(git -C "$RUN_DIR" rev-parse HEAD 2>/dev/null || true)"

# Derive the log location lexically, before prompt readability validation can exit.
if [ -n "${OPENCODE_DISPATCH_LOG_DIR:-}" ]; then LOG_DIR="$OPENCODE_DISPATCH_LOG_DIR"
else
  # [issue #17] Anchor logs to the PM directory, never to wherever the prompt file lives: a
  # prompt in /tmp wrote /tmp/logs/, and specs kept in logs/specs/ produced logs/logs/. The PM
  # dir is $PM_DIR when set (as the managed path already requires), else the directory that
  # holds the framework subtree (<pm>/framework/dispatch.sh), else — in a framework source
  # checkout — this script's own directory.
  if [ -n "${PM_DIR:-}" ]; then LOG_PM_DIR="$PM_DIR"
  elif [ "$(basename "$DISPATCH_HERE")" = framework ]; then LOG_PM_DIR="$(dirname "$DISPATCH_HERE")"
  else LOG_PM_DIR="$DISPATCH_HERE"; fi
  LOG_DIR="$LOG_PM_DIR/logs"
fi
# Resolve explicit PM context first; installed projects require a current lease even
# when hooks are disabled. Legacy projects keep the old dispatch contract.
DISPATCH_PM_DIR="${PM_DIR:-$(dirname "$LOG_DIR")}"

# --- [issue #57] A critic or reviewer never runs as a mutating builder turn -----------------
# Only the managed path enforced this (exit 31). Unmanaged, a critic without --read-only ran
# as a build: it could edit the tree, and its verdict was never recorded (record_verdict runs
# on the read-only path only). A missing flag is an invocation error: exit 2, like a missing
# --worktree or verify-cmd.
case "$PM_ROLE" in
  critic|reviewer)
    if ! $READ_ONLY; then
      echo "[dispatch] --role $PM_ROLE requires --read-only: a $PM_ROLE reads and reports, it never" >&2
      echo "           edits the tree, and only a read-only run records its verdict (issue #57)." >&2
      exit 2
    fi ;;
esac

# --- [issues #18, #50] Review gates: round caps and the critique build gate ----------------
# The critique gate and the "2 rounds, then the operator" limit were prose. T211 ran 5
# critique rounds and 10 reviewer fixups under them. Round counts and adjudications now live
# in a ledger (logs/verdicts.jsonl) written by this script and by review_gate.py, and the
# refusals happen here, where the tokens would be spent. Exit 31: a policy stop, never a
# failure_count event. Runs before the reservation so a refusal never strands one.
# review_gate.py exits 31 for a policy refusal and anything else for a broken call (bad
# --task, crash). Only the former is an exit-31 stop; the latter is a configuration error
# (exit 2) and must not send the operator to redesign/override/abort.
review_gate_call() {
  local log_dir="$1"; shift
  local rc=0
  python3 "$DISPATCH_HERE/scripts/review_gate.py" --pm-dir "$DISPATCH_PM_DIR" --log-dir "$log_dir" "$@" >/dev/null || rc=$?
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 31 ] && return 31
  echo "[dispatch] review gate could not run ($1 exited $rc) — configuration error, not a policy stop" >&2
  return 2
}

# [issue #57] The round lock. check-cap and the verdict record used to be two separate calls
# with the whole model run between them, so two concurrent runs on one task could both pass
# the cap. Descriptor 9 stays open on logs/locks/<task>.<role>.lock for the rest of this
# process; check-cap takes a non-blocking flock on it (refusing if another run holds it), and
# release_round_lock drops it after the verdict is recorded. If the dispatch dies, the kernel
# releases the lock with the descriptor — there is no stale lock to clean up.
ROUND_LOCK_HELD=false
release_round_lock() {
  $ROUND_LOCK_HELD || return 0
  ROUND_LOCK_HELD=false
  # Unlock explicitly: children that inherited fd 9 (a lingering builder) must not keep it.
  python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_UN)' 2>/dev/null || true
  exec 9>&-
}

review_gates() {  # $1 = ledger dir
  local lock_args=()
  case "$PM_ROLE" in
    critic|reviewer)
      if [ -z "$GATE_TASK_ID" ]; then
        echo "[dispatch] --role $PM_ROLE needs its task: pass --task T0XX or name the prompt ${PM_ROLE}-T0XX.md" >&2
        echo "           (round caps are counted per task — framework/.claude/rules/dispatch.md § Round caps)." >&2
        return 31
      fi
      # Only a well-formed id names a lock file; review_gate.py rejects any other (exit 2).
      if printf '%s\n' "$GATE_TASK_ID" | grep -Eq '^T[0-9]+[A-Za-z0-9]*$' && mkdir -p "$1/locks" 2>/dev/null \
         && exec 9>>"$1/locks/$GATE_TASK_ID.$PM_ROLE.lock"; then
        ROUND_LOCK_HELD=true
        lock_args=(--lock-fd 9)
      fi
      review_gate_call "$1" check-cap --role "$PM_ROLE" --task "$GATE_TASK_ID" ${lock_args[@]+"${lock_args[@]}"} || return $? ;;
  esac
  # No PLAN.md, no task to gate (a framework checkout, an ad-hoc run). A missing
  # review_gate.py beyond this point fails closed.
  if ! $READ_ONLY && [ -n "$GATE_TASK_ID" ] && [ -f "$DISPATCH_PM_DIR/PLAN.md" ]; then
    review_gate_call "$1" build-gate --task "$GATE_TASK_ID" || return $?
  fi
  # [issue #57] A build the gates cannot attribute to a task is not gated at all: no critique
  # check, no fixup cap. Allowed (Docs/upgrading.md: an ad-hoc prompt is not gated or counted),
  # but never silently in a managed project.
  if ! $READ_ONLY && [ -z "$GATE_TASK_ID" ] && $PM_MANAGED; then
    echo "[dispatch] WARNING: this build has no task id (no --task T0XX, prompt $RUN_PROMPT is not" >&2
    echo "           task-/fixup-T0XX*.md), so NO review gate applies: no critique check, no" >&2
    echo "           reviewer fixup cap. If it belongs to a PLAN task, re-run with --task T0XX." >&2
  fi
  return 0
}
# --- [issues #18, #50] end of review gates ---------------------------------------------------

if [ -f "$DISPATCH_PM_DIR/.orchestrator/config.json" ]; then
  PM_MANAGED=true
  LOG_DIR="$DISPATCH_PM_DIR/logs"
  PM_LEASE="$(python3 "$DISPATCH_HERE/scripts/orchestrator-state.py" --pm-dir "$DISPATCH_PM_DIR" check --token "${PM_ORCHESTRATOR_TOKEN:-}")" || exit 31
  PM_PROFILE="$(printf '%s' "$PM_LEASE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["profile"])')" || exit 31
  PM_ROLE="${PM_ROLE:-$RUN_ROLE}"
  [ "$PM_ROLE" != read-only ] || PM_ROLE=investigator
  PM_POLICY_ARGS=()
  $PM_SECURITY && PM_POLICY_ARGS+=(--security)
  $PM_EXCEPTIONAL && PM_POLICY_ARGS+=(--exceptional-adjudication)
  python3 "$DISPATCH_HERE/scripts/orchestrator-routing.py" check --profile "$PM_PROFILE" \
    --role "$PM_ROLE" --backend "$RUN_BACKEND" --model "$MODEL" --fallback-model "$FALLBACK_MODEL" \
    --author-model "$PM_AUTHOR_MODEL" --tier "$TIER" "${PM_POLICY_ARGS[@]}" >/dev/null || exit 31
  if ! $READ_ONLY && [ -z "$WORKTREE_BRANCH" ]; then
    echo "[dispatch] managed builders require --worktree" >&2; exit 31
  fi
  if [ "$PM_ROLE" != build ] && ! $READ_ONLY; then
    echo "[dispatch] planning/review roles require --read-only" >&2; exit 31
  fi
  review_gates "$LOG_DIR" || exit $?
  python3 "$DISPATCH_HERE/scripts/orchestrator-state.py" --pm-dir "$DISPATCH_PM_DIR" reserve \
    --token "${PM_ORCHESTRATOR_TOKEN:-}" --run-id "$RUN_ID" \
    --task-id "${RUN_TASK_ID:-$RUN_PROMPT}" --pid "$$" --worktree "$RUN_WORKTREE" --branch "$RUN_BRANCH" >/dev/null || exit 31
  PM_RESERVED=true
fi
if ! $PM_MANAGED; then
  review_gates "$LOG_DIR" || exit $?
fi
mkdir -p "$LOG_DIR" 2>/dev/null || true
LOG_FILE="${LOG_DIR}/$(basename "${PROMPT_FILE%.md}")-${RUN_ID}.log"
RUNS_FILE="${LOG_DIR}/runs.jsonl"
RUN_VERIFY_PASSED=null
RUN_FINISH_EMITTED=false

# Python is already a framework dependency and correctly escapes every free-form value.
# Build the whole object first, then append it once so readers never see a partial object.
run_json() {
  python3 -c 'import json,sys
keys=sys.argv[1].split(","); o={}
for k,v in zip(keys,sys.argv[2:]):
 o[k]=None if v=="__NULL__" else (int(v) if k in ("pid","duration_s","exit","commits") else (None if v=="null" else v=="true") if k=="verify_passed" else v)
print(json.dumps(o,separators=(",",":")))' "$@"
}
RUN_START_ROW="$(run_json 'event,run_id,ts_start,pid,role,pm_role,gate_task_id,prompt,task_id,model,backend,tier,dir,branch,worktree,base_sha,log,orchestrator_provider,orchestrator_session,routing_profile' run_start "$RUN_ID" "$RUN_TS_START" "$$" "$RUN_ROLE" "${PM_ROLE:-__NULL__}" "${GATE_TASK_ID:-__NULL__}" "$RUN_PROMPT" "${RUN_TASK_ID:-__NULL__}" "${MODEL:-__NULL__}" "${RUN_BACKEND:-__NULL__}" "${TIER:-__NULL__}" "${RUN_DIR:-__NULL__}" "${RUN_BRANCH:-__NULL__}" "${RUN_WORKTREE:-__NULL__}" "${RUN_BASE_SHA:-__NULL__}" "$(basename "$LOG_FILE")" "${PM_ORCHESTRATOR_PROVIDER:-__NULL__}" "${PM_ORCHESTRATOR_SESSION:-__NULL__}" "${PM_PROFILE:-__NULL__}")"
[ -n "$RUN_START_ROW" ] && printf '%s\n' "$RUN_START_ROW" >> "$RUNS_FILE" 2>/dev/null || true

emit_run_finish() {
  $RUN_FINISH_EMITTED && return 0
  RUN_FINISH_EMITTED=true
  local code="$1" end_epoch head_sha commits row
  end_epoch="$(date +%s)"
  head_sha="$(git -C "$RUN_REPO_PATH" rev-parse HEAD 2>/dev/null || true)"
  commits=""
  if [ -n "$RUN_BASE_SHA" ] && [ -n "$head_sha" ]; then commits="$(git -C "$RUN_REPO_PATH" rev-list --count "${RUN_BASE_SHA}..${head_sha}" 2>/dev/null || true)"; fi
  row="$(run_json 'event,run_id,ts_end,duration_s,exit,verify_passed,head_sha,commits,verdict' run_finish "$RUN_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$((end_epoch - RUN_START_EPOCH))" "$code" "$RUN_VERIFY_PASSED" "${head_sha:-__NULL__}" "${commits:-__NULL__}" "${RUN_VERDICT:-__NULL__}")"
  [ -n "$row" ] && printf '%s\n' "$row" >> "$RUNS_FILE" 2>/dev/null || true
  release_round_lock
  if $PM_RESERVED; then
    python3 "$DISPATCH_HERE/scripts/orchestrator-state.py" --pm-dir "$DISPATCH_PM_DIR" finish \
      --run-id "$RUN_ID" --pid "$$" >/dev/null || echo "[dispatch] reservation needs reconciliation: $RUN_ID" >&2
  fi
}
trap 'code=$?; emit_run_finish "$code"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Optional machine-local gh token helper; absent elsewhere, gh uses its own auth.
[ -x ~/.ssh/gh-agent-token.sh ] && eval "$(~/.ssh/gh-agent-token.sh)" || true

# --- [0c] Resolve the prompt file to an absolute path, once, before anything cds ---------
# Backends disagreed about what a relative <prompt-file> means: run_opencode_* and
# run_codex_fresh expand `$(cat "$PROMPT_FILE")` in the CALLER's cwd (they pass --dir/-C
# instead of cd'ing), while run_claude_* expand it inside `( cd "$DIR" && … )` — so the same
# relative argument resolved against the PM dir for two backends and against the target
# project dir for the third, where it failed silently. Same class as issue #11 (the critic's
# {{PLAN}} path). Resolve once, here, and the whole class is gone.
case "$PROMPT_FILE" in
  /*) ;;
  *)  _pf_dir="$(cd "$(dirname "$PROMPT_FILE")" 2>/dev/null && pwd)"
      [ -n "$_pf_dir" ] || { echo "[dispatch] prompt file directory not found: $(dirname "$PROMPT_FILE")" >&2; exit 2; }
      PROMPT_FILE="$_pf_dir/$(basename "$PROMPT_FILE")" ;;
esac
[ -r "$PROMPT_FILE" ] || { echo "[dispatch] prompt file not readable: $PROMPT_FILE" >&2; exit 2; }

# --- [0a] A build dispatch without a verifier is not a dispatch --------------------------
# Field data (307 runs across hometastic + gamedaytastic): 86% of gamedaytastic dispatches
# and 52% of hometastic's carried NO verify-cmd, so the self-correct loop never ran and the
# tier/backend escalation ladder — driven entirely by exit 20 — fired 4 times in 307 runs.
# Correctness silently moved into the orchestrator's context at peak cost. The verifier is
# cheap and mechanical; forgetting it is not recoverable after the fact, so refuse rather
# than warn. --read-only dispatches are exempt (they have no tree to verify).
if [ -z "$VERIFY_CMD" ] && ! $READ_ONLY && [ "${DISPATCH_ALLOW_NO_VERIFY:-0}" != "1" ]; then
  echo "[dispatch] refusing a build dispatch with no verify-cmd (arg 5)." >&2
  echo "           Pass the project's verify command from PROJECT.md § Verify command," >&2
  echo "           or set DISPATCH_ALLOW_NO_VERIFY=1 to override deliberately." >&2
  exit 2
fi
# --- [issue #15] A build dispatch without --worktree runs in the live checkout -----------
# dispatch.md said "always pass it for build tasks" — prose, and only the managed (leased)
# path enforced it. Same precedent as [0a]: the verifier rule was ignored on 86% of runs
# until it became exit 2. Refuse every build (non --read-only) dispatch without a worktree;
# DISPATCH_ALLOW_NO_WORKTREE=1 is the deliberate, TASK_LOG-justified exception.
if [ -z "$WORKTREE_BRANCH" ] && ! $READ_ONLY && [ "${DISPATCH_ALLOW_NO_WORKTREE:-0}" != "1" ]; then
  echo "[dispatch] refusing a build dispatch with no --worktree <branch>." >&2
  echo "           Builders never run in the live checkout (dispatch.md). Pass the task's branch," >&2
  echo "           or set DISPATCH_ALLOW_NO_WORKTREE=1 to override deliberately." >&2
  exit 2
fi
# --- [issue #36/#37] A verify-cmd that cannot compile the tests -------------------------
# `xcodebuild ... build` never compiles the test target, so a test file that does not build
# sails through as "verify passed" (gamedaytastic T077: exit 0, attempt 1/3, test target
# broken). `build-for-testing` compiles tests without booting a simulator — sim-independent
# and test-covering at once. Warn only: some projects legitimately have no test target, and
# the shape check cannot tell.
case "$VERIFY_CMD" in
  *build-for-testing*|*" test "*|*" test") ;;
  *xcodebuild*)
    echo "[dispatch] warning: verify-cmd runs xcodebuild without 'build-for-testing' — it will" >&2
    echo "           NOT compile the test target, so a broken test file verifies green." >&2
    echo "           See framework/VERIFY.md § Who runs what (issue #36)." >&2 ;;
esac

# tier is telemetry-only, so warn rather than refuse — but it was missing on 79% of runs,
# which is why cost-report.sh cannot attribute cost by tier today.
if [ -z "$TIER" ] && ! $READ_ONLY; then
  echo "[dispatch] warning: no tier (arg 7) — this run will not be attributable by tier in cost.jsonl." >&2
fi

# --- Backend selection (codex | claude | opencode) ---
infer_backend() {
  case "$1" in
    gpt-*|codex-*)                       echo codex ;;
    claude-*|sonnet|opus|haiku|fable)    echo claude ;;
    *)                                   echo opencode ;;
  esac
}
[ -z "$BACKEND" ] && BACKEND="$(infer_backend "$MODEL")"
case "$BACKEND" in codex|claude|opencode) ;; *)
  echo "[dispatch] unknown backend: $BACKEND" >&2; exit 1 ;;
esac
if ! command -v "$([ "$BACKEND" = opencode ] && echo opencode || echo "$BACKEND")" >/dev/null 2>&1; then
  echo "[dispatch] backend unavailable: $BACKEND CLI not on PATH" >&2
  exit 30
fi

# --- [issue #37] Builder-facing preamble: who runs the tests -----------------------------
# The sandbox limitation below was documented in exactly two places, both of which only the
# ORCHESTRATOR reads (this file's comments, and .claude/rules/dispatch.md). `grep -rn
# CoreSimulator prompts/` returned zero hits, so the builder was never told. The result, on
# gamedaytastic: the builder hits an opaque CoreSimulator denial, flails or fabricates a
# test result (issue #12), and a fresh orchestrator session re-derives a constraint the repo
# has known since July — measured in 27 of 35 partner transcripts. Telling the builder is
# cheap; leaving it in orchestrator-only prose has not worked.
#
# Two claims, aimed at two different failure modes:
#   1. codex only  — the denial is EXPECTED. Do not work around it, do not fail on it.
#   2. all backends — a builder's claim about test results is never evidence (VERIFY.md).
# Read-only dispatches (reviewer, critic) build nothing and are exempt.
prompt_preamble() {
  local shape=""
  case "$VERIFY_CMD $PROMPT_TASK_HINT" in
    *xcodebuild*|*xcodegen*|*.xcodeproj*|*.xcworkspace*|*simctl*|*xcrun*) shape="xcode" ;;
  esac
  $READ_ONLY && return 0

  # [issue #50] Every build turn is non-interactive: nobody answers a question until the run
  # has ended and been paid for. Field case (gamedaytastic T144): one whole fixup round was a
  # no-op because the builder stopped to ask for design approval.
  echo "## Working agreement (injected by dispatch.sh — read before you plan)"
  echo
  cat <<'PREAMBLE_AUTONOMY'
This run is non-interactive: nobody reads your messages until it has finished. **Do not stop
to ask for confirmation, clarification or design approval, and do not end your turn with a
question.** Where the spec leaves a choice open, take the most reasonable reading that stays
inside the spec's scope, implement it, and state the assumption in your final report. Only
stop early for something you truly cannot do (a missing file, a contradiction in the spec),
and then report exactly what blocked you and what you completed.

**End your final report with one acceptance line, on a line of its own:**
`ACCEPTANCE: MET` when every acceptance criterion the spec assigns to you is met, or
`ACCEPTANCE: UNMET — <which criterion, and why>` when any is not — including one the spec asks
you to demonstrate that you could not (a test you could not run, a red-first proof you could
not produce). dispatch.sh reads this line: UNMET makes the run exit 22 instead of green, so
the orchestrator acts on it. Test execution the orchestrator performs after your run is not
yours, and does not by itself make acceptance unmet.

PREAMBLE_AUTONOMY
  [ -n "$shape" ] || { echo "---"; echo; return 0; }

  echo "## Verification boundary (injected by dispatch.sh — read before you plan)"
  echo
  if [ "$BACKEND" = codex ]; then
    cat <<'PREAMBLE_CODEX'
You are running inside a `workspace-write` sandbox. Simulator-dependent tests **cannot run
here**: CoreSimulatorService is a Mach service, not a filesystem path, so no writable-root
grant can provide it. An `xcodebuild test` / `xcrun simctl` denial is **expected, is not
your fault, and is not a task failure**.

Do not attempt to work around it — not by relaxing the sandbox, not by shelling out
differently, not by substituting `swift parse` or a syntax check for a real build. If you
need compile-level confidence, use `xcodebuild build-for-testing`, which compiles the test
target without booting a simulator.

PREAMBLE_CODEX
  fi
  cat <<'PREAMBLE_ALL'
Test **execution** is not yours. It happens outside your run: dispatch.sh runs the
project's verify command in the parent shell after your turn and feeds any failure back to
you for correction, and the orchestrator runs the real suite on real hardware.

Therefore: **never report a test result you did not personally observe.** Do not write
"tests pass", do not produce a flake table, a baseline run count, or a mutation check unless
you actually executed those runs and can quote the output. If you could not run something,
say so plainly and state what you did verify instead. An unverifiable claim in your report is
worse than no claim — downstream gates treat your report as evidence.
PREAMBLE_ALL
  echo
  echo "---"
  echo
}

# Hint used only for shape detection above — the task prompt's own text. Read once; the
# preamble itself is composed after backend/read-only resolution.
PROMPT_TASK_HINT="$(head -c 20000 "$PROMPT_FILE" 2>/dev/null || true)"
PROMPT_PREAMBLE="$(prompt_preamble)"
# $( ) strips trailing newlines, so re-insert the blank line the preamble ends with —
# otherwise the "---" rule runs straight into the task's first heading.
if [ -n "$PROMPT_PREAMBLE" ]; then
  PROMPT_TEXT="${PROMPT_PREAMBLE}"$'\n\n'"$(cat "$PROMPT_FILE")"
else
  PROMPT_TEXT="$(cat "$PROMPT_FILE")"
fi
case "$PROMPT_PREAMBLE" in
  *"Verification boundary"*) echo "[dispatch] injected working-agreement + Xcode verification-boundary preamble (backend=$BACKEND)" >&2 ;;
  ?*) echo "[dispatch] injected working-agreement preamble (backend=$BACKEND)" >&2 ;;
esac
# [issue #50] Role prompts carry {{PROJECT_POLICY}} (the project's verify-tier meanings, risk
# triggers and round caps). The orchestrator normally renders it; fill any placeholder still
# left so a dispatched role never sees the raw token or a stale copy of the framework default.
case "$PROMPT_TEXT" in
  *'{{PROJECT_POLICY}}'*)
    PROMPT_TEXT="$(PROMPT_TEXT="$PROMPT_TEXT" python3 -c 'import os, sys
sys.path.insert(0, sys.argv[1])
import project_policy as p
sys.stdout.write(os.environ["PROMPT_TEXT"].replace("{{PROJECT_POLICY}}", p.render(p.load(sys.argv[2]))))' \
      "$DISPATCH_HERE/scripts" "$DISPATCH_PM_DIR")" \
      || { echo "[dispatch] could not render {{PROJECT_POLICY}} into the prompt" >&2; exit 2; } ;;
esac

# codex model slugs may carry an effort suffix (gpt-5.6-sol@low) — parsed per call so the
# fallback model can carry its own effort.
model_of()  { echo "${1%%@*}"; }
effort_of() { case "$1" in *@*) echo "${1##*@}" ;; *) echo "" ;; esac; }

# --- [0f/B4] Validate model slugs against MODELS.md before spending a dispatch -----------
# Four runs in the field died in 2-3 seconds on typo'd slugs — `deepseek/deepseek-v4-pro`
# and `deepseek-v4-pro` (missing the openrouter/ prefix), `openrouter/x-ai/grok-code-fast-1`
# (never in MODELS.md), `claude-sonnet-5` (MODELS.md defines sonnet = claude-sonnet-4.6).
# Each was logged as an ordinary task failure, so it could increment failure_count toward a
# Gate 2 that has nothing to do with the task. Exit 30 is the right code: "configuration
# problem, not task problem" — the PM skips to the next backend without touching
# failure_count. Under parallel fan-out a copy-pasted bad slug wastes N dispatches, not one.
# MODELS.md renders every slug in backticks in its tables; a missing MODELS.md skips the check.
MODELS_FILE="${MODELS_FILE:-$(dirname "$0")/MODELS.md}"
validate_model_slug() {
  local m; m="$(model_of "$1")"
  [ -n "$m" ] || return 0
  [ -r "$MODELS_FILE" ] || return 0          # framework copy missing — don't block the run
  grep -qF -- "\`$m\`" "$MODELS_FILE" && return 0
  echo "[dispatch] model slug '$m' is not listed in $MODELS_FILE." >&2
  echo "           Fix the slug in PLAN.md (a typo'd slug fails in seconds and pollutes failure_count)." >&2
  return 1
}
validate_model_slug "$MODEL" || exit 30
[ -n "$FALLBACK_MODEL" ] && { validate_model_slug "$FALLBACK_MODEL" || exit 30; }

# --- [issue #41] The escalation ladder must be real, not a label ------------------------
# Field audit (gamedaytastic, 307+ dispatches): `grep -c "tier_escalated\|backend_escalated\|
# backend_skipped" TASK_LOG.md` returned **0**. The ladder had never fired. `tier` was arg 7,
# "telemetry only", so the orchestrator picked a model directly and attached whatever tier
# string it liked — `standard` on sol@high (3 runs), `fast` on terra, `heavy` on sol@high, and
# no tier at all on 232 of 297. Because sol@high is defined as the TERMINAL rung, the burn gate
# guarding it had nothing to attach to: all 6 sol@high dispatches were first-attempt direct
# picks, 21.5M input tokens, ~37% of that ISO-week's codex burn.
#
# cost-report.sh already flagged those 6 as violations — after the tokens were spent. A
# detector with no preventer is a receipt, not a gate (#34). So the checks move here.
#
# MODELS.md is the single source of truth and is already parsed for slug validation
# ([0f/B4]); this reads the tier tables out of the same file rather than duplicating them.
tier_expected_model() {   # backend, tier -> base model slug for that rung ("" = unknown)
  local backend="$1" tier="$2"
  [ -r "$MODELS_FILE" ] || return 0
  case "$backend" in
    claude)   # prose, not a table: "fast/standard -> sonnet, heavy -> opus"
      case "$tier" in fast|standard) echo sonnet ;; heavy) echo opus ;; esac
      return 0 ;;
    codex)    _section="### Codex tier column" ;;
    opencode) _section="## OpenCode Tiers" ;;
    *) return 0 ;;
  esac
  # Scope to the named section so the "Previous Tier Models" table — same row shape, retained
  # for rollback — can never be mistaken for a live one.
  python3 -c "
import re,sys
sec,tier,path=sys.argv[1],sys.argv[2],sys.argv[3]
lines=open(path).read().splitlines()
try: start=next(i for i,l in enumerate(lines) if l.strip()==sec)
except StopIteration: sys.exit()
depth=sec.count('#')
for l in lines[start+1:]:
    if l.startswith('#') and (len(l)-len(l.lstrip('#'))) <= depth: break
    m=re.match(r'\|\s*\`'+re.escape(tier)+r'\`\s*\|\s*\`([^\`]+)\`',l)
    if m:
        print(m.group(1).split('@')[0]); break
" "$_section" "$tier" "$MODELS_FILE" 2>/dev/null
}

# A tier that does not select the model is decoration. Compare BASE slugs so codex's
# within-rung effort bumps (sol@low -> @medium -> @high, all the `heavy` rung) still match.
if [ -n "$TIER" ]; then
  EXPECTED_MODEL="$(tier_expected_model "$BACKEND" "$TIER")"
  # On the claude backend the alias and the pinned slug are one lane —
  # Docs/model-history.md § Field results: "One model, two names — the CLI alias `sonnet`
  # resolves to `claude-sonnet-5`".
  # PLAN.md tasks legitimately carry either, so normalise before comparing or the check
  # rejects correct dispatches.
  ACTUAL_MODEL="$(model_of "$MODEL")"
  if [ "$BACKEND" = claude ]; then
    case "$ACTUAL_MODEL" in
      claude-sonnet-*|sonnet) ACTUAL_MODEL=sonnet ;;
      claude-opus-*|opus)     ACTUAL_MODEL=opus ;;
      claude-haiku-*|haiku)   ACTUAL_MODEL=haiku ;;
      claude-fable-*|fable)   ACTUAL_MODEL=fable ;;
    esac
  fi
  if [ -n "$EXPECTED_MODEL" ] && [ "$ACTUAL_MODEL" != "$EXPECTED_MODEL" ]; then
    echo "[dispatch] tier/model mismatch: tier '$TIER' on backend '$BACKEND' is '$EXPECTED_MODEL'," >&2
    echo "           but the dispatch passed '$ACTUAL_MODEL'." >&2
    echo "           Re-resolve the model from MODELS.md for this tier, or pass the correct tier." >&2
    echo "           (issue #41: tier was a free-text label; 11 field runs contradicted MODELS.md.)" >&2
    exit 2
  fi
fi

# [issue #19] Promote the missing-tier warning to a refusal. It was a warning, and it was
# missing on 78% of runs, which is why cost-report.sh still cannot attribute cost by tier.
if [ -z "$TIER" ] && ! $READ_ONLY && [ "${DISPATCH_ALLOW_NO_TIER:-0}" != "1" ]; then
  echo "[dispatch] refusing a build dispatch with no tier (arg 7)." >&2
  echo "           Pass the task's current tier (fast|standard|heavy) — it now selects the" >&2
  echo "           model, not just the telemetry column. DISPATCH_ALLOW_NO_TIER=1 overrides." >&2
  exit 2
fi

# --- The codex sol@high burn gate, enforced where the tokens are actually spent ----------
# state.md asks the orchestrator to consult the ISO-week burn proxy and record it in a
# TASK_LOG cost_event. It was skipped 6 times out of 6. The figure is a sum over
# logs/cost.jsonl — a file this script already writes — so ask nobody: compute it, enforce
# the threshold, and stamp it into the run's own row. Self-evidencing by construction.
BURN_PROXY=""
codex_week_burn() {   # ISO-week codex token total from cost.jsonl (in + out + reasoning)
  python3 -c "
import json,sys,datetime
path=sys.argv[1]; wk=datetime.datetime.utcnow().isocalendar()[:2]; t=0
try: f=open(path)
except OSError: print(0); sys.exit()
for l in f:
    try: r=json.loads(l)
    except Exception: continue
    if r.get('backend')!='codex': continue
    ts=r.get('ts','')
    try: d=datetime.datetime.strptime(ts,'%Y-%m-%dT%H:%M:%SZ')
    except Exception: continue
    if d.isocalendar()[:2]!=wk: continue
    proxy=r.get('quota_proxy_tokens')
    if isinstance(proxy,(int,float)):
        t+=int(proxy); continue
    for k in ('input_tokens','output_tokens','reasoning_tokens'):
        v=r.get(k)
        if isinstance(v,(int,float)): t+=int(v)
print(t)" "${LOG_DIR}/cost.jsonl" 2>/dev/null || echo 0
}
burn_threshold() {    # codex_weekly_burn_threshold from PROJECT.md frontmatter, else default
  local pm project_md v
  pm="$(dirname "$LOG_DIR")"; project_md="$pm/PROJECT.md"
  if [ -r "$project_md" ]; then
    v="$(sed -n '/^---$/,/^---$/p' "$project_md" \
         | sed -n 's/^codex_weekly_burn_threshold:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)"
    [ -n "$v" ] && { echo "$v"; return 0; }
  fi
  echo 4000000   # MODELS.md § codex_weekly_burn_threshold default
}

if [ "$BACKEND" = codex ] && [ "$(effort_of "$MODEL")" = high ]; then
  if $READ_ONLY; then
    echo "[dispatch] refusing sol@high for a --read-only dispatch." >&2
    echo "           Read-only work (critic, reviewer, diagnosis) is cheap-tier work by rule" >&2
    echo "           (economy.md); the most expensive rung is never its lane." >&2
    exit 2
  fi
  # @high is the TERMINAL rung: heavy -> sol@low -> sol@medium -> (burn gate) -> sol@high.
  # A first-attempt @high is a category error — there is nothing to have escalated from.
  if [ "${DISPATCH_ALLOW_UNLADDERED_HIGH:-0}" != "1" ]; then
    PRIOR_20="$(python3 -c "
import json,sys
path,prompt=sys.argv[1],sys.argv[2]
try: f=open(path)
except OSError: print(0); sys.exit()
print(1 if any((lambda r: r and r.get('prompt')==prompt and r.get('exit')==20)(
    (lambda l: (json.loads(l) if l.strip().startswith('{') else None))(l)) for l in f) else 0)
" "${LOG_DIR}/cost.jsonl" "$(basename "$PROMPT_FILE")" 2>/dev/null || echo 1)"
    if [ "$PRIOR_20" != "1" ]; then
      echo "[dispatch] refusing a first-attempt sol@high (the heavy rung at @high)." >&2
      echo "           @high is the terminal rung, reached only by climbing the ladder on" >&2
      echo "           exit 20: heavy -> sol@low -> sol@medium -> (burn gate) -> sol@high." >&2
      echo "           No prior exit-20 run of $(basename "$PROMPT_FILE") is in cost.jsonl." >&2
      echo "           Start at the task's tier. DISPATCH_ALLOW_UNLADDERED_HIGH=1 overrides." >&2
      exit 2
    fi
  fi
  BURN_PROXY="$(codex_week_burn)"; BURN_LIMIT="$(burn_threshold)"
  echo "[dispatch] sol@high burn gate: ISO-week codex proxy ${BURN_PROXY} / threshold ${BURN_LIMIT}" >&2
  if [ "${BURN_PROXY:-0}" -ge "${BURN_LIMIT:-4000000}" ] 2>/dev/null; then
    echo "[dispatch] burn gate CLOSED — skipping the @high attempt." >&2
    echo "           Escalate to the next backend in builder_backends (backend_escalated)," >&2
    echo "           per MODELS.md § codex_weekly_burn_threshold. Log the skip reason." >&2
    exit 30
  fi
fi

# --- [issue #41] end of ladder/burn gate block ------------------------------------------
# Explicit end marker: selftest extracts this block by marker pair. Bounding it on /^fi$/
# silently truncated at the first block and three gates went untested — a check that cannot
# fail (#34). Do not remove; the selftest fails loudly if either marker goes missing.

# Logs anchor to the PM directory, not the caller's cwd or the prompt file's location (see
# the LOG_DIR resolution near the top, issue #17). This keeps cost.jsonl and run logs in one
# place no matter where the orchestrator invokes dispatch from or where a prompt was written.
# OPENCODE_DISPATCH_LOG_DIR overrides.
mkdir -p "$LOG_DIR"
# Per-run uniqueness (issue #5): the second-granularity timestamp alone collides when the same
# prompt is dispatched twice within one second (tier escalation, retries) and the fixed
# verifier-output path collides across concurrent --worktree dispatches. Suffix the PID so the
# logfile — and every temp path derived from it below (verifier output, captured builder
# output, per-backend event/result files) — is unique per invocation.
VERIFY_OUT="${LOG_FILE%.log}.verify.out"   # per-run, not the old shared ${LOG_DIR}/.verify.out
STALL_OUT="${LOG_FILE%.log}.lastout"       # captured builder stdout, used by the stall guard

# Active model — may switch to the fallback on an infra failure of the initial run.
ACTIVE_MODEL="$MODEL"

# Per-opencode-call wall-clock cap. A stalled model (e.g. a reasoning model burning its whole
# token budget on `reasoning` with no content/tool-call) otherwise hangs this call indefinitely
# — observed as a multi-hour no-op in logs/. On timeout, `timeout` exits 124, which flows through
# the same path as any non-zero opencode exit (fallback once, then a non-zero return to the PM),
# so a hang fails fast and cheap instead of stalling then needlessly escalating tiers. Override
# with OPENCODE_DISPATCH_TIMEOUT (seconds); 0 disables. No-op if `timeout` isn't on PATH.
DISPATCH_TIMEOUT="${OPENCODE_DISPATCH_TIMEOUT:-900}"
if [ "$DISPATCH_TIMEOUT" != "0" ] && command -v timeout >/dev/null 2>&1; then
  TIMEOUT_PREFIX=(timeout "$DISPATCH_TIMEOUT")
else
  TIMEOUT_PREFIX=()
fi

# --- Cost telemetry ---
# Append one structured record per dispatch to logs/cost.jsonl. Always-available signals
# (model, tier, attempts, verify result, exit, wall-clock) plus authoritative cost/token
# figures from opencode's local session store (~/.local/share/opencode/opencode.db): the
# `session` table records per-session cost (USD, as billed by OpenRouter) and token counts.
# We sum every session created in the target dir during this dispatch — that covers the
# primary run, --continue turns (same session), and a fallback-model rerun (second session).
# opencode's INFO logs do NOT carry usage, so the DB is the only reliable source.
# Never fatal — telemetry must not affect the dispatch exit code.
START_EPOCH="$(date +%s)"
ATTEMPTS_USED=1
ACCEPTANCE_STATE=""        # met | unmet | "" (no ACCEPTANCE line) — the builder's own claim
ACCEPTANCE_REASON=""
# Primary-reliability telemetry: the cost record's `model` field is ACTIVE_MODEL (what actually
# did the work, for correct cost attribution), which flips to the fallback on a primary infra
# failure — so a primary that fails and is rescued is otherwise invisible in cost.jsonl. Record
# the originally-requested primary and whether it needed rescuing so cost-report.sh can compute a
# per-primary failure rate (the qwen3-coder-flash question — MODELS.md fast tier).
FALLBACK_USED=false        # true once ACTIVE_MODEL switches to the fallback model
TIMED_OUT=false            # true once any builder turn hit DISPATCH_TIMEOUT
STALL_RETRIES_USED=0       # count of silent-stall same-model retries the primary needed
OPENCODE_DB="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}"
DIR_ABS="$(cd "$DIR" 2>/dev/null && pwd || echo "$DIR")"

# --- Worktree isolation: builders never touch the live checkout ---
BUILDER_ENV=(env -u PM_ORCHESTRATOR_TOKEN -u PM_ORCHESTRATOR_SESSION -u PM_ORCHESTRATOR_PROVIDER -u PM_DIR)
# Every dispatched run is gh-unauthenticated, read-only roles included: the read-only check
# compares the tree, so it cannot see a push, a PR or an issue comment.
BUILDER_GH_DIR="$(mktemp -d)"
BUILDER_ENV+=( -u GH_TOKEN -u GITHUB_TOKEN GH_CONFIG_DIR="$BUILDER_GH_DIR")
if [ -n "$WORKTREE_BRANCH" ]; then
  WT_ROOT="$(dirname "$DIR_ABS")/$(basename "$DIR_ABS")-worktrees"
  WT_PATH="${WT_ROOT}/$(worktree_dirname "$WORKTREE_BRANCH")"
  # If the branch is already checked out in some worktree (re-dispatch, review fixup on the
  # same PR branch under a different prompt name), reuse that path — `worktree add` would
  # hard-fail on an already-checked-out branch (issue #2).
  EXISTING_WT="$(git -C "$DIR_ABS" worktree list --porcelain 2>/dev/null \
    | awk -v b="branch refs/heads/${WORKTREE_BRANCH}" '/^worktree /{p=substr($0,10)} $0==b{print p; exit}')"
  if [ -n "$EXISTING_WT" ]; then
    WT_PATH="$EXISTING_WT"
  elif [ -d "$WT_PATH" ]; then
    # [issue #45] The path exists but the branch is checked out nowhere, so whatever is there
    # is NOT this branch (a sanitised-name collision such as a/b vs a-b, a detached or foreign
    # checkout, a stale directory). Reusing it would silently build on the wrong branch —
    # refuse instead; this is the check that can fail.
    WT_HAS="$(git -C "$WT_PATH" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "<no branch>")"
    if [ "$WT_HAS" != "$WORKTREE_BRANCH" ]; then
      echo "[dispatch] worktree path $WT_PATH exists but holds '$WT_HAS', not '$WORKTREE_BRANCH'." >&2
      echo "           Refusing to reuse it (issue #45). Remove it, or pick a distinct branch name." >&2
      exit 2
    fi
  else
    mkdir -p "$WT_ROOT"
    if git -C "$DIR_ABS" show-ref --verify --quiet "refs/heads/${WORKTREE_BRANCH}"; then
      git -C "$DIR_ABS" worktree add "$WT_PATH" "$WORKTREE_BRANCH" >&2 \
        || { echo "[dispatch] worktree add failed (branch ${WORKTREE_BRANCH})" >&2; exit 1; }
    else
      git -C "$DIR_ABS" worktree add -b "$WORKTREE_BRANCH" "$WT_PATH" >&2 \
        || { echo "[dispatch] worktree add -b failed (branch ${WORKTREE_BRANCH})" >&2; exit 1; }
    fi
  fi
  DIR="$WT_PATH"
  DIR_ABS="$WT_PATH"
  RUN_REPO_PATH="$WT_PATH"
  echo "[dispatch] worktree: $WT_PATH (branch ${WORKTREE_BRANCH})" >&2

  # Builders must not push or open PRs (issue #3) — the PM owns PR opening (dispatch.md).
  # Enforce structurally, not by prompt: gh is already unauthenticated (BUILDER_ENV above);
  # also poison this worktree's pushurl so `git push` fails fast. The pushurl is per-worktree config, so the live checkout and other worktrees
  # are unaffected; the PM pushes from the live checkout (`git -C <project-dir> push origin
  # <branch>`) or unsets it first (`git -C <wt> config --worktree --unset remote.origin.pushurl`).
  git -C "$WT_PATH" config extensions.worktreeConfig true 2>/dev/null || true
  git -C "$WT_PATH" config --worktree remote.origin.pushurl \
    "https://invalid.invalid/push-disabled-by-dispatch" 2>/dev/null \
    || echo "[dispatch] warning: could not poison pushurl; builder may be able to push" >&2
fi

# HEAD at dispatch start — used to detect builder self-commits when salvaging a run whose
# process exited non-zero after completing the work (issue #1).
HEAD_BEFORE="$(git -C "$DIR_ABS" rev-parse HEAD 2>/dev/null || true)"

emit_cost() {
  local code="$1" end_epoch dur verify_passed row cost_usd in_tok out_tok cache_tok cache_new_tok reason_tok quota_tok
  end_epoch="$(date +%s)"
  dur=$(( end_epoch - START_EPOCH ))
  if [ -z "$VERIFY_CMD" ]; then
    verify_passed=null   # no verifier configured — exit 0 means "opencode ran", not "verified"
  elif [ "$code" -eq 0 ] || [ "$code" -eq 22 ]; then
    verify_passed=true   # 22: the verifier passed; the builder reported acceptance unmet
  else
    verify_passed=false
  fi
  # [issues #21, #58] What a green covers, and what the builder said about acceptance.
  local verify_scope=verify_cmd acceptance=null
  { $READ_ONLY || [ -z "$VERIFY_CMD" ]; } && verify_scope=none
  [ -n "$ACCEPTANCE_STATE" ] && acceptance="\"$ACCEPTANCE_STATE\""
  cost_usd=null; in_tok=null; out_tok=null; cache_tok=null; cache_new_tok=null; reason_tok=null
  case "$BACKEND" in
    opencode)
      if command -v sqlite3 >/dev/null 2>&1 && [ -r "$OPENCODE_DB" ]; then
        row="$(sqlite3 -separator '|' "$OPENCODE_DB" \
          "select round(coalesce(sum(cost),0),6), coalesce(sum(tokens_input),0), coalesce(sum(tokens_output+tokens_reasoning),0), coalesce(sum(tokens_cache_read),0) \
           from session where directory='${DIR_ABS//\'/\'\'}' and time_created >= ${START_EPOCH}000;" 2>/dev/null)"
        if [ -n "$row" ]; then
          IFS='|' read -r cost_usd in_tok out_tok cache_tok <<< "$row"
        fi
      fi ;;
    codex)
      # Sum turn.completed usage across the fresh run and every resume turn. Subscription
      # lane: cost_usd stays null; tokens are the weekly-quota burn proxy (see MODELS.md).
      if [ -r "$CODEX_EVENTS" ]; then
        row="$(python3 -c "
import json,sys
i=o=c=r=0
for l in open(sys.argv[1]):
    try: e=json.loads(l)
    except Exception: continue
    if e.get('type')=='turn.completed':
        u=e.get('usage',{})
        i+=max(u.get('input_tokens',0)-u.get('cached_input_tokens',0),0); o+=u.get('output_tokens',0)
        c+=u.get('cached_input_tokens',0); r+=u.get('reasoning_output_tokens',0)
print(f'{i}|{o}|{c}|{r}')" "$CODEX_EVENTS" 2>/dev/null)"
        [ -n "$row" ] && IFS='|' read -r in_tok out_tok cache_tok reason_tok <<< "$row"
      fi ;;
    claude)
      # Subscription lane: sum usage from each result JSON; cost_usd stays null.
      if [ -r "$CLAUDE_RESULTS" ]; then
        row="$(python3 -c "
import json,sys
d=json.JSONDecoder(); s=open(sys.argv[1]).read(); i=o=c=w=0; pos=0
while pos < len(s):
    s2=s[pos:].lstrip()
    if not s2: break
    pos=len(s)-len(s2)
    try: obj,end=d.raw_decode(s,pos)
    except Exception: break
    pos=end
    u=obj.get('usage',{}) if isinstance(obj,dict) else {}
    i+=u.get('input_tokens',0); o+=u.get('output_tokens',0)
    c+=u.get('cache_read_input_tokens',0); w+=u.get('cache_creation_input_tokens',0) or 0
print(f'{i}|{o}|{c}|{w}')" "$CLAUDE_RESULTS" 2>/dev/null)"
        [ -n "$row" ] && IFS='|' read -r in_tok out_tok cache_tok cache_new_tok <<< "$row"
      fi ;;
  esac
  quota_tok=null
  if [[ "$in_tok" =~ ^[0-9]+$ ]] && [[ "$out_tok" =~ ^[0-9]+$ ]]; then
    quota_tok=$((in_tok + out_tok))
  fi
  printf '{"ts":"%s","role":"%s","backend":"%s","prompt":"%s","model":"%s","primary_model":"%s","fallback_used":%s,"stall_retries":%s,"timed_out":%s,"tier":%s,"attempts":%s,"verify_passed":%s,"verify_scope":"%s","acceptance":%s,"exit":%s,"duration_s":%s,"cost_usd":%s,"input_tokens":%s,"output_tokens":%s,"cache_read_tokens":%s,"cache_creation_tokens":%s,"reasoning_tokens":%s,"burn_proxy":%s,"quota_proxy_tokens":%s,"log":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${PM_ROLE:-opencode}" "$BACKEND" "$(basename "$PROMPT_FILE")" "$ACTIVE_MODEL" \
    "$MODEL" "$FALLBACK_USED" "${STALL_RETRIES_USED:-0}" "$TIMED_OUT" \
    "$([ -n "$TIER" ] && printf '"%s"' "$TIER" || echo null)" \
    "${ATTEMPTS_USED:-1}" "$verify_passed" "$verify_scope" "$acceptance" "$code" "$dur" \
    "${cost_usd:-null}" "${in_tok:-null}" "${out_tok:-null}" "${cache_tok:-null}" "${cache_new_tok:-null}" "${reason_tok:-null}" \
    "${BURN_PROXY:-null}" "$quota_tok" \
    "$(basename "$LOG_FILE")" | python3 "$DISPATCH_HERE/scripts/append-cost.py" "$LOG_DIR" || echo "[dispatch] cost telemetry append failed" >&2
}

# [issue #49] Every builder invocation ends its options with `--` before the prompt/message.
# Rendered prompts (prompts/*.md) begin with `---` frontmatter, and all three CLIs parsed that
# bare positional as an option: codex "unexpected argument '---...'", claude "unknown option",
# opencode printed usage — every backend failed before the model ran. `--` is honoured by all
# three (codex exec / exec resume, claude -p, opencode run; verified against codex-cli 0.157,
# Claude Code 2.1.283, opencode 1.17.18). Stdin is NOT used for the prompt: codex keeps
# `< /dev/null` (issue #10), and codex appends piped stdin to the prompt anyway.
run_opencode_fresh() {
  local model="$1"
  # Fresh session seeded with the task prompt file.
  "${TIMEOUT_PREFIX[@]}" "${BUILDER_ENV[@]}" opencode run \
    --model "$model" \
    --print-logs --log-level INFO \
    --dir "$DIR" \
    --dangerously-skip-permissions \
    -- "$PROMPT_TEXT" \
    < /dev/null 2>> "$LOG_FILE"
}

run_opencode_continue() {
  local model="$1" message="$2"
  # Continue the most recent session in DIR with a new message. DIR is the task's own
  # worktree (--worktree), so opencode's per-directory session store makes "most recent
  # session in DIR" unambiguous even with many dispatches in flight.
  "${TIMEOUT_PREFIX[@]}" "${BUILDER_ENV[@]}" opencode run \
    --continue \
    --model "$model" \
    --print-logs --log-level INFO \
    --dir "$DIR" \
    --dangerously-skip-permissions \
    -- "$message" \
    < /dev/null 2>> "$LOG_FILE"
}

# --- codex backend ---
# JSONL events accumulate in $CODEX_EVENTS across the fresh run and every resume turn;
# emit_cost sums all turn.completed usage records. thread.started supplies the thread id
# used by `codex exec resume` for the verify feedback loop.
CODEX_EVENTS="${LOG_FILE%.log}.codex-events.jsonl"
CODEX_THREAD_ID=""

codex_effort_args() {
  local eff; eff="$(effort_of "$1")"
  [ -n "$eff" ] && printf -- '-c\nmodel_reasoning_effort=%s\n' "$eff"
}

codex_postrun() {
  # Accumulate this turn's events, capture the thread id, and echo every agent message to
  # stdout so the PM sees the builder's report like it does with opencode.
  # [0f/B5] The turn file used to be appended to BOTH $CODEX_EVENTS and $LOG_FILE and then
  # left on disk, so every codex run stored its full event JSONL three times. Measured in
  # the field: 221 orphaned .turn files, 25 MB of pure duplication, and a 91 MB logs/ dir.
  # The events file is the machine-readable copy; $LOG_FILE is meant to stay human-readable.
  # Set DISPATCH_KEEP_TURN_FILES=1 to retain the per-turn files while debugging a run.
  cat "$CODEX_EVENTS.turn" >> "$CODEX_EVENTS" 2>/dev/null
  # Builder's report goes to stdout (like opencode's assistant output).
  python3 -c "
import json,sys
for l in open(sys.argv[1]):
    try: e=json.loads(l)
    except Exception: continue
    if e.get('type')=='item.completed' and e.get('item',{}).get('type')=='agent_message':
        print(e['item'].get('text',''))" "$CODEX_EVENTS.turn" 2>/dev/null || true
  local tid
  tid="$(python3 -c "
import json,sys
tid=''
for l in open(sys.argv[1]):
    try: e=json.loads(l)
    except Exception: continue
    if e.get('type')=='thread.started': tid=e.get('thread_id','')
print(tid)" "$CODEX_EVENTS.turn" 2>/dev/null || true)"
  [ -n "$tid" ] && CODEX_THREAD_ID="$tid"
  [ "${DISPATCH_KEEP_TURN_FILES:-0}" = "1" ] || rm -f "$CODEX_EVENTS.turn"
}

# Sandbox stays `workspace-write` (least privilege — no network-home-service widening), plus
# ONE narrow grant: the git directory as a writable_root. workspace-write blocks writes to the
# git store (index/refs/objects) — even when .git is inside the workspace — so a builder cannot
# `git commit` its own work; for a --worktree dispatch it's structurally worse, since the
# worktree only holds a gitdir *pointer* and the real store is the MAIN repo's .git, entirely
# outside the sandboxed workspace. Without this, codex produced correct-but-UNCOMMITTED work
# (observed 2026-07-15, hometastic T086/T087 — the orchestrator committed by hand). Granting the
# git common dir is sufficient and minimal: verified 2026-07-15 that a *signed* commit then
# succeeds (SSH signing reads the key FILE — no agent, no network). NOT full-access: codex still
# can't touch the home dir or reach services, and it doesn't need to — dispatch.sh runs the
# verify-cmd OUTSIDE the sandbox, so codex never has to run the build/test toolchain itself.
# `git --git-common-dir` resolves to the main .git for a worktree and to <repo>/.git otherwise;
# both need the grant. `exec resume` has no `-s` but accepts `-c`, so both paths pass it via -c.
# The git common dir is always granted (self-commit, above). CODEX_EXTRA_WRITABLE_ROOTS
# (issue #7) lets the PM add narrow extra writable roots per task so an in-sandbox verify can
# succeed where workspace-write otherwise denies the writes — for iOS/Xcode tasks that means
# the SwiftPM cache (e.g. ~/Library/Caches/org.swift.swiftpm) and the DerivedData root, passed
# as a colon-separated list of ABSOLUTE paths. Keep it least-privilege: name the specific cache
# dirs, not $HOME/Library. CAVEAT: CoreSimulatorService is a Mach service, NOT a filesystem
# path — it cannot be granted under workspace-write (only full-access, which is rejected here),
# so simulator-dependent tests still can't run inside the sandbox. This grant only unblocks
# compile / SwiftPM-cache / DerivedData writes so the builder can iterate against build errors;
# dispatch.sh's out-of-sandbox verify (run_verify) remains the correctness gate for sim tests.
codex_writable_roots_arg() {
  local gc roots=() r json
  gc="$(git -C "$DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
  [ -n "$gc" ] && roots+=("$gc")
  if [ -n "${CODEX_EXTRA_WRITABLE_ROOTS:-}" ]; then
    # [0f/B1] Split on colon AND space. PROJECT.md documents this var as
    # "space/colon-separated" and its worked example uses a space, but this loop split on
    # ":" only — so a space-separated value became ONE path containing a space, a directory
    # that does not exist, and the grant silently did nothing. That is the grant issue #7
    # was closed to provide, so #7 may never have taken effect in the field; it is also the
    # most likely mechanical cause of issue #12 (builders substituting `swift parse` for a
    # real build because they could not write the SwiftPM cache / DerivedData).
    local IFS=': '
    for r in $CODEX_EXTRA_WRITABLE_ROOTS; do [ -n "$r" ] && roots+=("$r"); done
  fi
  [ ${#roots[@]} -eq 0 ] && return 0
  json="$(printf '"%s",' "${roots[@]}")"
  printf -- '-c\nsandbox_workspace_write.writable_roots=[%s]\n' "${json%,}"
}

# --- [0d / issue #10] First-event watchdog -----------------------------------------------
# `codex exec` reads stdin when stdin is not a TTY, to append to the prompt. Invoked from a
# non-interactive context whose stdin is an open pipe that never closes (Claude Code's Bash
# tool today; `ssh host "cmd"` under the remote-builder phase), codex blocks forever BEFORE
# the turn begins. The issue-#4 stall guard cannot see it: no event is ever emitted, and the
# OS considers the process actively reading rather than idle. Field evidence: a critic
# dispatch that ran 7200 s with 0 input and 0 output tokens, plus 5 zero-byte .turn files.
#
# Primary fix is `< /dev/null` on every codex invocation below. This watchdog is the belt to
# that suspenders: if no event has been written after CODEX_FIRST_EVENT_TIMEOUT seconds the
# turn never started, so kill it now instead of burning the full DISPATCH_TIMEOUT. Set the
# timeout to 0 to disable.
codex_watchdog() {
  local pid="$1" secs="${CODEX_FIRST_EVENT_TIMEOUT:-60}"
  [ "$secs" = "0" ] && return 0
  sleep "$secs"
  if kill -0 "$pid" 2>/dev/null && [ ! -s "$CODEX_EVENTS.turn" ]; then
    echo "[dispatch] codex emitted no events in ${secs}s — turn never began (issue #10); aborting run." >&2
    echo "[dispatch] --- codex first-event watchdog fired at $(date) ---" >> "$LOG_FILE"
    kill -TERM "$pid" 2>/dev/null
  fi
}

# Run a codex command in the background under the watchdog and return its exit code.
# Backgrounding is what makes the watchdog possible; `wait` preserves the exit status
# exactly as the foreground form did, so every caller's error handling is unchanged.
# CODEX_RUN_CWD (optional) — run the command from this directory. `exec` in the subshell
# means $! is codex's own pid, so the watchdog kills the right process. Redirections live
# here rather than at the call sites so the watchdog's own message still reaches the real
# stderr instead of being swallowed into $LOG_FILE.
codex_supervised() {
  : > "$CODEX_EVENTS.turn"
  ( if [ -n "${CODEX_RUN_CWD:-}" ]; then cd "$CODEX_RUN_CWD" || exit 1; fi; exec "$@" ) \
    < /dev/null > "$CODEX_EVENTS.turn" 2>> "$LOG_FILE" &
  local cpid=$!
  codex_watchdog "$cpid" &
  local wpid=$!
  wait "$cpid"; local ec=$?
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  return $ec
}

run_codex_fresh() {
  local spec="$1" args=()
  while IFS= read -r a; do args+=("$a"); done < <(codex_effort_args "$spec")
  while IFS= read -r a; do args+=("$a"); done < <(codex_writable_roots_arg)
  CODEX_RUN_CWD="" codex_supervised \
    "${TIMEOUT_PREFIX[@]}" "${BUILDER_ENV[@]}" codex exec \
    --json -C "$DIR" -s workspace-write --skip-git-repo-check \
    -c sandbox_workspace_write.network_access=true \
    -m "$(model_of "$spec")" "${args[@]}" \
    -- "$PROMPT_TEXT"
  local ec=$?
  codex_postrun
  return $ec
}

run_codex_continue() {
  local spec="$1" message="$2" args=()
  [ -z "$CODEX_THREAD_ID" ] && { echo "[dispatch] codex: no thread id to resume" >&2; return 1; }
  while IFS= read -r a; do args+=("$a"); done < <(codex_effort_args "$spec")
  while IFS= read -r a; do args+=("$a"); done < <(codex_writable_roots_arg)
  # `exec resume` takes no -C/-s and runs in the CALLER's cwd (verified e2e 2026-07-15 —
  # it does NOT restore the thread's original cwd), so cd into the target dir explicitly.
  CODEX_RUN_CWD="$DIR" codex_supervised \
    "${TIMEOUT_PREFIX[@]}" "${BUILDER_ENV[@]}" codex exec resume "$CODEX_THREAD_ID" \
      --json --skip-git-repo-check \
      -c sandbox_workspace_write.network_access=true \
      -m "$(model_of "$spec")" "${args[@]}" \
      -- "$message"
  local ec=$?
  codex_postrun
  return $ec
}

# --- claude backend (subscription auth only — ANTHROPIC_API_KEY stripped) ---
# Result JSON (usage, session_id, total_cost_usd) accumulates in $CLAUDE_RESULTS; the
# session id feeds `claude -p --resume` for the verify feedback loop.
CLAUDE_RESULTS="${LOG_FILE%.log}.claude-results.jsonl"
CLAUDE_SESSION_ID=""

claude_postrun() {
  cat "$CLAUDE_RESULTS.turn" >> "$CLAUDE_RESULTS" 2>/dev/null
  python3 -c "
import json,sys
try: r=json.load(open(sys.argv[1]))
except Exception: sys.exit()
print(r.get('result',''))" "$CLAUDE_RESULTS.turn" 2>/dev/null || true
  local sid
  sid="$(python3 -c "
import json,sys
try: r=json.load(open(sys.argv[1]))
except Exception: sys.exit()
print(r.get('session_id',''))" "$CLAUDE_RESULTS.turn" 2>/dev/null || true)"
  [ -n "$sid" ] && CLAUDE_SESSION_ID="$sid"
}

# `sonnet@low` -> `--effort low`. No suffix leaves the CLI's own default.
claude_effort_args() {
  local eff; eff="$(effort_of "$1")"
  [ -n "$eff" ] && printf -- '--effort\n%s\n' "$eff"
}

run_claude_fresh() {
  local spec="$1" args=()
  while IFS= read -r a; do args+=("$a"); done < <(claude_effort_args "$spec")
  ( cd "$DIR" && "${TIMEOUT_PREFIX[@]}" "${BUILDER_ENV[@]}" env -u ANTHROPIC_API_KEY claude \
      -p --output-format json \
      --model "$(model_of "$spec")" "${args[@]}" \
      --dangerously-skip-permissions \
      -- "$PROMPT_TEXT" ) \
    < /dev/null > "$CLAUDE_RESULTS.turn" 2>> "$LOG_FILE"
  local ec=$?
  claude_postrun
  return $ec
}

run_claude_continue() {
  local spec="$1" message="$2" args=()
  [ -z "$CLAUDE_SESSION_ID" ] && { echo "[dispatch] claude: no session id to resume" >&2; return 1; }
  while IFS= read -r a; do args+=("$a"); done < <(claude_effort_args "$spec")
  ( cd "$DIR" && "${TIMEOUT_PREFIX[@]}" "${BUILDER_ENV[@]}" env -u ANTHROPIC_API_KEY claude \
      -p --output-format json --resume "$CLAUDE_SESSION_ID" \
      --model "$(model_of "$spec")" "${args[@]}" \
      --dangerously-skip-permissions \
      -- "$message" ) \
    < /dev/null > "$CLAUDE_RESULTS.turn" 2>> "$LOG_FILE"
  local ec=$?
  claude_postrun
  return $ec
}

run_builder_fresh()    { "run_${BACKEND}_fresh" "$@"; }
run_builder_continue() { "run_${BACKEND}_continue" "$@"; }

# Run a builder turn in THIS shell, save its human report, then replay it to both the run log
# and the caller's stdout. Do not turn this into `| tee`: codex_postrun/claude_postrun set the
# session id used by verify resumes, and a pipeline would strand that state in a subshell.
# The caller chooses the output path; the fresh stall guard deliberately reuses STALL_OUT so
# each silent retry overwrites the prior attempt and `[ -s "$STALL_OUT" ]` remains meaningful.
TURN_NUMBER=0
BACKEND_UNAVAILABLE=""
capture_builder_turn() {
  local model="$1" out="$2" ec log_mark events_mark
  shift 2
  TURN_NUMBER=$((TURN_NUMBER + 1))
  BACKEND_UNAVAILABLE=""
  echo "[dispatch] --- $model turn $TURN_NUMBER stdout ($(date)) ---" >> "$LOG_FILE"
  log_mark="$(wc -c < "$LOG_FILE" | tr -d ' ')"
  events_mark=0
  [ -f "$CODEX_EVENTS" ] && events_mark="$(wc -c < "$CODEX_EVENTS" | tr -d ' ')"
  rm -f "$CLAUDE_RESULTS.turn"
  "$@" > "$out"; ec=$?
  [ "$ec" -eq 124 ] && TIMED_OUT=true
  # Classify BEFORE the report is appended to the log: everything after log_mark is this
  # turn's backend stderr, never the builder's own prose.
  if [ "$ec" -ne 0 ] || [ ! -s "$out" ]; then
    BACKEND_UNAVAILABLE="$(backend_unavailable_signal "$log_mark" "$events_mark")"
  fi
  cat "$out" >> "$LOG_FILE"
  cat "$out"
  return "$ec"
}

# --- [issue #51] Backend availability comes from the backend, never from a handoff -------
# Field case (gamedaytastic, 2026-09-24): a handoff said "Codex quota is exhausted"; the quota
# had reset; the orchestrator routed a critique and a build to metered opencode on the
# strength of that sentence. The deeper gap was here: a quota / rate-limit / auth failure
# DURING a run exited 1 — an ordinary task failure that burns failure_count toward Gate 2 —
# so the only "signal" that a backend was out was prose somebody wrote down. Now a failed or
# silent turn is classified from the backend's own diagnostics, and a quota/auth refusal
# exits 30 (backend unavailable) so the orchestrator skips to the next backend on live
# evidence. The next dispatch re-asks the backend; nothing is cached or carried forward.
#
# Sources scanned — never the builder's report, which may legitimately discuss rate limits:
#   - this turn's stderr (the log bytes written after log_mark), error-level lines only
#   - codex: `error` / `turn.failed` events appended to $CODEX_EVENTS after events_mark
#   - claude: the turn's result JSON, only when it says is_error
# A cheap pre-flight probe is deliberately NOT used: no backend exposes remaining quota
# without spending a turn, and an auth-only probe (e.g. `codex login status`) cannot see
# quota at all — the first real turn IS the probe, and it costs nothing when refused.
backend_unavailable_signal() {
  python3 - "$LOG_FILE" "$1" "$CODEX_EVENTS" "$2" "$CLAUDE_RESULTS.turn" <<'PY' 2>/dev/null || true
import json, re, sys
log, log_mark, events, events_mark, claude_turn = sys.argv[1:6]
QUOTA = re.compile(
    r"usage[ _-]?limit|quota|rate[ _-]?limit|too many requests|insufficient[ _](?:credits|quota|balance|funds)"
    r"|credit balance|out of credits|limit (?:reached|exceeded)|\b(?:401|402|429)\b"
    r"|unauthori[sz]ed|not (?:logged|signed) in|please (?:run )?/?log ?in|invalid api key"
    r"|authentication (?:failed|required|error)", re.IGNORECASE)
ERRORISH = re.compile(r"\berror\b|\bfail(?:ed|ure)?\b|\bdenied\b|exceeded|limit", re.IGNORECASE)
def tail(path, mark):
    try:
        with open(path, "rb") as stream:
            stream.seek(int(mark or 0))
            return stream.read().decode("utf-8", "replace")
    except (OSError, ValueError):
        return ""
candidates = []
for line in tail(log, log_mark).splitlines():
    if line.startswith("[dispatch]") or " INFO " in line or line.startswith("INFO"):
        continue
    if ERRORISH.search(line):
        candidates.append(line)
for line in tail(events, events_mark).splitlines():
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if event.get("type") == "error":
        candidates.append(str(event.get("message", "")))
    elif event.get("type") == "turn.failed":
        error = event.get("error")
        candidates.append(str(error.get("message", "") if isinstance(error, dict) else error))
try:
    result = json.load(open(claude_turn))
except (OSError, ValueError):
    result = None
if isinstance(result, dict) and result.get("is_error"):
    candidates.append(" ".join(str(result.get(key, "")) for key in ("result", "api_error_status", "subtype")))
for text in candidates:
    if QUOTA.search(text):
        print(" ".join(text.split())[:300])
        break
PY
}

# A failed turn with a quota/auth signal is "backend unavailable" (30), not a task failure.
finish_failed_turn() {
  if [ -n "${BACKEND_UNAVAILABLE:-}" ]; then
    echo "[dispatch] backend unavailable: $BACKEND refused the run (quota/rate-limit/auth): $BACKEND_UNAVAILABLE" >&2
    echo "[dispatch] --- backend unavailable (exit 30) at $(date): $BACKEND_UNAVAILABLE ---" >> "$LOG_FILE"
    finish 30
  fi
  finish 1
}

# --- Silent-stall guard (issue #4) ---
# Intermittent OpenRouter/init stalls: the builder loads config, logs `init`, then produces
# NO assistant/tool output and exits non-zero ~60s later. The old flow then burned the
# fallback model on the same dead window (which stalled identically) and reported a whole
# cycle of zero work. Field evidence: an immediate re-dispatch of the SAME model succeeded.
# So: capture the fresh run's stdout (which for every backend is the builder's assistant
# report — empty means it never spoke), and when a run exits non-zero having produced no
# output, treat it as an infra stall and re-run the same model immediately, up to
# STALL_RETRIES times, before falling through to the fallback. A true no-exit hang is still
# bounded by DISPATCH_TIMEOUT (the `timeout` wrapper) above.
# The redirect+cat (not a pipe) keeps run_*_fresh in the current shell so the backend session
# state it sets (CODEX_THREAD_ID / CLAUDE_SESSION_ID, needed by the verify-resume loop) is
# preserved. Override count with OPENCODE_DISPATCH_STALL_RETRIES; 0 restores the old behavior.
STALL_RETRIES="${OPENCODE_DISPATCH_STALL_RETRIES:-1}"
run_fresh_stall_guarded() {
  local m="$1" tries=0 ec
  while :; do
    capture_builder_turn "$m" "$STALL_OUT" run_builder_fresh "$m"; ec=$?

    # The builder spoke: its exit code means what it says.
    [ -s "$STALL_OUT" ] && return "$ec"

    # [issue #51] Silent because the backend refused (quota/rate-limit/auth): a same-model
    # retry would be refused identically. Report it; the caller exits 30.
    if [ -n "$BACKEND_UNAVAILABLE" ]; then
      [ "$ec" -eq 0 ] && ec=1
      return "$ec"
    fi

    # Killed by DISPATCH_TIMEOUT, not stalled. `claude -p --output-format json` prints only when
    # it finishes, so a run cut off mid-task is silent too; re-running it from scratch would
    # spend the whole cap again on a half-edited tree. Leave it to the fallback / the PM.
    if [ "$ec" -eq 124 ]; then
      echo "[dispatch] $m hit the ${DISPATCH_TIMEOUT}s wall-clock cap with no output — timed out, not a stall; no same-model retry." >&2
      echo "[dispatch] --- $m timed out after ${DISPATCH_TIMEOUT}s at $(date) ---" >> "$LOG_FILE"
      return "$ec"
    fi

    # [0f/B3] It produced NOTHING. Previously an exit 0 here returned success, and with no
    # verify-cmd configured dispatch.sh went straight to `finish 0` — so a run that did no
    # work at all was recorded as a completed task and the PM, which is told to branch on
    # the exit code, moved on. A silent run is an infra failure whatever it exited with:
    # retry the same model (field evidence: an immediate re-dispatch of the same model
    # succeeds), then report failure so the fallback and the PM error branch both engage.
    if [ "$tries" -lt "$STALL_RETRIES" ]; then
      tries=$((tries + 1))
      STALL_RETRIES_USED=$((STALL_RETRIES_USED + 1))
      echo "[dispatch] $m exited $ec with no output — infra/OpenRouter stall; immediate same-model retry ($tries/$STALL_RETRIES)." >&2
      echo "[dispatch] --- $m silent-stall retry $tries at $(date) ---" >> "$LOG_FILE"
      continue
    fi

    if [ "$ec" -eq 0 ]; then
      echo "[dispatch] $m exited 0 but produced no output — treating as an infra failure, not a completed task." >&2
      echo "[dispatch] --- $m empty-output exit 0 reclassified as failure at $(date) ---" >> "$LOG_FILE"
      return 1
    fi
    return "$ec"
  done
}

run_verify() {
  # Run the verifier in the target dir; tee combined output to the logfile. Returns its exit.
  echo "[dispatch] --- verify: $VERIFY_CMD ($(date)) ---" >> "$LOG_FILE"
  ( cd "$DIR" && bash -c "$VERIFY_CMD" ) > "$VERIFY_OUT" 2>&1
  local vec=$?
  cat "$VERIFY_OUT" >> "$LOG_FILE"
  return $vec
}

finish() {
  local code="$1"
  emit_cost "$code"
  if [ "$code" -ne 0 ]; then
    echo "[dispatch] failed (exit $code). Last 40 log lines:" >&2
    tail -n 40 "$LOG_FILE" >&2
  fi
  echo "[dispatch] full log: $LOG_FILE" >&2
  [ -f "$CODEX_EVENTS" ] && echo "[dispatch] codex events: $CODEX_EVENTS" >&2
  [ -f "$CLAUDE_RESULTS" ] && echo "[dispatch] claude results: $CLAUDE_RESULTS" >&2
  exit "$code"
}

# --- [issues #21, #58] The builder's acceptance line ---------------------------------------
# gamedaytastic T073: the builder reported plainly that the spec's red-first proof could not be
# run, and dispatch still printed "verify passed" and exited 0 — its report was prose nobody
# parsed. The preamble now asks every build turn to end with `ACCEPTANCE: MET` or
# `ACCEPTANCE: UNMET — <why>`; the LAST such line across all of the run's turns wins (a later
# turn may resolve an earlier UNMET, or a verify-fix turn may not repeat it). A run whose
# builder said UNMET never exits 0: it exits 22 (see finish_build). Markdown decoration around
# the line (`**`, backticks, a quote marker) is tolerated. A claim of MET is recorded but proves
# nothing — the merge gate is where acceptance is observed.
note_acceptance() {
  local line
  [ -s "$1" ] || return 0
  line="$(grep -E '^[[:space:]>*`_]*ACCEPTANCE[*`_]*:[[:space:]*`_]*(UN)?MET([^A-Za-z]|$)' "$1" | tail -n 1)"
  [ -n "$line" ] || return 0
  case "$line" in
    *UNMET*)
      ACCEPTANCE_STATE=unmet
      ACCEPTANCE_REASON="$(printf '%s' "$line" | sed -E 's/^.*UNMET[^A-Za-z0-9]*//' | cut -c1-300)" ;;
    *) ACCEPTANCE_STATE=met; ACCEPTANCE_REASON="" ;;
  esac
}

# A build run that got this far is green on its verify-cmd (or had none). The builder's own
# UNMET turns that into exit 22: not green, not a failure — the orchestrator routes it
# (.claude/rules/dispatch.md, exit table).
finish_build() {
  if [ "$ACCEPTANCE_STATE" = unmet ]; then
    echo "[dispatch] acceptance UNMET (builder's report): ${ACCEPTANCE_REASON:-no reason given}" >&2
    echo "[dispatch] exit 22 — not green: the verify-cmd passed, but the builder says an acceptance criterion is unmet. Not a failure_count event; route it per dispatch.md." >&2
    echo "[dispatch] --- acceptance UNMET (exit 22) at $(date): ${ACCEPTANCE_REASON:-no reason given} ---" >> "$LOG_FILE"
    finish 22
  fi
  finish 0
}

# --- Read-only mode: snapshot the tree state so violations are detectable ---
# Snapshot = porcelain status (catches new/deleted/newly-modified files) + a hash of the
# full diff against HEAD (catches further edits to files that were ALREADY dirty, which
# leave the status line unchanged).
tree_state() {
  {
    git -C "$DIR_ABS" status --porcelain | sort
    git -C "$DIR_ABS" diff HEAD | shasum
    # Untracked, non-ignored files hashed by content (issue #6): status --porcelain lists them
    # by NAME only, so an in-place edit that keeps the same filename would otherwise leave the
    # snapshot unchanged. Ignored files (build products, DerivedData, node_modules) are
    # deliberately excluded to keep the snapshot practical — mutation of a gitignored file
    # remains an unenforced edge; lean on the backend's real sandbox for that case.
    ( cd "$DIR_ABS" && git ls-files --others --exclude-standard -z | sort -z \
        | xargs -0 -r shasum )
  } 2>/dev/null
}
if $READ_ONLY; then
  TREE_BEFORE="$(tree_state)"
fi

# A builder process exiting non-zero is a weak failure signal once commits exist (issue #1):
# models often self-commit completed work, then crash on an out-of-scope final step (e.g. a
# self-directed PR attempt). If the run left new commits and a clean tree, the work is
# plausibly complete — let the verify loop judge it instead of re-billing the whole task
# through the fallback (which would re-implement on top of the good commit).
salvageable_run() {
  $READ_ONLY && return 1   # a read-only run that committed is a violation, not a salvage
  local head_now
  head_now="$(git -C "$DIR_ABS" rev-parse HEAD 2>/dev/null)" || return 1
  [ -n "$HEAD_BEFORE" ] && [ "$head_now" != "$HEAD_BEFORE" ] || return 1
  [ -z "$(git -C "$DIR_ABS" status --porcelain 2>/dev/null)" ] || return 1
  return 0
}

# --- Initial run (silent-stall guard, then fallback on infra failure) ---
run_fresh_stall_guarded "$ACTIVE_MODEL"
if [ $? -ne 0 ]; then
  if salvageable_run; then
    echo "[dispatch] $ACTIVE_MODEL exited non-zero but left committed work and a clean tree — skipping fallback; verifying what's there." >&2
    echo "[dispatch] --- $ACTIVE_MODEL exit salvaged (commits present, tree clean) at $(date) ---" >> "$LOG_FILE"
  elif [ -n "$BACKEND_UNAVAILABLE" ]; then
    # Same backend, same account: the fallback model would be refused too (issue #51).
    finish_failed_turn
  elif [ -n "$FALLBACK_MODEL" ]; then
    echo "[dispatch] Primary model ($ACTIVE_MODEL) failed. Retrying with fallback: $FALLBACK_MODEL" >&2
    echo "[dispatch] --- primary ($ACTIVE_MODEL) infra failure at $(date) ---" >> "$LOG_FILE"
    ACTIVE_MODEL="$FALLBACK_MODEL"
    FALLBACK_USED=true
    run_fresh_stall_guarded "$ACTIVE_MODEL" || { salvageable_run || finish_failed_turn; }
  else
    finish_failed_turn
  fi
fi
$READ_ONLY || note_acceptance "$STALL_OUT"

# --- [issue #18] Record a critic/reviewer run's structured verdict --------------------------
# The verdict is parsed from the role's CRITIC_RESULT / REVIEWER_RESULT block (never from its
# prose) and appended to logs/verdicts.jsonl, which is what the round caps and the critique
# build gate count. A missing/invalid block is recorded as MALFORMED and still uses a round.
record_verdict() {
  case "$PM_ROLE" in critic|reviewer) ;; *) return 0 ;; esac
  [ -n "$GATE_TASK_ID" ] || return 0
  # [issue #35] Pin the verdict to the commit it read. The merge gate accepts a review only
  # for the exact SHA being merged, from a clean checkout — review the task worktree.
  local reviewed_sha reviewed_clean=false
  reviewed_sha="$(git -C "$DIR_ABS" rev-parse HEAD 2>/dev/null || true)"
  [ -n "$reviewed_sha" ] && [ -z "$(git -C "$DIR_ABS" status --porcelain 2>/dev/null)" ] && reviewed_clean=true
  RUN_VERDICT="$(python3 "$DISPATCH_HERE/scripts/review_gate.py" --pm-dir "$DISPATCH_PM_DIR" \
    --log-dir "$LOG_DIR" record --role "$PM_ROLE" --task "$GATE_TASK_ID" --output "$STALL_OUT" \
    --run-id "$RUN_ID" --prompt "$(basename "$PROMPT_FILE")" --model "$ACTIVE_MODEL" \
    ${reviewed_sha:+--head-sha "$reviewed_sha" --tree-clean "$reviewed_clean"})" \
    || echo "[dispatch] warning: the $PM_ROLE verdict could not be recorded — rounds will undercount" >&2
  echo "[dispatch] $PM_ROLE verdict for $GATE_TASK_ID: ${RUN_VERDICT:-unrecorded} (recorded in ${LOG_DIR}/verdicts.jsonl)" >&2
}

# --- Read-only mode: enforce that nothing changed; no verify loop ---
if $READ_ONLY; then
  TREE_AFTER="$(tree_state)"
  if [ "$TREE_BEFORE" != "$TREE_AFTER" ]; then
    echo "[dispatch] read-only violation — the run modified the target tree:" >&2
    diff <(echo "$TREE_BEFORE") <(echo "$TREE_AFTER") >&2 || true
    echo "[dispatch] changes left in place for inspection (not reverted)." >&2
    finish 21
  fi
  record_verdict
  release_round_lock
  finish 0
fi

# --- No verifier configured: preserve legacy behavior (build/no-op check is the PM's job) ---
[ -z "$VERIFY_CMD" ] && finish_build

# --- Verify + self-correct loop ---
attempt=1
while true; do
  ATTEMPTS_USED="$attempt"
  if run_verify; then
    RUN_VERIFY_PASSED=true
    echo "[dispatch] verify passed on attempt $attempt/$MAX_ATTEMPTS." >&2
    # [issues #21, #35] Say what that green covers: the project's verify-cmd, nothing more.
    echo "[dispatch] scope: verify-cmd only — not the task's acceptance observation; the merge gate (scripts/merge_gate.py) pins and checks that." >&2
    finish_build
  fi
  RUN_VERIFY_PASSED=false

  if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    echo "[dispatch] verify still failing after $MAX_ATTEMPTS attempts — escalation needed." >&2
    finish 20
  fi

  echo "[dispatch] verify failed (attempt $attempt/$MAX_ATTEMPTS). Feeding error back to $ACTIVE_MODEL." >&2
  FEEDBACK="$(printf 'The verification command failed. Fix the code so it passes, then stop.\n\nCommand:\n%s\n\nOutput (last 8000 of %s bytes; full output: %s):\n%s\n' \
    "$VERIFY_CMD" "$(wc -c < "$VERIFY_OUT" | tr -d ' ')" "$VERIFY_OUT" "$(tail -c 8000 "$VERIFY_OUT")")"

  # Unlike STALL_OUT this is only a relay file, not a stall signal; remove it immediately so
  # the human log and the machine-readable aggregate remain the run's retained records.
  CONTINUE_OUT="${LOG_FILE%.log}.turnout"
  capture_builder_turn "$ACTIVE_MODEL" "$CONTINUE_OUT" \
    run_builder_continue "$ACTIVE_MODEL" "$FEEDBACK"
  continue_ec=$?
  note_acceptance "$CONTINUE_OUT"
  rm -f "$CONTINUE_OUT"
  [ "$continue_ec" -eq 0 ] || finish_failed_turn
  attempt=$((attempt + 1))
done
