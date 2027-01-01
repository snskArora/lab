# SSO operations: rollback, rebuild, housekeeping

All commands run on the workstation (sunny), in `~/github/lab`. The rollback and rebuild steps have not been run yet; they follow from how the pieces are built.

## Rolling back a bad `sso-ui` image

Flux always deploys the newest image tag, so reverting its commit alone is undone within 5 minutes.

1. `flux suspend image update ory`
2. `git pull`, after committing or stashing your own changes: the deploy you want to undo is a commit by fluxcdbot that your checkout may not have yet.
3. In `apps/homelab/ory/sso-ui.yaml` put the previous `tag@digest` back on the `image:` line (it is in `git log -p apps/homelab/ory/sso-ui.yaml`), keep the `$imagepolicy` comment. The registry keeps only the newest 5 images: if the one you need is gone, revert the code in the `tools` repo instead and let CI build a new one. Then commit, push, then `flux reconcile kustomization apps --with-source`.
4. Fix the code in the `tools` repo and push. CI builds a newer tag.
5. `flux resume image update ory`: the newer tag is deployed.

While the automation is suspended no new image is deployed, also not a good one.

## After a cluster rebuild

The SSO needs these Secrets before Flux applies the repo, in this order:

1. `scripts/07-postgres-secrets.sh`: the `kratos`, `hydra`, `keto` and `sso_ui` database roles.
2. `scripts/08-cloudflare-dns-token.sh`: cert-manager needs it for the `*.sanskararora.in` certificate of the public Gateway.
3. `scripts/13-site-secrets.sh`: the git write key that Flux image automation uses, also for `sso-ui`.
4. `scripts/14-cloudflare.sh tunnel-secret`: the tunnel's run token for cloudflared.
5. `scripts/16-ory-secrets.sh`: asks for the GitHub OAuth App's client id and secret only if they are not in `passwords.json` (setting up the app: `sso-secrets.md`).

Then:

6. Let Flux apply the repo. The first line waits for you to paste a GitHub token that may administer the `lab` repo. Without `--components-extra` the image controllers are missing and nothing in `apps` applies; `--private=false` because the repo is public.
   ```
   read -rs GITHUB_TOKEN && export GITHUB_TOKEN
   flux bootstrap github --owner=snskarora --repository=lab --branch=main --path=clusters/homelab --personal --private=false --components-extra=image-reflector-controller,image-automation-controller
   unset GITHUB_TOKEN
   git pull
   ```
   The `sso-ui` and `iam-reconciler` images must be pullable: their GHCR packages (`tools/sso-ui`, `tools/iam-reconciler`) have to be public.
7. `scripts/14-cloudflare.sh preview`. If it shows missing tunnel routes or DNS records, `scripts/14-cloudflare.sh up`.
8. `scripts/22-sso-change-log.sh`, once `pg-1` runs: makes the tables of the change log and of the custom roles. Until then `sso-ui` cannot fill the bundles `admins` and `viewer`; it tries again every 10 seconds. Once Airflow runs, `scripts/23-airflow-reconciler-account.sh`: makes the Airflow account of `iam-reconciler`. Until then every Airflow role is `pending`.
9. Without the old Postgres data nobody exists any more. Create yourself first, sign in, enrol TOTP, then add the others (`sso-users-and-roles.md`). Everyone gets a new account id and enrols TOTP again:
   ```
   scripts/17-sso-users.sh add <username> --email <email> --roles admins --groups admins --name "<name>" --github-id <id>
   ```
10. `scripts/18-sso-test-login.sh` shows a complete sign-in.
11. On msi: `scripts/19-kubelet-authorization.sh --apply`. A fresh MicroK8s lets anyone with a cluster login use the kubelet, which includes running commands in the Postgres pod.

## After losing only the Postgres data

There are no backups, so people cannot be brought back. Not run yet.

