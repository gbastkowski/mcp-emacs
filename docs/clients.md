# Agent clients and runners

Five ways to run a coding agent from inside Emacs. They share one event
vocabulary and one keymap, so which one is driving is mostly an implementation
detail from the user's side.

| Surface | File | What it is |
|---|---|---|
| Claude client | `elisp/claude-client.el` | Terminal-free Claude Code: headless CLI, rendered into a normal buffer |
| opencode client | `elisp/opencode-client.el` | Native client for [opencode](https://opencode.ai)'s local HTTP API |
| OmO client | `elisp/omo-client.el` | Native client for [Oh My OpenAgent](https://github.com/code-yeongyu/oh-my-openagent)'s shared daemon |
| Claude runner | `elisp/mcp-emacs-run.el` | The Claude Code TUI in an `eat` terminal buffer |
| IDE + remote | `elisp/mcp-emacs-ide.el`, `-remote.el` | Diff review for Claude's native edits, plus an Org transcript |

The shared layer under the conversation clients is
[`elisp/agent-backend.el`](#shared-agent-backend), and
[`agent-session-overview.el`](#session-overview) lists what every backend is
doing in one buffer.

Prompts are written in a composition buffer rather than the minibuffer;
`elisp/agent-prompt.el` provides it, backend-agnostically, for every surface
here.

## Session overview

`elisp/agent-session-overview.el` lists every live AI session — across all
backends — in one `*ai-sessions*` buffer, and keeps it current.

Without it, each backend answers only for itself and only when asked:
`claude-client-list` and `mcp-emacs-run-list` print their own sessions into the
echo area, which is stale the moment it appears. With several conversations per
project and several projects open, that stops scaling.

```
M-x agent-session-overview
```

| Column | |
|---|---|
| Backend | `claude`, `eat`, `opencode`, or `omo` |
| Project | from the buffer name, or its `default-directory` for opencode and OmO |
| Session | project:number, or the title for opencode and OmO |
| State | see below |

Keys: `RET` visit, `k` quit the session, `i` interrupt its turn, `g` refresh,
`?` help, `q` bury. Quitting is **not** confirmed, including mid-turn — the
overview is where you go to stop things.

The mode line carries the key names so they are always in view, and `?` opens a
fuller help buffer that also explains the state column. Both are generated from
one list of bindings, so a new action cannot be documented in one place and
missing from the other.

Under evil, the single-letter keys are re-registered in normal and motion states
(they would otherwise be shadowed — `?` searches backward, `k` moves up). `g`
and `q` are left alone: `g r` reverts, as elsewhere in evil.

**State is only as precise as the backend allows.** Claude and OpenCode V2
report `working` / `idle` / `finished` from execution state. For OpenCode,
`finished` also means disconnected; it does not claim the remote work stopped.
The eat runner has no turn events and reports `live` / `dead` only. Working/idle
is never inferred from output activity.

While a turn is working, the conversation's mode line shows an animated
spinner beside the state and elapsed time, including while waiting for a
streaming tool result. It indicates activity, not completion percentage.
The timer stops when the turn ends, the session disconnects, or the buffer is
killed. Set `agent-backend-animate-mode-line` to nil to disable the animation.
This indicator is shared by the native Claude and OpenCode clients.

Rows update themselves off `agent-backend-event-functions`. The subscriber
swallows its own errors, so a rendering failure cannot propagate back into the
session that published the event.

Enumeration is a `buffer-list` scan against each backend's buffer-name pattern —
there is no session registry, by choice.

## Claude client (terminal-free)

`elisp/claude-client.el` drives Claude Code without a terminal emulator: it
spawns the CLI headless (`--output-format stream-json`), parses the NDJSON
stream, and renders the conversation into an ordinary `special-mode` buffer.
No `eat`, no TUI.

**How edits are gated.** Claude's own mutating tools are disabled with
`--disallowedTools`, and the mcp-emacs server is passed via `--mcp-config`. A
write can therefore only happen by calling `mcp__emacs__apply_diff` — which
opens an ediff you answer. (The CLI's `can_use_tool` control request is *not*
used: it is never emitted in headless mode.)

Conversations are per project, one buffer and one subprocess each, named
`*claude-client:<project>:<n>*`. Several can run at once, in one project or
across several. Turns are multi-turn over a single subprocess, so the session id
and its context carry across turns.

- `M-x claude-client-open` — open a conversation and compose its first prompt.
- `M-x claude-client-resume` — reopen a past session. It reads the same on-disk
  session store the terminal runner's picker uses, so a session started in
  either runner continues in the other. The rendered log is replayed from the
  session's on-disk transcript, so the conversation reads on rather than
  restarting empty.
- `M-x claude-client-list` / `-switch` / `-toggle` / `-quit` — manage conversations.
- `M-x claude-client-send-prompt` — compose the next turn. Worth binding
  globally: run from any buffer it sends to this project's most recently used
  conversation, falling back to any live one, and starts a conversation when
  there is none. With `C-u`, pick from the live conversations.

In the conversation buffer: `C-c C-s` send, `C-c C-i` interrupt,
`C-c C-r` resume, `C-c C-q` quit, `C-c C-h` help, and `TAB` expand the
tool result under point.

**Writing a prompt.** `C-c C-s` opens a composition buffer rather than
reading from the minibuffer, so a prompt can be multiline, edited, and pasted
into. `C-c C-c` sends it, `C-c C-k` discards it, and `M-p`/`M-n` walk back
through prompts sent this session. Under evil, `ZZ` and `ZQ` send and discard
as they would in `git-commit`, and the buffer opens in insert state.

The prompt window is a split of the conversation's own window, so several
conversations can each have their own: below by default, or to the right when
the conversation window is shorter than
`agent-prompt-split-height-threshold` (20 lines) and cannot spare the rows.
Set `agent-prompt-use-minibuffer` to restore the old `read-string` prompt.

**Seeding from the region.** An active region in the buffer you invoked from
lands in the composition buffer, so quoting the code you are looking at is not
a copy-switch-paste round trip. What goes in depends on size: a short selection
is inserted as a fenced block labelled with its path and line range, so the
text is in front of you while you write about it; a longer one becomes an
`@path:start-end` reference instead, which the agent can read for itself and
which stays right if the lines move on. The cutoff is
`agent-prompt-region-fence-max-lines` (12) with
`agent-prompt-region-fence-max-chars` (800) catching a few very wide lines.
Set `agent-prompt-region-seed` to `fenced`, `reference`, or nil to force one
shape or switch the seeding off.

**Appearance.** The Claude and OpenCode conversations use an Org outline.
Prompts are top-level headings. `Tools` sections start folded; press `TAB` on
the section heading to show its calls. `Response` is a sibling, so folding
tools leaves the reply visible. Fenced code in model replies becomes Org
source blocks with per-language highlighting.

The conversation buffer is editable for formatting and copying. Edits affect
only the displayed buffer, not the agent's session, and are overwritten when
the conversation is re-rendered (including during streaming). Copy or save
your edits elsewhere before the next update.

Tool results are bounded to `claude-client-tool-result-lines` (default 6),
because a `git diff` or a whole-file `Read` otherwise dumps its entire payload
and buries the prose — which defeats facing the two separately. Tool *input*
has always been bounded the same way, to one 60-column line. The elision says
how many lines it hid, and `TAB` on the result shows it in full (`TAB` again
re-collapses); nothing is discarded, since the full text stays in the event log.
Lines that are a bare field label with no value — the dozen `labels:` /
`assignees:` rows `gh issue view` answers with — are dropped outright. Set the
option to `nil` to show every line.

**Input.** `C-c C-s` sends a prompt. While a turn is running, each additional prompt
gets its own `:queued:` heading and runs in order in the same session. The
heading becomes `:running:`, then `:done:`, `:failed:`, or `:cancelled:`.
Replies appear under the prompt they answer. Use `C-c C-i` to interrupt the active
turn. Explicit notes still use the separate note queue, bounded by
`claude-client-max-pending-notes` (default 20).

**Permission gate.** A tool call the session is not allowed to make is a
question rather than a dead end: it raises a small buffer naming the tool and
the exact command, and the call waits for the answer. `a` allows it once, `d`
denies it (`q` too — there is no dismissing a buffer something is blocked on),
and `A` allows it and writes a rule so the same call stops asking.

The mechanism is a `PreToolUse` hook, installed into the session's settings and
pointed at `bin/permission-gate.sh`. The CLI blocks on that hook, which is what
makes a real gate possible: `can_use_tool` is never emitted in headless mode,
and `permission_denials` in the result is a post-hoc audit record — and an
unreliable one, recording some refusals and not others. The hook posts the
pending call to the mcp-emacs server (on the port this Emacs is serving, passed
in its environment) and prints back whatever the human decided.

It fails closed, everywhere: no Emacs, no server, a malformed reply, or nobody
at the keyboard for `mcp-emacs-server-permission-timeout` seconds (100) all
deny, and the reason says which. A gate that opened up when it broke would not
be one.

`A` writes to the project's `.claude/settings.local.json` — the same file the
terminal CLI reads — so it shows the exact rule and asks before writing. It
offers two forms, and the *exact command* is the default for a reason:

```
Bash(bin/test-emacs.sh --quiet)   matches that command, and nothing else
Bash(bin/test-emacs.sh *)         matches any arguments...
                                  ...including `... && rm -rf something`
```

The `*` runs past `&&` into a second command, so "allow all X commands" grants
more than it reads. (Relatedly, a rule with no `*` at all — `Bash(foo)` —
matches only `foo` exactly and silently misses `foo --bar`, which is the usual
reason a hand-written allowlist entry never fires.)

`claude-client-gate-tools` chooses what is gated, `'("Bash")` by default. Not
`*`: the mutating built-ins are already disabled outright, so gating them would
ask about calls that cannot happen, and gating reads would ask on nearly every
call. Set it to nil to turn the gate off entirely. opencode reaches the same
buffer through its own `permission.asked` events, so both backends ask the same
way.

Key options: `claude-client-executable`, `-model`, `-mcp-config`,
`-disallowed-tools`, `-allowed-mcp-tools`, `-system-prompt`,
`-window-direction` (default `right`), `-window-width` / `-height`,
`-focus-on-show`, `-restore-window-after-review`,
`-tool-result-lines` (default 6), `-gate-tools`, `-gate-script`..

## opencode client

`elisp/opencode-client.el` targets **OpenCode V2**, smoke-tested against
**v2.2.5**. It drives the HTTP API and renders SSE events into an ordinary Emacs
buffer, without a terminal or JavaScript sidecar. V1's server API is no longer
supported. Editor tools remain on the `emacs` MCP server in `opencode.json`;
orgspec and live buffer ownership remain in Emacs.
The V2 API is experimental; use the tested release or verify compatibility
before changing versions.

It requires the [`plz`](https://github.com/alphapapa/plz.el) package, loaded as
an optional dependency — installing `mcp-emacs` does not pull it in, and client
commands report clearly if it is missing.

Projects share **one service endpoint**, preferring OpenCode's registered
background service (`$XDG_STATE_HOME/opencode/service.json`, default
`~/.local/state/opencode/service.json`) with its own endpoint password.
Set `opencode-client-discover-service` to nil to use only your configured
host, port and credential source. Otherwise a standalone server is the fallback,
not a second server per project. Every session is created
with an explicit `location.directory`; listing and last-selected-session lookup
are project-scoped. Equal conversation titles cannot overwrite another session's
buffer. The client verifies `/api/info` and rejects non-V2 servers.

With a running shared service no endpoint configuration is needed. For a
standalone endpoint, configure `opencode-client-host`, `-port`, and optional
`-password`, then:

- `M-x opencode-client-connect` — verify the configured endpoint and credentials.
  `opencode-client-serve` connects to it if already available, otherwise starts
  one local standalone `opencode serve` on the configured port. It never changes
  or restarts your managed OpenCode service. A child gets `OPENCODE_PASSWORD`
  from your configured credential source, or a generated in-memory password.
- `M-x opencode-client-open` — create a session and open its prompt immediately.
  `agent-backend-start` uses this entry point when OpenCode is selected.
- `M-x opencode-client-create-session` / `-switch-session` — manage sessions.
  Resume reattaches to the existing ID and recovers its complete paginated history.
- In the chat buffer: `C-c C-c` to send a prompt (prefix arg steers a running
  turn), `C-c C-k` to interrupt. Permission and question requests are answered
  from Emacs. Ordinary prompts appear immediately as `:queued:`; OpenCode
  delivery changes the heading to `:running:`, and execution events settle it.
  Replies appear under the delivered prompt, above prompts still in the queue.
- **`C-c C-h`** toggles the available session keybindings, including the shared
  backend keys and TAB tool expansion. In Evil normal/motion states, `?` also
  toggles help.
  Press `?` or `q` in the help window to close only the help, not the session.

**Ask about a selection.** Select text in any buffer, then run
`M-x opencode-client-compose`. It targets this project's last-selected session
(or the current conversation when invoked inside one), and opens a composition
buffer beside that conversation. Short selections are quoted with file/line
context; longer selections become file-and-line references, using the shared
`agent-prompt-region-seed` settings. Add your question and send with `C-c C-c`,
or discard with `C-c C-k`. With no selection, the composer opens empty.
When the conversation is already open, this command uses the composition
window even if `agent-prompt-use-minibuffer` is enabled.
The target stays fixed while you edit the draft. A prefix argument steers a
running turn; without it, input queues normally.

The password may be resolved from a secret store instead of set directly: leave
`opencode-client-password` nil and set `opencode-client-password-command` to a
shell command (for example `pass show private/opencode/server-password`); its
trimmed output is used for HTTP basic auth.

To keep execution alive across Emacs restarts, run the server independently.
The managed V2 service is discovered automatically; inspect its address with
`opencode service status`. For a supervised standalone server, use `opencode serve
--hostname 127.0.0.1 --port 4096` with `OPENCODE_PASSWORD` from your secret store.
On macOS, `opencode-client-launchd-label` still supports kickstarting an existing
launchd agent; configure the **same port and password** on both sides. No random
port is allocated for launchd.

**Rendering.** Human prompts are top-level Org headings, assistant prose is
rendered as Org (fenced code becomes source blocks, Markdown links become Org
links), reasoning is dimmed, and
tool statuses are colour-coded.

Tool calls also show their arguments, result previews, error messages and file
attachment labels. Completed calls show a duration when timestamps are available.
**TAB** anywhere in a tool block expands or collapses its complete input and
result; this works in plain Emacs and Evil normal/motion states. Expansion stays
with the call across stream updates and history refreshes, and rendering keeps
your place when earlier calls grow.

Collapsed Input, Result, and Error sections each occupy one line, with whitespace
folded into spaces. Preview content defaults to 80 characters including a trailing
`…` when truncated (excluding indentation and the section label). Short content
is shown without an ellipsis. Customize `opencode-client-tool-preview-chars` to
change the limit; the old input/result line-count options are obsolete.
Expansion reveals the original multiline details without making another tool call
or changing remote state.

**Streaming and recovery.** Each conversation subscribes to `/api/event` and
filters by session ID. V2 subscriptions are live-only. On connection/reconnection,
the client fetches history, active execution, pending permissions and forms;
it never retries prompts or approvals automatically. Deltas racing a snapshot
trigger another snapshot rather than being appended twice. Explicit quit or
killing the conversation cancels retries and closes local approval menus without
deleting the remote session or stopping the shared server. Interrupt work first
if that is what you intend. Missed events are not replayed into external transcript
subscribers, although the conversation display recovers from stored history.

**Approvals and forms.** Permission choices are `a` once, `d` reject, and `A`
save in OpenCode, never in `.claude/settings.local.json`. Forms collect all fields,
preserve option values and typed answers, and submit once. Multiselect uses
comma-separated labels; `C-c C-k` cancels a form. URL/external forms are shown but
must be completed in OpenCode's web or terminal interface. Requests answered
elsewhere are dismissed locally without a second reply.

**Review policy is separate.** This migration preserves existing tool permissions;
connecting MCP does not force every write through ediff. To require `apply_diff`,
deny native `edit` and alternative mutators (including `emacs_eval`,
`emacs_edit_file_region` and `emacs_insert_at_point`), and gate shell/delegation
paths that could bypass review. These permissions are not an OS sandbox.
The repository uses native V2 `mcp.servers` and `commands` config; its Emacs MCP
execution timeout is ten minutes for human review and Org wait calls.
Session/UI scoping is not an editor sandbox: current-buffer MCP tools still
observe the foreground Emacs state. Coordinate simultaneous writers and prefer
explicit file/session arguments when available.

Tests: `bin/test-emacs.sh test/opencode-client-sse-test.el` covers V2 contracts.
With OpenCode V2 installed, `bin/test-emacs.sh test/opencode-client-v2-live.el`
starts a disposable server with separate storage and credentials and connects only
to the test Emacs MCP port. It makes **no model calls** and never uses your managed
service, provider keys, or production MCP connections.

## OmO client

`M-x omo-client-open` starts an [Oh My OpenAgent](https://github.com/code-yeongyu/oh-my-openagent)
(OmO Native) session for the current project and opens the prompt composer.
`M-x omo-client-resume` attaches to a session the daemon already holds, and
`M-x omo-client-compose` writes the next prompt from any buffer in the project,
seeded from the active region. Set `agent-backend-preference` to `omo` to make
`agent-backend-start` use it.

The client talks to OmO's shared daemon over its Unix socket, so it needs no
terminal and no helper process. It finds the agent directory with
`omo config agent-dir --json` (or `omo-client-agent-directory`), runs
`omo daemon run` when no daemon is listening (`omo-client-start-daemon`), and
proves its identity with the key the daemon publishes there. It refuses key
records that other users could read.

In the conversation:

- `C-c C-c` composes a prompt. A prompt sent while a turn is running waits as a
  `:queued:` heading and runs after it; with a prefix argument it steers the
  running turn instead.
- `C-c C-k` stops the running turn.
- Prompts are Org headings marked `:running:`, `:done:`, `:failed:` or
  `:cancelled:`. Tool calls are folded under `Tools`, with the first
  `omo-client-tool-result-lines` lines of each result; the reply stays visible
  under `Response`.
- Permission requests and questions open the shared answer menu. Answer them
  there, or in another client attached to the same session.

Sessions are opened with `retain_on_disconnect`, so killing the buffer or
`C-c C-q` only detaches Emacs. The session, its running turn, and the daemon
keep going, and other clients stay attached. Resume reloads its history.

Not supported yet: background-agent listings, one-shot `agent-backend-query`,
model selection, and sessions the daemon no longer holds (reopen those from an
OmO terminal first).

## Claude runner (terminal)

`elisp/mcp-emacs-run.el` runs the Claude Code CLI inside Emacs. The CLI is a
full-screen TUI, so it runs in an [`eat`](https://codeberg.org/akib/emacs-eat)
terminal buffer (eat is an optional dependency, loaded only when present). The
runner is project-aware, keeps one primary session per project, and displays its
terminal in an ordinary window placed in a configurable direction
(`mcp-emacs-run-window-direction`, default `right`) rather than a dedicated side
window, so the window stays splittable and closable. Editor-tool integration is
provided to the CLI through the `mcp-emacs` MCP server via your own MCP
configuration (e.g. `.mcp.json`); the runner only launches and places the
terminal.

Configure `mcp-emacs-run-executable` and `-flags`, then:

- `M-x mcp-emacs-run` — start (or switch to) the runner for the current project.
- `M-x mcp-emacs-run-start` — start the runner hidden (no window, no focus);
  reveal it later with `-toggle` or `-switch`.
- `M-x mcp-emacs-run-continue` / `-resume` — pick up a prior conversation
  (`-resume` uses the CLI's own in-terminal picker).
- `M-x mcp-emacs-run-resume-select` — pick a past session from a native Emacs
  `completing-read` (most recent first, labelled with a relative time and the
  first real prompt) and resume it with `--resume <id>`. Reads the store under
  `mcp-emacs-run-resume-projects-root` (default `~/.claude/projects`).
- `M-x mcp-emacs-run-toggle` — show/hide the runner window.
- `M-x mcp-emacs-run-list` / `-switch` / `-kill` — manage sessions.
- `M-x mcp-emacs-run-quit` — gracefully quit a session: sends the CLI quit
  (Ctrl-C twice), then force-kills the process and removes the buffer if it has
  not exited within `mcp-emacs-run-quit-timeout` seconds (default 10). Unlike
  `-kill`, it lets the CLI shut down cleanly first.

Drive a running session from anywhere in Emacs (these require a live session and
never launch one):

- `M-x mcp-emacs-run-send-prompt` — send a prompt to the session and submit it.
- `M-x mcp-emacs-run-send-escape` / `-send-newline` — send an interrupt, or a
  newline without submitting.
- `M-x mcp-emacs-run-send-return` — send a bare carriage return (accept a
  default / submit).
- `M-x mcp-emacs-run-send-1` / `-send-2` / `-send-3` — answer Claude's numbered
  menus.
- `M-x mcp-emacs-run-send-shift-tab` — cycle Claude's mode.
- `M-x mcp-emacs-run-send-up` / `-send-down` — arrow keys for history/menu
  navigation.

To explain a selection, use `M-x agent-backend-explain-selection` (see
[Shared agent-backend](#shared-agent-backend)).

### Popup output window

Formatted AI output is shown in a popup output window: a dedicated buffer per
kind (e.g. `*mcp-emacs:explain*`) rendered read-only with
[`markdown-mode`](https://github.com/jrblevin/markdown-mode)'s `gfm-view-mode`
and native code-block fontification. `markdown-mode` is an optional dependency,
loaded only when present; the popup commands error with an install hint if it is
missing. The window is an ordinary split placed via
`mcp-emacs-run-popup-direction` (default `below`, size
`mcp-emacs-run-popup-size`) — it does not auto-hide, and you can scroll, select,
and copy from it like any buffer. Re-rendering the same kind reuses its buffer
and window. `mcp-emacs-popup-show` is a reusable primitive other features can
render into.

## IDE integration (native-edit diff review)

`elisp/mcp-emacs-ide.el` makes Emacs act as a Claude Code *IDE* so that Claude
Code's **native** Edit/Write operations are reviewed in an interactive ediff
session before they are written — the same accept/reject flow as `apply_diff`,
but triggered automatically instead of only when the model calls a tool.

This is separate from the HTTP MCP server and is **opt-in and off by default**.
It relies on Claude Code's unofficial, reverse-engineered IDE protocol
(WebSocket, verified against Claude Code 2.1.212), so it can break across Claude
Code releases.

How it works: Emacs runs a WebSocket server and launches Claude Code with
`CLAUDE_CODE_SSE_PORT` and `ENABLE_IDE_INTEGRATION=true` in its environment, so
the CLI connects back and calls Emacs's `openDiff` before each edit. Because the
connection is driven by those launch-time environment variables, **only Claude
Code sessions started by the runner get diff review** — a Claude Code you start
by hand in a plain terminal will not.

To enable:

```elisp
(setq mcp-emacs-ide-enabled t)          ; allow the IDE surface to start
(setq mcp-emacs-run-ide-integration t)  ; make the runner launch Claude against it
```

Requires the [`websocket`](https://github.com/ahyatt/emacs-websocket) package
(loaded lazily; the surface errors with an install hint if it is missing). The
runner starts the IDE server automatically on the next launch and manages its
`~/.claude/ide/<port>.lock` discovery file; you can also drive it directly with
`M-x mcp-emacs-ide-start` / `mcp-emacs-ide-stop`.

On the first launch in a project, Claude Code shows a one-time "do you trust
this folder?" prompt; answer it (press Enter / choose *Yes*) so the CLI proceeds
to connect. Reviewing an edit: `C-c C-c` accepts (Claude Code writes the file),
`C-c C-k` or `q` rejects (the file is left unchanged).

The review captures your window configuration before it opens and restores it
when it ends — however you resolve it — so side windows (Treemacs and the like)
come back and your layout is left unchanged. This applies to both `apply_diff`
and the IDE `openDiff` flow, which share the review. By default the diff uses
ediff's plain full-frame layout; set `mcp-emacs-ediff-window-direction` (to
`right` / `left` / `above` / `below`, mirroring `mcp-emacs-run-window-direction`)
to place it in a predictable spot instead.

If you are migrating from `claude-code-ide.el`, disable it for the workspace
first so only one IDE lockfile is published.

## Remote control (Org transcript)

`mcp-emacs-remote.el` (opt-in) lets you drive the interactive Claude session
from ordinary Emacs input and watch its tool activity as a live Org
transcript — without reading the terminal.

- **Prompt input** — `mcp-emacs-remote-prompt` composes a prompt in a buffer
  (seeded from the active region when one is set) and sends it to the
  current project's running session; `mcp-emacs-remote-prompt-buffer` sends the
  whole current buffer. Both auto-submit via `mcp-emacs-run-send-prompt` and
  require a live session (they never launch one). Empty or whitespace-only input
  is not sent.
- **Org transcript** — a per-session `*claude: <project>*` Org buffer records
  the session's tool activity: one heading per tool call with its arguments, the
  accept/reject outcome of each `openDiff`, and a run-metadata drawer.
  `getDiagnostics` / `closeAllDiffTabs` are recorded compactly to keep the
  transcript readable.

Enable with `M-x mcp-emacs-remote-enable` (or set `mcp-emacs-remote-enabled`);
the transcript tap on the IDE surface is a no-op while disabled. Recording is
passive — it never changes whether or how a tool call is approved or executed,
and a rendering error cannot stall an edit.

Tool **approval** is not part of this surface: native Edit/Write flow through the
IDE surface's ediff review (above), which is the per-call gate. This is why the
session runs interactively rather than headless — `claude -p` has no
`--permission-prompt-tool` (removed in Claude Code 2.1.212) and never emits
`can_use_tool`, so neither can route a per-call approval back here. The
terminal-free client answers the same question a different way, with a
`PreToolUse` hook that the CLI blocks on (see [Claude client](#claude-client-terminal-free));
that gate is available to headless sessions and this one is not built on it.
Because the IDE socket carries structured tool calls but
not assistant prose, the transcript records tool activity only in this version; a
full-prose transcript is a tracked follow-up (see
[#23](https://github.com/gbastkowski/mcp-emacs/issues/23)).

## Magit commit message suggestions

Enable `M-x mcp-emacs-magit-message-mode` to get a suggestion when Magit opens
an empty commit message. To enable it at startup, add:

```elisp
(require 'mcp-emacs-magit)
(mcp-emacs-magit-message-mode 1)
```

The suggestion appears above the message without entering the buffer text.
Run `M-x mcp-emacs-magit-accept-suggestion` to insert it, then edit and commit
as usual. Typing your own message dismisses the suggestion. Prefilled
messages, including amend messages and templates, are left alone.

The request sends the changes being committed and excerpts from the
repository's `AGENTS.md` and `CONTRIBUTING.md` to the selected model. It does
not include unstaged changes from an ordinary staged commit. It follows
`agent-backend-preference`: `auto` uses a registered OpenCode service if
available, otherwise the Claude CLI. It does not open an agent conversation.
If Git uses a temporary index and omits the commit patch from the message
buffer, the mode skips the suggestion because it cannot identify that patch.

## Notifications

Turn on `M-x agent-notify-mode` to get a desktop notification when a
conversation has replied ("Response ready") or asks for a permission or an
answer. Conversations shown in a focused Emacs frame stay quiet; set
`agent-notify-when` to `always` to notify regardless. Clicking the
notification opens the conversation when `terminal-notifier` is installed;
otherwise macOS notifications come from `osascript`, and other systems use
D-Bus notifications.

Set `agent-notify-done-sound` and `agent-notify-request-sound` to sound files
to hear them as well. `agent-notify-sound-command` plays them (`afplay` on
macOS, `paplay` elsewhere).

```elisp
(require 'agent-notify)
(setq agent-notify-done-sound "~/.config/herdr/sounds/done.mp3"
      agent-notify-request-sound "~/.config/herdr/sounds/request.mp3")
(agent-notify-mode 1)
```

The Claude client's permission prompts come from the MCP server rather than
a conversation, so they don't notify.

## Shared agent-backend

`elisp/agent-backend.el` is the shared layer behind the two conversation
backends ([#41](https://github.com/gbastkowski/mcp-emacs/issues/41)). Both
`opencode-client.el` and `claude-client.el` subclass its EIEIO base class
`agent-backend`, so the backends are interchangeable from the user's point of
view: the same keybindings, the same event consumers, and the same Org
transcript work regardless of which backend is driving the session.

**Switching backends.** `agent-backend-preference` chooses which backend
`agent-backend-start` launches: `opencode`, `claude`, or `auto` (the default,
which probes for a reachable opencode server and otherwise falls back to
Claude). Change it with `M-x customize-variable agent-backend-preference`, or
`(setq agent-backend-preference 'opencode)` in your config, then launch with
`M-x agent-backend-start`. Set the preference per machine where only one
backend is usable — for example `opencode` on a machine without a Claude
subscription.

**The interface.** The base class declares a `cl-defgeneric` lifecycle
interface — `agent-backend-connect`, `-quit`, `-send`, `-interrupt`,
`-add-note`, `-note-policy`, `-reply-permission`, `-reply-question`,
`-list-sessions`, `-resume`, `-seed-history`, `-project-root`, `-render`,
`-mention`, and `-query`. The optional capabilities (permission/question
replies, sessions, resume, history seeding, project root, render, mention,
query) have no-op, `user-error` or delegating defaults on the base class, so a
minimal backend implements only connect, quit, send, interrupt, add-note, and
note-policy and compiles without stubs.

**Sharing what you are looking at.** `M-x agent-backend-mention-selection`, run
from a *code* buffer, hands the active region (or the line at point) to
whichever conversation is live — previously an eat-runner-only verb
([#56](https://github.com/gbastkowski/mcp-emacs/issues/56)). What gets sent is
a project-relative pointer, `@elisp/foo.el:12-40`, not the text: the agent can
read the file itself, and a pointer stays right as the code moves on. Buffers
with no file send their text instead, since there is nothing to point at.

The target is resolved in tiers — same project and visible, same project
hidden, any project visible, any project hidden — and you are asked only when
the winning tier is ambiguous. Conversations are found by scanning for a
buffer-local backend instance, so there is no registry and a new client is
found for free.

A mention is deliberately **not** a turn. `agent-backend-mention` defaults to
routing through `agent-backend-add-note`, which already means "the human said
this, deliver it with the next turn". Claude overrides it, because both of its
note paths are wrong here: mid-turn a note abandons the turn in flight, and
with nothing running a note drains *immediately* — which would submit the
mention as a turn of its own. So Claude queues the mention and logs it as
pending, and the next prompt you send carries it along.

**Explaining a selection.** `M-x agent-backend-explain-selection` asks about
the region (or line at point), with `agent-backend-explain-route` deciding
where:

| Route | Behaviour |
|---|---|
| `session-first` (default) | Ask in a conversation that is on screen; fall back to a one-shot query when none is |
| `one-shot` | Always ask outside any session, even with a conversation open |
| `session-only` | Ask in a visible conversation, refuse otherwise |

The default prefers a session because "explain this" is usually part of the
work already in that context — the model has it loaded, and the answer belongs
in the log with everything else, where you can follow up on it. Switch to
`one-shot` if explaining asides turns out to pollute the conversation: a dozen
questions about unrelated code push the actual work out of the model's context.
One-shot answers render in the popup output window near your code, and touch no
session state. `agent-backend-explain-prompt` (default `"explain %s"`) is the
template.

**Asking about a selection.** `M-x agent-backend-ask-about-selection` works the
same way, but prompts for your own question first and follows the same
`agent-backend-explain-route`. `agent-backend-ask-prompt` combines the two:
`%q` is the question and `%r` the selection reference. The default, `"%q\n\n%r"`,
makes the question the prompt's headline in the conversation, with the reference
below it. Previous questions are available in the minibuffer history.

Answering without a session is `agent-backend-query`. Claude shells out to
`claude -p`; OpenCode uses a throwaway agent session so it can read selection
references through tools (unlike a text-only generation request). The answer is
polled until the execution finishes, not merely a tool-calls step
(`opencode-client-query-timeout`, default 120s). The temporary session is
interrupted and deleted even on failure or timeout.

**The event vocabulary.** Every conversation event is published as a plist with
a `:kind` symbol on the abnormal hook `agent-backend-event-functions`, run with
(BUFFER EVENT). The shared kinds are `started`, `prompt`, `text`, `tool-use`,
`tool-result`, `finished`, `interrupted`, `note`, `notes-delivered`,
`note-dropped`, `resumed`, `permission-request`, `question-request`, and
`error`. Subscribers must ignore unknown kinds, so a new kind degrades to
silence rather than breaking a reader. This is what lets the remote Org
transcript record both opencode and Claude sessions through one subscriber.

**The mode.** `agent-backend-mode` derives from `special-mode` and binds the
common actions in a shared keymap (`C-c C-s` input, `C-c C-i` interrupt, `C-c
C-q` quit, `C-c C-r` resume); each backend's major mode derives from it and
layers its own keys on top. There is deliberately no note key: `C-c C-s` takes
whatever you have to say whether or not a turn is running.

**Input and notes.** `agent-backend-input` is the one verb behind the input
key: it sends when the conversation is idle and carries the text into the next
turn when one is in flight, never interrupting. The default routes to
`agent-backend-send`, so a backend whose service accepts mid-turn text needs no
method of its own — opencode posts with `queue` delivery and inherits it.

`agent-backend-note-policy` names how a human note reaches the model.
opencode notes ARE steering prompts (`:steer`), delivered immediately via its
HTTP API, which it can do without abandoning the turn; Claude's is always
`:queue`.
