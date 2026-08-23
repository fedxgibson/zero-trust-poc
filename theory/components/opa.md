# Open Policy Agent (OPA) — PDP (Policy Decision Point)

## What it is

A general-purpose policy engine. You feed it a document (`input`,
usually JSON) and a set of rules written in **Rego** (OPA's own policy
language), and it answers a single question: does this input satisfy the
policy or not. OPA has no idea what a "request," an "HTTP header," or a
"user" is — those are just fields in a JSON document to it. That
genericity is the whole point: the same engine can authorize HTTP
requests, Kubernetes admission, Terraform plans, or CI/CD pipelines.

## Why it's necessary

This is the **PDP** in NIST 800-207: the single place where "who can do
what" actually gets decided. Everything upstream of it (Traefik,
oauth2-proxy) only establishes *who* is making the request — none of
that answers *whether they're allowed to do this specific thing, right
now*. Concentrating that logic in one engine, in one file
(`opa/policies/authz.rego`), instead of scattering `if user.role ==
"admin"` checks across every service, gives you:

- **A single source of truth for access policy**, reviewable and
  version-controlled independently of application code.
- **Testability**: policies are pure functions of `input` → decision, so
  you can unit-test them without spinning up the whole stack (see the
  `opa eval` examples used while building this PoC).
- **Decoupling**: the proxy can change (Traefik → something else) or the
  IdP can change (Keycloak → Auth0) without touching a single line of
  authorization logic.

## Fundamentals: Rego in a few rules

`opa/policies/authz.rego` in this repo:

```rego
package authz

default allow := false

allow if {
    input.method == "GET"
    startswith(input.path, "/public")
    input.user != ""
}

allow if {
    startswith(input.path, "/sensitive")
    "sensitive-users" in input.groups
    business_hours
}
```

Key ideas:

- **`default allow := false`**: if no rule matches, the answer is
  deny. This is the *fail closed* principle made literal in code — there
  is no code path where an unrecognized request gets through by
  accident.
- **Multiple `allow` blocks = OR**: a request is allowed if *any* `allow`
  rule's conditions are all true. Each block's conditions, in turn, are
  an implicit AND — every line inside `{ }` must hold.
- **Rules can call other rules**: `business_hours` is itself a rule
  (further down in the file) that returns true/false; `allow` just uses
  it as one more condition. This is how you build context-aware checks
  (time of day, device posture, risk score, etc.) without turning `allow`
  into an unreadable wall of logic.
- **Context-aware, not just identity-aware**: the second `allow` rule is
  the clearest demonstration of *continuous* verification — the same
  user, with the same valid session, gets a different answer depending on
  the time of day. Zero Trust isn't "check once at login," it's "check
  every time, with everything you currently know."

## How it gets queried

OPA runs as an HTTP server (`opa run --server`). Any client can `POST` a
JSON `input` document to `/v1/data/<package>/<rule>` and get back
`{"result": true|false}`. In this PoC, that client is `opa-gateway`
(see [opa-gateway.md](opa-gateway.md)) — OPA itself never talks to
Traefik or parses an HTTP request; it only ever sees the clean `input`
document `opa-gateway` builds for it.

OPA itself is unaware of *how* `opa-gateway` reaches it — that detail
changed (from a direct Docker-network hop to an identity-gated overlay)
without a single line of `opa/policies/authz.rego` or OPA's own service
definition needing to change. See [openziti.md](openziti.md).

## Hot reload with `--watch`

The `opa` service in `docker-compose.yml` runs with `--watch`, pointed at
the `/policies` directory (bind-mounted from `opa/policies/`). That means
editing `authz.rego` on disk takes effect immediately, without
restarting the container — genuinely useful for iterating on policy
during development, and it's what lets you test "what if I change the
group name or the time window" in seconds instead of a full
rebuild/restart cycle.
