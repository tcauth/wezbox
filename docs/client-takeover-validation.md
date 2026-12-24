# Single interactive client validation

This feature is implemented in source and is off by default. It has not been
enabled on an existing DevBox or deployed to an installed client by this change.

## Local checks

Validated on Windows ARM64 using native PowerShell 7.7.1 and the pinned WezTerm
20240203-110809-5046fc22 binaries:

- 84 isolated ownership integration checks: authenticated ALPN/mTLS, opaque
  nested TLS, two owners, multiple streams, revocation, ownership-preserving
  retries, same-profile reopen, durable restart/corrupt/missing ledger handling,
  atomic-write failure, exec coexistence, and downgrade refusal.
- 69 Lua state/confirmation checks using WezTerm GLOBAL value-copy semantics.
  Cancel/dismiss/reload/focus/wake/late replies cannot manufacture a takeover;
  healthy Ctrl+Shift+R retains its existing reload/custom action.
- 151 lifecycle/status checks, including authenticated pushed notifications,
  revision ordering, no heartbeat traffic, and process ownership.
- 922 integrated connection/pipe/status/Lua checks.
- 45 mocked provisioning checks: default off, explicit flag forwarding,
  persistent opt-in, pairing metadata, and refusal before running-host mutation.
- Native identity/platform/peer regression checks passed on Windows. Ownership
  core, ownership fixture, and notification bridge also compile against the
  installed .NET 8.0.34 managed assemblies. This establishes API availability,
  not native Mac TLS/ALPN or PKCS#12 behavior.
- Real GUI displacement-only scenario passed: the banner explicitly names another
  sign-in; remote connection detaches; focused old client does not reclaim or
  restart its tunnel; mux remains alive.
- Feature-off real GUI recovery passed 30 checks, including a greater-than-60-second
  tunnel outage and a listening-but-unresponsive tunnel.
- Combined opt-in GUI/Kettlebridge-fixture recovery and displacement passed 48
  checks after the visible Connection-pane selection fix, including the long
  outage, stalled tunnel, preserved shell transcript, and no automatic reclaim.
- Real Windows GUI confirmation passed 28 checks: a guarded keyboard driver
  opened the actual selector, Enter on default Cancel kept the other owner ready,
  explicit Reconnect displaced it, and the original remote shell transcript was
  reattached. Screenshots of the selector and restored terminal were inspected.
- Headless ownership smoke passed 127 checks, including exact 100 KiB delivery
  and preservation of an existing interactive owner.

## Failures encountered, not counted as passes

Earlier combined GUI tests asserted that all non-Connection tabs disappear.
Pinned WezTerm can leave a local Connecting... tab after failed attachment; this
is not an active remote stream. Displacement now explicitly activates the local
Connection pane, and integration checks assert the actual visible window title.

An initial GUI confirmation driver used posted key messages, which do not update
Windows modifier key state. That driver did not prove the dialog worked. The
passing run used guarded real keyboard input to the owned foreground fixture,
then restored the previous foreground window. No keys went to a production pane.

Some earlier full headless runs failed a global no-new-GUI observation, large-page
delivery, or cleanup. They are not represented as full-suite passes. A bounded
isolated ownership smoke subsequently passed; the complete existing headless CI
suite remains configured separately.

## Remaining acceptance

The first PR CI run passed the native ownership suite (82 checks; the two
Windows-specific replacement-failure assertions do not run on Mac) and all 151
notification/lifecycle checks on both macOS Intel and ARM. Those jobs later
failed in a Kettlebridge fixture whose bare notification pipe name exceeded the
Darwin socket limit; that fixture now uses a short private absolute endpoint.
The Windows run passed ownership/lifecycle coverage, then exposed a provisioning
assertion-helper scope issue after a prior module import; that test now receives
its assertion callback explicitly and passes with a preloaded module locally.
The full corrected CI run is pending. CI's installed `pwsh` runtime is not pinned
to the minimum supported PowerShell 7.4/.NET 8 version.

A physical Windows-to-Mac takeover and native macOS confirmation interaction
remain to be tested. No battery benchmark or security-isolation claim against
the same credential-holding OS user is made.

Enabling the host changes its listener layout, so existing active hosts require
a planned maintenance window; setup refuses to restart their live mux/shells.
