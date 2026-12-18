---
name: wezbox-exec
description: Run authorized, bounded, noninteractive commands on a Windows Wezbox host from a Windows client without a GUI; select existing legacy or Kettlebridge profiles, capture byte-exact results and reconcile uncertain execution using receipts.
---

# Wezbox headless exec

Use this skill for a task requiring a command on an already configured Windows
Wezbox host without opening a terminal GUI. It is not a GUI keystroke workaround.
Windows clients and hosts only initially; existing macOS GUI Kettlebridge support
is unaffected. Require a current source installation, PowerShell 7.4+, the pinned
WezTerm CLI and the configured Dev Tunnel path. Do not silently substitute SSH,
WinRM, an unverified binary or a GUI connector.

## Authority and profile selection

- Match the command, host, effects and output audience to the user's current task
  and applicable standing authorization. Existing asset access does not authorize
  arbitrary shell work, messages, publication or permission changes. Do not add a
  generic approval gate for actions already authorized within that scope.
- Inspect `wezbox list` or `wezbox list --kettlebridge` and select the intended
  existing profile. `Work` in examples is a generic alias, not a discovery rule.
  Do not create/reconfigure a production host just to execute a task.
- Legacy pairing uses existing certificates and normal Dev Tunnel login. Use the
  configured identity and supported authentication recovery; no alternate account,
  raw token transfer or weakened TLS checks. Exec does not start a login browser.
- Kettlebridge requires its existing configured target/trusted broker and enrolled
  phone. Add `--kettlebridge`; exec prints an approval link, comparison code and
  local QR-page URL to stderr, without opening a browser. Manually open the QR
  page if needed and request only the necessary human phone approval. No owner-login
  fallback. `--broker HTTPS_ORIGIN` overrides only this invocation's trusted broker.

## Shipped interface

Read `wezbox exec --help` first; its supported options are authoritative. Full
semantics are in `docs/headless-exec.md` in the source/installation. The installed
Windows command goes through `lib\WezboxCommand.ps1`:

```powershell
wezbox exec Work -- pwsh.exe -NoProfile -Command "Get-Date"
wezbox exec Work --kettlebridge -- whoami.exe
```

All options go before `--`; the host executable and each argument follow it.
`--cwd` is an absolute **host** Windows path. If host PowerShell 7 is absent from
the mux's PATH, use `--remote-pwsh 'C:\Program Files\PowerShell\7\pwsh.exe'` to
select the runner bootstrap. This does not select the child command after `--`.

For automation, bypass the installed `.cmd` launcher's Windows quoting/expansion
limitations. From PowerShell 7, invoke installed `lib\Exec.ps1` with an argv array,
not a joined command string. Record a fresh ID before submission:

```powershell
$installRoot = Join-Path $env:LOCALAPPDATA 'Wezbox' # adjust for -InstallRoot
$runId = [guid]::NewGuid().ToString('N')
$execArgs = @(
    'Work', '--id', $runId, '--json',
    '--timeout-seconds', '60', '--wait-seconds', '120',
    '--max-output-bytes', '1048576',
    '--', 'pwsh.exe', '-NoProfile', '-Command', 'Get-Date -Format o'
)
$json = & pwsh -NoProfile -File "$installRoot\lib\Exec.ps1" @execArgs
$execExit = $LASTEXITCODE
$receipt = $json | ConvertFrom-Json
```

Use a reviewed host script with `pwsh.exe -NoProfile -File` for complex work.
Arguments are JSON data and reach .NET's native argument list; NUL and oversized
bootstrap requests are rejected. Cmdlets need an explicit PowerShell executable.
Do not interpolate untrusted values into `-Command`, `cmd /c` or another shell's
source; separate arguments do not make deliberately constructed shell code safe.

## Capture and interpret results

- Stdin is EOF: no piping input, prompts or TTY programs. Native live streaming is
  unavailable. Output is buffered, with distinct stdout/stderr byte pipes and no
  ordering guarantee between streams. The default combined cap is 1 MiB;
  `--max-output-bytes` accepts 1024–16777216 bytes.
