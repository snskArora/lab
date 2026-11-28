# GoatCounter

Privacy-friendly analytics for sanskararora.in. Stateless pod in namespace `goatcounter`; all data in the `goatcounter` database (schema `goatcounter`) on the CNPG cluster `pg`. Full documentation is in the `my_site` repo (`wiki.md`).

- Dashboard (LAN only): https://stats.lab.sanskararora.in
- Public, through the tunnel: only `/count` and `/count.js` on `stats.sanskararora.in`, with the origin Host header set to `stats.lab.sanskararora.in` so GoatCounter finds the site.

## Not wired in yet

This folder is not listed in [../kustomization.yaml](../kustomization.yaml). Before listing it:

1. Add the role to [../postgres/cluster.yaml](../postgres/cluster.yaml) under `managed.roles`:

   ```yaml
   - name: goatcounter
     ensure: present
     login: true
     passwordSecret:
       name: pg-goatcounter
   ```

2. Add `goatcounter:pg-goatcounter` to the user list in `scripts/07-postgres-secrets.sh` and run it, then run `scripts/13-site-secrets.sh`.
3. After the first deploy, create the site and your login once:

   ```sh
   kubectl -n goatcounter exec -it deploy/goatcounter -- sh -c 'goatcounter db create site -db "$GOATCOUNTER_DB" -vhost stats.lab.sanskararora.in -user.email you@example.com'
   ```
