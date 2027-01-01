# SSO secrets: what each one protects and how to replace it

The secrets of the SSO are recorded in `passwords.json` (section `.ory`, plus the four database passwords in `.postgres`) and applied to the cluster by `scripts/16-ory-secrets.sh` and `scripts/07-postgres-secrets.sh`; two more that the scripts do not manage are listed at the end. Pods read their Secrets when they start. All commands run on the workstation (sunny), in `~/github/lab`.

None of the replacements below has been run on this cluster yet. The steps follow from how the scripts, Kratos, Hydra and hydra-maester work (checked in their source on 2026-12-28); do the first one of each kind at a quiet time.

## Removing a value so that the script makes a new one

`scripts/16-ory-secrets.sh` reuses a value that is in the file and generates one that is missing. To replace a value, delete it from the file (the first line of each procedure below does that without printing it), then run the script. The two secrets marked **Do not edit** are the exception: when one of them is missing from the file, the script copies it back from the cluster.

## The secrets

| Secret | Path in `passwords.json` | Protects | What replacing it does |
|---|---|---|---|
| Token hook key | `.ory.sso_ui.token_hook_key` | The call from Hydra to `sso-ui` that re-checks every token | Nothing visible, if both pods are restarted together |
| koshpal's lookup key | `.ory.sso_ui.lookup_koshpal_key` | The `sso-ui` lookup that tells koshpal about a person. A copy is Secret `sso-lookup` in namespace `koshpal` | koshpal cannot check people until both sides run with the new key |
| Reconciler key | `.ory.iam_reconciler.key` | The calls from `sso-ui` to `iam-reconciler`, which can make Airflow roles | Roles cannot be changed until both pods run with the new key; sign-ins go on |
| Airflow password of `iam-reconciler` | `.ory.iam_reconciler.airflow_password` | A local Airflow Admin account, usable on the LAN name | Roles cannot be changed until script 23 has run and the pod is restarted |
| OAuth client secret | `.ory.clients.<client id>.client_secret` | One app's login against Hydra | People sign in again on that app |
| GitHub client secret | `.ory.github.client_secret` | "Sign in with GitHub", reading a person's verified email addresses (`user:email`) | Nothing visible |
| Database passwords | `.postgres.users.kratos`, `.postgres.users.hydra`, `.postgres.users.keto`, `.postgres.users.sso_ui` | The four databases | A short interruption while the pods restart |
| Kratos cookie and default secrets, Hydra cookie secret, login UI secrets | `.ory.kratos.secrets.cookie`, `.default`, `.ory.hydra.secrets.cookie`, `.ory.login_ui.*` | Session cookies and half-finished login flows | Everyone signs in again on `auth.`; apps already open keep working until their session ends |
| Kratos cipher secret | `.ory.kratos.secrets.cipher` | GitHub tokens of linked accounts stored in the Kratos database | **Do not edit.** Stored values become unreadable |
| Hydra system secret | `.ory.hydra.secrets.system` | Hydra's signing keys and other data stored in its database | **Do not edit.** Hydra can no longer read its keys |

TOTP secrets are not protected by any of these: Kratos stores them in plain form in its database. Database access is what protects them. The same goes for a new password typed on the settings page more than 15 minutes after signing in: Kratos keeps it in plain form until the person has signed in again, or for up to about 7.5 hours if they do not.

## Procedures

### Token hook key

```
( umask 077; jq 'del(.ory.sso_ui.token_hook_key)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
kubectl -n ory rollout restart deploy/hydra deploy/sso-ui
kubectl -n ory rollout status deploy/hydra
kubectl -n ory rollout status deploy/sso-ui
```

Until both pods run with the new key, token requests are refused (the safe direction). Check with `scripts/18-sso-test-login.sh`.

### koshpal's lookup key

```
( umask 077; jq 'del(.ory.sso_ui.lookup_koshpal_key)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
kubectl -n ory rollout restart deploy/sso-ui
kubectl -n koshpal rollout restart deploy
```

### Reconciler key, and its Airflow password

To replace only one of them, leave the other out of the `del(...)`.

```
( umask 077; jq 'del(.ory.iam_reconciler.key, .ory.iam_reconciler.airflow_password)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
scripts/23-airflow-reconciler-account.sh
kubectl -n ory rollout restart deploy/iam-reconciler deploy/sso-ui
kubectl -n ory rollout status deploy/iam-reconciler
kubectl -n ory rollout status deploy/sso-ui
```

