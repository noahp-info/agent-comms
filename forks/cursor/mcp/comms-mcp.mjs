#!/usr/bin/env node
// comms-mcp.mjs — UNTESTED SKELETON.
//
// Minimal Node stdio MCP server that exposes agent-comms verbs as MCP tools so
// Cursor's agent (and the user) can drive the coordination bus from chat, and
// so `comms_inbox` provides the PULL backstop for the injection gap
// (docs/porting/cursor.md §3). Each tool is a thin wrapper that shells to the
// REUSED engine (comms.sh) — no bus logic is reimplemented here.
//
// STATUS: NOT IMPLEMENTED / NOT TESTED. This sketches the tool surface and the
// shell-out pattern only. It intentionally does NOT wire a real MCP transport
// (add @modelcontextprotocol/sdk and register handlers) and has no dependency
// installed. Do not treat as functional.
//
// DELIBERATE OMISSION: there is NO `comms_steer` tool. Steers are operator-only
// (SPEC.md v2 "producer guard"); an agent-reachable steer tool would be a trust
// violation. Keep it that way.

import { execFile } from "node:child_process";

const COMMS_SH = process.env.COMMS_SH || `${process.env.HOME}/.cursor/scripts/comms.sh`;

// Reused-engine verbs safe to expose to the agent (read + agent-to-agent write).
// Mirrors skill/SKILL.md's verb table, minus operator-only surfaces.
const TOOLS = {
  comms_status:     { verb: "status",     args: () => [] },
  comms_who:        { verb: "who",        args: () => [] },
  comms_log:        { verb: "log",        args: (a) => (a?.n ? [String(a.n)] : []) },
  comms_room:       { verb: "room",       args: () => [] },
  comms_say:        { verb: "say",        args: (a) => a?.files ? [a.text, "--files", a.files] : [a.text] },
  comms_dm:         { verb: "dm",         args: (a) => [a.target, a.text] },
  comms_status_msg: { verb: "status-msg", args: (a) => [a.text] },
  // comms_inbox: the PULL backstop for the §3 injection gap. TODO: back this with
  // a dedicated engine verb that returns unread relevant traffic since this
  // session's cursor (the reactive hook-inject logic, invoked on demand).
  comms_inbox:      { verb: "log",        args: () => ["20"] }, // placeholder mapping
};

function runVerb(verb, args) {
  return new Promise((resolve) => {
    execFile(COMMS_SH, [verb, ...args], { timeout: 5000 }, (err, stdout, stderr) => {
      // SPEC parity: engine is silent/safe; surface stdout, swallow failures.
      resolve(String(stdout || stderr || "").trim());
    });
  });
}

// TODO: wire a real MCP server here, e.g.:
//   import { Server } from "@modelcontextprotocol/sdk/server/index.js";
//   import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
//   - advertise TOOLS with JSON-schema input (text, files?, target?, n?)
//   - on call: const t = TOOLS[name]; return runVerb(t.verb, t.args(input));
//   - connect StdioServerTransport.
//
// Nothing below runs a server yet — this file is a skeleton, not a program.
export { TOOLS, runVerb };
