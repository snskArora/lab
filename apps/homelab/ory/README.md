# Ory: single sign-on

Kratos (people, passwords, GitHub sign-in, TOTP), Hydra (OAuth2 / OpenID Connect), Keto (who holds which role), and our own pages and consent service, served on `auth.sanskararora.in` through the public Gateway.

| File | What |
|---|---|
| [kratos.yaml](kratos.yaml) | Kratos: config, the identity schema (username, email, name), hourly cleanup job |
| [hydra.yaml](hydra.yaml) | Hydra: issuer, token lifetimes, where login and consent live, hourly janitor job; also hydra-maester |
| [keto.yaml](keto.yaml) | Keto: the model (people, bundles, roles) and its config |
| [sso-roles.jsonc](sso-roles.jsonc) | The roles of the SSO itself. Every app has such a file next to it; [../kustomization.yaml](../kustomization.yaml) collects them |
| [login-ui.yaml](login-ui.yaml) | Ory's reference UI. No route points to it any more; it stays for a quick way back and is removed once our pages have proved themselves |
| [sso-ui.yaml](sso-ui.yaml) | Our sign-in, settings and session pages, the pages for people, roles, bundles and the change log, consent, sign-out, token hook and lookup (source: `tools` repo, folder `sso-ui`) |
| [iam-reconciler.yaml](iam-reconciler.yaml) | Makes and checks roles inside Airflow for `sso-ui` (source: `tools` repo, folder `iam-reconciler`) |
| [clients.yaml](clients.yaml) | The OAuth clients, and the grants that let other namespaces read their Secrets |
| [automation.yaml](automation.yaml) | Flux image automation: deploys the newest `sso-ui` and `iam-reconciler` images |
| [routes.yaml](routes.yaml) | Public routes, rate limits per visitor address, 404 answers for flows nothing uses yet |
| [networkpolicy.yaml](networkpolicy.yaml) | Default deny; the admin APIs are reachable only from `sso-ui`, hydra-maester, Kratos and Hydra; Keto and `iam-reconciler` only from `sso-ui` |

Guides:

- [Connect an app](../../../runbooks/sso-connect-an-app.md)
- [People and roles](../../../runbooks/sso-users-and-roles.md), with [scripts/17-sso-users.sh](../../../scripts/17-sso-users.sh)
- [Narrow views of metrics and logs](../../../runbooks/sso-vmauth-rules.md)
- [Secrets](../../../runbooks/sso-secrets.md), created by [scripts/16-ory-secrets.sh](../../../scripts/16-ory-secrets.sh)
- [Rollback, rebuild, housekeeping](../../../runbooks/sso-operations.md)

Good to know:

- Kratos' registration is off. Accounts come from the user script or from an invite link made on `https://auth.sanskararora.in/invites`; people can change their own username and email. The admin APIs have no route on any Gateway.
- The databases `kratos`, `hydra`, `keto` and `sso_ui` are defined in [../postgres/cluster.yaml](../postgres/cluster.yaml). `sso_ui` holds the change log and the custom roles; [scripts/22-sso-change-log.sh](../../../scripts/22-sso-change-log.sh) makes its tables.
- `iam-reconciler` uses a local Airflow Admin account, made by [scripts/23-airflow-reconciler-account.sh](../../../scripts/23-airflow-reconciler-account.sh).
- [scripts/18-sso-test-login.sh](../../../scripts/18-sso-test-login.sh) checks a complete sign-in with a temporary app.
- Flux commits new `sso-ui` and `iam-reconciler` image tags to this folder (`ory: deploy <image>`, by fluxcdbot), so pull before pushing your own changes.
- Three logs are cut down because they would hold credentials: the login UI's pod log prints session cookies and is not collected (`kubectl -n ory logs deploy/login-ui` shows it), and the public Envoy's access log records paths without their query strings ([envoy-gateway-public.yaml](../../../infrastructure/configs/envoy-gateway-public.yaml)). From Kratos' log, Fluent Bit drops `received_cookies` and `expected_token` before storage; `kubectl -n ory logs deploy/kratos` can still show whole session cookies, so do not paste that output anywhere.
