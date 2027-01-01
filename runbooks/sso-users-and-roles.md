# SSO users and roles

Status on 2027-01-01: roles from Keto are live for Grafana, Airflow, metrics and logs. So are the pages for people, roles, bundles and the change log. All commands run on the workstation (sunny), in `~/github/lab`. Background: `../../sso-architecture.md`.

This repo is public: never write a real email address, username list or GitHub id into this file or any tracked file.

## 1. The model in one page

- A **person** is one identity in Kratos. Nobody can create their own; you create every one.
- A person logs in with **GitHub** or **username + password**, then always a **TOTP** code.
- A person holds **roles**. A role belongs to one app and says what they may do there, such as `grafana.edit`.
- A **bundle** is a named set of roles. Giving somebody a bundle gives every role in it, also ones added later.
- Keto stores who holds what. `sso-ui` asks it at every sign-in and every token refresh, and puts the app's own name for the role into the token (`role`: `Editor`). Someone with several roles in one app gets the highest, except in Airflow: it gets all of them (`roles`), and they add up. No role in an app means no access to it.
- **If Keto is down, sign-ins and refreshes are refused** (decided 2027-01-01): metrics, logs and Grafana close within 5 minutes, Airflow within 15. The LAN names still work with the local logins.

Which roles exist is decided in git, in one file per app:

| App | File | Roles, lowest first -> what the app receives |
|---|---|---|
| Grafana | `apps/homelab/monitoring/grafana/sso-roles.jsonc` | `grafana.view` -> Viewer, `grafana.edit` -> Editor, `grafana.admin` -> Admin |
| Airflow | `apps/homelab/airflow/sso-roles.jsonc` | `airflow.view` -> Viewer, `airflow.trigger` -> User, `airflow.admin` -> Admin |
| Metrics | `apps/homelab/monitoring/sso-roles-metrics.jsonc` | `metrics.read` |
| Logs | `apps/homelab/monitoring/sso-roles-logs.jsonc` | `logs.read` |
| The SSO itself | `apps/homelab/ory/sso-roles.jsonc` | `iam.viewer` (sees the Ory side: people, roles, service accounts), `iam.new_user.invite`, `iam.role.assign`. `iam.viewer` opens the pages in section 2. `iam.role.assign` gives nothing yet |

Every Grafana role can query **all** metrics and logs, because open-source Grafana cannot limit data sources inside an org. Logs can hold sensitive details.

| Bundle | Holds | Kept up to date by |
|---|---|---|
| `admins` | Every role in the files, and every custom role | `sso-ui`, each time it starts and when a custom role is made |
| `viewer` | `iam.viewer` and the view role of every app (marked `"viewer": true` in the files) | `sso-ui`, each time it starts |
| `grafana`, `airflow`, `metrics`, `logs` | The role the old group of that name gave | made once by `scripts/21-sso-copy-groups.sh` |

**koshpal is not part of this yet.** It still uses the old groups: `koshpal` lets people in, `admins` makes them its admin. `admins` as a group and `admins` as a bundle are two separate things, so a new administrator who also needs koshpal gets both.

## 2. Tooling

### The pages

Sign in at `https://auth.sanskararora.in` and open **People and roles**. Looking needs the role `iam.viewer` (in `viewer` and `admins`); changing anything needs the bundle `admins`. Both need a code and a sign-in from the last 15 minutes.

| Page | Shows | `admins` can |
|---|---|---|
| People | Everyone: state, two-step verification, what they were given. A name opens that person | Give and take roles and bundles, sign out everywhere, disable, enable |
| Roles | Every role per app, the bundles it is in, who has it | |
| Bundles | Every bundle and its roles | Create, change and delete bundles. `admins` and `viewer` are locked, they follow the role files. A bundle somebody has cannot be deleted |
| Change log | Who changed what and when, newest first, for everybody or one person | Nobody can change or delete entries here |

- The last administrator who can sign in cannot be removed, disabled or renamed there. One who is disabled or has no two-step verification does not count as another.
- Giving `admins`, disabling somebody and deleting a bundle ask once more.
- If the change log cannot be written, nothing is given; taking away still works (`sso-operations.md`, "The change log").
- Only the script can delete people, reset a TOTP, make a password link or change koshpal's groups.

