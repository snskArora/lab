# Connecting an app or tool to the SSO

Status on 2026-12-27: **draft written from the design, before anything is deployed.** The manifests below show the shape; each is replaced by a tested copy when its build step lands (step 4 for the gateway wall, step 5 for native OIDC). Background: `../../sso-architecture.md`.

## 1. Pick the pattern

| The app... | Pattern | Who does the login |
|---|---|---|
| has no login of its own, or one you do not want to use (vmui, a dashboard, an internal tool) | **A. Gateway wall** | Envoy |
| has users and roles inside it and supports OIDC (Grafana, Airflow) | **B. Native OIDC** | The app |
| is an API called by scripts or other services, not by a browser | **C. Machine client** | The caller, with its own client id and secret |
| needs a native app or TV client that cannot follow a browser redirect (Jellyfin) | Not solved yet (v2) | |

Rule of thumb: if the app needs to know *who* you are inside it, use B. If it only needs to know *that you are allowed in*, use A.

Facts that apply to every pattern:

- Issuer: `https://auth.sanskararora.in`. Discovery document: `https://auth.sanskararora.in/.well-known/openid-configuration`. Keys: `https://auth.sanskararora.in/.well-known/jwks.json`.
- Claims in the ID token: `sub` (stable user id), `email`, `groups` (list of strings).
- Key users on `sub`, never on `email`.
- Access and ID tokens live 5 minutes. Ask for the `offline_access` scope so the client can refresh.
- TOTP is already enforced before any token is issued. The app does not need to check it.
- One public hostname per app, `<app>.sanskararora.in`. No cookie is ever set on the apex domain.

## 2. Steps common to A and B

### 2.1 Choose who may use it

Decide which groups may open the app. Use an existing group or add one (see `sso-users-and-roles.md`, "Adding a group"). `admins` is allowed everywhere.

Add the client to the consent gate's table in the `sso-ui` config (client name -> allowed groups). A client that is not in the table is refused for everyone.

### 2.2 Register the client in git

A client is one object next to the app's manifests. hydra-maester creates it in Hydra and writes its id and secret into a Secret in the same namespace.

```yaml
apiVersion: hydra.ory.sh/v1alpha1
kind: OAuth2Client
metadata:
  name: myapp
  namespace: myapp
spec:
  clientName: myapp
  grantTypes: [authorization_code, refresh_token]
  responseTypes: [code]
  scope: "openid offline_access"
  redirectUris:
    - https://myapp.sanskararora.in/oauth2/callback
  tokenEndpointAuthMethod: client_secret_basic
  skipConsent: true
  secretName: myapp-oidc
  metadata:
    allowed_groups: [myapp, admins]
```

- `redirectUris` must match exactly what the app sends: scheme, host, path. A mismatch is the most common failure.
- The app's namespace must be in hydra-maester's `enabledNamespaces` list (in the Ory HelmRelease); otherwise the object is ignored.
- `skipConsent: true` only removes the click. The consent gate still runs.
- `metadata.allowed_groups` is the consent gate's list: only people in one of these groups get tokens for this app. Leave it out and nobody gets in. The app or the Gateway still checks groups itself; this is the second lock.

### 2.3 Route it through the public Gateway

- An `HTTPRoute` with `parentRefs` pointing at the **public** Gateway and hostname `myapp.sanskararora.in`.
- A tunnel route in `infrastructure/iac/cloudflare/Pulumi.lab.yaml`: `myapp.sanskararora.in -> https://<public gateway service>:443`, then `scripts/14-cloudflare.sh preview` and `up` (on the workstation).
- If the app had a `.lab` name, make it redirect to the public name.
- A NetworkPolicy so the app's pods accept traffic only from the Envoy pods (and vmauth where relevant). Without it, anything in the cluster can skip the wall.

## 3. Pattern A: gateway wall

One `SecurityPolicy` attached to the app's route does three things: runs the login, verifies the token, checks the group.

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: myapp-sso
  namespace: myapp
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: myapp
  oidc:
    provider:
      issuer: https://auth.sanskararora.in
    clientID: <client id>
    clientSecret:
      name: myapp-oidc
    redirectURL: https://myapp.sanskararora.in/oauth2/callback
    logoutPath: /logout
    scopes: [openid, offline_access]
    refreshToken: true
    cookieNames:
      idToken: myapp-id
      accessToken: myapp-at
  jwt:
    providers:
      - name: ory
        issuer: https://auth.sanskararora.in
        remoteJWKS:
          uri: https://auth.sanskararora.in/.well-known/jwks.json
        extractFrom:
          cookies: [myapp-id]
  authorization:
    defaultAction: Deny
    rules:
      - name: allowed-groups
        action: Allow
        principal:
          jwt:
            provider: ory
            claims:
              - name: groups
                valueType: StringArray
                values: [myapp, admins]
