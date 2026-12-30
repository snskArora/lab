# SSO users, groups and roles

Status on 2026-12-30: the SSO is live for `metrics.`, `logs.` and `grafana.`, Airflow's connection is written, and the user script is in use. All commands run on the workstation (sunny), in `~/github/lab`. Background: `../../sso-architecture.md`.

This repo is public: never write a real email address, username list or GitHub id into this file or any tracked file.

## 1. The model in one page

- A **person** is one identity in Kratos. Nobody can create their own; you create every one.
- A person logs in with **GitHub** or **username + password**, then always a **TOTP** code.
- A person has a list of **groups**. Groups are stored in a field only the admin API can write, and are copied into every token as the `groups` claim.
- A **group** is only a name. What it means is defined where it is checked:

| Where | What a group decides there | Defined in |
|---|---|---|
| Consent gate (`sso-ui`) | Which apps the person may log into at all | `metadata.allowed_groups` on the app's client in `apps/homelab/ory/clients.yaml` (see `sso-connect-an-app.md`) |
| Envoy | Which routes, paths and methods | the app's `SecurityPolicy` |
| vmauth | Which paths, metrics and log streams | One rule per group in `apps/homelab/monitoring/vmauth.yaml`, with a forced filter where wanted (see `sso-vmauth-rules.md`) |
| Grafana | Role | `role_attribute_path` in `apps/homelab/monitoring/grafana/grafana.yaml` |
| Airflow | Role | `AUTH_ROLES_MAPPING` in `apps/homelab/airflow/helmrelease.yaml` |

Starting groups:

| Group | Meaning at the start |
|---|---|
| `admins` | Listed in `allowed_groups` of every app, admin role in every app |
| `metrics` | May read all metrics on `metrics.` |
| `logs` | May read all logs on `logs.` |
| `grafana` | Viewer in Grafana. That includes reading **all** metrics and logs, because open-source Grafana cannot limit data sources inside an org: give it only to people who may |
| `airflow` | `User` in Airflow: see and trigger DAGs, no connections or variables |

Keep group names opaque and few (about 20 at most): the list travels in a browser cookie.

## 2. Tooling

`scripts/17-sso-users.sh` talks to the Kratos and Hydra admin APIs through a `kubectl port-forward` on a random loopback address that lives only while the script runs, because those APIs have no route on any Gateway.

| Subcommand | Does |
|---|---|
| `list [--no-groups]` | Everyone: username, state, TOTP, GitHub, groups. With `--no-groups` only people who have none, such as new sign-ups |
| `show <user>` | One person in detail |
| `add <user> --email <email> --groups <g1,g2> [--name <name>] [--github-id <id>]` | Create a person; refuses a taken username, email or GitHub account |
| `groups <user> [--add g1,g2] [--remove g1,g2]` | Show or change groups |
| `password-link <user>` | Print a one-time link (1 hour) where they set a new password |
| `signout <user>` / `signout --all` | End sessions and revoke tokens; the account stays active |
| `reset-totp <user>` | Delete a lost TOTP and end their sessions |
| `disable <user>` / `enable <user>` | Off switch, including session and token revocation |
| `delete <user>` | Remove the person |

A GitHub account can be linked by you at creation (`--github-id`), or later by the person themselves on the settings page while logged in. There is no admin command to change the link afterwards; delete and re-add, or let them do it.

## 3. Onboarding a person

### By invite link (the person does the work)

1. Sign in at `https://auth.sanskararora.in` and open **Invite someone**. You need the group `admins`, and a sign-in from the last 15 minutes; otherwise you are asked again.
2. Create a link and send it over a channel you trust. It is shown once, works for 24 hours and makes one account. Opening it changes nothing, so a chat preview does not use it up. Cancel it on the same page if it went to the wrong place.
3. The person chooses a username and email, sets a password and sets up an authenticator app. If they stop halfway, the same link lets them continue until the authenticator app is set up. Then it is spent.
4. They verify their email by linking GitHub in the settings and choosing one of its verified addresses. Until then, apps that ask for an email stay closed.
5. `scripts/17-sso-users.sh list --no-groups` shows them. Give them groups: `scripts/17-sso-users.sh groups <username> --add <g1,g2>`.

People can change their username, which removes all their groups, and their email, which unlinks GitHub and has to be verified again. Do not rename the only member of `admins`: the script can add the group again, the pages cannot.