Then press **Check now** on the Roles page.

### OAuth client secret

hydra-maester registers a client once and does not notice a changed Secret, so the client has to be registered again.

```
( umask 077; jq 'del(.ory.clients["vmui-metrics"].client_secret)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
kubectl -n ory delete oauth2client vmui-metrics
flux reconcile kustomization apps
kubectl -n ory get oauth2client
```

Deleting the object removes the client and its tokens from Hydra; Flux puts the object back and hydra-maester registers it with the new secret. Between the two, logins to that app fail. Afterwards open the app once and sign in.

For Grafana (`grafana` instead of `vmui-metrics`) also run `kubectl -n monitoring rollout restart deploy/grafana`: it reads its copy of the secret, `grafana-oidc`, only at start.

For Airflow (`airflow`) the same with `kubectl -n airflow rollout restart deploy/airflow-api-server`; its copy is `airflow-oidc`.

### GitHub OAuth App (new or replaced)

On GitHub: Settings -> Developer settings -> OAuth Apps -> New OAuth App. Homepage `https://auth.sanskararora.in`; redirect URI, exactly and without a wildcard: `https://auth.sanskararora.in/self-service/methods/oidc/callback/github`; device flow off. Generate a client secret, then:

```
( umask 077; jq 'del(.ory.github.client_id, .ory.github.client_secret)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
kubectl -n ory rollout restart deploy/kratos
```

The script asks for both values. People stay linked, because the link is their GitHub account number.

### GitHub client secret

On the GitHub OAuth app page, generate a new client secret. Then:

```
( umask 077; jq 'del(.ory.github.client_secret)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
kubectl -n ory rollout restart deploy/kratos
```

The script asks for the new secret (input hidden). Delete the old secret on GitHub once a GitHub sign-in has worked.

### Database password of `kratos`, `hydra`, `keto` or `sso_ui`

`scripts/07-postgres-secrets.sh` takes the password from the file, so the new value is written into the file first (letters and digits only; the command does not print it). For the others, write `.postgres.users.hydra`, `.postgres.users.keto` or `.postgres.users.sso_ui` instead:

```
( umask 077; jq --rawfile p <(openssl rand -hex 24 | tr -d '\n') '.postgres.users.kratos = $p' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/07-postgres-secrets.sh
scripts/16-ory-secrets.sh
kubectl -n ory rollout restart deploy/kratos deploy/hydra deploy/keto deploy/sso-ui
```

Script 07 changes the password in Postgres; script 16 rebuilds the connection strings that contain it. Pods keep their open connections until the restart, but cannot open new ones, so run the four lines without a pause. The hourly housekeeping jobs read the new value at their next run.

### Cookie secrets (everyone signs in again on `auth.`)

```
( umask 077; jq 'del(.ory.kratos.secrets.cookie, .ory.kratos.secrets.default, .ory.hydra.secrets.cookie, .ory.login_ui)' passwords.json > passwords.json.tmp && mv passwords.json.tmp passwords.json )
scripts/16-ory-secrets.sh
kubectl -n ory rollout restart deploy/kratos deploy/hydra deploy/login-ui
kubectl -n ory rollout status deploy/kratos
kubectl -n ory rollout status deploy/hydra
scripts/17-sso-users.sh signout --all
```

The last line is what ends the sessions behind apps that are already open.

To sign everyone out without touching any secret, use `scripts/17-sso-users.sh signout --all` instead.

### Kratos cipher secret, Hydra system secret, signing keys

No procedure is written for these. Both secrets encrypt data inside their database, so a new value without the old one makes that data unreadable; Hydra's signing keys live in its database under the system secret and are never replaced on a schedule. If one of them leaks, work the procedure out first (it involves rebuilding that service's data and signing everyone out) and write it here.

## Not managed by the scripts

- The certificate for `*.sanskararora.in` renews itself through cert-manager. Check: `kubectl -n envoy-gateway-system get certificate public-wildcard`.
- The key Envoy uses to protect its login cookies on `metrics.` and `logs.` (Secret `envoy-oidc-hmac` in `envoy-gateway-system`) was created by Envoy Gateway at install and is never replaced by it. Replacing it signs everyone out of those two apps; no procedure is written yet.
