# Rule rationale

Why some rules exist, moved out of the files every session loads. The rules themselves stay in
`.claude/rules/`.

## Why diagnosis has its own command (issue #42)

Delegation in this framework happens where the flow **forces** it, and almost nowhere else.
Measured on gamedaytastic:

| lane | status in the flow | dispatches |
|---|---|---|
| critic | hard precondition for any R1+/`security` build (since #50: `risk`/`security`) | **104** |
| reviewer | merge gate | **24** |
| **diagnosis** | *advice, in the delegation table* (`.claude/rules/pm-scope.md` § Delegation defaults) | **10** |

Over the same period the orchestrator personally read **467 target-repo source files**
(~304K tokens, 30.7% of everything it ingested). Critique and review run constantly because
there is no legal way past them; diagnosis had a recommendation. The work it should have
absorbed came back as source reads at peak cost.

Part of that is friction — dispatching an investigation meant hand-writing a prompt file,
picking a backend and tier, and assembling the `dispatch.sh` line, while reading the file
was one tool call. `investigate.sh` collapses that to one command so the cheap path is also
the easy one.

This is deliberately **not** a block. `pm-scope.md`'s "the user asked you directly"
exemption is real and the orchestrator is also the human's thinking partner — a hook cannot
tell answering Tim from diagnosing by reading. If the ratio does not move, the next lever is
giving diagnosis a *place in the flow* (a defect task that cannot enter the build loop
without an instrumentation artifact or a diagnosis report attached), not a wall. Issue #46
took the first step: a defect-fix spec carries Symptom / Mechanism / Evidence, and the critic
blocks a critiqued (`risk`/`security`) defect fix whose Evidence is missing or reasoning-only
(`VERIFY.md` § Pre-build critique).
