# oauth2-proxy — OIDC Session Validator

> For a deeper, line-by-line walkthrough of the `oauth2-forwardauth`
> middleware block and exactly why Keycloak alone isn't enough, see
> [../02-faq-oauth2-proxy.md](../02-faq-oauth2-proxy.md).

## What it is

A special-purpose proxy: it knows how to speak OIDC/OAuth2 with an IdP
(Keycloak, Google, Azure AD, etc.) and, in exchange, exposes a simple
endpoint that any reverse proxy that's "dumb" about OIDC can query to
find out "does this request have a valid session, yes or no?".

## Why it's necessary

Traefik knows nothing about OIDC: it doesn't negotiate authorization
codes, doesn't validate JWT signatures, doesn't handle encrypted session
cookies. Implementing all of that by hand in every proxy or every app
would mean repeating complex security logic that's easy to get wrong
(signature validation, expiry, PKCE, CSRF...). oauth2-proxy exists so
that logic gets implemented **once**, audited and battle-tested by the
community, and the rest of the system simply trusts its verdict via
`forwardAuth` (see [traefik.md](traefik.md)).

In NIST 800-207 terms, it's the piece that answers "is this request's
session genuine and still valid?" — a prerequisite before even asking the
PDP (OPA) anything.

## Fundamentals: what it does on every request

Key endpoint: `/oauth2/auth`. Traefik calls it on every request to a
protected route:

- **No session cookie, or an invalid/expired one** → responds `401`.
  That triggers Traefik's `oauth2-errors` middleware, which turns it into
  a real `302` towards `/oauth2/start`, kicking off OIDC login against
  Keycloak.
- **Valid cookie** → responds `202`, and adds headers with identity
  extracted from the ID token (`X-Auth-Request-User`, `-Email`,
  `-Preferred-Username`, `-Groups`). Those headers are what `opa-gateway`
  later uses to build the input it sends to OPA — it's how identity
  "travels" from the IdP to the PDP without OPA ever needing to speak
  OIDC.

## The session cookie: why it exists

After the first login, oauth2-proxy doesn't hit Keycloak again on every
single request (that would be slow and add unnecessary load). Instead, it
stores session state in an **encrypted cookie** (`_oauth2_proxy`,
encrypted with `OAUTH2_PROXY_COOKIE_SECRET`) that the browser sends back
on every request. oauth2-proxy just needs to decrypt it and check
expiry — much cheaper than redoing the whole OIDC dance.

Important detail discovered while building this PoC: this cookie is
**independent** from the SSO session Keycloak itself keeps (its own
cookie on `auth.localhost`). Closing only oauth2-proxy's cookie
(`/oauth2/sign_out`) does not close the session in Keycloak — if you
request login again, Keycloak silently re-authenticates you as the same
user because it still has an active session. To test as a different user
you need to close both sessions (see the "Testing" section of the
[README](../../README.md)).

## Why "forward auth" and not a full "reverse proxy"

oauth2-proxy can also act as a complete reverse proxy (proxying directly
to the backend after authenticating). Here we configure it in pure
`forwardAuth` mode (`OAUTH2_PROXY_UPSTREAMS: static://200` — a *fake*
upstream that just returns 200), because we want **Traefik** to remain
the single entry point and router, and we want a second check (OPA) to
still happen after oauth2-proxy, before the request reaches the real
backend. If oauth2-proxy proxied directly, there'd be no way to slot in
that second authorization check.
