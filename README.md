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

## Paste a screenshot into a server agent

After installing this version on the **laptop**, copy an image (for example with
Windows Snipping Tool), select the remote agent's pane, and press
**Ctrl+Alt+Shift+V**. A local `Paste image` tab captures the Windows image clipboard
and uploads a PNG through the existing authenticated mux connection. When the
upload succeeds, focus returns to the original pane and a quoted **DevBox-local
image path** is pasted there. Add your question and submit it yourself: the
shortcut never presses Enter or sends shell commands to the agent pane. Ordinary
text paste is unchanged. The receiving agent must support reading local images.

No SSH server, extra tunnel port, credentials, or host reinstall is needed. A
short-lived Windows PowerShell receiver runs in a separate remote tab; bounded,
acknowledged frames, a length limit and SHA-256 verification guard the transfer.
The receiver suppresses image-data echo and is closed after success or failure.
Failures stay visible in the local helper tab and do not paste a partial path.
Select an attached, responsive pane belonging to this profile; the local
Connection tab and other domains cannot initiate an upload.

Images are limited to **8 MiB after PNG encoding** and **40 million pixels**.
The laptop does not save a clipboard image file. Uploaded images remain in a
private, randomly named directory under the DevBox user's
`%LOCALAPPDATA%\Wezbox\clipboard` so the agent can read them later. Delete those
image directories when no longer needed; successful uploads are not automatically
expired. Containers/WSL need an accessible mapping of that Windows path. Clipboard
files, text-only clipboard contents, and non-Windows hosts are not supported.
Large images can take time because this deliberately uses the terminal transport,
not a bulk file-transfer service. Avoid typing into or closing the temporary tabs
during an upload.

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

`tests\ImageUpload.Integration.Tests.ps1 -WeztermDirectory <portable-runtime>`
checks clipboard-image transport with a real isolated GUI and TLS mux, including
a multi-frame PNG, private output permissions and path paste without submitting.
It generates its own image and does not read or modify the Windows clipboard.
