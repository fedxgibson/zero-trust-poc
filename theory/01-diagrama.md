# Diagrams: Topology & Request Flow

## Topology

How the containers sit on the `ztna` Docker network, and why Traefik is
the only thing reachable from outside. Note the two `app.localhost` /
`auth.localhost` aliases on Traefik — that's what makes east-west traffic
(oauth2-proxy → Keycloak) route back through the PEP instead of hitting
Keycloak's container directly (see `docker-compose.yml` and the "how were
you able to use app.localhost" explanation earlier in this project).

```mermaid
graph TB
    Browser["Browser<br/>(host machine)"]

    subgraph host["Host - published ports"]
        P80["localhost:80"]
        P8081["localhost:8081 (Traefik dashboard)"]
        P1280["localhost:1280 (Ziti ZAC console)"]
    end

    subgraph ztna["Docker network: ztna"]
        Traefik["<b>Traefik</b><br/>PEP - single entry point<br/>aliases: app.localhost, auth.localhost"]
        Keycloak["<b>Keycloak</b><br/>IdP - :8080"]
        OAuth2["<b>oauth2-proxy</b><br/>session check - :4180"]
        ZitiGw["<b>ziti-router-opa-gateway</b><br/>tproxy sidecar - :4181<br/>+ opa-gateway<br/>(shared network namespace)"]
        ZitiCtrl["<b>ziti-controller</b><br/>Ziti controller<br/>+ embedded quickstart-router"]
        Public["<b>app-public</b><br/>whoami - :80"]
        Sensitive["<b>app-sensitive</b><br/>whoami - :80"]
    end

    subgraph netopa["Docker network: net-opa"]
        OPA["<b>OPA</b><br/>PDP - :8181<br/>unreachable from ztna"]
    end

    Browser --> P80 --> Traefik
    Browser -.-> P8081
    Browser -.-> P1280

    Traefik -->|"Host: auth.localhost"| Keycloak
    Traefik -->|"/oauth2/*"| OAuth2
    Traefik -->|"/public/*"| Public
    Traefik -->|"/sensitive/*"| Sensitive
    Traefik -->|"forwardAuth: /authorize"| ZitiGw

    OAuth2 -.->|"OIDC discovery + token exchange<br/>(auth.localhost resolves to Traefik)"| Traefik
    ZitiGw ==>|"dark overlay<br/>identity-gated, encrypted"| ZitiCtrl
    ZitiCtrl -->|"host.v1 config: opa, port 8181<br/>plain Docker DNS on net-opa"| OPA

    style Traefik fill:#2b6cb0,color:#fff
    style OPA fill:#c05621,color:#fff
    style Keycloak fill:#276749,color:#fff
    style ZitiGw fill:#805ad5,color:#fff
    style ZitiCtrl fill:#805ad5,color:#fff
```

Only Traefik publishes application ports to the host (`1280` is the Ziti
admin console, PoC-only). Everything else — Keycloak, oauth2-proxy, OPA,
both `whoami` backends — is only reachable from inside `ztna`, and OPA
isn't even reachable from *there*: it moved to its own `net-opa` network,
shared only with `ziti-controller`. The purple nodes are the identity
overlay described in
[05-microseg-identity-overlay.md](05-microseg-identity-overlay.md) and
[components/openziti.md](components/openziti.md) — everything else is
unchanged from the base architecture.

## Request flow

Two passes through the same route (`GET /sensitive`): the first with no
session (triggers login), the second with a valid session (goes through
the full PEP→PDP chain). This mirrors what actually happens when you test
the PoC in a browser.

