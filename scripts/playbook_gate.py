#!/usr/bin/env python3
"""Load a step's rules when the step starts, and prove they were loaded.

Rules used only at one step live in ``playbooks/<step>.md`` instead of ``.claude/rules/``: any
read under ``framework/`` loads every rules file, so a step file kept there is never on demand.
A "read this when you get there" note gets skipped, so orchestrator-hook.py calls this module on
PreToolUse: the step's first command is refused (exit 2) until the playbook has been read whole
in this session. The next one passes.

- A read is recorded per session and per subagent, with the playbook's SHA-256: a framework
  update asks for one fresh read.
- Compaction and /clear drop the text from context, so the SessionStart hook
  (handoff-volatile-hook.py) calls ``reset`` for those sources.
- This is about context, not safety. The critique gate and round caps are enforced by
  dispatch.sh and review_gate.py whether or not this hook runs, so internal errors allow the
  command. ``PLAYBOOK_GATE_OFF=1`` in the environment the session was launched with turns it off.

Pilot: the critique step only.
"""
import hashlib
import json
import os
from pathlib import Path
import re

SHELL_TOOLS = {"Bash", "shell", "exec_command"}
READ_TOOLS = {"Read", "read_file"}
RESET_SOURCES = {"compact", "clear"}

# A command position: start of line, after ; & | ( — then env assignments, a timeout, an
# interpreter. Text that merely mentions a script (grep, a commit message) does not match.
_START = r"(?:^|[;&|(]|\n)\s*(?:\w+=\S*\s+)*(?:env\s+)?(?:timeout\s+\S+\s+)?(?:(?:bash|sh|python3?)\s+)?"
_REST = r"[^\n;&|]*?"
STEPS = {
    "critique": re.compile(
        _START + r"[\"']?[^\s\"';&|]*(?:"
        r"dispatch\.sh[\"']?\s" + _REST + r"--role[ =][\"']?critic\b"
        r"|review_gate\.py[\"']?\s" + _REST + r"\b(?:adjudicate|override-cap)\b)"
    ),
}

ADVICE = """[playbook-gate] Blocked: read the {step} playbook before this command.

Its rules are no longer loaded at startup, and it has not been read since this session started
or was last compacted. Read it whole, in its own tool call, then run the command again:

    cat {path}

Asked once per session. Nothing was dispatched and no round was used."""


def command_text(tool_input):
    value = tool_input.get("command") or tool_input.get("cmd") or ""
    if isinstance(value, list):
        value = "\n".join(str(part) for part in value)
    return str(value).replace("\\\n", " ")


def playbook_path(framework_dir, step):
    return Path(framework_dir) / "playbooks" / f"{step}.md"


def _short(value):
    return hashlib.sha256(str(value).encode()).hexdigest()[:16]


def _state_path(pm_dir, payload):
    return (Path(pm_dir) / ".orchestrator/playbooks"
            / f"{_short(payload['session_id'])}-{_short(payload.get('agent_id') or 'main')}.json")


def _load(path):
    try:
        value = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def reads_whole(tool, tool_input, step, line_count):
    """True when this call puts the whole playbook in context; a partial read does not count."""
    name = rf"[^\s\"';&|]*playbooks/{step}\.md"
    if tool in READ_TOOLS:
        path = str(tool_input.get("file_path") or tool_input.get("path") or "")
        limit, offset = tool_input.get("limit"), tool_input.get("offset")
        return (re.fullmatch(name, path.replace("\\", "/").replace(" ", "_")) is not None
                and (not limit or limit >= line_count) and (not offset or offset <= 1))
    if tool not in SHELL_TOOLS:
        return False
    command = command_text(tool_input)
    end = r"[\"']?\s*(?:$|\n|;|&&)"
    if re.search(rf"(?:^|\n|;|&&)\s*cat\s+[\"']?{name}{end}", command):
        return True
    ranged = re.search(rf"(?:^|\n|;|&&)\s*sed\s+-n\s+[\"']?1,(\d+|\$)p[\"']?\s+[\"']?{name}{end}", command)
    return bool(ranged) and (ranged.group(1) == "$" or int(ranged.group(1)) >= line_count)


def check(pm_dir, framework_dir, payload, tool_input):
    """Return (message or None, evidence label or None) for one PreToolUse call."""
    if os.environ.get("PLAYBOOK_GATE_OFF") == "1" or not payload.get("session_id"):
        return None, None
    tool = payload.get("tool_name")
    if tool not in SHELL_TOOLS and tool not in READ_TOOLS:
        return None, None
    state_path = _state_path(pm_dir, payload)
    label = None
    for step, trigger in STEPS.items():
        path = playbook_path(framework_dir, step)
        try:
            content = path.read_bytes()
        except OSError:
            continue
        digest = hashlib.sha256(content).hexdigest()
        # Gate first: reading and dispatching in one command shows the rules too late.
        if tool in SHELL_TOOLS and trigger.search(command_text(tool_input)):
            if _load(state_path).get(step) != digest:
                return ADVICE.format(step=step, path=path), f"{step}:blocked"
            label = f"{step}:allowed"
        elif reads_whole(tool, tool_input, step, content.count(b"\n")):
            state = _load(state_path)
            state[step] = digest
            state_path.parent.mkdir(parents=True, exist_ok=True)
            temporary = state_path.with_suffix(f".{os.getpid()}.tmp")
            temporary.write_text(json.dumps(state))
            os.replace(temporary, state_path)
            label = f"{step}:read"
    return None, label


def reset(pm_dir, payload):
    """Forget this session's reads (subagents included) once their text has left the context."""
    if payload.get("source") not in RESET_SOURCES or not payload.get("session_id"):
        return
    folder = Path(pm_dir) / ".orchestrator/playbooks"
    for path in folder.glob(f"{_short(payload['session_id'])}-*.json"):
        path.unlink()
