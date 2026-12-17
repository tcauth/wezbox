# Wezbox

A private, persistent PowerShell terminal on your Windows DevBox, opened from
WezTerm on your Windows laptop. No RDP or SSH server needed.

```text
Laptop WezTerm -- mutual TLS over Dev Tunnel --> headless WezTerm mux --> PowerShell 7
```

## Install

The pinned `v0.1.0` preview supports Windows x64 on both machines. The current
source also supports Windows ARM64 **laptops**, using the same pinned x64 WezTerm
under Windows x64 emulation (not an ARM64-native WezTerm build). DevBox hosts remain
Windows x64 only. Run setup in PowerShell as your normal user, not an administrator.

The retained-window/reconnection update is currently on `main`. To install it,
use a source checkout of `main` and run `setup-laptop.ps1`; the pinned `v0.1.0`
bootstrap commands below still install the original preview.

**DevBox:**

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/tcauth/wezbox/v0.1.0/install.ps1))) -Role DevBox
```

**Laptop:**

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/tcauth/wezbox/v0.1.0/install.ps1))) -Role Laptop
```

Review downloaded scripts before running them if required by your policy.

For ARM64 laptop support, run `setup-laptop.ps1` from the current source checkout,
not the pinned release bootstrap above. The laptop must support Windows x64
emulation. Both legacy pairing and `-Kettlebridge` laptop setup use this platform
support; ARM64 DevBox/host setup is not supported.

Windows PowerShell 5.1 setup first reuses an installed `pwsh.exe` 7.4+ on PATH
(including native ARM64 PowerShell). Otherwise it uses the pinned portable x64
PowerShell bootstrap, verifying the download checksum and checking that the
executable runs PowerShell 7.4+ before relaunching setup. On ARM64, that portable
fallback also relies on Windows x64 emulation. Setup installs the pinned x64
WezTerm build and downloads Microsoft's signed x64 Dev Tunnel CLI if it is missing.
No Python, OpenSSL, or Git is required by the installers.

The bootstrap downloads the pinned `v0.1.0` source and starts the appropriate
setup script. Alternatively, download the release's source ZIP and extract it
on each machine, then run the following commands from the extracted directory.

**1. On the DevBox:**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-devbox.ps1
```

Enter a name (for example `Work`) and a pairing password of at least 12 characters.
The installer prints the path to an encrypted `Work.wezbox` pairing file.
Securely copy that file to your laptop; share its password separately.

**2. On the laptop:**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-laptop.ps1
```

Enter the pairing file path, password and optional local alias. The installer
opens the remote terminal immediately. In subsequent terminals:

```powershell
wezbox Work
wezbox list
wezbox stop Work
```

The WezTerm window title shows the local profile alias and active tab title,
for example `WezBox [Work] — PowerShell`. The profile stays visible when switching
tabs and on the `Connection` tab during a disconnect. Ordinary local WezTerm
windows are unaffected.

Keep the connector terminal running while using its WezTerm window.
Stopping the connector disconnects its window, **not the remote mux or shells**.
Sleep, tunnel expiry and transport loss no longer close the WezTerm window:
a local **Connection** status tab keeps it open. Activate the window to recover
the tunnel and reattach to the existing remote shells in that same window.
Failed recovery retries with backoff while the window is focused; inactive
windows do not restart their tunnels. Closing the connector is still an explicit
disconnect; reopen it with `wezbox Work`.

The persistent helper waits on C# named-pipe/process events rather than polling
files. A random, current-user-only Windows named pipe carries bounded JSON
request/reply frames (maximum 4096 bytes). The local Connection tab bridges pane
input to the pipe and pushes replies through WezTerm user-variable events;
blocking pipe I/O never runs in GUI callbacks. Only that local pane can deliver
reconnect replies. Requests are correlated, duplicate replies cannot reattach,
and retrying the latest request does not repeat tunnel recovery.

Window focus comes directly from WezTerm. The two-second status callback checks
in-memory connection state and schedules disconnected retries; it does not read
reconnect files. `presence.json` remains one-time window identity/discovery
metadata, not a heartbeat or reconnect message channel. Legacy `reconnect.json`
and `reconnect-result.json` files are ignored, even when locked.
Generated GUI configuration lives in `profiles\NAME\gui\`, separate from mutable
IPC and tunnel logs: the pinned WezTerm watches its config's parent directory,
so placing those files together would repeatedly reload the GUI configuration.

### Optional Kettlebridge phone approval (source preview)

The default commands above remain the legacy pairing/owner-login mode. An updated
source installation can opt into a separate native client, including on a fresh
machine without a `.wezbox` pairing archive or a client-side owner login:

```powershell
# Run from a complete updated source checkout on the new laptop.
# Installs tools + the normal wezbox command; no pairing archive or owner login.
.\setup-laptop.ps1 -Kettlebridge -Name Jarvis -Broker https://TRUSTED-BROKER -NoConnect