**First, only if the volume of `pg-1` itself is gone or beyond repair.** CloudNativePG does not start a new, empty database by itself. The next command throws away everything in Postgres, also Grafana's and Airflow's databases and the old copy `pg-2`. Copy anything worth saving out of `/var/lib/local-path` on msi first: the old directories stay there only until the local-path reaper removes them, after about 3 days.

```
kubectl -n databases delete cluster pg
kubectl -n databases get pods,pvc
flux reconcile kustomization apps
kubectl -n databases get pods --watch
```

Go on past the second command when it shows no `pg-` pods or volumes, and past the last one when `pg-1` is `1/1 Running` (the Cluster object itself never becomes ready with one node). The passwords come from the Secrets that still exist. Airflow needs its database back as well: step 1 below, with `pg-airflow`.

**Then, with new and empty databases:**

1. Check that the databases exist again: `kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -Atc "select datname from pg_database"`. If `kratos`, `hydra`, `keto` or `sso_ui` is missing, delete its object so that Flux creates it anew: `kubectl -n databases delete database pg-kratos` (or `pg-hydra`, `pg-keto`, `pg-sso-ui`), then `flux reconcile kustomization apps`. Then run `scripts/22-sso-change-log.sh`: it makes the tables of the change log and of the custom roles. The old entries and the custom roles are gone with the data. Once Airflow runs on its new database, run `scripts/23-airflow-reconciler-account.sh`.
2. Create the tables: they are made by a job that runs only on a Helm upgrade, so force one.
   ```
   flux reconcile helmrelease kratos -n ory --force
   flux reconcile helmrelease hydra -n ory --force
   flux reconcile helmrelease keto -n ory --force
   ```
3. Restart them, because they read the identity of their database only once, at start. `sso-ui` fills the bundles `admins` and `viewer` again when it starts; give everybody else their roles one by one:
   ```
   kubectl -n ory rollout restart deploy/kratos deploy/hydra deploy/keto deploy/sso-ui
   kubectl -n ory rollout status deploy/kratos
   kubectl -n ory rollout status deploy/hydra
   kubectl -n ory rollout status deploy/keto
   ```
4. Register the OAuth clients again: `kubectl -n ory rollout restart deploy/hydra-hydra-maester`, then check its log for errors.
5. Create the people (step 9 above), then run `scripts/18-sso-test-login.sh`.

## Custom roles and iam-reconciler

`iam-reconciler` (namespace `ory`, no route) is the only program that makes roles in Airflow. It signs in there as the local account `iam-reconciler`, an Airflow Admin that `scripts/23-airflow-reconciler-account.sh` makes. Only `sso-ui` can reach it.

| Seen | Check |
|---|---|
| The page says Airflow does not answer | `kubectl -n ory logs deploy/iam-reconciler`. A refused password: `scripts/23-airflow-reconciler-account.sh` sets it again. Otherwise `kubectl -n airflow get pods` |
| Nobody gets into Airflow with the SSO | `kubectl -n ory logs deploy/sso-ui` names the pending roles. The LAN name still works |
| Airflow lost its database | Script 23, then **Check now** on the Roles page, then **Put back** on each custom role |

**Going back to the version before custom roles.** An older `sso-ui` does not start with today's role files, and Airflow's sign-in accepts both forms. So first take `check` and `adds_up` out of `apps/homelab/airflow/sso-roles.jsonc` and `apps/homelab/monitoring/grafana/sso-roles.jsonc`, and the two `RECONCILER_` variables out of `apps/homelab/ory/sso-ui.yaml`; push and let Flux apply. People then get only their highest Airflow role from git, and custom roles give nothing. After that the older image can be set as usual. The definitions stay in Postgres.

## The change log

Table `change_log` in the database `sso_ui`, shown at `https://auth.sanskararora.in/log`. It is kept forever and holds usernames and account ids, never email addresses. `sso-ui` can add and read entries, nothing else: `scripts/22-sso-change-log.sh` sets that up and checks it each time it runs. Whoever has cluster access can still change the table as `postgres`.