```

Notes:

- `defaultAction: Deny` is the point: a route with a typo in its rules lets nobody in, instead of everybody.
- Rules can also match path and method, first match wins. Use that for "group X may read, only admins may write".
- hydra-maester writes the secret under keys Envoy does not read by default. How the two are bridged is settled in step 4 and written here then.
- Envoy forwards the decrypted tokens to the app. If the app should not see them, strip the headers on the route.
- Finer rules than "in or out" belong behind the wall. For metrics and logs that is vmauth: add a block per group with its forced filters. An app that reads a header can be given a scalar claim (`claimToHeaders`); lists cannot be passed that way.
- A removed person keeps access for at most 5 minutes.

## 4. Pattern B: native OIDC

Give the app:

| Setting | Value |
|---|---|
| Issuer / discovery | `https://auth.sanskararora.in` |
| Client id and secret | from the Secret named in `secretName`, mounted as env vars, never written into a values file |
| Scopes | `openid offline_access` |
| Redirect URI | whatever the app documents; register that exact address in the `OAuth2Client` |
| User id claim | `sub` |
| Email claim | `email` |
| Groups claim | `groups` |
| Token signature check | on, with the JWKS address above (some apps, Grafana included, do not check by default) |

Then:

1. Map groups to the app's roles in the app's own config. No match must mean no access, not a default role.
2. Turn off self-registration inside the app, and decide whether "create the user on first login" is on (it has to be for Grafana and Airflow).
3. Keep one local admin for break-glass, with an email that no SSO user has, and block its login path on the public route so it only works through the LAN Gateway.
4. Make sure the app sees `X-Forwarded-Proto: https`; otherwise it builds `http://` callback addresses.
5. Set the app's own session lifetime short enough that removing someone takes effect in reasonable time, or note that removing them also means deleting them in the app.

Specifics for the two apps already planned (filled in with tested config in step 5):

- **Grafana**: `[auth.generic_oauth]`. The redirect address is derived from `root_url` only, so Grafana lives on exactly one hostname. Audiences are separated by org (`org_mapping`), because in the open-source build everyone in an org can query all its data sources.
- **Airflow**: FAB auth manager, `webserver_config.py` through `apiServer.apiServerConfig`, `AUTH_ROLES_MAPPING`. Keep `[api] base_url` unset. `POST /auth/token` still accepts local passwords: that is the break-glass, and it is blocked on the public name.

## 5. Pattern C: machine client

For a script or service calling an API behind the SSO, without a person.

- Register an `OAuth2Client` with `grantTypes: [client_credentials]` and no redirect address.
- The caller gets a token from `https://auth.sanskararora.in/oauth2/token` with its id and secret, and sends it as `Authorization: Bearer`.
- The route's `SecurityPolicy` has `jwt` + `authorization` only (no `oidc` block), matching on the client's `sub` or a scope.
- These tokens carry no `groups` and no TOTP, so give each machine client its own narrow rule. Do not add machine clients to person groups.

To verify before the first use: token format for such clients (opaque by default; the gateway needs JWT, which can be set per client).

## 6. Finishing checklist

- [ ] Client in git, namespace in `enabledNamespaces`, Secret created.
- [ ] `metadata.allowed_groups` set on the client.
- [ ] Route on the public Gateway, tunnel route applied, old `.lab` name redirects.
- [ ] NetworkPolicy: only Envoy (or vmauth) reaches the pods.
- [ ] Not logged in -> redirected to `auth.sanskararora.in`.
- [ ] Logged in, in the group -> in. Logged in, not in the group -> refused.
- [ ] A person with no TOTP enrolled gets nothing.
- [ ] Removing the person from the group cuts access within 5 minutes (A) or at the app's session end (B).
- [ ] Break-glass works from the LAN and is refused on the public name (B).
- [ ] Link added to the header/footer list (`my_site` config and `sso-ui`).
- [ ] Decision and implementation notes in `decision.md` / `pad.md`.
