# Headless remote commands

`wezbox exec` runs a bounded, noninteractive command without starting or requiring
`wezterm-gui`. Initially it supports **Windows clients and Windows hosts only**.
The existing Windows and experimental macOS GUI connectors are unchanged.

Use a current source installation; the pinned `v0.1.0` bootstrap does not include
exec. Client prerequisites remain PowerShell 7.4+, the checksum-pinned WezTerm
CLI and Dev Tunnel CLI. The host needs its existing Wezbox mux/tunnel and
PowerShell 7. The installed Windows command dispatches through
`lib\WezboxCommand.ps1`; no additional host listener or GUI connector is needed.

## Select an authorized profile

`Work` below is a generic, already configured laptop profile. Inspect profiles
with `wezbox list` (or `wezbox list --kettlebridge`); select the intended host,
authentication mode and task scope before executing anything.

- **Legacy pairing:** use the existing laptop profile/certificates and normal
  Dev Tunnel owner login. Both ends must already have the appropriate
  `devtunnel user login` state; exec does not initiate a login browser.
- **Kettlebridge:** configure the target with the normal
  `setup-laptop.ps1 -Kettlebridge -Name Work -Broker https://TRUSTED-BROKER -NoConnect`
  flow first, then add `--kettlebridge`. Exec prints the approval link, comparison
  code and a local QR-page URL to stderr. Manually open that URL if a QR is needed,
  compare the code on the already enrolled phone and explicitly approve. Exec
  never opens a browser automatically and never falls back to owner login.

Access to a host is not authority for arbitrary commands, contacting others or
publishing results. Run only actions authorized by the current task; keep output
within its authorized audience. Never place tokens, pairing archives or private
keys in commands, logs or shared artifacts.

## Commands and arguments

```powershell
wezbox exec --help
wezbox exec Work -- pwsh.exe -NoProfile -Command "Get-Process"
wezbox exec Work --kettlebridge -- pwsh.exe -NoProfile -Command "Get-Date"
wezbox exec Work --remote-pwsh 'C:\Program Files\PowerShell\7\pwsh.exe' -- whoami.exe
```

An existing profile literally named `exec` remains reachable as `wezbox -Name exec`
(with `--kettlebridge` if appropriate). A bare `wezbox exec` preserves that legacy
connection when its legacy profile exists; use `wezbox exec --help` for exec help.

All exec options precede `--`; everything after it is the executable and its
argument list, not more exec options. Executables, `--cwd` and script paths refer
to the **Windows host**, not the client. `--remote-pwsh` selects the PowerShell 7
used to bootstrap the runner; supply its absolute host path if `pwsh.exe` is not
on the mux's PATH. It does not change the command after `--`.

The installed `wezbox.cmd` retains Windows `cmd.exe` quoting/expansion limitations.
For exact arguments, including embedded quotes, empty strings, Unicode and shell
metacharacters, bypass that launcher and call the installed `lib\Exec.ps1` with a
PowerShell 7 argument array. Do not join arguments into a command string:

```powershell
$installRoot = Join-Path $env:LOCALAPPDATA 'Wezbox' # adjust for -InstallRoot
$runId = [guid]::NewGuid().ToString('N')
$execArgs = @(
    'Work', '--id', $runId, '--json',
    '--', 'pwsh.exe', '-NoProfile', '-Command',
    '[Console]::Out.Write("hello 雪"); [Console]::Error.Write("diagnostic"); exit 7'
)
$json = & pwsh -NoProfile -File "$installRoot\lib\Exec.ps1" @execArgs
$execExit = $LASTEXITCODE
$receipt = $json | ConvertFrom-Json
# Decode as text only when the target's encoding is known to be UTF-8.
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($receipt.stdout))
```

The executable is launched directly with a .NET argument list, not through an
implicit shell. Cmdlets require an explicit `pwsh.exe -NoProfile -Command ...`;
prefer a reviewed host script with `-File` for larger programs. Passing data as
separate arguments avoids an extra shell interpretation layer; interpolating
untrusted input into PowerShell or `cmd /c` source still creates injection risk.
NUL characters are rejected, and the Windows bootstrap command has a size limit:
use a host script file rather than an oversized inline program.

