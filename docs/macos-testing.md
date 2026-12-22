# Experimental MacBook client testing

The Mac client is Kettlebridge-only. Keep the existing Windows DevBox and broker
running normally; no host reinstall, new phone enrollment, owner login or tunnel
permission change is required. Experimental Mac client support is merged into
`main`; this guide does not claim that real-device acceptance has passed.

## 1. Get current source and prerequisites

```sh
git clone https://github.com/tcauth/wezbox.git
cd wezbox
```

For an existing checkout, preserve local changes before updating. If testing an
unmerged follow-up, use its reviewed source revision instead; cloning `main`
does not include changes that have not been pushed or merged.

Install these through their normal trusted distribution paths:

- [PowerShell](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-macos)
  7.4 or newer, available as `pwsh`.
- The exact [WezTerm 20240203-110809-5046fc22 release](https://github.com/wezterm/wezterm/releases/tag/20240203-110809-5046fc22),
  installed as `/Applications/WezTerm.app` or `~/Applications/WezTerm.app`, or with
  both `wezterm` and `wezterm-gui` on PATH. The latest release is not a substitute
  for the host's pinned codec version.
- [Microsoft Dev Tunnels CLI](https://learn.microsoft.com/azure/developer/dev-tunnels/get-started),
  with `devtunnel` available on PATH.

The client checks the exact CLI and GUI version strings. It does not download,
verify a new Mac artifact checksum, update applications, or bypass normal macOS
application trust controls. Use the appropriate trusted build for your Mac.

## 2. Run isolated contracts first

From the checkout:

```sh
pwsh -NoProfile -File ./tests/Platform.Tests.ps1
pwsh -NoProfile -File ./tests/Peer.Tests.ps1
pwsh -NoProfile -File ./tests/NativeIdentity.Tests.ps1
pwsh -NoProfile -File ./tests/MacProcess.Tests.ps1
pwsh -NoProfile -File ./tests/Kettlebridge.Tests.ps1 -OsContracts
```

Run each command in its own PowerShell process as shown, not by dot-sourcing the
suites into one shared session. Process-supervision types retain session state.

These tests use disposable directories, fake tools, local sockets and owned
processes. They do not use your broker, phone, owner account, production tunnel
or installed runtime. Lifecycle tests deliberately terminate only their own
identified fixtures. The Mac process suite includes a bounded startup timeout,
so a successful run is not instantaneous.

The suites cover platform/setup paths, private modes, real local peer identity,
framing/cancellation, independent status-helper lifetime, native identity checks,
intentional stop versus launcher/worker/guardian failure, and unrelated-process
survival. Kettlebridge contracts additionally exercise native keys, grant
validation, approval-state transitions, a protected loopback page and fake-CLI
token-on-stdin transport without a real broker. They do not prove the actual
WezTerm GUI's process topology or a phone-approved connection.
On Windows, the same Mac process suite runs compilation/identity guards only;
`-CompilationOnly` makes that intent explicit.

If a contract fails, retain the terminal output and stop before the live test.
Do not work around a native identity failure by disabling the guard or granting
Accessibility/AppleEvent permissions.

## 3. Prepare without connecting

Replace `Work` and the broker placeholder with an existing registered target and
its trusted HTTPS broker origin:

```sh
pwsh -NoProfile -File ./setup-laptop.ps1 \
  -Kettlebridge -Name Work -Broker https://TRUSTED-BROKER -NoConnect
export PATH="$HOME/Library/Application Support/Wezbox/bin:$PATH"
wezbox list --kettlebridge
```

`Work` is the existing broker target, not an arbitrary new Mac host name. For a
target registered as `laptop`, use `-Name laptop` above and
`wezbox laptop --kettlebridge` to connect. The explicit `--kettlebridge` flag is
required on macOS; `laptop` is not a subcommand.

For a custom `-InstallRoot`, use the PATH instruction setup prints instead.
Preparation writes local runtime files and nonsecret profile/tool metadata only.
It must not open approval, generate a client key, contact the broker, or start a
tunnel. Existing WezTerm configuration and shell startup files are not changed.

Record the checkout commit (`git rev-parse HEAD`), `sw_vers`, `uname -m`,
`pwsh --version`, the pinned WezTerm version and the Dev Tunnel CLI version.
These are useful environment diagnostics, not acceptance by themselves.

## 4. Real connection acceptance

Keep the connector terminal visible:

```sh
wezbox Work --kettlebridge
```

Check each item and record PASS, FAIL or NOT RUN rather than inferring success
from a queued request, HTTP response or open local window:

- The local approval page/QR opens. Compare the code on the already trusted
  phone, then explicitly approve. Scanning alone must not approve or enroll.
- A dedicated WezTerm window opens, retains a local Connection tab and actually
  runs a command on the Windows DevBox. Confirm the remote host identity.
- No owner-login fallback or Accessibility/AppleEvent automation prompt appears.
- Create a long-running remote shell activity or leave a uniquely named remote
  shell variable as evidence. Closing only the Mac connector must not terminate
  the host mux or remote shells.
- Reopen the connection and verify the same remote shell/activity remains.
- Press Ctrl+C in the foreground connector terminal. It must stop the owned local
  connection promptly without leaving its tunnel/GUI running or stopping remote
  shells. Reopen afterward. This real-terminal check is separate from CI SIGINT.
- Switch focus between this window, another WezTerm window and another app.
  Background windows must not start reconnect loops or attach on stale replies.
- Temporarily interrupt the Mac network, then restore it. The original window
  and Connection tab must remain; foreground recovery must reattach existing
  remote shells without spawning a replacement window or restarting the host.
- Sleep and wake the Mac, restore connectivity and repeat the same-window check.
- Run `wezbox stop Work --kettlebridge` from another terminal. It must acknowledge
  the owned local supervisor, close the local connection and leave remote shells
  alive. Check both terminals: the stop command and original connector must exit
  successfully, without a "Mac connector exited with code" crash diagnostic.
  A later connection must still work.
- If a safely configured short-lived test grant is already available, verify
  that expiry does not tear down a healthy existing connection on focus. Only a
  new establishment/recovery attempt needing credentials should request approval
  again. Do not change the system clock or production grant policy for this test;
  otherwise record this case NOT RUN.

The isolated process suite tests forced termination. Do not use `killall` or
broad process-name matching against real WezTerm, PowerShell or Dev Tunnel
processes. The native scheme supervises the pinned cooperative topology; it is
not arbitrary-descendant containment or protection against simultaneous forced
loss of both supervisors.

## 5. Report a failure safely

Useful nonsecret evidence includes:

- Commit, OS/architecture and tool versions.
- Failing command and exact stage/error category.
- Whether approval completed, whether a remote command actually ran, and which
  window/pane survived.
- Relevant sanitized `connect.stdout.log` / `connect.stderr.log` entries under
  the selected profile and isolated-test assertion output.

Do not attach entire profiles or private directories. Never share private keys,
pairing archives, decrypted grants, relay tokens, raw authentication material or
phone/browser session data. Inspect diagnostics before pasting them into a PR.
Do not publish a real broker or internal target unnecessarily.

Real Mac/Windows/phone acceptance remains a separate gate even when all isolated
CI contracts pass. Record the tested revision and actual PASS/FAIL/NOT RUN results
before describing the experimental client as accepted on a real MacBook.
