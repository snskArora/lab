# SSO users, groups and roles

Status on 2026-12-27: **draft written from the design, before anything is deployed.** The user script does not exist yet (build step 2); its name and subcommands below are the plan and are corrected here when it lands. Background: `../../sso-architecture.md`.

This repo is public: never write a real email address, username list or GitHub id into this file or any tracked file.

## 1. The model in one page

- A **person** is one identity in Kratos. Nobody can create their own; you create every one.
- A person logs in with **GitHub** or **username + password**, then always a **TOTP** code.
- A person has a list of **groups**. Groups are stored in a field only the admin API can write, and are copied into every token as the `groups` claim.
- A **group** is only a name. What it means is defined where it is checked:

| Where | What a group decides there | Defined in |
|---|---|---|
| Consent gate (`sso-ui`) | Which apps the person may log into at all | `sso-ui` config: client -> groups |
| Envoy | Which routes, paths and methods | the app's `SecurityPolicy` |
| vmauth | Which metrics and log streams | vmauth config: one block per group with forced filters |
| Grafana | Org and role | `org_mapping` and role mapping in the Grafana values |
| Airflow | Role, and through it which DAGs | `AUTH_ROLES_MAPPING`, custom roles, `access_control` on DAGs |

Starting groups:

| Group | Meaning at the start |
|---|---|
| `admins` | Everything, admin role in every app |
| `grafana` | May log into Grafana |
| `airflow` | May log into Airflow |
| `metrics` | May open the metrics UI |
| `logs` | May open the logs UI |

Keep group names opaque and few (about 20 at most): the list travels in a browser cookie.

## 2. Tooling

Planned: `scripts/17-sso-users.sh`, run on the workstation. It talks to the Kratos and Hydra admin APIs through a short-lived `kubectl port-forward`, because those APIs have no route on any Gateway. It never prints a secret and never takes one on the command line.

| Subcommand (planned) | Does |
|---|---|
| `add` | Create an identity: username, email, name, groups, and optionally a GitHub link |
| `list` / `show <user>` | Identities, their groups, state, whether TOTP is enrolled |
| `groups <user> --add g --remove g` | Change groups |
| `link-github <user>` | Add or replace the GitHub link |
| `reset-totp <user>` | Delete a lost TOTP so the person can enrol again |
| `reset-password <user>` | Start a new password hand-over |
| `disable <user>` / `enable <user>` | Off switch, including session and token revocation |
| `delete <user>` | Remove the identity |

## 3. Onboarding a person

1. **Collect** (over a channel you trust): the username they want, their email, and if they want GitHub sign-in, their GitHub username.
2. **Look up the numeric GitHub id** (workstation). The link is made on this number, not on the username, because usernames can be renamed and re-registered by someone else:
   ```
   curl -s https://api.github.com/users/<github-username> | jq .id
   ```
   Confirm with the person that the profile is theirs.
3. **Create the identity** with its groups (workstation): `scripts/17-sso-users.sh add`.
4. **Hand over the first credential.**
   - GitHub sign-in: nothing to hand over. They click "Sign in with GitHub".
   - Password: how the first password reaches them is an open choice (see the questions of 2026-12-27); this step is written when it is decided.
5. **They enrol TOTP.** On first login they land on the settings page and scan the QR code with an authenticator app. Until they have, the consent gate refuses every app. TOTP cannot be set up on their behalf.
6. **Check**: `show <user>` says TOTP is enrolled; they can open exactly the apps their groups allow.

With no SMTP yet there is no self-service recovery. When SMTP arrives with alerting, recovery by email can be revisited; note that email recovery is then a way around a lost password, so it must still end at the TOTP prompt.

## 4. Changing what someone can do

| Change | How | Takes effect |
|---|---|---|
| Add to / remove from a group | `groups <user> --add/--remove` | Gateway-wall apps (metrics, logs): within 5 minutes, at the next token refresh. Grafana and Airflow: at their next login to the app |
| Change what a group means in one tool | Edit that tool's mapping in git (table in section 1), commit, let Flux apply | When the pod reloads |
| Give one person something nobody else has | Make a group for it. Do not write rules on a single user id; they are invisible later |  |

Removing someone from a group in Grafana or Airflow does not end a session that is already open there. For an immediate cut, also delete or disable the user inside that app.

## 5. Adding a group

1. Pick an opaque name.
2. Decide what it means, layer by layer, and edit only the layers it touches:
   - consent gate: which clients it may log into;
   - Envoy: which routes / paths (`SecurityPolicy` `authorization.rules`);
   - vmauth: which label or stream filters it is forced into;
   - Grafana: which org and role;
   - Airflow: which role (create the role in the init job if it is new) and which DAGs list that role.
3. Commit, let Flux apply.
4. Assign people: `groups <user> --add <group>`.
5. Test with a person who has only that group: what they should see works, and one thing they should not see is refused.
6. Log the group and its meaning in `decision.md`.

## 6. Fine-grained separation, tool by tool

| Tool | Finest boundary available in open source | How |
|---|---|---|
| VictoriaMetrics | Per label set | vmauth forces `extra_label` / `extra_filters` per group; a group cannot widen its own query |
| VictoriaLogs | Per stream / field filter | vmauth forces `extra_stream_filters` / `extra_filters` per group |
| Grafana | Org, then folder and dashboard | One org per audience with data sources that point at vmauth with that audience's filters. Per-data-source permissions and custom roles are Enterprise only |
| Airflow | Per DAG, per action | Custom FAB roles + `access_control` on each DAG |
| Any gateway-wall app | Path and method | Envoy `authorization` rules |
| Kubernetes, Postgres | Per service principal, short-lived | Workload IAM phase: Keto tuples + the act-as broker |

## 7. Lost things

| Lost | Do | Then the person |
|---|---|---|
| Phone / TOTP | Verify it is really them over another channel, then `reset-totp <user>` | logs in and is sent to enrol again |
| Password | `reset-password <user>` | follows the hand-over from onboarding step 4 |
| GitHub account access | They use their password instead; `link-github` again if the account changed | |
| Both factors of an admin | Another admin fixes it; if there is none, the script still works from the workstation, because it uses cluster access, not SSO | |

A reset request is the classic way in for an impostor. Never reset on the strength of a message alone.

## 8. Offboarding

1. `disable <user>`: marks the identity inactive, revokes their Kratos sessions and their Hydra consent and refresh tokens.
2. Gateway-wall apps stop within 5 minutes.
3. Delete or disable the user inside Grafana and Airflow for an immediate cut there.
4. Later, `delete <user>` if they are not coming back. Their `sub` is never reused.

## 9. Admin hygiene

- Keep at least two ways for yourself to log in (GitHub and password), each with TOTP.
- The break-glass admins in Grafana and Airflow are not SSO users. Their passwords live in `passwords.json`; they work only on the LAN.
- Cluster access (kubectl on the workstation) is above all of this: whoever has it can call the admin APIs. That is why the user script needs no SSO login, and why the workstation is part of the trust boundary.
- Review `list` now and then: people with no TOTP enrolled, people in `admins`, identities that never logged in.