| Option | Contract |
| --- | --- |
| `--cwd PATH` | Absolute Windows host working directory; otherwise the runner inherits its working directory. |
| `--remote-pwsh PATH` | Host PowerShell 7 executable; default `pwsh.exe` on host PATH. |
| `--id ID` | 32 hexadecimal characters; otherwise a fresh random ID is generated. Record it before submission. |
| `--status ID` | Read a prior remote receipt; does not execute its command. Do not combine with `--id`. |
| `--timeout-seconds N` | Remote command deadline, 1–86400 seconds; default 300. |
| `--wait-seconds N` | Client result wait, 1–86760 seconds; default 360. Set above the remote deadline with delivery margin. |
| `--max-output-bytes N` | Combined stdout + stderr cap, 1024–16777216 bytes; default 1048576 (1 MiB). |
| `--json` | Emit a receipt with base64 `stdout` and `stderr` byte strings. |
| `--kettlebridge` | Use normal Kettlebridge phone approval for this invocation. |
| `--broker HTTPS_ORIGIN` | Override the trusted broker for this invocation; requires `--kettlebridge`. |
| `--help` | Show the shipped command help, the authority for supported options. |

## Output, limits and transport

- Stdin is closed immediately (**EOF**). Piping client input, interactive prompts,
  TTY applications and native live output streaming are not supported.
- Output is buffered, with separate raw stdout/stderr bytes. Without `--json`,
  those bytes are written to the corresponding local streams after collection;
  Wezbox diagnostics go to stderr. Wezbox adds no formatting or terminal escapes
  to child output, but does not strip bytes or escape sequences the child emits.
  There is **no cross-stream ordering guarantee**. Use JSON and base64 decoding
  for binary output, exact capture or unambiguous machine-readable state.
- The cap is shared by the two concurrent pipe readers, not a separate budget per
  stream. Exceeding it stops the command and reports `outputLimit` with retained,
  potentially truncated bytes. A remote deadline reports `timedOut`; neither
  condition rolls back effects already performed. Large receipts can also exhaust
  the bounded result-delivery wait. Result delivery allows 30 seconds per page and
  300 seconds overall, independently of the remote command deadline.

The pinned CLI does not offer a native separate-stream remote-exec RPC. Instead,
its private local mux socket connects to a custom .NET bridge, which forwards mux
protocol bytes over the existing authenticated private Dev Tunnel and verified
end-to-end mutual TLS. Certificate and hostname verification remain enabled; no
GUI, SSH/WinRM listener or public tunnel is introduced.

A task-owned PowerShell runner captures the child through **separate redirected
byte pipes** and obtains its native exit code. It sends a paginated, base64 JSON
terminal envelope with run ID, page sequence, SHA-256 checks and acknowledgements.
The CLI reads only this runner-controlled envelope from the control pane; it does
**not scrape the child's terminal screen** or infer stderr/exit status from text.
Only result-page acknowledgements may repeat; command submission is not retried.

Exec uses a private invocation workspace, tunnel, local socket and configuration.
Kettlebridge profile/key/certificate material is isolated from the GUI profile;
legacy credentials are reused without changing them. Existing GUI connectors and
remote shells are not stopped or repurposed. `mux spawn --new-window` creates an
owned remote **mux** window/control pane, not a GUI window: it does not automatically
open or show a GUI, although the pane can appear in mux enumeration.

## Receipts, cancellation and uncertain outcomes

Choose and retain a run ID for automation. A run ID is bound to the original
execution request; it must not be reused for a different executable, arguments,
working directory, deadline or output cap. Duplicate submission is not a recovery
procedure: use status instead.

```powershell
# Use the same profile, auth mode and ID as the original run.
wezbox exec Work --status 0123456789abcdef0123456789abcdef --json
# For a Kettlebridge run, also add --kettlebridge (and the same broker if overridden).
```

