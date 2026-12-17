# Kettlebridge laptop verification

Recorded 2026-12-17 UTC (2026-12-16 Pacific). This record distinguishes isolated
contracts from actual two-machine acceptance. Physical-phone approval, actual
laptop-to-host terminal execution and still-valid-grant transport recovery passed.
Full-lifetime expiry/reapproval remains an isolated-test result, not a live claim.

## Implementation completed in this continuation

- Preserved the pending native safe-diagnostic changes from the host checkout:
  controlled stage/category errors without raw response bodies or credentials.
- Added Windows ARM64 laptop setup through pinned x64 WezTerm under Windows
  emulation. Native PowerShell 7.4+ is usable; Windows PowerShell 5.1 detects the
  native processor architecture before handing off. Hosts remain Windows x64 only.
- Pinned the vendored QR JavaScript to LF with `.gitattributes`; Windows Git's
  `core.autocrlf=true` otherwise changes its cryptographic source hash.
- Removed grant expiry as an independent reason to stop a healthy tunnel during
  focus recovery. The provider checks expiry when an actual transport restart is
  needed, preserving already-established sessions.
- Added a bounded phase-transition confirmation poll. A pending/issuing response
  can become stale in flight while the host advances before its deadline. One
  same-receipt poll within a five-second boundary allowance may observe that
  transition; the original server deadlines and absolute ceilings never move.
  Expired same-phase responses and excessive latency still fail closed.

## Executed on a Windows ARM64 laptop

| Check | Result | Boundary |
|---|---:|---|
| `tests/Run-Tests.ps1` | 253 checks passed | Includes installer routing/forwarding plus actual Windows PowerShell 5.1 architecture detection and handoff to installed ARM64 PowerShell 7.7.1 |
| `tests/Kettlebridge.Tests.ps1 -OsContracts -WeztermDirectory <pinned-tools>` | 206 checks passed | Generated keys, ACLs, loopback page, fake logged-out CLI/token stdin, fresh/additional-target profiles, phase races, real isolated pinned-mux mTLS |
| `tests/Reconnect.Tests.ps1 -WeztermDirectory <pinned-tools>` | 22 checks passed | Real isolated GUI, >60-second outage, retained window and remote shell |
| `tests/Reconnect.Tests.ps1 -Kettlebridge -WeztermDirectory <pinned-tools>` | 28 checks passed | Real native stdin/GUI/mTLS; fake approval/service boundary; healthy expiry and one reapproval after actual outage |
| Kettlebridge `tests/fixtures/WezboxCrossRepository.ps1` | passed | Native proof/CSR, Node phone-CSRF routes, host crypto, encrypted grant, native validation/ACK/cache; fake service-token boundary |

Negative mTLS cases intentionally produce handshake diagnostics while confirming
rejection of the wrong host/client identity. Their successful rejection is not a
live-service failure.

## Actual host/client observations

- The existing headless host was already registered with the Kettlebridge broker.
  A dedicated remote inspection shell established the host's actual identity.
- The initial inspection preserved the host's existing mux identity and broker.
  At the later phone test, the broker processes had stopped and their saved status
  was stale. The supported broker startup restored service without restarting mux.
- Physical scans exposed a SameSite=Strict entry-navigation bug: the approval GET
  required the cookie that browsers withhold on cross-site QR navigation. The broker
  now serves only the static approval shell publicly; the same-origin session,
  review and decision endpoints still require phone trust and mutation CSRF/origin
  checks. The focused broker suites passed 40 logic/mailbox and 4 HTTP contracts.
  Applying that fix required a broker-only restart and fresh phone enrollment.
- A separate laptop runtime and fresh Kettlebridge profile were prepared using
  verified pinned tool binaries. No legacy pairing archive, client certificate or
  private key was copied into that profile. Existing runtime/PATH/profile settings
  were not replaced.
