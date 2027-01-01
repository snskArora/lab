# Connecting an app or tool to the SSO

Status on 2027-01-01: pattern A matches what is deployed for `metrics.` and `logs.` (`apps/homelab/ory/clients.yaml`, `apps/homelab/monitoring/public-sso.yaml`). Pattern B: live for Grafana and Airflow. Pattern C is a draft until the first machine client. All commands run on the workstation (sunny), in `~/github/lab`. Background: `../../sso-architecture.md`.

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
- Claims in the ID token: `sub` (stable user id) and `role` (one string, the app's own name for the person's role) always; `email` only when the client asks for the `email` scope (such a client opens only for people with a verified email); `preferred_username` and `name` only with the `profile` scope.
- Key users on `sub`, never on `email`.
- Access and ID tokens live 5 minutes. Ask for the `offline_access` scope so the client can refresh.
- TOTP is already enforced before any token is issued. The app does not need to check it.
- One public hostname per app, `<app>.sanskararora.in`. No cookie is ever set on the apex domain.

## 2. Steps common to A and B

### 2.1 Choose who may use it

Write the app's roles into a file next to the app, for example `apps/homelab/myapp/sso-roles.jsonc`, lowest role first:

```
{
  "app": "myapp",
  "title": "My App",
  "client": "myapp",
  "roles": [
    { "name": "myapp.view", "title": "Look at things", "app_role": "viewer", "viewer": true },
    { "name": "myapp.admin", "title": "Change things", "app_role": "admin" },
  ],
}
```

- `client` is the client id from section 2.2. `app_role` is what the app receives in the claim `role`.
- `"check"` and `"adds_up"` are for apps that `sso-ui` knows how to check: today `"check": "grafana"`, and `"check": "airflow"` with `"adds_up": true`. Leave both out for a new app. An app with `adds_up` gets the claim `roles` (a list) instead of `role`.
- `"viewer": true` gives the role to everybody with the bundle `viewer`. Leave it out for a sensitive app. `admins` gets every role by itself.
- Add the file to the list in `apps/homelab/kustomization.yaml`: `- myapp.jsonc=myapp/sso-roles.jsonc`.

### 2.2 Register the client in git

All clients live in one file, `apps/homelab/ory/clients.yaml`, in namespace `ory`. hydra-maester runs in single-namespace mode there, so it has no access to Secrets anywhere else.

1. Add the client to `apps/homelab/ory/clients.yaml`:

```yaml
apiVersion: hydra.ory.sh/v1alpha1
kind: OAuth2Client
metadata:
  name: myapp
  namespace: ory
spec:
  clientName: My App
  secretName: oidc-myapp
  grantTypes: [authorization_code, refresh_token]
  responseTypes: [code]
  scopeArray: [openid, offline_access]
  tokenEndpointAuthMethod: client_secret_basic
  redirectUris:
    - https://myapp.sanskararora.in/oauth2/callback
  postLogoutRedirectUris:
    - https://myapp.sanskararora.in/
  metadata:
    access: roles
```

2. Run `scripts/16-ory-secrets.sh` **before** pushing. It reads the client names from `clients.yaml`, generates each missing client secret into `passwords.json` and creates Secret `oidc-<client id>` in `ory` with keys `client-id` and `client-secret`. If the Secret is missing when Flux applies the client, hydra-maester invents its own id and secret and the app's login fails.
   If that happened (the client is in Hydra under a random id): hydra-maester made the Secret itself and owns it, so deleting the client deletes the Secret too. Stop Flux from re-creating the client until the right Secret exists:
   ```
   flux suspend kustomization apps
   kubectl -n ory delete oauth2client <client id>
   kubectl -n ory wait --for=delete secret/oidc-<client id> --timeout=60s && scripts/16-ory-secrets.sh && flux resume kustomization apps
   ```
   The script runs only once the old Secret is gone. If the wait times out, do not resume Flux yet: find out why the Secret is still there.
3. After every change to a client, check that it reached Hydra: `kubectl -n ory logs deploy/hydra-hydra-maester --tail=20` must show no error for it. hydra-maester marks a client Ready even when Hydra refused the change, so the log is the proof, not the status. Then open the app itself. `scripts/18-sso-test-login.sh` tests the sign-in chain with a temporary client of its own, not this client.
4. If the app's policy lives in another namespace and must read the Secret (pattern A), add the Secret's name and that namespace to a `ReferenceGrant` in `clients.yaml`.

- `redirectUris` must match exactly what the app sends: scheme, host, path. A mismatch is the most common failure.
- Changing a client secret later: `sso-secrets.md`.
- `postLogoutRedirectUris` must be exactly `https://<host>/`, with the trailing slash: that is what Envoy sends on sign-out.
- The client id is the object's name; the secret is hex because Envoy sends it without escaping.
- `metadata.access: roles` tells the consent gate to ask for a role from the app's role file. Without it, or without the file, nobody gets in. The app or the Gateway still checks the role itself; this is the second lock. (koshpal still uses the older form, `allowed_groups` with a `groups` claim.)

### 2.3 Route it through the public Gateway

