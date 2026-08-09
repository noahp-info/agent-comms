"""codex_transcript_reader.py — UNTESTED Codex CLI adapter (agent-comms fork).

Adapter point #4 (v4 transcript mirror). The core's viewer/server.py has two
Claude-Code-specific pieces the Codex fork must replace:

  1. transcript_path(sid): Claude uses <projects>/<slug>/<sid>.jsonl where slug =
     the cwd with non-alnum -> '-'. Codex instead writes
     ~/.codex/sessions/YYYY/MM/DD/rollout-<ISO-ts>-<uuid>.jsonl (date-partitioned).
  2. _clean_message(obj): keyed to Claude's record schema (type user/assistant,
     message.content blocks of text/tool_use/tool_result). Codex's rollout schema
     is a {timestamp,type,payload} envelope — different types and field names.

Everything else in the v4 mirror (the transcript-mirror.enabled gate, the 403,
the bounded tail, the since= polling loop) is agent-agnostic and REUSED. This
module only supplies the two Codex-specific replacements.

!!! UNTESTED. Every `# VERIFY` is a real unknown. Confirm the schema against a
!!! real ~/.codex/sessions/.../rollout-*.jsonl before trusting output. The
!!! rollout format has multiple documented versions (>=0.44 / mid / 2025-08).
!!! See docs/porting/codex.md §3(#4) and §9.5.

Sources: dev.to/milkoor "Reverse engineering Codex CLI rollout traces";
DeepWiki openai/codex 3.5.2 (Rollout Persistence and Replay);
PixelPaw-Labs/codex-trace.
"""

import glob
import json
import os

# Codex session store. Overridable for tests (never point at a real store in a
# test). Mirrors how server.py exposes AC_PROJECTS_DIR for the Claude path.
CODEX_SESSIONS_DIR = os.environ.get("AC_CODEX_SESSIONS_DIR") or os.path.expanduser(
    "~/.codex/sessions"
)

TEXT_CAP = 2000  # match the core's per-message cap


def transcript_path(sid, registry_transcript_path=""):
    """Resolve a Codex session id to its rollout .jsonl.

    PREFERRED: pass the transcript_path the SessionStart hook handed us (the
    registry shim records it as `transcriptPath`); no guessing needed.

    FALLBACK: glob the date-partitioned tree for a rollout file whose name ends
    in the session uuid. VERIFY that the filename actually embeds `sid`
    (rollout-<ISO-ts>-<uuid>.jsonl) on your Codex version.
    """
    if registry_transcript_path and os.path.isfile(registry_transcript_path):
        return registry_transcript_path
    if not sid:
        return None
    # rollout-*-<sid>.jsonl anywhere under YYYY/MM/DD/. VERIFY the uuid suffix.
    matches = glob.glob(
        os.path.join(CODEX_SESSIONS_DIR, "*", "*", "*", "rollout-*%s*.jsonl" % sid)
    )
    if not matches:
        return None
    return max(matches, key=os.path.getmtime)


def clean_message(obj):
    """Render ONE Codex rollout line to {"role","text"} or None to drop it.

    Codex envelope:  {"timestamp": "...", "type": "...", "payload": {...}}
      - type "response_item", payload.type "message":
            payload.role in ("user","assistant","developer")
            payload.content = [{"type":"input_text"|"output_text","text":"..."}]
      - type "response_item", payload.type "function_call":
            collapse to "⚙ <name>"
      - type "response_item", payload.type "function_call_output":
            collapse to "⚙ result"
      - type "session_meta" / "event_msg" / reasoning: dropped

    Output shape ({"role","text"}) matches what server.py's transcript() loop
    already expects, so the surrounding v4 code is unchanged.

    VERIFY: exact content[].type strings ("input_text"/"output_text") and the
    role vocabulary across Codex versions (§9.5).
    """
    if not isinstance(obj, dict):
        return None
    if obj.get("type") != "response_item":
        return None  # drop session_meta, event_msg, etc.

    payload = obj.get("payload")
    if not isinstance(payload, dict):
        return None
    ptype = payload.get("type")

    if ptype == "function_call":
        name = payload.get("name")
        return {"role": "assistant", "text": "⚙ %s" % (name if isinstance(name, str) and name else "tool")}
    if ptype == "function_call_output":
        return {"role": "assistant", "text": "⚙ result"}

    if ptype != "message":
        return None

    role = payload.get("role")
    if role == "developer":
        # Developer/system framing is not part of the human-visible CLI flow.
        return None
    if role not in ("user", "assistant"):
        return None

    content = payload.get("content")
    parts = []
    if isinstance(content, str):
        if content:
            parts.append(content)
    elif isinstance(content, list):
        for block in content:
            if isinstance(block, str):
                if block:
                    parts.append(block)
                continue
            if not isinstance(block, dict):
                continue
            # VERIFY: Codex uses input_text (user) / output_text (assistant).
            if block.get("type") in ("input_text", "output_text", "text"):
                t = block.get("text")
                if isinstance(t, str) and t:
                    parts.append(t)

    text = "\n".join(parts).strip()
    if not text:
        return None
    if len(text) > TEXT_CAP:
        text = text[:TEXT_CAP] + "…"
    return {"role": role, "text": text}


def iter_clean(lines):
    """Map a sequence of raw JSONL lines to cleaned {role,text} dicts, tolerant
    of torn/corrupt lines (parity with the core's fromjson?-style skip)."""
    for raw in lines:
        raw = raw.strip()
        if not raw:
            continue
        try:
            obj = json.loads(raw)
        except (ValueError, TypeError):
            continue
        cleaned = clean_message(obj)
        if cleaned is not None:
            yield cleaned


# NOTE: no __main__ / no tests on purpose — this is an unverified stub. Wire it
# into a Codex fork of server.py in place of transcript_path()/_clean_message().
