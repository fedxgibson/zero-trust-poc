# Keycloak — Identity Provider (IdP)

## What it is

An open source identity server (from Red Hat) that implements standard
authentication and authorization protocols: **OIDC** (OpenID Connect),
**OAuth2**, and **SAML**. It's the source of truth for "who exists" and
"which groups they belong to" across the whole architecture.

## Why it's necessary

In Zero Trust, identity is the new perimeter: you no longer trust the
network, you trust (partially, and verifiably) *who* is making the
request. That requires a central place where:

- Accounts exist (users, passwords, MFA).
- Users can be grouped by role/permission (groups).
- Any application can verify identity without handling passwords
  directly (delegation).

Without a centralized IdP, every service would end up reinventing its own
login — its own password store, inconsistent MFA, no single place to
revoke a user's access.

## Fundamentals: OIDC in one page

OIDC is an identity layer on top of OAuth2. The flow this PoC uses is the
**Authorization Code Flow**:

1. The user tries to reach a protected app without a session.
2. The app (here, oauth2-proxy acting on the app's behalf) redirects them
   to Keycloak's `authorization_endpoint`.
3. The user enters credentials **on Keycloak**, not on the app — the app
   never sees the password.
4. Keycloak redirects back with a one-time-use `code`.
5. The app exchanges that `code` for tokens, talking directly to Keycloak
   (server-to-server, doesn't go through the browser):
   - **ID token**: who you are (a signed JWT with claims: email, groups,
     etc).
   - **Access token**: what you can do (to call APIs on your behalf).
   - **Refresh token**: to renew without re-entering a password.

That exchange requires a **client secret** — which is why Keycloak and
oauth2-proxy share one (`gateway` / `poc-client-secret` in
`keycloak/realm-export.json` and `.env`): it's how Keycloak knows whoever
is requesting the token is really the registered app, not an impostor who
intercepted the `code`.

## Key concepts used in this PoC

- **Realm**: an isolated space of users/clients/config. Here,
  `zero-trust-poc` — separate from the `master` realm (which is only for
  administering Keycloak itself).
- **Client**: a registered application that can request tokens. Here,
  `gateway`, used by oauth2-proxy.
- **Protocol mapper**: rules that decide what extra information travels
  inside the token. We use two:
  - `oidc-group-membership-mapper`: puts the user's groups into the
    `groups` claim of the ID token — without this, OPA would have no way
    to know which group someone belongs to.
  - `oidc-audience-mapper`: adds the `aud` (audience) claim to the token.
    Without this explicit mapper, Keycloak doesn't include it by default,
    and oauth2-proxy rejects the whole login (`audience claims [aud] do
    not exist in claims`) — this actually happened while building this
    PoC.
- **Groups vs. roles**: we use groups (`public-users`, `sensitive-users`)
  because they map 1:1 to "what resources do I access" — the natural unit
  for OPA to consume when deciding. Roles are more about fine-grained
  permissions within a single app; for this PoC, a group is enough.

## What Keycloak alone does NOT solve

Keycloak certifies identity, it doesn't authorize access to specific
resources. "You are alice, and you're in the sensitive-users group" is a
fact Keycloak issues — but "can alice enter /sensitive right now?" is a
business decision that belongs to the PDP (OPA), not the IdP. Mixing
those two responsibilities into the same component is exactly what Zero
Trust avoids.