- Prefer `--json`. Its `stdout` and `stderr` are **base64 bytes**, not text. Decode
  with `[Convert]::FromBase64String(...)`; choose text decoding only when the
  target's encoding is known. Without JSON, child bytes go to local stdout/stderr
  and may contain the child's own terminal escapes; diagnostics also use stderr.
- The GUI-free .NET bridge uses the private Dev Tunnel and verified mTLS to the
  pinned CLI. The runner captures child pipes and sends a paginated, SHA-256-checked
  terminal envelope. It is not scraping child screen text for output/exit codes.
- `completed` returns the native child exit code, including nonzero codes.
  `timedOut` returns 124; `unknown`/`running` return 125;
  `failed`/`outputLimit` return 126; client/pre-submission failures return 127.
  Remote codes can overlap these values: inspect JSON `state`, `exitCode`,
  `message` and `outputTruncated`, not only `$LASTEXITCODE`.
- `--timeout-seconds` is the remote deadline (default 300, range 1–86400).
  `--wait-seconds` is the client result wait (default 360, range 1–86760), not a
  cancellation guarantee. Leave delivery margin. Output overflow stops the child
  with potentially truncated bytes. Delivery is separately bounded to 30 seconds
  per page and 300 seconds overall; large output can outlast that budget.

## Unknown outcome: reconcile, never blindly replay

1. Retain the run ID, profile/auth mode and local receipt path printed to stderr.
   The ID is bound to the original executable, argv, cwd, deadline and byte cap;
   never reuse it for different work.
2. A disconnect, Ctrl+C, wait expiry or client death can happen after execution.
   Neither an error nor missing output proves no effects. There is no remote
   cancel switch, and process cleanup cannot undo writes.
3. Query the **same ID, profile and auth mode**, not a new command submission:

   ```powershell
   $statusArgs = @('Work', '--status', $runId, '--json')
   # For an original Kettlebridge run, also add --kettlebridge and its broker override, if any.
   & pwsh -NoProfile -File "$installRoot\lib\Exec.ps1" @statusArgs
   ```

4. `running` means no final receipt yet. `unknown`, including a dead owner or
   missing/invalid receipt, remains unresolved. Inspect task-specific application
   state and receipts. Never retry a possibly executed side-effecting operation
   blindly or under a new ID; decide on a new operation only after reconciliation.

Client metadata is retained at `<InstallRoot>\exec\ID-<random>.json`. Durable host
locks/results are under the mux account's
`%LOCALAPPDATA%\Wezbox\exec-receipts\ID\`; results retain captured output and are
not automatically pruned. Do not delete `owner.lock` or receipts to force reuse.
Treat output and receipts as potentially sensitive.

Exec uses isolated temporary profiles/certificates/workspace and its own tunnel;
it does not alter a GUI connector or stop unrelated shells. Its new mux window
is not automatically shown by a GUI, but its owned control pane may appear in mux
enumeration. The runner contains child descendants in a Windows Job Object;
client cleanup checks pane ownership and only cleans its own resources. Transport
loss may prevent confirming remote cleanup. Do not kill production processes by
name or remove unrelated panes/resources while diagnosing a task.

## Discovery and evidence

Source location: `skills/wezbox-exec/SKILL.md`; setup bundles it at
`<InstallRoot>\skills\wezbox-exec\SKILL.md`. A user may manually copy that directory
with `Copy-Item -Recurse` into the intended harness's `~/.agents/skills` or
`~/.claude/skills`. Bundling alone is not global discovery. Do not install/change
global skills or settings automatically as part of an execution task.

When validating development changes, see `tests/ExecRunner.Tests.ps1` and
`tests/Exec.Tests.ps1 -WeztermDirectory <isolated-pinned-tools>`. Unit tests do not
prove real GUI-free transport or live tunnel/phone acceptance. Report only tests
actually run, their results and coverage gaps; do not claim acceptance from help,
source inspection or a receipt alone.
