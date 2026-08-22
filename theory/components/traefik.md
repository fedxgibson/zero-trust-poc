# Traefik — Reverse Proxy / PEP (Policy Enforcement Point)

## What it is

An open source reverse proxy and API gateway. It receives all HTTP
traffic entering the system and decides which internal container to
forward it to, based on routing rules (`Host`, `PathPrefix`, etc.).

## Why it's necessary

In this architecture, Traefik plays the role of NIST 800-207's **PEP**
(Policy Enforcement Point): it's the only door traffic can come through.
No backend (`app-public`, `app-sensitive`, not even Keycloak) exposes its
port directly to the host — only Traefik publishes `80:80`. That matters
for two reasons:

1. **One single place to apply controls.** If every backend exposed its
   own port, each one would need its own auth logic — and forgetting to
   apply it on just one breaks the whole model. With a single entry
   point, the policy is applied once, consistently.
2. **Minimal attack surface.** Fewer exposed ports means fewer things an
   external attacker can touch directly.

Important: Traefik **does not decide** who can access what — that's the
PDP's job (OPA, see [opa.md](opa.md)). Traefik only **enforces** the
decision, delegating the "do I let this through?" question to other
services before forwarding the request to the real backend.

## Fundamentals: how it routes

- **Router**: a rule that matches an incoming request
  (`Host(app.localhost) && PathPrefix(/sensitive)`) and associates it
  with a service + middlewares.
- **Service**: definition of which backend(s) to forward to (here,
  `http://app-sensitive:80`).
- **Middleware**: a piece of logic that runs *before* the request reaches
  the backend. In this PoC we chain three middlewares per protected
  route (see `traefik/dynamic.yml`):
  1. `oauth2-errors`: turns a 401 (no session) into a real 302 towards
     Keycloak's login.
  2. `oauth2-forwardauth`: asks oauth2-proxy "does this request have a
     valid session?".
  3. `opa-forwardauth`: asks `opa-gateway` (which in turn queries OPA)
     "can this identity access this resource?".

  If either `forwardAuth` responds with anything other than a 2xx code,
  Traefik cuts the chain right there — the backend never even finds out
  there was an attempt.

## `forwardAuth`: the central mechanism

`forwardAuth` is the pattern that makes it possible to decouple
authentication and authorization from the proxy itself: for every
request, Traefik makes an HTTP sub-request to a configured URL (passing
relevant headers from the original request plus automatic
`X-Forwarded-*` headers), and depending on the response code:

- **2xx** → lets the original request through to the next middleware or
  the backend, adding whatever headers the middleware authorized
  (`authResponseHeaders`) to the real request.
- **Any other code** → cuts it there, returning that response to the
  client.

It's the same pattern nginx implements as `auth_request` — it decouples
"who's allowed in?" from pure proxying logic, letting any HTTP service
(oauth2-proxy, a custom gateway, etc.) act as a verifier without Traefik
ever needing to know anything about OIDC, JWTs, or Rego.

## Why we do NOT use the Docker provider

Traefik can auto-discover routes by reading labels off Docker containers,
but that requires mounting it the Docker socket
(`/var/run/docker.sock`) — which gives Traefik full administrative
control over the Docker host (create/kill any container, read any
volume). That's exactly the kind of excessive privilege Zero Trust tries
to avoid. This PoC uses the `file` provider instead (static config in
`traefik/dynamic.yml`): less "magic," but with a minimal, explicit
privilege surface.
