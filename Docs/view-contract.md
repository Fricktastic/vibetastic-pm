# View contract: optional events and projection rules

Moved from `.claude/rules/state.md`. Read it when writing a View event or changing the View.

## View events (optional)

`scripts/view_contract.py` publishes a read-only dashboard projection from existing state. Two
optional TASK_LOG events feed it; nothing gates on them, and omitting them only leaves the
panels empty.

Artifact references come from each task's PLAN `outputs:` and nothing else: top-level
`artifacts[]` (`id`, `path`, `kind`, `media_type`, `title`, `exists`, `task_ids`) and per-task
`artifacts` (ids). A path must be clean, relative and resolve inside the PM dir; `logs/`,
`.git/`, `.orchestrator/`, `.claude/`, `.codex/` and `prompts/` are refused, except the role
deliverables `prompts/design-spec.md` and `prompts/build-spec.md`. A refused output is an
`artifact_path_rejected` warning that never echoes the path. List a task's deliverables in
`outputs:` to make them viewable.

Runs: an open reservation is `active`; a journal finish is `finished`; a journal start with
no finish and no reservation is `unfinished` (`orphaned_run` attention), or `abandoned` once it started over 24 hours ago. Run warnings carry `run_id` and the journal line. A run links to its
`gate_task_id`, else to the `T###` in a prompt-name key (journal or reservation); `step` and `round` keep the key's prefix and `-rN` (the key itself is never exported).(`fixup-T159D-r3.md`). Only
live runs raise linkage attention; a finished unlinked run is a `historical_run_unlinked`
warning. Explicit attention for a task that is done, closed or absent from PLAN is dropped. `recommended_next` is populated only by a `next_recommended` TASK_LOG event.

```markdown
### <ISO8601> · operator_action_requested      # "needs your action"; task_id may be null
```yaml
task_id: <id | null>
agent: pm
reason: <what the operator must do>
```

### <ISO8601> · next_recommended               # the latest one replaces earlier ones
```yaml
task_id: null
agent: pm
items:                                          # in recommended order
  - task_id: <id>
    why: <one line: what doing it now unblocks or achieves>
```
```
