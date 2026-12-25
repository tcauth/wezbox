# Phone-selected Kettlebridge bootstrap

This feature removes **per-instance broker URL and target entry** from a new
client connection. With current WezBox, Kettlebridge and Teacup:

```powershell
wezbox --kettlebridge
```

The local helper opens its loopback QR page. In Teacup, choose the intended
paired instance in Settings, choose **Connect WezBox**, and scan. Select a
registered target and continue through the disclosed pairing relay. Compare
the laptop's code with Teacup and approve. The same QR starts selection and
approval; no second scan is required. WezBox saves the selected target/broker,
uses the existing KBW1 credential flow and opens the terminal normally.

## Prerequisites and honest deployment boundary

- Register the host target and enable the Kettlebridge broker as before.
- Pair Teacup to that instance normally. This QR **cannot enroll an untrusted
  phone**, extend phone trust, or bypass the target's authorization policy.
- Install current client prerequisites once:
  `./setup-laptop.ps1 -Kettlebridge -PhoneSelect -NoConnect` (explicit opt-in
  to install without a target). Without `-PhoneSelect`, the existing installer
  keeps its target-name prompt and named-profile behavior.
- Deploy the separate, minimal relay from the companion Kettlebridge change
  behind HTTPS. There is **no bundled public service, production endpoint or
  automatic cloud deployment** in these PRs.
- Configure the relay once for the client fleet, not separately per instance:

```powershell
$env:WEZBOX_PAIRING_RELAY = 'https://your-pairing-relay.example'
wezbox --kettlebridge
```

Alternatively save `pairing-relay.json` in the WezBox installation root:

```json
{"version":1,"origin":"https://your-pairing-relay.example"}
```

These hostnames are examples, not running services. Origins must be canonical
HTTPS DNS roots without a path, query, user information or explicit port.
Without configuration, the client reports the prerequisite before creating a
pairing; it does not invent an endpoint or fall back to another account.

### Local pairing (no relay)

If no relay is configured, `wezbox --kettlebridge` pairs over the local network
instead of failing. The desktop itself answers the two phone routes of the relay
contract below (read the projection, write the selection) for that one pairing,
so the rest of the flow is unchanged. The phone must reach the laptop directly:
the same Wi-Fi, or a shared private network such as Tailscale.

- The listener binds one private IPv4 address (RFC 1918 or `100.64.0.0/10`) on an
  ephemeral port, never a public or loopback address. The address is the
  default-route source address, else the first private interface with a gateway;
  override it with `WEZBOX_LAN_ADDRESS`.
- Each pairing generates a fresh self-signed ECDSA P-256 certificate. The QR is
  version 2, `{version:2,relay,pin,id,writer}`, where `relay` is
  `https://<ip>:<port>` and `pin` is the base64url SHA-256 of that certificate.
  Teacup accepts TLS only for that exact certificate, so another device on the
  network cannot read the capability or substitute a selection.
- The listener serves only `GET /v1/wezbox/pairings/<id>` and
  `POST /v1/wezbox/pairings/<id>/selection` with the QR's writer capability,
  rejects `Origin`/`Cookie`, caps connections, requests and sizes, returns `410`
  after the 180-second deadline and stops when the pairing completes or fails.
  Request publication happens in process.
- Client isolation (common on guest and corporate Wi-Fi) blocks local pairing;
  use the explicit `wezbox <target> --kettlebridge` or a relay there.
- **Failure reporting.** If the desktop fails after the phone's selection and
  before it publishes the broker request (for example a same-name target on
  another broker, missing laptop tools, or a broker that refuses the request),
  the projection becomes `{version:1,id,state:"failed",expiresAt,error[,selection]}`
  and the desktop waits up to 10 seconds for the phone's next poll before it
  stops listening. `error` is a short code, never exception text:
  `target-conflict`, `setup-required`, `already-connected`,
  `broker-unreachable`, `broker-refused` or `laptop-error`. Phones must show
  unknown codes generically. Once the request is published the phone follows
  the broker, so later failures are not reported here.
- **Diagnostics.** Each pairing appends to `logs/pairing.log` in the Wezbox
  installation (rotated at 1 MiB): the listener address, each phone connection
  and response status (polls only when the state changes), the chosen broker
  origin and target, why a selection was rejected, the comparison code, the
  failure code and whether the phone received it. It never records the pairing
  id, capabilities, headers, cookies or credentials.

For subsequent connections, the existing explicit command remains available:
`wezbox <target> --kettlebridge`. Bare `wezbox --kettlebridge` intentionally
starts fresh phone selection, rather than silently choosing a remembered host.
A same-name target on another broker is rejected without overwriting the saved
profile. Profile identity is the target name, not the broker: a selected
target with no local profile yet is created as a new profile even when another
profile already uses the same broker, reusing the installation-wide laptop
tools from an existing profile. `wezbox setup --kettlebridge` is not introduced as a second command in
this change; `setup-laptop.ps1` remains the prerequisite installer.

## Cross-repository wire contract (version 1)

Relay routes are rooted at `/v1/wezbox/pairings`:

1. Desktop generates independent random 32-byte `id`, `reader`, and `writer`
   values (canonical base64url). `POST` root with `{id,reader,writer}` returns
   `{version:1,id,expiresAt}`. An uncertain create retries the exact same body.
2. QR text is `wezbox://pair#<base64url UTF-8 JSON>` with **exactly**
   `{version:1,relay,id,writer}`. The private desktop reader capability is not in
   the QR. The QR authorizes only this short-lived selection; do not share it.
3. Phone obtains `GET /wezbox/targets` directly from its selected broker with
   the existing Kettlebridge cookie. It publishes only `{origin,target}` to
   `POST /<id>/selection`, using `Authorization: Bearer <writer>`.
4. Desktop polls `GET /<id>` with its reader capability, learns the immutable
   selection and creates a normal signed KBW1 broker request directly.
5. Desktop publishes **only** `{origin,target,requestId,code,expiresAt}` to
   `POST /<id>/request` with its reader capability. Phone polls the relay with
   its writer capability, validates the selected origin/target, then reviews
   the exact request directly with the trusted broker. Phone checks that the
   broker's request ID, target and comparison code match before approval.
6. Existing phone session/CSRF/review/decision and desktop signed
   poll/decrypt/validate/ACK/native-tunnel paths complete the connection.

Projection replies are `{version:1,id,state,expiresAt}`, adding `selection` in
`selected`/`request` states and `request` only in `request` state. Pairing TTL is
180 seconds and never extends. Selection and request metadata are write-once;
exact retries are idempotent and conflicting updates fail.

The relay is not a terminal proxy, broker or credential issuer. Cookies,
private keys, CSRs, signed KBW1 payloads, certificates, access tokens and grants
never go to it. Only one-time pairing capabilities and public discovery/request
metadata do. The QR stays in the local loopback page, not terminal output or a
persistent profile; only broker/target settings and existing native materials
are saved. The local page is disposed on failure/cancellation and initial
credential completion. Reconnection after that uses the saved broker and the
existing phone approval mechanism, not a lingering relay capability.

## Verification

```powershell
pwsh -NoProfile -File tests/KettlebridgeBootstrap.Tests.ps1
pwsh -NoProfile -File tests/Kettlebridge.Tests.ps1
```

These cover parsing, strict metadata binding, fixed deadlines, exact retry
bodies and legacy approval integration. Physical-phone scanning, a deployed
HTTPS relay, Mac GUI behavior and an actual two-machine terminal connection
remain separate acceptance checks. Approval/credential delivery alone does
not establish that the terminal connected.
