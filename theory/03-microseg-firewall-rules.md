# Micro-segmentation, option 2: firewalls / iptables rules

> Part of a series exploring how to close the "minimal network
> micro-segmentation" gap flagged in the main [README](../README.md).
> See [00-zero-trust.md](00-zero-trust.md) for how this fits into the
> broader Zero Trust picture, and [04-microseg-service-mesh.md](04-microseg-service-mesh.md) /
> [05-microseg-identity-overlay.md](05-microseg-identity-overlay.md) for
> stronger (and heavier) alternatives.

## What it is

Packet filtering at L3/L4 (IP address + port + protocol), enforced by the
Linux kernel's `netfilter` subsystem — configured via `iptables` (or its
modern successor `nftables`). This sits *underneath* what Docker networks
already give you: when you create a Docker network, Docker itself
provisions `iptables` rules behind the scenes to isolate that bridge from
others. Option 2 means writing **additional, explicit rules** on top of
that default behavior — deny-by-default ACLs between specific IPs/ports,
even for containers that already share a network.

## Why it's a distinct option from "just use separate networks"

Splitting containers across multiple Docker networks (the approach this
project's [README](../README.md) points towards as the near-term fix) is
itself powered by iptables under the hood — but it only gives you
**binary, whole-network isolation**: either two containers share a
network and can reach each other on *any* port, or they don't share one
and can't reach each other at all. Firewall rules let you be more
surgical without necessarily creating a new network for every
distinction:

- Two containers *do* need to talk, but only on one specific port — not
  every port the process happens to expose. Example: if `opa` exposed
  both its decision API (`8181`) and a diagnostics port, you could allow
  `opa-gateway → opa:8181` while blocking everything else, even though
  both containers are on the same network.
- You want **default-deny** behavior for an entire network segment (drop
  everything not explicitly allowed) rather than Docker's normal
  default-allow-within-a-network behavior.
- You're constrained to fewer networks than you'd ideally want (a
  service-discovery tool, a legacy app, or an orchestrator's networking
  model that assumes flatter topology) and need finer control without
  restructuring the network layout.

## Fundamentals

- **`DOCKER-USER` chain**: Docker manages its own `iptables` chains
  (`DOCKER`, `DOCKER-ISOLATION-STAGE-*`, etc.) and will happily overwrite
  rules you add elsewhere on every restart or network change. The
  officially documented, durable place to add your own rules is the
  `DOCKER-USER` chain — Docker guarantees it won't touch it. Anything
  placed there is evaluated before Docker's own forwarding rules.
- **`internal: true` networks**: a Docker Compose network flag that gives
  the network no route to the outside world (no default gateway to the
  host's external interface). Containers on it can still reach each
  other, but not the internet and not networks outside the `internal`
  one — useful for a backend that should categorically never make an
  outbound call (a good fit for `opa` or the `whoami` backends in this
  repo, which have no legitimate reason to reach the internet at all).
- **`ports` vs `expose`**: `ports` publishes a container port to the
  Docker host (and, unless bound to `127.0.0.1`, potentially to anything
  that can reach the host); `expose` only documents/opens a port to other
  containers on the same Docker network, never to the host. Auditing
  which services use `ports` vs `expose` is itself a quick way to check
  for accidental exposure — in this repo, only `traefik` should ever need
  `ports`.
- **Stateful vs stateless filtering**: `iptables` with the `conntrack`
  module (the default in Docker's setup) tracks connection state, so you
  typically only need to allow the *initiating* direction of a
  connection — return traffic for an established connection is allowed
  automatically. Rules should still be as narrow as possible on the
  initiating side (source, destination, destination port).

## The fundamental limitation

Everything here is **address-based, not identity-based**. A rule like
"allow `172.20.0.5` to reach `172.20.0.8:8181`" doesn't actually know or
verify that the traffic is really coming from the `opa-gateway` process —
it just trusts whatever process happens to be sending packets from that
IP. If an attacker manages to run code inside *any* container that shares
the source IP's network path (or spoofs it, where the network topology
allows), the firewall rule doesn't distinguish "opa-gateway" from
"something else with that address." IP addresses are also often
recycled and reassigned by Docker's DHCP-like allocation on container
restarts, which turns rule maintenance into an ongoing chore in anything
beyond a small, static compose file.

This is exactly the gap that workload identity (mTLS, via a service mesh
— see [04-microseg-service-mesh.md](04-microseg-service-mesh.md)) closes:
instead of trusting "traffic from this IP," you cryptographically verify
"traffic signed by this specific service's certificate," which survives
IP churn and can't be forged without the private key.

## Where this leads beyond Docker Compose

If you outgrow a single Docker host, the natural next step for
address-based policy is a CNI-level network policy engine in Kubernetes
— **Calico** or **Cilium** are the common choices. Cilium in particular
is worth knowing about because it uses eBPF (kernel-level programmable
packet filtering) to enforce policy that can go beyond plain L3/L4 into
L7-aware rules (e.g., "allow only HTTP GET on `/public`") and even
identity-aware policy based on Kubernetes service accounts — which starts
to blur into the territory of option 3. For a single-host Docker Compose
PoC like this one, though, that's well past what the substrate can
usefully support; `DOCKER-USER` rules or `internal: true` networks are
the appropriately-scoped version of this idea here.

## Trade-offs, summarized

| | Pros | Cons |
|---|---|---|
| Separate Docker networks | Native, declarative, zero extra tooling | Coarse: all-or-nothing per network |
| `DOCKER-USER` iptables rules | Fine-grained (port/protocol level), default-deny possible | Imperative, host-level, not part of the Compose file, easy to drift or forget |
| `internal: true` | Simple way to deny all outbound egress for a segment | Still address-based, still binary per-network |

None of these authenticate the caller — they only ever answer "can a
packet from this address reach that address on that port," never "is
this really the service I think it is." That question is what the next
two documents address.
