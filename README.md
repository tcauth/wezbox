# Wezbox

A private, persistent PowerShell terminal on your Windows DevBox, opened from
WezTerm on your Windows laptop. No RDP or SSH server needed.

```text
Laptop WezTerm -- mutual TLS over Dev Tunnel --> headless WezTerm mux --> PowerShell 7
```

## Install

Preview release: Windows x64 on both machines. Run the appropriate command
in PowerShell as your normal user, not an administrator.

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

Windows 10/11 x64 on both machines. Run as your normal user, not an administrator.
The scripts bootstrap portable PowerShell 7 if necessary, install a pinned
WezTerm build, and download Microsoft's signed Dev Tunnel CLI if it is missing.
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

Both machines must already be logged into Dev Tunnel with the **same account**.
Setup never initiates interactive authentication. If needed, explicitly run
`devtunnel user login` on each machine and rerun setup. If the CLI was downloaded
privately, the error gives its executable path. Follow your organization's
authentication policy; device-code login is not required.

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
