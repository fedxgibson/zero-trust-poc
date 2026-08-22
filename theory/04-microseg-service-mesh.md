# Micro-segmentation, option 3: service mesh with mTLS

> Part of a series exploring how to close the "minimal network
> micro-segmentation" gap flagged in the main [README](../README.md).
> See [03-microseg-firewall-rules.md](03-microseg-firewall-rules.md) for
> the address-based option this one supersedes, and
> [05-microseg-identity-overlay.md](05-microseg-identity-overlay.md) for
> a still-stronger alternative.

## What it is

A layer of infrastructure that transparently intercepts *all* traffic
between your services and routes it through per-service proxies (a
**sidecar**), which handle mutual TLS, retries, and L7-aware
authorization — without your application code knowing any of this is
happening. Concretely, tools like **Istio** (Envoy-based) and
**Linkerd** (its own lightweight `linkerd2-proxy`, written in Rust) are
the two dominant open source meshes.

## Why it's a step up from firewall rules

[03-microseg-firewall-rules.md](03-microseg-firewall-rules.md) covered
the core limitation of address-based segmentation: a rule like "allow
`172.20.0.5` to reach `opa:8181`" trusts *whatever* is sending packets
from that IP — it has no way to cryptographically verify that the sender
really is `opa-gateway`. A service mesh closes exactly that gap by giving
every workload a **cryptographic identity** (an X.509 certificate,
typically short-lived and auto-rotated) and requiring **mutual** TLS —
both sides present and verify a certificate, not just the client
verifying the server like in ordinary HTTPS.

That identity is what NIST 800-207 calls **workload identity** — the
missing piece this project's README flags explicitly ("this PoC only
authenticates human users... a complete ZTA also authenticates *services*
to each other"). Right now, in this repo, `opa-gateway` calling
`opa:8181` is just a plain HTTP call trusted purely because it's on the
same Docker network — no proof of identity happens at all at that layer.
A mesh would make that call mTLS-authenticated on both ends.

## Fundamentals

- **Data plane vs control plane.** The *data plane* is the set of
  sidecar proxies actually sitting next to every workload, intercepting
  and forwarding traffic. The *control plane* is what issues
  certificates, distributes policy, and configures the sidecars — you
  never talk to it for a single request, but it's what makes the whole
  thing coherent.
- **SPIFFE / SPIRE**: the standard this whole space converged on for
  workload identity. A SPIFFE ID looks like
  `spiffe://trust-domain/ns/<namespace>/sa/<service-account>` — a
  portable, verifiable identity for a workload, independent of its IP.
  **SPIRE** is the reference implementation: it *attests* a workload
  (verifies it really is what it claims to be, e.g. by checking which
  Kubernetes namespace/service account launched it) and issues it a
  short-lived X.509 or JWT credential (an "SVID"), automatically
  rotating it before expiry with no app restart required. Istio can
  integrate directly with SPIRE, or use its own built-in identity
  mechanism that follows the same SPIFFE ID shape.
- **Automatic mTLS.** Linkerd, for example, does this by default for TCP
  traffic between meshed workloads — identity is tied to the Kubernetes
  ServiceAccount, and certificates rotate roughly every 24 hours,
  entirely transparently. You get encryption-in-transit and mutual
  authentication for free, without touching application code.
- **L7, identity-aware authorization policy.** This is the part that
  goes meaningfully beyond firewall rules: policy is expressed in terms
  of *who* (verified identity), not *where* (IP address).
  - Istio's `AuthorizationPolicy` (API group `security.istio.io`) lets
    you write rules like "allow requests where the source's `principals`
    includes `cluster.local/ns/default/sa/opa-gateway`" — matching the
    identity extracted from the mTLS certificate itself, not a network
    address.
  - Linkerd's policy CRDs (`policy.linkerd.io`) split this into pieces:
    `Server` describes a protected port, `AuthorizationPolicy` says what
    a `Server` requires, and `MeshTLSAuthentication` /
    `NetworkAuthentication` describe the two ways a caller can prove
    itself — by mesh identity or, as a fallback, by IP/subnet (which is
    really just the option-2 mechanism nested inside option 3's policy
    model).

  Applied to this repo's topology, a policy like "only the workload with
  identity `opa-gateway` may call `opa` on its decision endpoint" would
  be enforced *cryptographically* — even a compromised container that
  somehow gets network access to `opa`'s address couldn't complete a
  valid mTLS handshake without `opa-gateway`'s actual private key.

## Why this is out of scope for this Docker Compose PoC (for now)

A mesh assumes an orchestrator that understands "workload identity" as a
first-class concept — Kubernetes ServiceAccounts, namespaces, and
automatic sidecar injection via a mutating admission webhook. Docker
Compose has none of that: there's no equivalent of "inject a sidecar into
every pod automatically." You *can* run Envoy or `linkerd2-proxy` as
manually-wired sidecar containers in Compose, but you lose most of what
makes a mesh valuable — the automation, the identity attestation tied to
orchestrator-native concepts, and often the policy CRDs (which are
Kubernetes API resources with no direct Compose equivalent). What's left
is a lot of hand-maintained proxy config that mostly reimplements
step-ca-style certificate issuance yourself.

Concretely, **step-ca** (already mentioned in the README as a future
mTLS extension) is roughly "the certificate-issuing half of a mesh's
control plane, without the sidecar automation or the L7 policy engine."
Adopting a full mesh is the more complete version of that same idea —
appropriate once this architecture actually runs on an orchestrator that
can automate sidecar injection and identity attestation, not before.

## Trade-offs, summarized

| | Pros | Cons |
|---|---|---|
| Firewall / network rules (option 2) | Simple, no new infra | Address-based only, no encryption, no real identity |
| Service mesh (this doc) | Cryptographic workload identity, automatic mTLS, L7-aware policy | Needs an orchestrator to be worth it; meaningful operational complexity (control plane, cert lifecycle, sidecar resource overhead) |

The mesh's mTLS answers "prove you're really who you say you are" for
service-to-service calls — but it still assumes the network itself is
reachable in the first place (an attacker on the same subnet can still
*attempt* a handshake, they just can't complete one without valid
credentials). The next document covers an approach that goes one step
further: making the network itself invisible to anyone without a valid
identity.