# In a new terminal (the broker origin is already saved):
wezbox Jarvis --kettlebridge
wezbox list --kettlebridge
wezbox stop Jarvis --kettlebridge
```

Scan the local browser QR with the already-enrolled phone, compare target/code,
and explicitly approve. Wezbox then opens the normal WezTerm GUI on the existing
remote mux and shells. Kettlebridge authorizes the connection; terminal data goes
directly through the private Dev Tunnel with end-to-end WezTerm mutual TLS.

For another registered target, the same installed tools are reused without a
legacy profile or another installer run:

```powershell
wezbox OtherBox --kettlebridge --broker https://TRUSTED-OTHER-BROKER
```

`install.ps1 -Role Laptop -Kettlebridge -Name Jarvis -Broker https://TRUSTED-BROKER -NoConnect`
from a complete checkout uses its co-located setup script, not the old release.
A standalone downloaded bootstrap must select an explicit reviewed `-Ref` that
contains Kettlebridge support. The default pinned `v0.1.0` download does **not**
support Kettlebridge; it is never silently selected for this mode. `-Repository`
and/or `-Ref` explicitly select downloaded source instead of local setup.

The broker must already register that target and the phone must already have a
host-enrolled Kettlebridge session. The alias does not discover a broker globally:
provide its trusted HTTPS origin once (or answer the first-use prompt). Existing
laptop profiles can use `--kettlebridge` without changing their default mode.

A local IPv4-loopback browser page shows a bundled QR, comparison code and status.
Compare the code on the trusted phone before explicitly approving. Scanning alone
never enrolls or approves a phone. Requests expire after three minutes; phone trust
lasts at most 24 hours and ends on gateway restart. The browser never receives a
relay token, private key or decrypted grant. Native requests retain normal TLS
verification, reject redirects and send no Origin/cookies; the optional tunnel
interstitial-skip header is informational, not authentication.

