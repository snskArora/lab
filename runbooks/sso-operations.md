# SSO operations: rollback, rebuild, housekeeping

All commands run on the workstation (sunny), in `~/github/lab`. The rollback and rebuild steps have not been run yet; they follow from how the pieces are built.

## Rolling back a bad `sso-ui` image

Flux always deploys the newest image tag, so reverting its commit alone is undone within 5 minutes.

1. `flux suspend image update ory`
2. In `apps/homelab/ory/sso-ui.yaml` put the previous `tag@digest` back on the `image:` line (it is in `git log -p apps/homelab/ory/sso-ui.yaml`), keep the `$imagepolicy` comment, commit, push, then `flux reconcile kustomization apps --with-source`.
3. Fix the code in the `tools` repo and push. CI builds a newer tag.
4. `flux resume image update ory`: the newer tag is deployed.

While the automation is suspended no new image is deployed, also not a good one.

## After a cluster rebuild

The SSO needs these Secrets before Flux applies the repo, in this order:

1. `scripts/07-postgres-secrets.sh`: the `kratos` and `hydra` database roles.
2. `scripts/08-cloudflare-dns-token.sh`: cert-manager needs it for the `*.sanskararora.in` certificate of the public Gateway.
3. `scripts/13-site-secrets.sh`: the git write key that Flux image automation uses, also for `sso-ui`.
4. `scripts/14-cloudflare.sh tunnel-secret`: the tunnel's run token for cloudflared.
5. `scripts/16-ory-secrets.sh`: asks for the GitHub OAuth App's client id and secret only if they are not in `passwords.json`.

Then:

6. Let Flux apply the repo. The `sso-ui` image must be pullable: its GHCR package (`tools/sso-ui`) has to be public.
7. `scripts/14-cloudflare.sh preview`. If it shows missing tunnel routes or DNS records, `scripts/14-cloudflare.sh up`.
8. Without the old Postgres data nobody exists any more. Create yourself first, sign in, enrol TOTP, then add the others (`sso-users-and-roles.md`). Everyone gets a new account id and enrols TOTP again:
   ```
   scripts/17-sso-users.sh add <username> --email <email> --groups admins --name "<name>" --github-id <id>
   ```
9. `scripts/18-sso-test-login.sh` shows a complete sign-in.

## Housekeeping of the databases

Two hourly jobs in namespace `ory` remove what has expired: `kratos-cleanup` (login, settings and recovery flows, and sessions, 6 hours after they expire) and `hydra-janitor` (expired tokens, abandoned requests). Did they run:

```
kubectl -n ory get cronjob
kubectl -n ory get jobs
```

One table is not covered, because Kratos has no command for it: `selfservice_errors`, one row per error page shown. A visitor can add rows by provoking errors, within the rate limit. On 2026-12-29 it was 48 kB. Its size, and the way to empty it of rows older than a week (the rows are only the text of error pages):

```
kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -d kratos -Atc "select pg_size_pretty(pg_total_relation_size('selfservice_errors'))"
kubectl -n databases exec pg-1 -c postgres -- psql -U postgres -d kratos -c "delete from selfservice_errors where created_at < now() - interval '7 days'"
```
