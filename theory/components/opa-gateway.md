# opa-gateway — Custom PEP↔PDP Adapter

## What it is

A small Flask service, written for this PoC (`opa-gateway/app.py`), that
sits between Traefik and OPA. It's not a well-known off-the-shelf
component like the others — it exists to solve a specific protocol
mismatch, and understanding *why* it's needed teaches something real
about how these pieces actually fit together (or don't, out of the box).

## Why it's necessary

Traefik's `forwardAuth` middleware and OPA's decision API speak two
different "languages":

- **Traefik's `forwardAuth`** expects to call a URL and get back an HTTP
  status code (2xx = allow, anything else = deny). It forwards the
  original request's headers to that URL.
- **OPA's decision API** expects a `POST` with a specific JSON shape —
  `{"input": {...}}` — and answers with `{"result": true|false}`, not an
  HTTP status code that means "allow."

Nothing translates one into the other automatically. Without this
adapter, you'd either need OPA to understand raw HTTP semantics (it
doesn't, and shouldn't — see [opa.md](opa.md) on why OPA stays generic),
or you'd need to bolt authorization-check logic directly onto Traefik
(which would break the PEP/PDP separation this whole architecture is
built around).

There's a broader lesson here: real Zero Trust deployments are rarely
"drop in three components and it works." The pieces are chosen precisely
because each does one thing well, but stitching them together honestly
usually needs a thin, purpose-built adapter like this one — and that
adapter is exactly the kind of code worth keeping small and boring, since
it sits on the critical path of every single request.

## What it does, step by step (`app.py`)

1. Reads identity headers that oauth2-proxy already set upstream
   (`X-Auth-Request-User`, `-Email`, `-Groups`) and request context
   headers Traefik sets automatically (`X-Forwarded-Method`,
   `X-Forwarded-Uri`, `X-Forwarded-Host`).
2. Builds the exact JSON shape OPA expects:
   `{"input": {"user": ..., "groups": [...], "method": ..., "path": ...,
   "host": ...}}`.
3. `POST`s it to OPA's decision endpoint
   (`http://opa:8181/v1/data/authz/allow`).
4. Translates OPA's answer back into what Traefik understands: `result:
   true` → HTTP `200`; anything else (including `result: false`, a
   timeout, or OPA being unreachable) → HTTP `403`.

## Fail closed, on purpose

Look closely at the exception handling:

```python
try:
    resp = requests.post(OPA_URL, json=opa_input, timeout=OPA_TIMEOUT_SECONDS)
    resp.raise_for_status()
    allowed = resp.json().get("result") is True
except (requests.RequestException, ValueError):
    allowed = False
```

If OPA is down, times out, or returns something unexpected, `allowed`
becomes `False` — never `True`. This is the same *fail closed* principle
from [../00-zero-trust.md](../00-zero-trust.md), enforced at the one point in
the system where a bug or an outage could otherwise silently turn into
"let everyone in." A PDP that's unreachable is not the same as a PDP that
said yes.

## A note on its network identity

`opa-gateway` no longer has its own `networks:`/`ports:` in
`docker-compose.yml` — it runs with `network_mode: "service:ziti-router-opa-gateway"`,
sharing a sidecar's network namespace entirely so its outbound calls to
OPA get transparently routed through an identity-based overlay instead of
the plain Docker bridge. None of `app.py` above changed for this; only
its `OPA_URL` environment variable (now `http://opa.internal:8181/...`,
not `http://opa:8181/...`) and its network wiring did. See
[openziti.md](openziti.md) for the mechanism.

## Why a custom service instead of an existing plugin

There are Traefik plugins that claim to integrate directly with OPA, but
their compatibility and exact request/response contract vary across
versions and aren't something you want to depend on blindly for a design
meant to teach the underlying mechanism clearly. A ~50-line Flask app
that you can read top to bottom in a minute is more valuable here than a
third-party plugin whose internals are opaque — the entire point of this
piece is to make the PEP↔PDP handoff visible and auditable, not to hide
it behind more magic.
