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

1. `scripts/07-postgres-secrets.sh`: the `kratos` and `hydra` database roles.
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
   The `sso-ui` image must be pullable: its GHCR package (`tools/sso-ui`) has to be public.
7. `scripts/14-cloudflare.sh preview`. If it shows missing tunnel routes or DNS records, `scripts/14-cloudflare.sh up`.
8. Without the old Postgres data nobody exists any more. Create yourself first, sign in, enrol TOTP, then add the others (`sso-users-and-roles.md`). Everyone gets a new account id and enrols TOTP again:
   ```
   scripts/17-sso-users.sh add <username> --email <email> --groups admins --name "<name>" --github-id <id>
   ```
9. `scripts/18-sso-test-login.sh` shows a complete sign-in.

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

1. Check that the databases exist again: `kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -Atc "select datname from pg_database"`. If `kratos` or `hydra` is missing, delete its object so that Flux creates it anew: `kubectl -n databases delete database pg-kratos` (or `pg-hydra`), then `flux reconcile kustomization apps`.
2. Create the tables: they are made by a job that runs only on a Helm upgrade, so force one.
   ```
   flux reconcile helmrelease kratos -n ory --force
   flux reconcile helmrelease hydra -n ory --force
   ```
3. Restart both, because they read the identity of their database only once, at start:
   ```
   kubectl -n ory rollout restart deploy/kratos deploy/hydra
   kubectl -n ory rollout status deploy/kratos
   kubectl -n ory rollout status deploy/hydra
   ```
4. Register the OAuth clients again: `kubectl -n ory rollout restart deploy/hydra-hydra-maester`, then check its log for errors.
5. Create the people (step 8 above), then run `scripts/18-sso-test-login.sh`.

## After losing `passwords.json`

If the cluster still runs, its Secrets hold everything the SSO needs. Do not run script 16 without the option first: it would make new client secrets that Hydra does not know. Not run yet.

```
scripts/07-postgres-secrets.sh
scripts/16-ory-secrets.sh --recover
```

Both print what they copied. Other tools have their own sections in that file and are not covered here. If the cluster is gone as well, there is nothing to copy from: follow "After a cluster rebuild"; keep a copy of `passwords.json` somewhere safe outside this machine.

## A failed upgrade of Kratos or Hydra

After one failed Helm upgrade (Postgres down for more than 10 minutes, registry unreachable), Flux does not try again and the old configuration keeps running. After every push that touches `kratos.yaml` or `hydra.yaml`:

```
flux get helmreleases -n ory
```

If one is not `Ready`, fix the cause, then:

```
flux reconcile helmrelease <name> -n ory --force
```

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