- An initial request expired without approval and without owner-login fallback.
  After the operator's physical phone enrollment and explicit approval, production
  issuance delivered a new client certificate and delegated relay token; the real
  native tunnel forwarded to the existing host mux and the laptop GUI attached.
- A dedicated remote verification pane printed the expected host identity and
  shell PID 22948 and set an in-memory marker. Only the task-owned delegated tunnel
  was stopped (PID 62188, verified parent/executable/creation time). It restarted
  as PID 63116 with the still-valid in-memory grant, without another phone scan.
  GUI PID 51584 and its native window were unchanged. A new command printed the
  same host, same shell PID 22948 and the original in-memory marker after recovery.
  This establishes actual two-machine terminal execution and live shell retention,
  not merely successful broker ACK or relay startup.
- The laptop already has a legacy owner session. Isolated tests explicitly use a
  logged-out fake CLI, but this laptop is not evidence of a globally logged-out
  second machine.

## Standard installer and command completion

- Ran the real `setup-laptop.ps1 -Kettlebridge ... -NoConnect` into an empty
  task-owned installation directory. The pinned WezTerm archive was downloaded
  and checksum-verified; no existing WezTerm binaries or profile credentials were
  copied into it. The existing installed Dev Tunnel CLI and PowerShell were reused.
  The generated normal `bin/wezbox.cmd` passed list/stop commands. No legacy profile
  or certificate/key directory was created. The temporary PATH addition was
  restored so the standard installation remained the selected command.
- Packaged credential-free source ZIP was extracted into a fresh directory, then
  its co-located `install.ps1 -Role Laptop -Kettlebridge ... -NoConnect` was invoked
  through actual Windows PowerShell 5.1. It handed off normally, downloaded the
  pinned tools into another empty installation and produced a working standard
  `wezbox.cmd`. No pairing archive, legacy profile or credentials were used.
- Added nonsecret root-level laptop-tool metadata so another registered target
  can be configured on first `wezbox NAME --kettlebridge --broker ORIGIN` without
  needing a same-name legacy profile or repeated setup.
- Fixed `install.ps1` to use co-located setup when run from a source checkout and
  forward nonsecret role-specific options. Explicit repository/ref selectors use
  downloaded source. Standalone Kettlebridge without a supporting explicit ref
  fails instead of silently installing pinned legacy v0.1.0. Synthetic bootstrap
  tests also passed under Windows PowerShell 5.1.
- Backed up the standard laptop runtime, then ran normal setup into the existing
  standard installation. Verified legacy Jarvis/Vishanti profile and GUI config
  hashes unchanged, legacy certificate lengths/write times unchanged, shared
  appearance hash unchanged and installed library hashes equal to source.
- Executed the actual PATH-resolved `wezbox Jarvis --kettlebridge`, not the test
  launcher. Physical-phone approval delivered fresh credentials under the standard
  profile subtree. Its normal WezTerm GUI executed a command on the expected host
  in PowerShell PID24980. Stopping only its verified owned tunnel triggered recovery
  in the same GUI PID11332/window and same shell PID24980; an in-memory marker was
  printed after recovery. Legacy no-flag mode remains unchanged.

## Remaining live coverage

- Full real-service grant expiry and later physical-phone reapproval were not
  accelerated or simulated against the production host. Isolated GUI/provider
  tests cover this branch, but do not establish its live-service result.
- A genuinely globally logged-out Windows client was not used. Explicit native
  `--access-token -` was used here, with no owner-login preflight/fallback.
- No public release was published. Fresh machines need this updated source bundle
  or a supporting source ref after publication, not the old pinned bootstrap.

Do not extend request lifetimes, reuse enrollment cookies elsewhere or substitute
owner authentication to bypass the phone step. Do not copy tokens or host keys
into reports. The focused broker fix was deployed to the existing host
checkout/gateway. Runtime acceptance preceded source publication; Git history and
the associated pull requests record the subsequent publication.