### By script (you do the work)

An email you enter here counts as verified.


1. **Collect** (over a channel you trust): the username they want, their email, and if they want GitHub sign-in, their GitHub username.
2. **Look up the numeric GitHub id.** The link is made on this number, not on the username, because usernames can be renamed and re-registered by someone else:
   ```
   curl -s https://api.github.com/users/<github-username> | jq .id
   ```
   Confirm with the person that the profile is theirs.
3. **Create the identity** with its groups:
   ```
   scripts/17-sso-users.sh add <username> --email <email> --groups <g1,g2> --name "<name>" --github-id <id>
   ```
   Leave `--github-id` out for a password-only person.
4. **Hand over the first credential.**
   - GitHub sign-in: nothing to hand over. They click "Sign in with GitHub".
   - Password: `scripts/17-sso-users.sh password-link <username>` prints a one-time link, valid for one hour. Send it over a channel you trust; whoever opens it first sets the password. You never see the password. The link works once: a chat app or mail scanner that opens links to preview them uses it up, so send it as plain text where nothing previews it, and make a new one if it arrives dead. A link sent to the wrong place cannot be withdrawn by `signout` or by a newer link: `disable <user>` until its hour is over, then `enable <user>` and make a new one. After opening it the person should set the password straight away (the page stops accepting the change after 15 minutes).
5. **They enrol TOTP.** With a password link they arrive on the settings page and scan the QR code there. After a GitHub sign-in they open `https://auth.sanskararora.in/settings` themselves, or follow the link on the "Set up two-step verification" page that the first app shows them. Until they have, the consent gate refuses every app. TOTP cannot be set up on their behalf.
6. **Check**: `show <user>` says TOTP is enrolled; they can open exactly the apps their groups allow.

With no SMTP yet there is no self-service recovery. When SMTP arrives with alerting, recovery by email can be revisited; note that email recovery is then a way around a lost password, so it must still end at the TOTP prompt.

## 4. Changing what someone can do

| Change | How | Takes effect |
|---|---|---|
| Add to / remove from a group | `groups <user> --add/--remove` | `metrics.` and `logs.`: within 5 minutes, at the next token refresh. Grafana: someone left without any of its groups is out within 5 minutes; a changed role (for example `admins` taken away, `grafana` kept) arrives only at their next sign-in, so run `signout <user>` as well. Airflow: both within 15 minutes |
| Change what a group means in one tool | Edit that tool's mapping in git (table in section 1), commit, let Flux apply | Once Flux has applied it: `allowed_groups` at the next token refresh (within 5 minutes), the Gateway policy within seconds, vmauth within about a minute. Grafana restarts by itself and uses the new mapping at each person's next sign-in. Airflow restarts by itself and uses the new mapping within 15 minutes |
| Give one person something nobody else has | Make a group for it. Do not write rules on a single user id; they are invisible later |  |

## 5. Adding a group

1. Pick an opaque name.
2. Decide what it means, layer by layer, and edit only the layers it touches:
   - consent gate: which clients it may log into (`allowed_groups` of each client in `apps/homelab/ory/clients.yaml`);
   - Envoy: which routes / paths (`SecurityPolicy` `authorization.rules`);
   - vmauth: which rule it gets, and which filter is forced on it (`sso-vmauth-rules.md`);
   - Grafana: which role;
   - Airflow: which role.
3. Commit, let Flux apply.
4. Assign people: `groups <user> --add <group>`.
5. Test with a person who has only that group: what they should see works, and one thing they should not see is refused.
6. Log the group and its meaning in `decision.md`.

## 6. Fine-grained separation, tool by tool

| Tool | Finest boundary available in open source | How |
|---|---|---|
| VictoriaMetrics | Per label set | vmauth forces a filter per group that the group cannot widen, if it is written as in `sso-vmauth-rules.md` |
| VictoriaLogs | Per log stream (namespace, pod, container, node) | vmauth forces `extra_stream_filters` per group (`sso-vmauth-rules.md`) |
| Grafana | Org, then folder and dashboard | One org per audience with data sources that point at vmauth with that audience's filters. Per-data-source permissions and custom roles are Enterprise only. Not set up: one org for everybody (decided 2026-12-28) |
| Airflow | Per DAG, per action | Custom FAB roles + `access_control` on each DAG |
| Any gateway-wall app | Path and method | Envoy `authorization` rules |
| Kubernetes, Postgres | Per service principal, short-lived | Workload IAM phase: Keto tuples + the act-as broker |

