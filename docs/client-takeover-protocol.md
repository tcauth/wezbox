# Optional single interactive client transport (implementation contract)

Default off. An enabled host runs an mTLS ownership gateway on the existing
loopback tunnel port and moves its WezTerm mux listener to a private backend
loopback port. TLS remains authenticated in both the gateway and nested native
mux connection. Gateway ALPN is `wezbox-owner-v1`; native direct mux clients that
do not negotiate it cannot bypass ownership on an enabled host.

Each outer TLS connection carries one bounded LF-terminated UTF-8 JSON request
(maximum 4096 bytes), and the gateway sends a bounded LF JSON response before
control events or opaque nested mux bytes. TLS versions use platform defaults
(minimum TLS 1.2), custom configured CA validation and localhost hostname; client
certificates require clientAuth and configured host username CN. Never relax
certificate or hostname validation. No raw tokens/keys in frames or diagnostics.

Protocol version field `version:1` required. Request client IDs are random GUID
N-format strings persisted in each local device/profile. They are correlations,
not security credentials; all access requires the existing authenticated user certificate.

Requests:
- `{version:1,op:"control",clientId:"...",takeover:true|false}`
  true only for confirmed GUI takeover. Startup and ordinary recovery use false;
  false resumes only the current owner or claims an empty host. Server durably
  stores current client ID before replacing ownership. Even a new-device launcher
  asks before it evicts an existing owner.
- `{version:1,op:"data",clientId:"...",role:"interactive"|"exec"}`
  interactive requires current ownership; exec is authenticated but does not
  acquire or displace interactive ownership. Multiple streams per client allowed.
- `{version:1,op:"probe"}` responds ok, does not acquire ownership.

Responses: `{ok:true}` or `{ok:false,displaced:true}` or
`{ok:false,error:"controlled-category"}`. Control initial ok response includes
`generation` integer for diagnostics (not needed for authorization). A control
connection is held open event-driven, with unsolicited `{displaced:true}` when
another client explicitly claims. No heartbeat or lease-renewal timer. A second
control channel for the same client replaces its old control stream without
revoking its data. Disconnecting control does not release ownership. A resumed
old owner must never seize ownership. Server retains current owner across gateway
restarts; corrupt/missing-on-restart state is not silently treated as a new claim
unless no ledger ever existed. A durable initialization marker makes deletion of
an established ledger fail closed. Atomic writes before destructive effects.

Before accepting a data stream, establish backend TCP, then recheck ownership
under the ownership lock and register the stream. Before ownership swap, establish
backend TCP reachability; swap under lock, atomically forbid old new streams and
close registered old interactive streams (not exec or mux process). Best effort
push displaced notification; stream closure does not depend on notification.
The server process/mux remains alive, including all shells.

Client auto-detection: one authenticated TLS probe using ALPN on normal startup
or tunnel replacement. ALPN absent means legacy direct mux and no ownership
wrapper. If ALPN is negotiated, enforce this protocol; never downgrade after a
protocol/authentication error. A native unauthenticated TCP health check must not
change ownership. Legacy server probes must not create remote tabs.

Client APIs expected by integration:
- Server `WezboxOwnershipServer(int listenPort,int backendPort,string caPath,
  string certPath,string keyPath,string username,string statePath)`; `Port`,
  IDisposable. Supports listen port 0 in tests. No credential material logged.
- Client `WezboxOwnershipClient(int tunnelPort,string certDirectory,Action changed,
  bool execOnly=false)` and overload with fifth `string clientId` for a persisted
  local profile identity; initial constructor probes protocol but does not claim.
  `Supported`, `Port` (local opaque nested-TLS forwarding listener),
  `State` (`Offline`,`Ready`,`Displaced`), `EnsureConnected(bool takeover)`,
  `SetTarget(int tunnelPort)`, IDisposable. `EnsureConnected(true)` explicit claim,
  false ownership-preserving resume (or first claim on an empty host). `execOnly`
  never claims, and only opens exec data. Notify changed via supplied C# Action, never a PowerShell callback.

Displaced UI text: `Disconnected because another client signed in.` Recovery is
latched off until explicit confirmation: `Reconnect? This will disconnect the
other client. Remote shells will keep running.` Cancellation/ordinary focus,
wake and network recovery must never send takeover:true. Suggested shortcut
Ctrl+Shift+R opens confirmation; display its availability in local Connection
pane and right status. Superseded sessions never relaunch themselves to claim.