```mermaid
sequenceDiagram
    participant B as Browser
    participant T as "Traefik (PEP)"
    participant O as "oauth2-proxy"
    participant K as "Keycloak (IdP)"
    participant G as "opa-gateway"
    participant P as "OPA (PDP)"
    participant A as "app-sensitive"

    rect rgb(60,40,40)
    Note over B,A: Phase 1 - no session yet
    B->>T: GET /sensitive
    T->>O: forwardAuth - GET /oauth2/auth
    O-->>T: 401 Unauthorized
    T->>O: errors middleware - GET /oauth2/start
    O-->>T: 302, statusRewrite 401 to 302
    T-->>B: 302 Location - Keycloak login page
    B->>K: GET /realms/zero-trust-poc/protocol/openid-connect/auth
    K-->>B: login form
    B->>K: POST credentials
    K-->>B: 302 to app.localhost/oauth2/callback
    B->>T: GET /oauth2/callback with code
    T->>O: route to oauth2-proxy callback
    O->>K: exchange code for tokens
    K-->>O: ID token with groups and aud, plus access token
    O-->>B: Set-Cookie oauth2 proxy cookie, 302 to original URL
    end

    rect rgb(30,55,40)
    Note over B,A: Phase 2 - same route, now with a valid session
    B->>T: GET /sensitive with session cookie
    T->>O: forwardAuth - GET /oauth2/auth
    O-->>T: 202, plus X-Auth-Request identity headers
    T->>G: forwardAuth - GET /authorize, plus identity headers
    G->>P: POST /v1/data/authz/allow with input document
    P-->>G: result true or false
    alt allowed
        G-->>T: 200
        T->>A: GET /sensitive, plus identity headers
        A-->>T: 200
        T-->>B: 200, whoami response
    else denied
        G-->>T: 403 Forbidden by policy
        T-->>B: 403
    end
    end
```

Two things worth noticing:

- **The identity headers travel forward, decision travels backward.**
  oauth2-proxy adds `X-Auth-Request-*` headers going *into* the chain;
  OPA's `allow`/`deny` comes back *out* of it. Traefik never inspects
  either — it just relays.
- **Fail closed is structural, not a special case.** If `opa-gateway`
  can't reach OPA, or OPA times out, the `alt` branch above still only
  has two outcomes: `200` or `403`. There's no third path where an error
  becomes a silent allow (see [components/opa-gateway.md](components/opa-gateway.md)).
- **The `G->>P` hop is drawn simplified.** In this repo's current build,
  `opa-gateway` doesn't call OPA over a plain Docker-network hop — that
  connection is transparently intercepted and routed through an identity
  overlay. See the next section for what actually happens on the wire.

## Zooming in: the OpenZiti overlay on `opa-gateway -> opa`

The diagram above draws `opa-gateway -> OPA` as one hop for readability.
Concretely, in this repo, that hop is transparently intercepted and
rerouted through OpenZiti — see
[05-microseg-identity-overlay.md](05-microseg-identity-overlay.md) and
[components/openziti.md](components/openziti.md) for the full
explanation. This is what actually happens for every one of those calls:

```mermaid
sequenceDiagram
    participant OG as "opa-gateway (app.py)"
    participant DNS as "Ziti resolver, 127.0.0.1"
    participant TP as "iptables TPROXY rule"
    participant TUN as "Ziti tunneler"
    participant QR as "quickstart-router"
    participant OPA as "opa:8181 (net-opa only)"

    Note over OG,TUN: all four share one network namespace<br/>(network_mode: service:ziti-router-opa-gateway)

    OG->>DNS: resolve opa.internal
    DNS-->>OG: 100.64.0.2, a synthetic intercept address
    OG->>TP: connect to 100.64.0.2 port 8181
    Note over TP: rule installed at router boot,<br/>scoped to exactly this address and port
    TP->>TUN: connection transparently redirected
    TUN->>QR: dial opa-svc over the overlay,<br/>mTLS, identity opa-gateway-router
    Note over QR: policy-advisor already confirmed<br/>this identity holds Dial rights
    QR->>OPA: open the real connection,<br/>host.v1 config: opa, port 8181
    OPA-->>QR: HTTP response
    QR-->>TUN: relayed back over the overlay
    TUN-->>OG: HTTP response, indistinguishable<br/>from a normal request to opa.internal
```

`opa-gateway/app.py` never changed for any of this — as far as its own
code is concerned, it's making one ordinary HTTP call to
`http://opa.internal:8181/...`. Every step above happens underneath that
call, inside the network namespace it shares with
`ziti-router-opa-gateway`, entirely outside the application's own logic.
That's the same property a service mesh sidecar aims for (see
[04-microseg-service-mesh.md](04-microseg-service-mesh.md)): security
enforcement that the application code doesn't have to know about, let
alone implement itself.
