# Airflow

Apache Airflow 3.2.2 (official chart 1.22.0) in namespace `airflow`, deployed by Flux from this folder.

| Piece | Setup |
|---|---|
| UI | https://airflow.sanskararora.in from anywhere, with the SSO and an `airflow.` role. https://airflow.lab.sanskararora.in on the LAN, for when the internet or the SSO is down: user `admin`, password in `passwords.json` under `airflow` |
| Executor | LocalExecutor: tasks run inside the scheduler pod. Pods: api-server, scheduler, dag-processor, statsd, all on msi |
| Database | CNPG cluster `pg`, database `airflow`, role `airflow`; tables live in schema `airflow` (the role's default search path), over TLS |
| DAGs | git-sync pulls https://github.com/snskArora/airflow_homeserver_dags (branch `main`, folder `dags/`) every 60 s |
| Task logs | Airflow UI for 2 hours (pod-local disk, capped at 256Mi, gone if the scheduler restarts); VictoriaLogs for 14 days |
| Metrics | statsd exporter, scraped by VictoriaMetrics; Grafana board Homelab / Airflow |

## Adding or changing a DAG

Push to `main` of the DAG repo. git-sync picks it up within a minute and the dag-processor parses it; import errors show at the top of the DAG list in the UI. The image is the stock `apache/airflow`, so only the standard providers are available; a DAG that needs extra Python packages needs a custom image first.

## Task logs in VictoriaLogs

Every task log line is also written to the scheduler's stdout, so it lands in VictoriaLogs with the other pod logs. Airflow logs one JSON object per line (`[logging] json_logs`), so `level`, `logger`, `dag_id`, `task_id`, `run_id` and `try_number` are fields. In Grafana -> Explore -> VictoriaLogs, or https://logs.lab.sanskararora.in:

```
kubernetes.namespace_name:airflow dag_id:test_health_check
kubernetes.namespace_name:airflow level:in(warning,error,critical)
```

`kubectl logs` shows the raw JSON lines.

## Sign-in

`apiServer.apiServerConfig` in [helmrelease.yaml](helmrelease.yaml) is Airflow's `webserver_config.py`. It replaces the login page, the sign-out and how an SSO person becomes an Airflow account. It also changes how roles named `airflow.` are saved over the API: Airflow's own version only adds permissions and never removes any.

- **Public name:** the login page goes straight to the SSO, also when a session is still open. Session and UI token last 15 minutes, then the browser passes through the SSO again without a question, as long as the SSO session lives. A removed person or a changed role therefore takes effect within 15 minutes. The page may reload at that moment and lose a half-filled form.
- **LAN name:** the password form, for local accounts only. It has the same 15 minute token, renewed by itself.
- **Accounts** are keyed on the SSO id, which is what Airflow shows as the username; the first name holds the readable one. An existing account with the same email blocks the sign-in ("Sign-in failed") until it is renamed or deleted.
- **Sign-out** on the public name signs out of the whole SSO.
- The Gateway refuses everything on the public name that takes a password or hands out further tokens ([httproute.yaml](httproute.yaml)). API tokens can be made on the LAN name only, with a local account.

After an Airflow upgrade: sign in on both names, sign out on the public one, and check that a person without an Airflow role is refused. Then open a custom role on `https://auth.sanskararora.in/roles`, take a permission away, and check that the role stays `ready`.

Roles come from [sso-roles.jsonc](sso-roles.jsonc), or are made on that page ([how](../../../runbooks/sso-users-and-roles.md)). Someone with several has the rights of all of them. Do not edit `airflow.` roles in Airflow itself. The local account `iam-reconciler` makes them; [scripts/23-airflow-reconciler-account.sh](../../../scripts/23-airflow-reconciler-account.sh) creates it.

## Secrets

[scripts/12-airflow-secrets.sh](../../../scripts/12-airflow-secrets.sh) creates the Secrets the chart reads: the database connection (from the `airflow` Postgres password), the fernet key that encrypts connections and variables in the database, the session and token signing keys, and the admin password. Values are generated once into `passwords.json` and reused on every run. Run it before the first deploy and again after a password change. The SSO client secret, `airflow-oidc`, comes from [scripts/16-ory-secrets.sh](../../../scripts/16-ory-secrets.sh).

- Never change `fernet_key` casually: connections and variables already stored would become unreadable.
- Airflow creates the admin user only once. To change the password, change it in the UI (Your Profile), put the new value in `passwords.json`, re-run the script.

## Known gaps

- The sign-in code depends on the FAB provider's internals: test it after every Airflow upgrade (see Sign-in).
- No triggerer, so deferrable operators and sensors will not run until it is enabled.
- Stock image only (no extra Python packages).
