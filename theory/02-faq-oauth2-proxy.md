# FAQ: Why oauth2-proxy, and how `forwardAuth` actually works

This is a deeper dive into two questions that come up naturally once you've
read [components/oauth2-proxy.md](components/oauth2-proxy.md) and
[components/traefik.md](components/traefik.md): why
can't Traefik just talk to Keycloak directly, and what exactly happens,
header by header, in the `oauth2-forwardauth` middleware block.

## Why not talk to Keycloak directly?

Because Keycloak only solves half the problem. It knows how to
authenticate (username/password, MFA) and issue signed tokens
(OIDC/OAuth2/SAML) — it's an identity server. But it is **not** a reverse
proxy, and it doesn't manage HTTP sessions for arbitrary web apps. It has
no endpoint whose entire job is "tell me whether this incoming request
already has a valid session, yes or no" designed for something like
Traefik to call on every single request.

If you tried to use Keycloak "directly," something in the stack (each
app? Traefik itself?) would have to implement, from scratch:

1. The full OIDC Authorization Code flow: redirect to the
   `authorization_endpoint`, handle the callback with the `code`, exchange
   it for tokens.
2. JWT validation: fetch and cache Keycloak's public keys (JWKS), verify
   the signature, expiration, `issuer`, `audience`.
3. Session management: once authenticated, you don't want to redo that
   whole flow on every request — you need to persist "this browser is
   already logged in" somewhere (a cookie), with expiry and refresh-token
   renewal.
4. All of that done securely: CSRF protection (`state` parameter), PKCE,
   encrypted cookies, and so on.

That's a large amount of security-critical code, and it's easy to get
subtly wrong. **oauth2-proxy is exactly that code, written once, audited
by the community**, translating all of it into something binary and
trivial to consume: an HTTP endpoint that returns `200`/`401`. Traefik
understands nothing about OIDC or JWTs — it only knows "call this URL, if
it answers 2xx let the request through." oauth2-proxy is the translator
between "the complex world of OIDC" and "the simple world of
`forwardAuth`" that Traefik needs.

Bonus: since oauth2-proxy is IdP-agnostic (it works the same with
Keycloak, Google, Okta, Auth0, ...), swapping Keycloak for a different IdP
tomorrow only means changing environment variables — not the rest of the
architecture.

## The `oauth2-forwardauth` block, line by line

From `traefik/dynamic.yml`:

```yaml
oauth2-forwardauth:
  forwardAuth:
    address: "http://oauth2-proxy:4180/oauth2/auth"
    authResponseHeaders:
      - "X-Auth-Request-User"
      - "X-Auth-Request-Email"
      - "X-Auth-Request-Preferred-Username"
      - "X-Auth-Request-Groups"
```

**`oauth2-forwardauth:`** — the middleware's name. It's the string later
used by the routers (`app-public`, `app-sensitive`, same file) inside
their `middlewares:` list to invoke it.

**`forwardAuth:`** — the middleware *type*. It tells Traefik: "before
letting this request through, make an HTTP call to a third party to check
whether it's allowed."

**`address: "http://oauth2-proxy:4180/oauth2/auth"`** — the URL Traefik
calls for every request that passes through this middleware.

- `oauth2-proxy` resolves via Docker's internal DNS to that container
  (both are on the `ztna` network) — this doesn't need the alias trick
  used for `auth.localhost`, because this is one container calling
  another by its plain service name, not a browser.
- `4180` is the port oauth2-proxy listens on
  (`OAUTH2_PROXY_HTTP_ADDRESS: "0.0.0.0:4180"` in `docker-compose.yml`).
- `/oauth2/auth` is a special oauth2-proxy endpoint built exactly for this
  pattern (the same one nginx calls `auth_request`): it doesn't render a
  page, it only ever answers `202` or `401`.

What matters here is **what actually travels in that call**. Traefik does
not forward the original request as-is — it issues a new sub-request to
that `address`, but copies onto it:

- Headers it adds automatically: `X-Forwarded-Method`, `X-Forwarded-Uri`,
  `X-Forwarded-Host`, etc. (describing what the original request was:
  method, path, host).
- The "normal" headers from the original request, **including the
  `Cookie: _oauth2_proxy=...` header** the browser sent.

That last part is the whole mechanism's linchpin: the session cookie is
what actually reaches oauth2-proxy in this sub-request, so it can decrypt
and validate it. Without that, oauth2-proxy would have no way to know who
you are.

**`authResponseHeaders:`** — the less obvious part. By default, the
*response* to that sub-request (status code + oauth2-proxy's own headers)
is only used to decide pass/fail, then discarded — none of oauth2-proxy's
response headers automatically flow into the real request that continues
on. This list is an explicit allow-list: "of everything oauth2-proxy
returned, copy exactly these 4 headers onto the real request before it
continues to the next middleware/backend."

Those 4 names aren't arbitrary — they exist because
`docker-compose.yml` sets `OAUTH2_PROXY_SET_XAUTHREQUEST: "true"`, which
tells oauth2-proxy "when the session is valid, add these headers to your
response, extracted from the ID token":

| Header | Where it comes from |
|---|---|
| `X-Auth-Request-User` | ID token subject |
| `X-Auth-Request-Email` | `email` claim |
| `X-Auth-Request-Preferred-Username` | `preferred_username` claim (e.g. `bob`) |
| `X-Auth-Request-Groups` | `groups` claim (e.g. `public-users,sensitive-users`) |

**Why listing them here matters:** the next middleware in the chain,
`opa-forwardauth`, points at `opa-gateway`. And `opa-gateway` (see
[`opa-gateway/app.py`](../opa-gateway/app.py)) builds the `input` it sends
to OPA by reading **these exact same 4 headers** off the request it
receives. If they weren't in `authResponseHeaders`, session validation
would still work fine (pass/fail would be correct), but OPA would receive
an empty user with no groups — nothing to actually decide on.

This is literally what we saw in the browser while testing the PoC: the
`whoami` response showed `X-Auth-Request-Groups:
public-users,sensitive-users` — that header made it all the way to the
final backend after passing through both `forwardAuth` hops, entirely
thanks to this `authResponseHeaders` list.

## Full trip for one request to `/sensitive`

1. Browser → Traefik, with `Cookie: _oauth2_proxy=...`.
2. Traefik → oauth2-proxy (`/oauth2/auth`), forwarding that cookie.
3. oauth2-proxy answers `202` + the 4 identity headers.
4. Traefik copies those 4 headers onto the real request and continues to
   the `opa-forwardauth` middleware.
5. That middleware calls `opa-gateway`, which reads those same headers to
   build OPA's `input`.
6. If OPA allows, the request (headers still attached) reaches the
   backend.