| Receipt state | Meaning | Local exit |
| --- | --- | --- |
| `completed` | Child finished and its output/exit code were captured. Nonzero is still completed. | Remote native exit code |
| `timedOut` | Remote command deadline expired; effects may already have occurred. | 124 |
| `failed` | Runner launch/setup/capture failure. Inspect `message`; do not assume no effects. | 126 |
| `outputLimit` | Combined byte budget exceeded; retained output may be truncated. | 126 |
| `running` | Receipt owner is still live; no final result yet. Query status later. | 125 |
| `unknown` | No reliable final result, including possible submission or unconfirmed cleanup. | 125 |
| Client/pre-submission failure | Client could not establish/prepare execution; diagnostics on stderr. | 127 |

Remote exit codes can overlap 124–127. Inspect JSON `state`, `exitCode` and
`message`, not the exit number alone. Final receipts also report timestamps,
duration, byte counts and `outputTruncated` where available.

A disconnect, client wait expiry, Ctrl+C or client termination **does not prove
that the command never ran or that all effects stopped**. There is no remote
cancel command. Cleanup is best effort, and killing a process cannot undo writes.
Never blindly retry an unknown operation, including under a new ID. Reconnect in
the same mode and query `--status` for the same ID; inspect application state and
receipts to reconcile effects before deciding whether any new operation is safe.
An absent receipt or dead owner without a final receipt remains `unknown`, not
permission to replay.

- **Client:** metadata receipts live at `<InstallRoot>\exec\ID-<random>.json`.
  They record profile/mode, submission state and owned pane ID when known; they
  are not the remote output receipt. The ID and local receipt path are printed
  to stderr before possible submission.
- **Host:** `%LOCALAPPDATA%\Wezbox\exec-receipts\ID\` under the mux account holds
  `owner.lock` and a durable `result.json` when available. This host path is
  independent of the client install root. Results retain command output, which
  may be sensitive. Locks/results are not automatically pruned. Do not remove
  them to force reuse of an ID: doing so destroys duplicate-execution protection.
- **Cleanup:** the runner contains its command descendants in a Windows Job
  Object and applies bounded execution/delivery deadlines. The client attempts
  to remove only its nonce-workspace-identified control pane and owned tunnel/transport,
  then removes its temporary workspace. It does not kill processes by name or
  stop an existing GUI connector. Transport loss can prevent confirmed remote
  cleanup; retain the receipt and inspect only task-owned resources.

## Agent skill and validation

The repository skill is `skills/wezbox-exec/SKILL.md`; setup bundles it at
`<InstallRoot>\skills\wezbox-exec\SKILL.md`. Bundling is not global discovery.
To opt into an agent harness's user skill directory, review the skill and manually
copy it, for example from the repository root:

```powershell
$skillRoot = Join-Path $HOME '.agents\skills' # or .claude\skills for that harness
New-Item -ItemType Directory -Force $skillRoot | Out-Null
Copy-Item -Recurse .\skills\wezbox-exec $skillRoot
# An installed copy can be used as the source instead:
# Copy-Item -Recurse "$installRoot\skills\wezbox-exec" $skillRoot
```

Choose one discovery root supported by the intended harness; do not overwrite an
unrelated skill or edit global settings as part of running exec. Restart/reload
skill discovery only as that harness requires.

Development checks from the repository root:

```powershell
pwsh -NoProfile -File .\tests\ExecRunner.Tests.ps1
pwsh -NoProfile -File .\tests\Exec.Tests.ps1 -WeztermDirectory 'C:\path\to\isolated-pinned-wezterm'
pwsh -NoProfile -File .\tests\Run-Tests.ps1
```

Use only disposable test resources and the exact pinned binaries. The opt-in
Windows fixture runs the real CLI and native mux with a private Unix socket,
behind a disposable .NET mTLS relay and fake Dev Tunnel CLI. It deliberately does
not start a native Windows TLS listener: the pinned upstream mux unconditionally
regenerates shared default runtime PKI even with explicit configured certificates.
The fixture covers actual Windows argv, capture, receipts and mux behavior, but
is not live Dev Tunnel, broker/phone or native Windows TLS-listener acceptance.
Native pinned TLS wire interoperability is a separate isolated test surface.
Runner/unit checks alone do not establish GUI-free mux transport or coexistence;
report actual results and these coverage boundaries.
