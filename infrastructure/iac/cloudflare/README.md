# Cloudflare (Pulumi)

Python Pulumi program (uv) for the `sanskararora.in` zone: a few DNS records and the homelab tunnel `homelab`. Run by hand from sunny with [scripts/14-cloudflare.sh](../../../scripts/14-cloudflare.sh). Flux does not read this folder.

| Managed here | Left as is (by hand in the dashboard) |
|---|---|
| `*.lab.sanskararora.in` A 10.10.10.1 (DNS only, Envoy on the LAN) | apex and `www` records |
| `postgres.sanskararora.in` A 10.10.10.3 (DNS only) | `_domainconnect`, `_dmarc` |
| Tunnel `homelab`, remotely managed (protected: Pulumi refuses to delete it) | `_acme-challenge` TXT records (cert-manager creates and removes them) |
| The tunnel's routes (hostname, optional path -> in-cluster service) | Access applications, redirect rules, Workers |
| A proxied CNAME `<tunnel id>.cfargotunnel.com` for each route's hostname | |

## Files

| File | What it is |
|---|---|
| [Pulumi.lab.yaml](Pulumi.lab.yaml) | The data: zone, tunnel name, records and routes. Most changes are an edit here |
| [\_\_main\_\_.py](__main__.py) | Turns the data into resources, after checking it |
| [Pulumi.yaml](Pulumi.yaml) | Project `lab-cloudflare`, Python runtime with uv |
| [pyproject.toml](pyproject.toml), `uv.lock` | Pulumi and provider versions; uv.lock pins them exactly (commit it) |

## Changing a record or a route

1. Edit `Pulumi.lab.yaml`. Records use full lowercase names. A route looks like:

   ```yaml
   lab-cloudflare:tunnelHostnames:
     - hostname: grafana.sanskararora.in
       service: http://grafana.monitoring.svc.cluster.local:80
   ```

   Optional per route: `path` (regex) and `httpHostHeader` (Host header sent to the origin). Several routes may share a hostname with different paths; the hostname gets one CNAME.
2. `scripts/14-cloudflare.sh preview`, read the diff.
3. `scripts/14-cloudflare.sh up`. Pulumi shows the plan again and asks before changing anything.

Before anything reaches Cloudflare, the program refuses unknown keys (e.g. `proxy` for `proxied`), names outside the zone or with uppercase, a bad IP in an A or AAAA record, duplicate records, a CNAME next to another record on the same name, a route hostname that is also listed as a record, a service without a scheme, and an empty route list (which would delete every route).

Routes changed in the Cloudflare dashboard are overwritten on the next `up`. `preview` and `refresh` show the difference first.

## Running it

- **Install:** `install` runs `uv sync` (creates `.venv`, updates `uv.lock`); run it after changing `pyproject.toml`. The other commands refuse to run if the lock or `.venv` is out of date. The first `preview` also downloads the Cloudflare provider plugin.
- **Cap:** `install` and every Pulumi command run in a capped scope (5 GiB memory, no swap, 6 CPUs, lowest priority); over the cap the job is killed, not the desktop.
- **Token:** an account API token at `.pulumi.cloudflare.token`, with `.pulumi.cloudflare.account_id`, in `passwords.json`. Permissions: Zone / DNS / Edit and Zone / Zone / Read on sanskararora.in, Account / Cloudflare Tunnel / Edit.
- **Tunnel run token:** `tunnel-secret` fetches it from Cloudflare into `.cloudflare.tunnel` and the Secret `cloudflared/tunnel-token`. cloudflared pods pick it up when they restart.
- **State:** `~/.local/state/pulumi` on sunny, outside the repo. If it is lost, `import` adopts the records again; the tunnel would need importing by hand.
- **Passphrase:** `.pulumi.passphrase` in `passwords.json`, generated on first use, handed to Pulumi through a temp file.
- Needs `uv`, `pulumi`, `jq`, `curl`, `openssl`, `systemd-run` (and `kubectl` for `tunnel-secret`) on sunny.
- **Why Python, not Go:** the Go SDK of the Cloudflare provider is one package too large to compile within 5 GiB.

`cnameTunnelId` in `Pulumi.lab.yaml` points the CNAMEs at another tunnel while moving between tunnels. Unset, they point at `homelab`.

## Known gaps

- State only on sunny; moving runs to GitHub Actions (remote state) is in the backlog.
- No Cloudflare Access in front of the public hostnames; each app's own login is the only gate.