### The script

`scripts/17-sso-users.sh` talks to the Kratos and Hydra admin APIs through a `kubectl port-forward` on a random loopback address that lives only while the script runs, because those APIs have no route on any Gateway. Its changes appear in the change log too, marked "with the script" and with the name of your user on this machine. It does not protect the last administrator.

| Subcommand | Does |
|---|---|
| `list [--no-roles]` | Everyone: username, state, TOTP, GitHub, and the roles and bundles given to them. With `--no-roles` only people who have none, such as new sign-ups |
| `show <user>` | One person in detail |
| `add <user> --email <email> --roles <r1,r2> [--groups <g1,g2>] [--name <name>] [--github-id <id>]` | Create a person; refuses a taken username, email or GitHub account |
| `roles` | Every live role, and what each bundle holds |
| `roles <user> [--add r1,r2] [--remove r1,r2]` | Show or change what a person was given. Takes roles and bundles; refuses names that do not exist |
| `groups <user> [--add g1,g2] [--remove g1,g2]` | The same for the old groups, for koshpal only |
| `password-link <user>` | Print a one-time link (1 hour) where they set a new password |
| `signout <user>` / `signout --all` | End sessions and revoke tokens; the account stays active |
| `reset-totp <user>` | Delete a lost TOTP and end their sessions |
| `disable <user>` / `enable <user>` | Off switch, including session and token revocation |
| `delete <user>` | Remove the person |

A GitHub account can be linked by you at creation (`--github-id`), or later by the person themselves on the settings page while logged in. There is no admin command to change the link afterwards; delete and re-add, or let them do it.

## 3. Onboarding a person

### By invite link (the person does the work)

1. Sign in at `https://auth.sanskararora.in` and open **Invite someone**. You need the role `iam.new_user.invite` (`admins` holds it), and a sign-in from the last 15 minutes; otherwise you are asked again.
2. Create a link and send it over a channel you trust. It is shown once, works for 24 hours and makes one account. Opening it changes nothing, so a chat preview does not use it up. Cancel it on the same page if it went to the wrong place.
3. The person chooses a username and email, sets a password and sets up an authenticator app. If they stop halfway, the same link lets them continue until the authenticator app is set up. Then it is spent.
4. They verify their email by linking GitHub in the settings and choosing one of its verified addresses. Until then, apps that ask for an email stay closed.
5. Open them on the **People** page and give them roles. With the script: `scripts/17-sso-users.sh list --no-roles`, then `scripts/17-sso-users.sh roles <username> --add <r1,r2>`.

People can change their username, which removes all their roles and groups, and their email, which unlinks GitHub and has to be verified again. The only administrator cannot rename themselves.

### By script (you do the work)

An email you enter here counts as verified.


1. **Collect** (over a channel you trust): the username they want, their email, and if they want GitHub sign-in, their GitHub username.
2. **Look up the numeric GitHub id.** The link is made on this number, not on the username, because usernames can be renamed and re-registered by someone else:
   ```
   curl -s https://api.github.com/users/<github-username> | jq .id
   ```
   Confirm with the person that the profile is theirs.
3. **Create the identity** with its roles:
   ```
   scripts/17-sso-users.sh add <username> --email <email> --roles <r1,r2> --name "<name>" --github-id <id>
   ```
   Leave `--github-id` out for a password-only person.
4. **Hand over the first credential.**
   - GitHub sign-in: nothing to hand over. They click "Sign in with GitHub".
   - Password: `scripts/17-sso-users.sh password-link <username>` prints a one-time link, valid for one hour. Send it over a channel you trust; whoever opens it first sets the password. You never see the password. The link works once: a chat app or mail scanner that opens links to preview them uses it up, so send it as plain text where nothing previews it, and make a new one if it arrives dead. A link sent to the wrong place cannot be withdrawn by `signout` or by a newer link: `disable <user>` until its hour is over, then `enable <user>` and make a new one. After opening it the person should set the password straight away (the page stops accepting the change after 15 minutes).
5. **They enrol TOTP.** With a password link they arrive on the settings page and scan the QR code there. After a GitHub sign-in they open `https://auth.sanskararora.in/settings` themselves, or follow the link on the "Set up two-step verification" page that the first app shows them. Until they have, the consent gate refuses every app. TOTP cannot be set up on their behalf.
6. **Check**: `show <user>` says TOTP is enrolled; they can open exactly the apps their roles allow.

