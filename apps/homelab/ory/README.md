# Ory: single sign-on

Kratos (people, passwords, GitHub sign-in, TOTP), Hydra (OAuth2 / OpenID Connect) and a login UI, served on `auth.sanskararora.in` through the public Gateway.

| File | What |
|---|---|
| [kratos.yaml](kratos.yaml) | Kratos HelmRelease: config and the identity schema (username, email, name) |
| [hydra.yaml](hydra.yaml) | Hydra HelmRelease: issuer, token lifetimes, where login and consent live |
| [login-ui.yaml](login-ui.yaml) | Ory's reference UI for login, settings and recovery, until our own replaces it |
| [sso-ui.yaml](sso-ui.yaml) | Our consent, sign-out and token-hook service (source: `tools` repo, folder `sso-ui`) |
| [clients.yaml](clients.yaml) | OAuth clients (registered by hydra-maester, which is part of the Hydra release) and the grants that let other namespaces read their Secrets |
| [automation.yaml](automation.yaml) | Flux image automation: deploys the newest `sso-ui` image |
| [routes.yaml](routes.yaml) | Public routes and the per-visitor rate limits |
| [networkpolicy.yaml](networkpolicy.yaml) | Default deny; admin APIs reachable only between the Ory pods |

- Databases `kratos` and `hydra`: [../postgres/cluster.yaml](../postgres/cluster.yaml).
- Secrets: [scripts/16-ory-secrets.sh](../../../scripts/16-ory-secrets.sh) (run after `07-postgres-secrets.sh`, before Flux applies this folder).
- People and groups: [scripts/17-sso-users.sh](../../../scripts/17-sso-users.sh), guide in [runbooks/sso-users-and-roles.md](../../../runbooks/sso-users-and-roles.md).
- End-to-end check with a temporary app: [scripts/18-sso-test-login.sh](../../../scripts/18-sso-test-login.sh).
- Putting an app behind it: [runbooks/sso-connect-an-app.md](../../../runbooks/sso-connect-an-app.md).

Registration is off: nobody can create their own account. The admin APIs have no route on any Gateway.

Flux commits new `sso-ui` image tags to this folder (`ory: deploy <image>`, by fluxcdbot), so pull before pushing your own changes.