## 7. Lost things

| Lost | Do | Then the person |
|---|---|---|
| Phone / TOTP | Verify it is really them over another channel, then `reset-totp <user>` | logs in and is sent to enrol again |
| Password | `password-link <user>` | opens the link; if they have TOTP they are asked for the code before the password can change |
| GitHub account access | No password yet: `password-link <user>` first. Then on the settings page they unlink the old GitHub account and link the new one (one GitHub link at a time). If someone else may hold the old account, also `signout <user>` after it is unlinked | signs in with the password; the old GitHub account works until it is unlinked |
| Both factors of an admin | Another admin fixes it; if there is none, the script still works from the workstation, because it uses cluster access, not SSO | |

A reset request is the classic way in for an impostor. Never reset on the strength of a message alone.

## 8. Offboarding

1. `disable <user>`: marks the identity inactive, revokes their Kratos sessions and their Hydra consent and refresh tokens.
2. Metrics, logs and Grafana stop within 5 minutes, Airflow within 15. Their account in Grafana and Airflow stays in the user list there, without a way in; delete it there if you like.
3. Local accounts in Grafana and Airflow are separate. If the person has one, remove it there.
4. Later, `delete <user>` if they are not coming back. Their `sub` is never reused.

## 9. Sign-in trouble

- "Signed in as someone else" or an error page right after logging in, on a browser another person used before: the browser still holds the earlier person's remembered login. Open `https://auth.sanskararora.in/logout`, press the button, then sign in again.
- "Set up two-step verification": the account has no TOTP yet, or it was removed on the settings page. Enrol it on the settings page; the app opens afterwards.
- "An email containing a recovery link has been sent" on the recovery page: no email is ever sent, there is no mail server. The person has to ask you for a `password-link <user>`.
- "No access to <app>": the account is in none of the app's groups. `groups <user> --add <group>`.

- Grafana shows its own login page with an error, or Airflow "Sign-in failed", after an SSO sign-in: most often a Grafana account with the same username or email already exists and is not tied to this SSO account (accounts are never matched by name or email, or somebody could take one over). Rename or delete the old one as the local admin on the LAN. The password form on that page does not work on the public name.
- The account's other devices were signed out: that happens after every password change, on purpose.

## 10. Admin hygiene

- Keep at least two ways for yourself to log in (GitHub and password), each with TOTP.
- The break-glass admins in Grafana and Airflow are not SSO users. Their passwords live in `passwords.json`. They work only on the LAN: `https://grafana.lab.sanskararora.in` and `https://airflow.lab.sanskararora.in`.
- Cluster access (kubectl on the workstation) is above all of this: whoever has it can call the admin APIs. That is why the user script needs no SSO login, and why the workstation is part of the trust boundary.
- Review `list` now and then: people with no TOTP enrolled, people in `admins`.
- After any suspicion that a session cookie or token leaked: `signout --all`. Everyone signs in again. That ends sessions only: whoever held a session less than 15 minutes old could also have set a new password, TOTP or GitHub link. So check the person afterwards as in section 11.
- Secrets and how to replace them: `sso-secrets.md`.

## 11. An account may have been taken over

1. `signout <user>`.
2. `show <user>`: `github:` shows the number of the linked GitHub account. Compare it with the person's own: `curl -s https://api.github.com/users/<github-username> | jq .id`.
3. Ask the person, over another channel, to sign in with their own password or GitHub account and their own code.

If the number is wrong, or their password or code no longer works, do not repair the account: `reset-totp` alone leaves a foreign password or GitHub link in place. Note the email, name and groups from `show`, then (groups separated by commas, without spaces):

```
scripts/17-sso-users.sh delete <user>
scripts/17-sso-users.sh add <user> --email <email> --groups <groups> --name "<name>"
scripts/17-sso-users.sh password-link <user>
```

The person sets a new password and enrols TOTP in the same sitting. They get a new account id: `metrics.` and `logs.` do not care, but apps that store the id (Grafana, Airflow, koshpal) see a new user. Grafana and Airflow refuse that new user while the old account with the same email (Grafana: or username) exists: delete it there first, as the local admin on the LAN (Grafana: Administration -> Users and access -> Users; Airflow: Security -> Users). Not run yet.