If Postgres does not answer, giving access on the pages is refused. Taking it away works, and the entry goes to the pod's own log as `change is NOT in the change log`: `kubectl -n ory logs deploy/sso-ui`. The user script makes its change and prints a warning.

To read it without the page:

```
kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -d sso_ui -c "select at, written_by, actor, action, person, detail from change_log order by id desc limit 50"
```

## After losing `passwords.json`

If the cluster still runs, its Secrets hold everything the SSO needs. Do not run script 16 without the option first: it would make new client secrets that Hydra does not know. Not run yet.

```
scripts/07-postgres-secrets.sh
scripts/16-ory-secrets.sh --recover
```

Both print what they copied. Other tools have their own sections in that file and are not covered here. If the cluster is gone as well, there is nothing to copy from: follow "After a cluster rebuild"; keep a copy of `passwords.json` somewhere safe outside this machine.

## A failed upgrade of Kratos, Hydra or Keto

After a failed Helm upgrade (Postgres down for more than 10 minutes, registry unreachable) Flux tries again every 5 minutes until it works; it never goes back to an older version by itself, because the database may already have been changed for the new one. A mistake in the configuration keeps failing until it is corrected in git. After every push that touches `kratos.yaml`, `hydra.yaml` or `keto.yaml`:

```
flux get helmreleases -n ory
```

If one is not `Ready`, fix the cause. To not wait for the next try:

```
flux reconcile helmrelease <name> -n ory --force
```

## The kubelet's permission check

`scripts/19-kubelet-authorization.sh`, run on msi, makes the kubelet ask the API server what a caller may do. Without an argument it only checks. If `kubectl logs` or the metrics stop working later because of it: `scripts/19-kubelet-authorization.sh --rollback` on msi puts the old settings back. The dell node needs the same setting before it joins again; the script does not cover it.

## Who may connect to the SSO databases

`pg_hba` in `apps/homelab/postgres/cluster.yaml`: only the role `kratos` into the database `kratos`, only `hydra` into `hydra`, only `keto` into `keto`, only `sso_ui` into `sso_ui`, only from pods and only with TLS. `psql` from the LAN is refused for these four, also as `postgres`; use `kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -d kratos`. The other databases are unchanged.

## HTTPS only

Cloudflare sends every `http://` address of the public names to `https://` and tells browsers to remember that for 6 months (HSTS), per name and not for all subdomains. Set in `infrastructure/iac/cloudflare` (`hstsMaxAge`). To undo it, set `hstsMaxAge: 0` and run `scripts/14-cloudflare.sh up`: a browser forgets it at its next visit. Removing the setting from the file changes nothing.

## Log lines that look like errors but are not

Hydra logs `An error occurred` / `the OAuth 2.0 Authorization request must be aborted` at level `error` each time it sends a browser to the sign-in page. It only means "stop here, the redirect is the answer"; the next line for the same request is `completed handling request` with status 302.

## Housekeeping of the databases

Two hourly jobs in namespace `ory` remove what has expired: `kratos-cleanup` (login, settings and recovery flows, and sessions, 6 hours after they expire) and `hydra-janitor` (expired access and refresh tokens). Did they run:

```
kubectl -n ory get cronjob
kubectl -n ory get jobs
```

Hydra keeps a few small rows for every completed sign-in for good; it has no command to remove them. Size of that database:

```
kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -Atc "select pg_size_pretty(pg_database_size('hydra'))"
```

Kratos has no command for one table either: `selfservice_errors`, one row per error page shown. A visitor can add rows by provoking errors, within the rate limit. On 2026-12-29 it was 48 kB. Its size, and the way to empty it of rows older than a week (the rows are only the text of error pages):

```
kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -d kratos -Atc "select pg_size_pretty(pg_total_relation_size('selfservice_errors'))"
kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -d kratos -c "delete from selfservice_errors where created_at < now() - interval '7 days'"
```
