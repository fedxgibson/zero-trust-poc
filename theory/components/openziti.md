# OpenZiti — Identity-Based Network Overlay

> This component is scoped to one edge only (`opa-gateway → opa`), as a
> working demonstration of option 4 from
> [../05-microseg-identity-overlay.md](../05-microseg-identity-overlay.md).
> It isn't wired into the rest of the topology.

## What it is

A Zero Trust Network Access (ZTNA) fabric: instead of a network you're
on, plus checks layered on top, OpenZiti makes **the network path itself
not exist until you've cryptographically proven identity**. Backends are
published into the overlay as named *services*, bound to real addresses
by policy — never exposed as a routable `IP:port` to anything that
hasn't been granted access.

## Why it's necessary here

Before this piece existed, `opa-gateway`'s only path to `opa` was "both
containers happen to share the `ztna` Docker network" — the exact kind of
implicit, address-based trust [../00-zero-trust.md](../00-zero-trust.md)
argues against. OpenZiti replaces that with an explicit, identity-gated
path: `opa` now lives on its own network (`net-opa`), reachable by
**nobody** except the Ziti fabric itself, and `opa-gateway` reaches it
only by holding a valid, enrolled identity that's been granted a policy
to dial the specific service.

## The two pieces built in this repo

**`ziti-controller`** (`docker-compose.yml`) — the identity and policy
plane, plus an embedded router (named `quickstart-router`), bundled into
one container via OpenZiti's official "quickstart" image
(`openziti/ziti-controller`, running `ziti edge quickstart`). It sits on
both `ztna` and `net-opa`, which is what lets it resolve `opa` by plain
Docker DNS (needed for the host-side config, below) while still being
reachable by anything on `ztna` that needs to talk to the fabric's
control plane.

**`ziti-router-opa-gateway`** — a second router, running in
`ZITI_ROUTER_MODE: tproxy`, holding its own enrolled identity
(`opa-gateway-router`). This is the piece that actually intercepts and
redirects `opa-gateway`'s outbound traffic — see "How `opa-gateway`'s
networking changed" below.

## Fundamentals: the moving pieces

- **Controller vs. routers.** The controller is the identity/policy
  plane: where identities get enrolled and policies get defined. Routers
  are the data-plane fabric that actually carries traffic. A single
  container can run both (as the quickstart image does) or many routers
  can attach to one controller.
- **Identities and enrollment.** Every participant — including a router
  itself — has a cryptographic identity, obtained by *enrolling*: a
  one-time JWT issued by the controller gets redeemed for a real
  certificate-backed identity. `ziti-router-opa-gateway` enrolled this
  way at first boot, using `ZITI_ENROLL_TOKEN` (fed from
  `ZITI_OPA_GATEWAY_ENROLL_TOKEN` in `.env`) — see
  [../../README.md](../../README.md) for the exact commands used to
  create that identity and its regeneration steps if it's ever lost.
- **Services aren't addresses.** A Ziti *service* (`opa-svc` in this
  repo) is a named, policy-governed resource, defined by pairing two
  config objects:
  - `intercept.v1` — the address the **dialing** side sees:
    `opa.internal:8181`. This address resolves to nothing outside the
    overlay; it only means something to a container that's actually
    inside it.
  - `host.v1` — the address the **binding/hosting** side actually
    forwards to: the real `opa:8181`, on plain Docker DNS.

  Nothing in `opa-gateway`'s own code or config ever mentions `opa:8181`
  — it only ever knows `opa.internal:8181`.
- **Dial/Bind policies.** Two `service-policy` objects tie identities to
  the service by role-attribute, not by name: any identity tagged
  `opa.clients` may *dial* `opa-svc`; any identity tagged `opa.servers`
  may *bind/host* it. `opa-gateway-router` got the former;
  `quickstart-router` (the embedded router already living inside
  `ziti-controller`, which can already reach `opa` by Docker DNS) got the
  latter — so no extra "hosting" container was needed on the `opa` side.

## How `opa-gateway`'s networking changed

This is the part worth reading twice, because it's the actual mechanism
that makes traffic interception possible. `opa-gateway` in
`docker-compose.yml` has no `networks:` and no `ports:` — instead:

```yaml
network_mode: "service:ziti-router-opa-gateway"
```

This makes `opa-gateway` share `ziti-router-opa-gateway`'s entire network
namespace: same interfaces, same routing table, same `/etc/resolv.conf`.
It's the same trick Kubernetes uses to give a pod's containers a shared
`localhost` — Compose just calls it `network_mode: "service:X"`.

Concretely, that sharing is what makes the following chain work without
any code in `opa-gateway/app.py` knowing anything about Ziti:

1. The sidecar's DNS config (`dns: [127.0.0.1, 127.0.0.11, 1.1.1.1]`)
   applies to `opa-gateway` too. When it resolves `opa.internal`, the
   *first* resolver — `127.0.0.1`, the router's own embedded Ziti
   resolver — answers with a synthetic address in the `100.64.0.0/10`
   range (observed as `100.64.0.2` in this setup), not a real routable
   IP.
2. The router installed an `iptables` TPROXY rule at startup, scoped to
   exactly that synthetic address and port
   (`-d 100.64.0.2/32 -p tcp --dport 8181`). Since `opa-gateway` shares
   the router's network namespace, that rule applies to `opa-gateway`'s
   own outbound connection too — it gets transparently redirected into
   the Ziti tunneler running inside the same container, no proxy
   configuration or client-side awareness required.
3. The tunneler dials the service over the overlay (mTLS to the fabric),
   which routes it to whichever router holds a valid *bind* — here,
   `quickstart-router` inside `ziti-controller` — which then opens the
   real connection to `opa:8181` per the `host.v1` config.

`127.0.0.11` (Docker's own embedded DNS) is kept as a second resolver in
that chain deliberately: it's what lets the *router itself* keep
resolving ordinary Docker service names (like `ziti-controller`, for its
control-plane connection) that the Ziti resolver has no reason to know
about. Only `opa.internal` needs the Ziti path; everything else falls
through to normal Docker DNS.

**Knock-on effect:** since `opa-gateway` no longer has its own network
identity, anything that used to reach it by its own container name
(`opa-gateway:4181`) has to reach it by the sidecar's name instead —
which is why `traefik/dynamic.yml`'s `opa-forwardauth` middleware points
at `ziti-router-opa-gateway:4181`, not `opa-gateway:4181`. See
[traefik.md](traefik.md) for the middleware chain this fits into.

## Gotchas worth knowing (found while building this)

- **Enrollment is one-time and persisted, not repeated on every
  restart.** The router's identity, once enrolled, is written to its
  named volume (`ziti_router_opa_gateway`). Ordinary restarts and
  recreates reuse it; only wiping that volume (`docker compose down -v`)
  requires generating a fresh enrollment JWT.
- **`docker compose down -v` invalidates more than you'd expect.** Since
  `ziti_home` (the controller's own state) is also a named volume,
  removing it means re-running every `ziti edge create ...` command from
  scratch — the service, configs, and policies aren't defined anywhere
  in this repo's files, only inside the controller's own database. This
  is a real gap compared to everything else in this PoC (Keycloak's
  realm, Traefik's routes, OPA's policy all live as files under version
  control) — worth being aware of rather than assuming a full
  `docker compose down -v && up` reproduces this piece unattended.
- **`network_mode: "service:X"` couples the two containers' lifecycles.**
  `opa-gateway` can't start meaningfully before `ziti-router-opa-gateway`
  has a network namespace to attach to — hence
  `depends_on: ziti-router-opa-gateway: condition: service_healthy`.