- An `HTTPRoute` with `parentRefs` pointing at the **public** Gateway and hostname `myapp.sanskararora.in`.
- The app's namespace in the public Gateway's `allowedRoutes` list (`infrastructure/configs/envoy-gateway-public.yaml`); routes from other namespaces are ignored.
- A tunnel route in `infrastructure/iac/cloudflare/Pulumi.lab.yaml`, then `scripts/14-cloudflare.sh preview` and `up`. Without `matchSNItoHost` the tunnel refuses the Gateway's certificate:
  ```yaml
  - hostname: myapp.sanskararora.in
    service: https://envoy-public.envoy-gateway-system.svc.cluster.local:443
    matchSNItoHost: true
  ```
- If the app had a `.lab` name, it stays on the LAN Gateway without SSO, as the way in when the internet or the SSO is down (for pattern B: with the app's local admin only).
- A NetworkPolicy so the app's pods accept traffic only from the Envoy pods and whatever else truly needs them. Without it, anything in the cluster can skip the wall.
- Route only the paths people need. The wall decides who gets in, the path list decides what they can reach.

## 3. Pattern A: gateway wall

One `SecurityPolicy` attached to the app's route does three things: runs the login, verifies the token, checks the role.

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
      name: myapp-public
  oidc:
    provider:
      issuer: https://auth.sanskararora.in
      authorizationEndpoint: https://auth.sanskararora.in/oauth2/auth
      tokenEndpoint: http://hydra-public.ory.svc.cluster.local:4444/oauth2/token
      endSessionEndpoint: https://auth.sanskararora.in/oauth2/sessions/logout
    clientID: myapp
    clientSecret:
      name: oidc-myapp
      namespace: ory
    redirectURL: https://myapp.sanskararora.in/oauth2/callback
    logoutPath: /logout
    scopes: [openid, offline_access]
    cookieNames:
      accessToken: sso-access
      idToken: sso-id
    cookieConfig:
      sameSite: Lax
    refreshToken: true
    defaultRefreshTokenTTL: 24h
    denyRedirect:
      headers:
        - name: sec-fetch-dest
          value: empty
  jwt:
    providers:
      - name: sso
        issuer: https://auth.sanskararora.in
        audiences: [myapp]
        remoteJWKS:
          uri: http://hydra-public.ory.svc.cluster.local:4444/.well-known/jwks.json
        extractFrom:
          cookies: [sso-id]
  authorization:
    defaultAction: Deny
    rules:
      - name: allowed-roles
        action: Allow
        principal:
          jwt:
            provider: sso
            claims:
              - name: role
                valueType: String
                values: [viewer, admin]
```

Notes:

- `defaultAction: Deny` is the point: a route with a typo in its rules lets nobody in, instead of everybody.
- Rules can also match path and method, first match wins. Use that for "viewers may read, only admins may write".
- The `oidc` block only runs the login. It does not check the token. The `jwt` block does, and `audiences` must be this app's client id, or a token issued for any other app would pass.
- The route must also match `/oauth2/callback` and `/logout`, or those two addresses never reach the policy.
- The token exchange and the key download stay in-cluster (`http://hydra-public.ory...`); only the browser redirect uses the public name.
- `/logout` on the app signs the person out of the SSO as a whole, then returns to the app's front page.
- Envoy forwards the decrypted tokens to the app in the `Cookie` header (and in `Authorization` with `forwardIDToken`). An app that does not need them should not get them: vmauth strips both for metrics and logs.
- Finer rules than "in or out" belong behind the wall. For metrics and logs that is vmauth (`apps/homelab/monitoring/vmauth.yaml`): the policy forwards the ID token with `forwardIDToken.header: Authorization`, and vmauth holds one entry per role with its forced filters. How to add one: `sso-vmauth-rules.md`. An app that reads a header can be given a scalar claim (`claimToHeaders`); lists cannot be passed that way.
- A removed person keeps access for at most 5 minutes.

## 4. Pattern B: native OIDC

Give the app:

| Setting | Value |
|---|---|
| Issuer / discovery | `https://auth.sanskararora.in` |
| Client id and secret | from a copy of the client's Secret in the app's own namespace (a pod cannot read a Secret of another namespace; `scripts/16-ory-secrets.sh` creates the copy, one line per app at its end), mounted as env vars, never written into a values file |
| Scopes | `openid offline_access email profile` (pattern B apps want the e-mail and a display name; add `email` and `profile` to the client's `scopeArray` too) |
| Redirect URI | whatever the app documents; register that exact address in the `OAuth2Client` |
| User id claim | `sub` |
| Email claim | `email` |
| Role claim | `role` |
| Token signature check | on, with the JWKS address above (some apps, Grafana included, do not check by default) |

Then:

1. Have the app take its role from `role`. No match must mean no access, not a default role.
2. Turn off self-registration inside the app, and decide whether "create the user on first login" is on (it has to be for Grafana and Airflow).
3. Keep one local admin for break-glass, with a username and email that no SSO user has, and refuse its login path on the public route so that it only works through the LAN Gateway.
4. Make sure the app sees `X-Forwarded-Proto: https`; otherwise it builds `http://` callback addresses.
5. Set the app's own session lifetime short enough that removing someone takes effect in reasonable time, or note that removing them also means deleting them in the app.

Specifics:

- **Grafana** (live since 2026-12-30, `apps/homelab/monitoring/grafana/grafana.yaml`): `[auth.generic_oauth]`, and the rules on its public route.
  - The redirect address is derived from `root_url` only, so SSO works on exactly one hostname, `grafana.sanskararora.in`. The LAN name sends its SSO button there and keeps the local login form.
  - Signature check: `validate_id_token` with `jwk_set_url`; off by default. `role_attribute_strict: true` turns "no valid role" into "no access".
  - `use_refresh_token: true` makes Grafana refresh every 5 minutes and end the session when that is refused. It does not read the role again at a refresh.
  - The Gateway refuses `POST /login` and `Authorization: Basic` on the public name (Grafana takes a password in both), and sends `GET /login` to the SSO, except when the `login_error` cookie says there is an error to show; without that exception a refused person would go round in a loop.
  - One org for everybody (decided 2026-12-28): in the open-source build everyone in an org can query all its data sources, so letting someone into Grafana means letting them read all metrics and logs. One org per audience (`org_mapping`) is the way to real separation.
- **Airflow** (written 2026-12-30): FAB auth manager, `webserver_config.py` through `apiServer.apiServerConfig`. One server has one login type, so the password form on the LAN name, the 15 minute re-check and the SSO sign-out are our own small classes in that file; `apps/homelab/airflow/README.md` explains them. Out of the box a session lives 30 days without asking the SSO, `/ui/auth/token` renews a token for ever, and `/auth/token` and `/auth/api/v1/security/login` take passwords: all four are closed on the public name. Keep `[api] base_url` unset.

## 5. Pattern C: machine client

For a script or service calling an API behind the SSO, without a person.

- Register an `OAuth2Client` with `grantTypes: [client_credentials]` and no redirect address.
- The caller gets a token from `https://auth.sanskararora.in/oauth2/token` with its id and secret, and sends it as `Authorization: Bearer`.
- The route's `SecurityPolicy` has `jwt` + `authorization` only (no `oidc` block), matching on the client's `sub` or a scope.
- These tokens carry no `role` and no TOTP, so give each machine client its own narrow rule. Do not give machine clients a person's roles.

To verify before the first use: token format for such clients (opaque by default; the gateway needs JWT, which can be set per client).

## 6. Asking about someone who is not signed in

An app that lets people do things without a browser session (SSH keys, access tokens, adding a member by name) needs to know whether a person exists, is active and may use the app. `sso-ui` answers that for one person at a time. Only koshpal has access today.

- Address: `http://sso-ui.ory.svc.cluster.local:3002/lookup?username=<name>` or `?sub=<id>`, with `Authorization: Bearer <key>`. The key is `key` in Secret `sso-lookup` in koshpal's namespace, mounted as a file.
- `200`: `{"sub", "username", "active", "allowed"}`. `allowed` is true only for an active person in one of the groups in the client's `allowed_groups`. It says nothing about TOTP: someone who has not set it up yet, or removed it, can still be `allowed`, but cannot sign in to the app. There is no email, and no way to list people.
- `404`: there is no such person. `502` or no answer at all: unknown. Refuse, or use an answer that is at most 5 minutes old; never treat it as "not found" or "active".
- `401`: wrong key. Treat it like `502` and check the key (`sso-secrets.md`). `400`: not exactly one valid username or `sub`; a name with other characters than `a-z 0-9 . _ -` cannot exist here.
- Store the `sub`, not the username: people can change their username.
- The app's OAuth client must be registered (section 2.2) under the id in `LOOKUP_CLIENT`; until then a lookup of an existing person answers `502` (an unknown one already answers `404`).
- Reachable only from pods labelled `app.kubernetes.io/name: koshpal` in namespace `koshpal` (`apps/homelab/ory/networkpolicy.yaml`).

For a second app, `sso-ui` needs a small change first: it knows one lookup client and one key.

## 7. Finishing checklist

- [ ] Client in `apps/homelab/ory/clients.yaml`, `scripts/16-ory-secrets.sh` run before the push, ReferenceGrant lists its Secret (pattern A).
- [ ] Role file written, listed in `apps/homelab/kustomization.yaml`, and `metadata.access: roles` set on the client.
- [ ] Route on the public Gateway, tunnel route applied, the `.lab` name still works from the LAN.
- [ ] NetworkPolicy: only Envoy (or vmauth) reaches the pods.
- [ ] Not logged in -> redirected to `auth.sanskararora.in`.
- [ ] Logged in with a role -> in. Logged in without one -> refused.
- [ ] A person with no TOTP enrolled gets nothing.
- [ ] Taking the role away cuts access within 5 minutes (A) or at the app's session end (B).
- [ ] Break-glass works from the LAN and is refused on the public name (B).
- [ ] Link added to the header/footer list (`my_site` config, and `SSO_LINKS` in `apps/homelab/ory/sso-ui.yaml`).
- [ ] Decision and implementation notes in `decision.md` / `pad.md`.
