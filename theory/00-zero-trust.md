# Zero Trust Architecture (NIST SP 800-207)

## What it is

A security model where **no request is trusted by default**, regardless
of where it comes from: not because it's "inside" the corporate network,
not because it already authenticated once, not because the container
that originated it is "yours." Every request is verified explicitly, with
the minimum privilege necessary, assuming the network is already
compromised ("assume breach").

It's the answer to the old model — "castle and moat": a hard perimeter
(firewall, VPN) and implicit trust for everything inside. That model
breaks the moment something inside gets compromised (a container, a
laptop, a stolen credential), or when "inside" stops making sense
altogether (microservices, cloud, remote work).

## Why it matters

With a traditional perimeter, a single compromised credential or service
inside the network grants lateral access to everything else. Zero Trust
assumes that's going to happen sooner or later and limits the blast
radius: every access, including east-west traffic between services, is
authenticated and authorized independently.

## The pillars (and where they live in this PoC)

NIST 800-207 defines logical components that we separate explicitly in
`docker-compose.yml`:

| NIST concept                          | In this PoC                                        | Doc |
| -------------------------------------- | --------------------------------------------------- | --- |
| **Policy Enforcement Point (PEP)**     | Traefik — single entry point, nothing bypasses it   | [components/traefik.md](components/traefik.md) |
| **Policy Decision Point (PDP)**        | Open Policy Agent — decides allow/deny               | [components/opa.md](components/opa.md) |
| **Subject identity**                   | Keycloak — who you are                               | [components/keycloak.md](components/keycloak.md) |
| **Session verification**               | oauth2-proxy — validates that you're authenticated   | [components/oauth2-proxy.md](components/oauth2-proxy.md) |
| **PEP↔PDP adapter**                    | `opa-gateway` (custom)                               | [components/opa-gateway.md](components/opa-gateway.md) |

Not a standing pillar, but worth knowing about: on one edge
(`opa-gateway -> opa`) the plain Docker network path was replaced with
an identity-gated overlay ([OpenZiti](https://openziti.io/)) — see
[components/openziti.md](components/openziti.md) and
[05-microseg-identity-overlay.md](05-microseg-identity-overlay.md).

See [01-diagrama.md](01-diagrama.md) for the topology and request-flow
diagrams — useful to have open while reading the rest of these docs. See
[02-faq-oauth2-proxy.md](02-faq-oauth2-proxy.md) for a deeper dive on why
oauth2-proxy exists and how the `forwardAuth` header handoff works.

This PoC currently shares one flat Docker network across every service —
the "least micro-segmentation" gap called out below. For the theory
behind closing it, in increasing order of strength (and operational
weight): [03-microseg-firewall-rules.md](03-microseg-firewall-rules.md)
(address-based ACLs), [04-microseg-service-mesh.md](04-microseg-service-mesh.md)
(mTLS + workload identity), and
[05-microseg-identity-overlay.md](05-microseg-identity-overlay.md)
(identity-based dark networks).

The PEP/PDP split is the central idea here: the proxy (Traefik) **doesn't
decide anything**, it only enforces what OPA decides. That lets you
audit, version, and test authorization policy independently of the
component that routes traffic — and swap out either piece without
touching the other.

## Concepts that repeat across every service

- **Fail closed (default deny):** on doubt, error, or timeout, the
  answer is deny. Never "if I don't know, let it through." See
  `opa/policies/authz.rego` (`default allow := false`) and
  `opa-gateway/app.py` (any exception → 403).
- **Continuous verification, not a one-time check:** logging in doesn't
  grant permanent access to everything. Every request gets re-evaluated
  (which is why the business-hours rule in `authz.rego` is a good
  example: same user, same session, different decision depending on
  context).
- **Least privilege:** each component can only do exactly what it needs.
  Concrete example in this repo: Traefik does NOT mount
  `/var/run/docker.sock` (that would give it root control over the host)
  — it uses static config instead. See `traefik/traefik.yml`.
- **Workload identity, not just user identity:** this PoC only
  authenticates human users. A complete ZTA also authenticates *services*
  to each other (mTLS with short-lived certificates) — see the "What
  this PoC is NOT" section of the main [README](../README.md).
