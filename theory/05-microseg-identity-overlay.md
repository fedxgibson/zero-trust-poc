# Micro-segmentation, option 4: identity-based overlay networks

> Part of a series exploring how to close the "minimal network
> micro-segmentation" gap flagged in the main [README](../README.md).
> See [04-microseg-service-mesh.md](04-microseg-service-mesh.md) for the
> mTLS-based option this one goes beyond.

## What it is

Instead of "a network you're on, plus checks layered on top of it,"
this approach makes **the network itself not exist until you
cryptographically prove identity to join it**. Sometimes called a "dark"
network, or Zero Trust Network Access (ZTNA) fabric. Two concrete
technologies represent this idea well, at different layers:

- **WireGuard**: a minimal, modern VPN protocol that builds encrypted
  point-to-point tunnels between peers identified by public keys, not
  IP addresses or hostnames.
- **OpenZiti**: a full ZTNA platform built explicitly around these
  ideas, with its own identity plane, routing fabric, and per-identity
  service policies.

## Why it goes further than a service mesh

A service mesh (option 3) authenticates *who's calling*, cryptographically, once the
connection attempt reaches the destination. But an attacker who can
route packets to that destination in the first place can still *see*
that something is listening there, probe it, and attempt (and fail) a
handshake. This approach removes that first step: unauthenticated
traffic doesn't get a response *at all* — the service is invisible
unless you already hold a valid identity, not just unreachable in a
meaningful sense once you try.

## Fundamentals: WireGuard

- **Cryptokey routing** — WireGuard's own term (from its whitepaper) for
  associating a peer's public key with a set of `AllowedIPs`, and
  routing packets based on that key rather than on IP address alone.
  Identity (the keypair) is the primary concept; IP addresses are almost
  incidental, assigned *because* of who you are, not the other way
  around.
- **Silent drop.** This is the property that makes WireGuard genuinely
  "dark": a packet from an unrecognized public key gets no response of
  any kind — no TCP `RST`, no ICMP "port unreachable." WireGuard keeps no
  state for and never replies to unauthenticated traffic. A port scanner
  hitting a WireGuard endpoint without valid keys just sees nothing,
  indistinguishable from a dead IP.
- **Small, auditable surface.** WireGuard is famously compact — a few
  thousand lines of code, versus the sprawling complexity of a full
  IPsec or OpenVPN + TLS stack. Less code implementing a security-critical
  protocol means fewer places for a subtle bug to hide.

Applied to this repo: instead of Docker's bridge networking, every
container could hold its own WireGuard keypair and only accept traffic
from peers whose public key is explicitly allowed — `opa-gateway` and
`opa` would each need the other's public key configured before any
packet between them is even acknowledged, regardless of what Docker
network membership might otherwise allow.

## Fundamentals: OpenZiti

OpenZiti builds a complete ZTNA fabric on similar principles, with more
structure than raw WireGuard:

- **Controller**: the identity and policy plane — where identities get
  enrolled and where policies (which identity may reach which service)
  are defined and distributed.
- **Routers** (the current general term for what was originally called
  "edge routers"): the data-plane fabric that actually carries traffic
  between an authenticated client and the backend service, without ever
  exposing the backend's real IP:port to the client directly.
- **Enrollment**: a one-time process where an identity redeems a JWT
  issued by the controller and receives a cryptographic identity (keys +
  certificate) in return — conceptually similar to how Keycloak issues an
  identity token after login (see [keycloak.md](keycloak.md)), except this
  identity lives at the *network* layer instead of the application layer,
  and is checked before a connection is even established, not after.
- **Services, not IP:port.** Backends are exposed as named services
  bound to identities through policy — "identity `opa-gateway` may dial
  service `opa-decision-api`" — completely decoupled from what subnet or
  Docker network anything happens to live on. This is what makes OpenZiti
  services **dark**: without a matching identity and policy, the service
  isn't just access-denied, it's not discoverable or reachable at all.
- **Outbound-only connectivity.** Routers and endpoints typically *dial
  out* to the fabric rather than accepting inbound connections, which
  means protected services often need zero open inbound firewall ports —
  there's nothing for an external scanner to find in the first place.

## Overlay vs underlay

Both tools build an **overlay**: a virtual network layered on top of
whatever physical or L3 network already exists — the internet, a
corporate LAN, or (in principle) a Docker bridge. Participants don't need
to share a subnet, or even a cloud provider, to be logically "on the same
segmented network." That's a genuine operational advantage at scale
(services can live anywhere and still enforce the same identity-based
reachability rules) but it's also exactly why this is a bigger
architectural commitment than anything covered in the previous two
documents — it's not a tweak to `docker-compose.yml`, it's a different
network model altogether.

## Why this is (well) out of scope for this PoC

Standing up either of these for real means running a controller, an
enrollment/identity lifecycle, and — for OpenZiti — router
infrastructure, none of which has an equivalent already present in this
project. It's a legitimate, serious answer to "how do I get true
Zero Trust networking," and it's exactly the model used by organizations
that have gotten rid of the traditional VPN/firewall perimeter entirely
— but it's a genuine infrastructure investment, not something to bolt
onto a single-host Docker Compose PoC. The right point to reach for it is
when services genuinely need to live in different networks, clouds, or
trust domains and still enforce consistent, identity-based reachability
— not when everything still fits comfortably on one Docker host.

## Trade-offs, summarized

| | Pros | Cons |
|---|---|---|
| Firewall rules (option 2) | Simple, native | Address-based, no encryption, no identity |
| Service mesh (option 3) | Cryptographic identity, automatic mTLS, L7 policy | Needs an orchestrator; connections are still discoverable/attemptable |
| Identity overlay (this doc) | Network is dark by default; identity fully replaces addressing; often needs zero inbound ports | Significant new infrastructure; a real paradigm shift, not a config tweak |

## Where this leaves the four options together

Read as a progression:

1. **Docker networks** (this project's near-term plan) — coarse,
   binary, free.
2. **Firewall rules** — finer-grained, still address-based.
3. **Service mesh** — identity-based, but the network path still exists
   and is attemptable.
4. **Identity overlay** — identity-based *and* the network path itself
   doesn't exist without it.

Each step trades more operational weight for a stronger, more literal
reading of "never trust, always verify" — right down to whether an
unauthorized peer can even see that something is there to attack.