Mode metadata, protected local RSA key, issued public certificates, GUI config and
logs live under `profiles\NAME\kettlebridge\`; legacy profiles/certificates are not
overwritten. Only nonsecret broker/target/tool metadata is saved in its profile.
The relay token stays in connector memory and reaches the CLI only through UTF-8
stdin (`--access-token -`); CLI diagnostics are allowlisted before disk. Certificate
CN is the registered **host username**, with client-auth-only EKU, `CA=false`, and
at most 24 hours/actual token/CA lifetime. Server `expected_cn` stays `localhost`.
Valid credentials are reused in memory. Expiry requires another phone approval on
reconnect, retaining the GUI/stable forwarder and remote mux/shells; there is no
owner-login fallback. A healthy established connection is not torn down just because
its grant expires or its window gains focus. Closing the helper loses its in-memory
relay token.

Client prerequisites are still PowerShell 7.4+, the pinned WezTerm and signed Dev
Tunnel CLI: no Node, Python, OpenSSL, Git, QR service or browser CDN. The unmodified
`qrcode-generator@1.4.4` browser source, MIT license, public provenance and SHA-256
are in `lib/kettlebridge-qr*`.

Tests: `pwsh -NoProfile -File tests/Kettlebridge.Tests.ps1` runs logic-only checks.
Add `-OsContracts` for task-owned crypto/ACL/loopback/fake-CLI/stdin contracts, and
`-WeztermDirectory <isolated-pinned-tools>` for headless CSR-leaf mTLS contracts
(no GUI, account or real tunnel). Two-machine/actual-phone acceptance is a separate
opt-in gate; isolated tests do not establish that live end-to-end result.

In **legacy mode**, both machines must already be logged into Dev Tunnel with the **same account**.
Setup never initiates interactive authentication. If needed, explicitly run
`devtunnel user login` on each machine and rerun setup. If the CLI was downloaded
privately, the error gives its executable path. Follow your organization's
authentication policy; device-code login is not required.

### Experimental macOS laptop client

The source checkout supports Kettlebridge-approved connections from Intel and
Apple Silicon Macs to the existing Windows DevBox. The Windows host and broker
protocol are unchanged. Mac legacy pairing and DevBox hosting are not supported.
This is experimental source functionality, not a claim that real Mac/phone/GUI
acceptance has passed. The pinned `v0.1.0` bootstrap does not include it.

Install PowerShell 7.4+, the trusted macOS WezTerm
**20240203-110809-5046fc22** app, and Microsoft's Dev Tunnel CLI first. Put WezTerm
in `/Applications/WezTerm.app` or `~/Applications/WezTerm.app`, or expose its
`wezterm` and `wezterm-gui` binaries on PATH. Expose `devtunnel` on PATH too. Setup
checks the exact CLI/GUI WezTerm versions; it does not download, checksum-verify,
replace or update these user-installed Mac applications.

From this source checkout, substitute your existing target and trusted broker:

```sh
pwsh -NoProfile -File ./setup-laptop.ps1 -Kettlebridge -Name Work -Broker https://TRUSTED-BROKER -NoConnect
export PATH="$HOME/Library/Application Support/Wezbox/bin:$PATH"
wezbox list --kettlebridge
wezbox Work --kettlebridge
```

Approve on the already trusted phone and compare the code. `-NoConnect` is
optional: omit it to connect immediately after setup. To disconnect without
stopping the remote shells, close the connector or run:

```sh
wezbox stop Work --kettlebridge
```

The default local root is `~/Library/Application Support/Wezbox`; `-InstallRoot`
overrides it. Private directories use mode `0700` and generated private text/JSON
files use `0600`. Setup creates an owner-executable POSIX launcher and prints a
PATH instruction; it never edits shell startup files. With `-NoConnect`, setup
creates only runtime/nonsecret metadata: no approval, login, keys, certificates,
tunnel or broker request.

Mac connections use a dedicated worker session and a reciprocal guardian before
starting tools. A short private `/tmp/wezbox-<random>/` directory contains
current-user-only control sockets, independently of long macOS TMPDIR paths.
The Connection-pane helper monitors its owner separately because PTYs create a
new session. Native pipe peer PID, process creation identity, actual GUI parent
and GUI socket peer checks bind the bridge; native AppKit foreground checks
supplement the retained Lua window-focus guards. No Accessibility/AppleEvent
permission or permissive foreground/IPC fallback is requested.

This supervision covers the expected pinned GUI/tunnel topology and separately
monitored status helper. It is **not kernel-enforced Job Object containment**:
simultaneously killing both supervisors, or an unexpected persistent descendant
that deliberately detaches into an unmonitored session, is outside that guarantee.
Cleanup is nonrecursive and limited to the owned sockets/empty runtime directory;
a crash before guardian readiness can leave an empty private directory.

See [the MacBook test checklist](docs/macos-testing.md) for isolated contracts,
real GUI/phone acceptance and safe diagnostics. CI runs native Mac contracts
without a real broker or phone; fixture success is not end-to-end acceptance.

### Noninteractive options

Use PowerShell 7.4+ when supplying a SecureString password programmatically:

```powershell
.\setup-devbox.ps1 -Name Work -Port 9879
.\setup-laptop.ps1 -Name Work -PairingFile "$HOME\Downloads\Work.wezbox" -NoConnect
```

`-InstallRoot` defaults to `%LOCALAPPDATA%\Wezbox`.
The laptop alias may differ from the DevBox name. Each connection has its own
certificates, profile and logs. A loopback-only, byte-transparent forwarder keeps
the GUI's address stable when a restarted tunnel chooses a different local port.
TLS remains end-to-end; certificate and hostname verification are unchanged,
and established forwarding connections have no idle timeout.

## What setup changes

- DevBox: installs headless WezTerm only, binds mux to `127.0.0.1`, creates a
  new owner-only tunnel exposing one mux port, and registers limited-privilege
  interactive-user login tasks for mux, tunnel and a two-minute health check.
- Laptop: installs an isolated, matching portable WezTerm GUI and adds the
  `wezbox` command to the current user's PATH. Existing WezTerm config, domains
  and installation are not overwritten. Wezbox uses its own window/config.
- Both: writes only to the chosen install root, apart from the DevBox's scheduled
  tasks and the user's PATH. Downloads are checksum-verified (PowerShell/WezTerm)
  or Authenticode-verified (new Dev Tunnel CLI downloads).

Rerunning setup preserves existing certificates and live host tasks. A conflicting
name or port fails instead of replacing another connection. The host health check
restarts only a disconnected tunnel after two failed checks. It starts a stopped
mux but never restarts a live mux.

## Optional Windows mux stack workaround

For repeated `0xc00000fd` (stack overflow) crashes on the pinned unsigned Windows
mux, this source checkout includes an **opt-in mitigation**, not a confirmed fix
for [upstream issue #7861](https://github.com/wezterm/wezterm/issues/7861). It raises
the executable's default stack reserve from 1 MiB to 8 MiB while leaving its
4 KiB initial commit unchanged. Reserved address space is not an immediate 8 MiB
physical-memory allocation. `RUST_MIN_STACK` is not equivalent: it does not set
the Windows main thread's stack size. More stack will not fix infinite recursion.

From this checkout, using PowerShell 7.4 or newer on the Windows x64 DevBox:

```powershell
pwsh -NoProfile -File .\set-mux-stack.ps1 `
    -ProfilePath "$env:LOCALAPPDATA\Wezbox\profiles\Work\profile.json" -StackReserveMiB 8
```

