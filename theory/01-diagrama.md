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

    subgraph host["Host — published ports"]
        P80["localhost:80"]
        P8081["localhost:8081 (dashboard)"]
    end

    subgraph docker["Docker network: ztna"]
        Traefik["<b>Traefik</b><br/>PEP · single entry point<br/>aliases: app.localhost, auth.localhost"]
        Keycloak["<b>Keycloak</b><br/>IdP · :8080"]
        OAuth2["<b>oauth2-proxy</b><br/>session check · :4180"]
        Gateway["<b>opa-gateway</b><br/>PEP↔PDP adapter · :4181"]
        OPA["<b>OPA</b><br/>PDP · :8181"]
        Public["<b>app-public</b><br/>whoami · :80"]
        Sensitive["<b>app-sensitive</b><br/>whoami · :80"]
    end

    Browser --> P80 --> Traefik
    Browser -.-> P8081

    Traefik -->|"Host: auth.localhost"| Keycloak
    Traefik -->|"/oauth2/*"| OAuth2
    Traefik -->|"/public/*"| Public
    Traefik -->|"/sensitive/*"| Sensitive

    OAuth2 -.->|"OIDC discovery + token exchange<br/>(auth.localhost resolves to Traefik, not to Keycloak directly)"| Traefik
    Gateway -->|"POST /v1/data/authz/allow"| OPA

    style Traefik fill:#2b6cb0,color:#fff
    style OPA fill:#c05621,color:#fff
    style Keycloak fill:#276749,color:#fff
```

Only Traefik publishes ports to the host. Everything else — Keycloak,
oauth2-proxy, OPA, `opa-gateway`, both `whoami` backends — is only
reachable from inside the `ztna` network. There is no path from the
browser (or from any container) to a backend that skips Traefik.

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
  becomes a silent allow (see [opa-gateway.md](opa-gateway.md)).
