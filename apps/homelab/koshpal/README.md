# koshpal

[koshpal](https://github.com/snskArora/koshpal), our own git forge, on `koshpal.sanskararora.in` through the public Gateway. It signs people in through the [SSO](../ory/README.md) itself; the groups `koshpal` and `admins` may use it, and `admins` are its site admins.

| File | What |
|---|---|
| [source.yaml](source.yaml), [helmrelease.yaml](helmrelease.yaml) | The chart, from koshpal's repo, and our values |
| [automation.yaml](automation.yaml) | Flux image automation: deploys the newest image and commits its tag here, so pull before pushing |
| [httproute.yaml](httproute.yaml) | Public route and per-visitor rate limit |
| [networkpolicy.yaml](networkpolicy.yaml) | Only the public Envoy pods may connect |

- Database `koshpal`: [../postgres/cluster.yaml](../postgres/cluster.yaml).
- OAuth client: [../ory/clients.yaml](../ory/clients.yaml).
- Repositories: volume `koshpal-data` on msi's disk. No backup yet.

## First deployment

On the workstation, in this order. The scripts create the Secrets that the pods wait for, so they come before the push.

```
scripts/07-postgres-secrets.sh
scripts/16-ory-secrets.sh
scripts/20-koshpal-secrets.sh
git push
scripts/14-cloudflare.sh preview
scripts/14-cloudflare.sh up
```

Then give people access: `scripts/17-sso-users.sh groups <user> --add koshpal` (not needed for `admins`).

## Checks

```
flux get helmreleases -n koshpal
kubectl -n koshpal get pods
kubectl -n koshpal logs deploy/koshpal
curl -i https://koshpal.sanskararora.in/readyz
```

After an SSO account was deleted and created again (`runbooks/sso-users-and-roles.md`, section 11), koshpal refuses it until it is linked. `scripts/17-sso-users.sh show <user>` prints the new account id:

```
kubectl -n koshpal exec deploy/koshpal -- koshpal admin relink-user <user> <new account id>
```