Use the exact existing **host** profile path (including a custom install root).
The command verifies all four original runtime files against `dependencies.json`,
rejects signed/unsupported mux inputs, and creates a separate profile-private
runtime. Shared upstream files and other profiles stay untouched. It selects the
copy through the profile's existing `weztermDirectory` field and records hashes
and the original path for rollback. Repeat enable verifies and reuses that copy;
conflicting files fail rather than being overwritten. Do not edit the profile or
run setup concurrently with this maintenance command; its lock coordinates only
other invocations of the same command.

**No mux is restarted.** Selection applies on the next mux start, including
an automatic recovery start. A currently running mux retains its old stack.
Restarting mux ends every shell it hosts, so save work before separately arranging
a restart. This command does not touch tasks, tunnels, PATH, pairing or certificates.
Do not rerun host setup merely to activate it: setup can provision services and
start stopped tasks. The pinned release installer does not include unreleased
source-checkout changes automatically.

Rollback selects the verified original runtime on the next start:

```powershell
pwsh -NoProfile -File .\set-mux-stack.ps1 `
    -ProfilePath "$env:LOCALAPPDATA\Wezbox\profiles\Work\profile.json" -StackReserveMiB 0
```

Rollback uses recorded original hashes, preserves unrelated profile settings,
and leaves the derived files in place so a running mux is not disturbed. Do not
delete a runtime while a process uses it. Track recurrence only after confirming
the next mux runs from the selected directory. This helper targets repo-managed
host profiles; it does not discover or modify older custom mux launchers.

## Security and limitations

The connection requires both Dev Tunnel account authorization and a client
certificate signed by the connection's private CA. Hostname checks stay enabled.
The pairing file uses AES-256-GCM with PBKDF2-SHA256 (210,000 iterations, random
salt/nonce); it includes only the client private key/certificate, public CA and
connection metadata, **never the CA/server private keys or account tokens**.
Treat it as a credential and delete unneeded copies after pairing.

Private directories grant access only to the current user, SYSTEM and local
Administrators. Client certificates expire after two years; certificate rotation
is not implemented in this first version. Reconnection never opens a login
browser or bypasses authentication; expired authentication remains visible in
the connector's recovery warning while the window stays open.
Use a new profile to replace a connection, and explicitly delete the old tunnel
to revoke it. Do not publish profiles, pairing files or private keys.

DevBox tasks start **after the user logs into Windows**, not before first login
after reboot. No automatic Windows login, firewall opening or elevated service is
configured. Sessions survive transport loss only while their mux/processes remain
alive. Dev Tunnels is a preview service, not a production availability guarantee.
GUI and mux use the same pinned WezTerm release to avoid codec mismatches.

## Remove

First stop laptop connectors with `wezbox stop NAME`. On the DevBox, inspect
`profiles\NAME\profile.json` under the install root for its exact `taskPrefix`
and `tunnelId`. Stop and unregister only its `-Health`, `-Tunnel`, and `-Mux`
tasks, then explicitly delete that tunnel with `devtunnel delete TUNNEL_ID`.
Stopping mux terminates its shells. Remove only that profile's directory and
encrypted export. Remove the user PATH entry only when uninstalling all profiles.

## Development

```powershell
pwsh -NoProfile -File .\tests\Run-Tests.ps1
```

Tests use temporary private directories and isolated processes; they do not
change your real tunnels, PATH or scheduled tasks. Tunnel provisioning is mocked;
the optional `-WeztermDirectory` parameter also checks a real isolated mux and TLS
connection. Cross-machine relay connectivity and the interactive GUI need a
manual smoke test on your actual DevBox and laptop.

The optional `tests\Reconnect.Tests.ps1` exercises a real isolated GUI and TLS
mux, retains its window beyond the 60-second client timeout, then checks recovery
after a foreground-state transition. It controls the foreground adapter because
Windows can deny synthetic activation; it never uses your real tunnels.
Add `-Kettlebridge` to exercise the real native token-stdin/forwarder/GUI/mTLS path
while the fake CLI is explicitly logged out. That isolated mode substitutes only
the approval/service boundary and verifies healthy-session expiry preservation,
exactly one expired-credential reapproval on actual reconnect, sanitized diagnostics
and remote-shell preservation. It is not physical-phone or live-service acceptance.

See [the laptop verification record](docs/kettlebridge-laptop-verification.md) for
executed coverage and the remaining physical-phone gate.