With no SMTP yet there is no self-service recovery. When SMTP arrives with alerting, recovery by email can be revisited; note that email recovery is then a way around a lost password, so it must still end at the TOTP prompt.

## 4. Changing what someone can do

| Change | How | Takes effect |
|---|---|---|
| Give or take a role or bundle | The person's page, or `roles <user> --add/--remove` | `metrics.` and `logs.`: within 5 minutes, at the next token refresh. Grafana: someone left without any of its roles is out within 5 minutes; a changed role (for example Admin to Viewer) arrives only at their next sign-in, so sign them out as well (their page, or `signout <user>`). Airflow: both within 15 minutes |
| Add, change or remove a role | Edit the app's role file, commit, let Flux apply (section 5) | `sso-ui` restarts by itself and updates `admins` and `viewer`. A removed role counts for nobody from then on |
| Give one person something nobody else has | Make a role for it. Do not write rules on a single user id; they are invisible later |  |

## 5. Adding a role

For Airflow, an administrator can also make a role on the page (section 5.1). The steps here are for a role in git.

1. Add a line to the app's `sso-roles.jsonc`, in the right place: **lowest first**, because someone with several roles gets the last one they hold (in Airflow the order does not matter). `//` comments and trailing commas are allowed.
   ```
   { "name": "airflow.op", "title": "Manage connections and runs", "app_role": "Op" },
   ```
   - `name`: `<app>.<something>`. Do not rename a role that people hold: to Keto the new name is a new role.
   - `app_role`: what the app receives. For Airflow and Grafana the Roles page shows the role as `pending` while the app has no role of that name, and it gives nothing until then. For metrics and logs nobody checks it, so look it up there.
   - `"viewer": true` also puts it into the bundle `viewer`, for everybody who has that.
   - `admins` gets every new role by itself.
2. Teach the app the name, if it does not know it yet: metrics and logs `public-sso.yaml` and `vmauth.yaml` (`sso-vmauth-rules.md`). Grafana knows only Viewer, Editor and Admin. Airflow needs nothing, as long as the role exists there.
3. Commit, let Flux apply. `scripts/17-sso-users.sh roles` must list it. If it does not, `sso-ui` refused the files and the old version keeps running: `kubectl -n ory logs -l app=sso-ui` says why.
4. Give it to somebody and test: one thing they should see works, one thing they should not see is refused.

### 5.1 A custom role for Airflow

Only administrators make these; `iam.viewer` sees them. The definition is kept in our Postgres, and `iam-reconciler` copies it to Airflow.

1. On `https://auth.sanskararora.in/roles`, choose **New Airflow role, starting as** Viewer, User or Op. Give it a name and tick what it may do. It is called `airflow.<name>` on our pages and in Airflow. The bundle `admins` gets it by itself, `viewer` does not.
2. To open only some DAGs: take read, edit and delete away from `DAGs`, and tick them at the line `DAG:<name>`. The other lines still say what the role may do inside those DAGs. Starting a run needs `edit` at the DAG and `create` at `DAG Runs`.
3. Give it to somebody on their page. It reaches them at their next sign-in to Airflow or within 15 minutes.

