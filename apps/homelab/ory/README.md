# Ory: single sign-on

Kratos (people, passwords, GitHub sign-in, TOTP), Hydra (OAuth2 / OpenID Connect) and a login UI, served on `auth.sanskararora.in` through the public Gateway.

| File | What |
|---|---|
| [kratos.yaml](kratos.yaml) | Kratos HelmRelease: config and the identity schema (username, email, name) |
| [hydra.yaml](hydra.yaml) | Hydra HelmRelease: issuer, token lifetimes, where login and consent live |
| [login-ui.yaml](login-ui.yaml) | Ory's reference UI, until our own replaces it |
| [routes.yaml](routes.yaml) | Public routes and the per-visitor rate limits |
| [networkpolicy.yaml](networkpolicy.yaml) | Default deny; admin APIs reachable only between the Ory pods |

- Databases `kratos` and `hydra`: [../postgres/cluster.yaml](../postgres/cluster.yaml).
- Secrets: [scripts/16-ory-secrets.sh](../../../scripts/16-ory-secrets.sh) (run after `07-postgres-secrets.sh`, before Flux applies this folder).
- People and groups: [scripts/17-sso-users.sh](../../../scripts/17-sso-users.sh), guide in [runbooks/sso-users-and-roles.md](../../../runbooks/sso-users-and-roles.md).
- Putting an app behind it: [runbooks/sso-connect-an-app.md](../../../runbooks/sso-connect-an-app.md).

Registration is off: nobody can create their own account. The admin APIs have no route on any Gateway.