- Connections and variables can hold passwords and keys. Permissions on roles, accounts and passwords are not offered, because they lead to full control.
- Roles add up: someone who also has `airflow.view` still sees every DAG.
- A change to a role reaches everybody who has it within a minute, without a new sign-in (Airflow remembers a person's rights for 30 seconds). The page lists them first.
- A role that somebody or a bundle other than `admins` holds cannot be deleted.

**State `pending`** means the role gives nothing at sign-in, with the reason next to it:

| Reason | Do |
|---|---|
| It was changed inside Airflow | Open the role. **Put back** makes Airflow's role as saved here; **Keep** saves Airflow's version here. Keep is refused if the change added a forbidden permission |
| Airflow has no role with this name | Custom role: **Put back**. Role from git: correct `app_role` |
| Airflow has not confirmed it yet | Airflow or `iam-reconciler` did not answer since the role was made: `sso-operations.md` |

Roles are checked when `sso-ui` starts, when a role is made, changed, opened or given, and with **Check now**. There is no timer: a change made by hand in Airflow works until the next check, and somebody signed in keeps it until their next pass through the SSO. If Airflow does not answer, roles that passed before keep working, but none can be made or changed. A bundle can be given while one of its roles is pending.

A new app needs a new file, listed in `apps/homelab/kustomization.yaml` (see `sso-connect-an-app.md`).

## 6. Fine-grained separation, tool by tool

| Tool | Finest boundary available in open source | How |
|---|---|---|
| VictoriaMetrics | Per label set | vmauth forces a filter per role that the person cannot widen, if it is written as in `sso-vmauth-rules.md` |
| VictoriaLogs | Per log stream (namespace, pod, container, node) | vmauth forces `extra_stream_filters` per role (`sso-vmauth-rules.md`) |
| Grafana | Org, then folder and dashboard | One org per audience with data sources that point at vmauth with that audience's filters. Per-data-source permissions and custom roles are Enterprise only. Not set up: one org for everybody (decided 2026-12-28) |
| Airflow | Per DAG, per action | Custom roles on the page (section 5.1) |
| Any gateway-wall app | Path and method | Envoy `authorization` rules |
| Kubernetes, Postgres | Per service principal, short-lived | Workload IAM phase: Keto + the act-as broker |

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
- "No access to <app>": the account holds no role in that app. `roles <user> --add <role>`.
- "Nothing was changed" on the people and roles pages: the change log cannot be written. `kubectl -n databases get pods`, and `kubectl -n ory logs deploy/sso-ui` for the reason.
- "Something went wrong" at every app, and "Your roles cannot be read right now" on the start page: Keto does not answer. `kubectl -n ory get pods` and `kubectl -n ory logs deploy/keto`.

- Grafana shows its own login page with an error, or Airflow "Sign-in failed", after an SSO sign-in: most often a Grafana account with the same username or email already exists and is not tied to this SSO account (accounts are never matched by name or email, or somebody could take one over). Rename or delete the old one as the local admin on the LAN. The password form on that page does not work on the public name.
- The account's other devices were signed out: that happens after every password change, on purpose.

## 10. Admin hygiene

- Keep at least two ways for yourself to log in (GitHub and password), each with TOTP.
- The break-glass admins in Grafana and Airflow are not SSO users. Their passwords live in `passwords.json`. They work only on the LAN: `https://grafana.lab.sanskararora.in` and `https://airflow.lab.sanskararora.in`.
- Cluster access (kubectl on the workstation) is above all of this: whoever has it can call the admin APIs. That is why the user script needs no SSO login, and why the workstation is part of the trust boundary.
- Review the People page and the change log now and then: people with no TOTP enrolled, people with `admins`.
- After any suspicion that a session cookie or token leaked: `signout --all`. Everyone signs in again. That ends sessions only: whoever held a session less than 15 minutes old could also have set a new password, TOTP or GitHub link. So check the person afterwards as in section 11.
- Secrets and how to replace them: `sso-secrets.md`.

## 11. An account may have been taken over

1. `signout <user>`.
2. `show <user>`: `github:` shows the number of the linked GitHub account. Compare it with the person's own: `curl -s https://api.github.com/users/<github-username> | jq .id`.
3. Ask the person, over another channel, to sign in with their own password or GitHub account and their own code.

If the number is wrong, or their password or code no longer works, do not repair the account: `reset-totp` alone leaves a foreign password or GitHub link in place. Note the email, name, roles and groups from `show`, then (separated by commas, without spaces; leave `--groups` out if there are none):

```
scripts/17-sso-users.sh delete <user>
scripts/17-sso-users.sh add <user> --email <email> --roles <roles> --groups <groups> --name "<name>"
scripts/17-sso-users.sh password-link <user>
```

The person sets a new password and enrols TOTP in the same sitting. They get a new account id: `metrics.` and `logs.` do not care, but apps that store the id (Grafana, Airflow, koshpal) see a new user. Grafana and Airflow refuse that new user while the old account with the same email (Grafana: or username) exists: delete it there first, as the local admin on the LAN (Grafana: Administration -> Users and access -> Users; Airflow: Security -> Users). Not run yet.
