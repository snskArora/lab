#!/usr/bin/env bash
# People in the SSO: accounts (Ory Kratos) and their roles (Ory Keto): add, list, roles, password link, sign-out, lost TOTP, disable, delete.
# Run on sunny. Guide: runbooks/sso-users-and-roles.md
#
# The admin APIs of Kratos, Hydra and Keto have no route on any Gateway. This script reaches them through a
# kubectl port-forward that lives only while the script runs, so whoever can run it needs cluster
# access, not an SSO login.
set -euo pipefail

NS=ory
# Port-forwards listen on a random loopback address, so that a page open in a browser cannot find them
# (other programs running on this machine still can).
ADDR="127.$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1))"
NAMES_RE='^[a-z0-9][a-z0-9_.-]*(,[a-z0-9][a-z0-9_.-]*)*$'
GROUPS_RE='^[a-z0-9][a-z0-9-]{0,31}(,[a-z0-9][a-z0-9-]{0,31})*$'
USER_RE='^[a-z0-9][a-z0-9._-]{2,31}$'

usage() {
  cat <<'USAGE'
Usage: scripts/17-sso-users.sh <command>

  list [--no-roles]                      everyone, or only people without a role: username, state, TOTP, GitHub, roles
  show <username>                        one person in detail
  add <username> --email <email> --roles <r1,r2> [--groups <g1,g2>] [--name <name>] [--github-id <numeric id>]
  roles                                  every role and bundle that exists
  roles <username> [--add <r1,r2>] [--remove <r1,r2>]
  groups <username> [--add <g1,g2>] [--remove <g1,g2>]     only koshpal still uses groups
  password-link <username>               one-time link (1 hour) to set a new password
  signout <username> | --all             end sessions and revoke tokens, account stays active
  reset-totp <username>                  delete a lost TOTP and end their sessions
  disable <username>                     switch off, end sessions, revoke tokens
  enable <username>
  delete <username>

A role looks like grafana.view; a bundle (admins, viewer, ...) is a set of roles. --roles takes both.

The numeric GitHub id:  curl -s https://api.github.com/users/<github-username> | jq .id
USAGE
}

die() { echo "ERROR: $*" >&2; exit 1; }
need() { [[ $# -ge 2 ]] || die "$1 needs a value"; }
for c in jq kubectl curl; do command -v "$c" >/dev/null || die "$c is required"; done
[[ $# -ge 1 ]] || { usage; exit 1; }
case $1 in -h|--help|help) usage; exit 0 ;; esac

TMP=$(mktemp -d)
PIDS=()
cleanup() {
  local pid
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT
umask 077

# forward <service> <remote port>: sets PORT to the local end
forward() {
  local log="$TMP/pf-$1.log"
  kubectl -n "$NS" port-forward --address "$ADDR" "svc/$1" ":$2" > "$log" 2>&1 &
  PIDS+=($!)
  PORT=""
  for _ in $(seq 75); do
    PORT=$(sed -n "s/^Forwarding from ${ADDR//./\\.}:\([0-9]*\).*/\1/p" "$log" | head -n1)
    [[ -n $PORT ]] && return 0
    sleep 0.2
  done
  die "could not reach $NS/$1: $(tr '\n' ' ' < "$log")"
}

forward kratos-admin 80
KRATOS="http://$ADDR:$PORT"
HYDRA=""
hydra() { # started only by the commands that need it
  [[ -n $HYDRA ]] && return 0
  forward hydra-admin 4445
  HYDRA="http://$ADDR:$PORT"
}

KETO_READ="" KETO_WRITE="" LIVE=""
keto() {
  [[ -n $KETO_READ ]] && return 0
  forward keto-read 80; KETO_READ="http://$ADDR:$PORT"
}
keto_write() {
  [[ -n $KETO_WRITE ]] && return 0
  forward keto-write 80; KETO_WRITE="http://$ADDR:$PORT"
}

# call <method> <url> [json file]: body on stdout, dies on an HTTP error
call() {
  local method=$1 url=$2 body=${3:-} code
  if [[ -n $body ]]; then
    code=$(curl -sS -o "$TMP/out" -w '%{http_code}' -X "$method" -H 'Content-Type: application/json' --data-binary "@$body" "$url")
  else
    code=$(curl -sS -o "$TMP/out" -w '%{http_code}' -X "$method" "$url")
  fi
  [[ $code =~ ^2 ]] || die "$method ${url#http://*/} -> HTTP $code: $(head -c 400 "$TMP/out")"
  cat "$TMP/out"
}
# Same, but a 404 is fine (nothing to delete). Returns 1 on any other answer.
call_lenient() {
  local code
  code=$(curl -sS -o "$TMP/out" -w '%{http_code}' -X "$1" "$2") || code=000
  [[ $code =~ ^2 || $code == 404 ]] && return 0
  echo "    FAILED: $1 ${2#http://*/} -> HTTP $code" >&2
  return 1
}

all_identities() {
  call GET "$KRATOS/admin/identities?page_size=500" > "$TMP/all.json"
  [[ $(jq 'length' "$TMP/all.json") -lt 500 ]] || die "500 or more identities: this script needs paging first"
}

# id_of <username>: sets ID
id_of() {
  [[ $1 =~ $USER_RE ]] || die "not a valid username: $1"
  all_identities
  ID=$(jq -r --arg u "$1" '[.[] | select(.traits.username == $u)] | if length == 1 then .[0].id else empty end' "$TMP/all.json")
  [[ -n $ID ]] || die "no person with username $1"
}

# tuples <namespace>: every entry of Role or Bundle, as one JSON list in $TMP/<namespace>.json
tuples() {
  local token=""
  : > "$TMP/pages"
  keto
  while :; do
    call GET "$KETO_READ/relation-tuples?namespace=$1&page_size=500&page_token=$(jq -rn --arg t "$token" '$t | @uri')" > "$TMP/page"
    cat "$TMP/page" >> "$TMP/pages"
    token=$(jq -r '.next_page_token // ""' "$TMP/page")
    [[ -n $token ]] || break
  done
  jq -s '[.[].relation_tuples[]?]' "$TMP/pages" > "$TMP/$1.json"
}
# held: $TMP/held.json, person id -> the roles and bundles given to them directly
held() {
  tuples Role
  tuples Bundle
  jq -s 'add | map(select(.subject_set.namespace == "User")) | group_by(.subject_set.object)
    | map({ key: .[0].subject_set.object, value: (map(.object) | unique) }) | from_entries' "$TMP/Role.json" "$TMP/Bundle.json" > "$TMP/held.json"
}
held_by() { jq -r --arg id "$1" '(.[$id] // []) | join(",")' "$TMP/held.json"; }
# known: $TMP/known.json, every live role (asked from sso-ui) and every bundle that holds one
known() {
  forward sso-ui 3001
  LIVE="http://$ADDR:$PORT"
  call GET "$LIVE/roles" > "$TMP/live.json"
  jq -n --slurpfile l "$TMP/live.json" --slurpfile r "$TMP/Role.json" '
    { roles: [$l[0].apps[].roles[].name], bundles: ([$r[0][] | select(.subject_set.namespace == "Bundle") | .subject_set.object] | unique) }' > "$TMP/known.json"
}
check_names() {
  [[ -z $1 || $1 =~ $NAMES_RE ]] || die "not a valid role list: '$1' (names separated by single commas)"
}
# log_change <action> <username> <person id> [detail]: the change log of https://auth.sanskararora.in/log.
# Comes after the change, and never stops it: the script is also the way in when Postgres is down.
log_change() {
  local pod
  pod=$(kubectl -n databases --request-timeout=10s get pod -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || pod=""
  if [[ -z $pod ]] || ! timeout 15 kubectl -n databases exec -i "$pod" -c postgres -- psql -U postgres -d sso_ui -X -q -v ON_ERROR_STOP=1 \
      -v actor="${USER:-script}" -v action="$1" -v person="$2" -v id="$3" -v detail="${4:-}" > /dev/null 2> "$TMP/log.err" <<'SQL'
insert into public.change_log (actor, action, person, person_id, detail) values (:'actor', :'action', :'person', :'id', :'detail');
SQL
  then
    echo "WARNING: the change was made, but it is NOT in the change log: $(head -c 300 "$TMP/log.err" 2>/dev/null | tr '\n' ' ')" >&2
  fi
}
# log_roles <username> <given> <taken>: one entry for each
log_roles() {
  local name
  for name in ${2//,/ }; do log_change role.give "$1" "$ID" "$name"; done
  for name in ${3//,/ }; do log_change role.take "$1" "$ID" "$name"; done
}

# check_roles <list>: every name is a live role or an existing bundle. Needs held and known first.
check_roles() {
  local bad
  check_names "$1"
  bad=$(jq -r --arg a "$1" '($a | split(",") | map(select(. != ""))) - .roles - .bundles | join(", ")' "$TMP/known.json")
  [[ -z $bad ]] || die "no such role or bundle: $bad. Nothing was changed. All of them: scripts/17-sso-users.sh roles"
}
# change_roles <person id> <add> <remove>: one request, so all of it happens or nothing
change_roles() {
  jq -n --arg id "$1" --arg a "$2" --arg r "$3" --arg have "$(held_by "$1")" '
    def list: split(",") | map(select(. != "")) | unique;
    def entry($action): { action: $action, relation_tuple: { namespace: (if contains(".") then "Role" else "Bundle" end), object: ., relation: "members",
      subject_set: { namespace: "User", object: $id, relation: "" } } };
    [(($a | list) - ($have | list))[] | entry("insert")] + [($r | list)[] | entry("delete")]' > "$TMP/tuples.json"
  [[ $(jq length "$TMP/tuples.json") -eq 0 ]] && return 0
  keto_write
  call PATCH "$KETO_WRITE/admin/relation-tuples" "$TMP/tuples.json" >/dev/null
}

check_groups() {
  [[ -z $1 || $1 =~ $GROUPS_RE ]] || die "not a valid group list: '$1' (names of lowercase letters, digits and dashes, separated by single commas)"
}

describe() { # one identity JSON on stdin; needs held
  jq -r --arg roles "$(held_by "$ID")" '"username: \(.traits.username)",
         "name:     \(.traits.name // "")",
         "email:    \(.traits.email)\(if (.metadata_public // {} | has("email_verified") | not) then " (set by the admin)" elif .metadata_public.email_verified == .traits.email then " (verified)" else " (NOT verified)" end)",
         "id:       \(.id)",
         "state:    \(.state)",
         "roles:    \($roles | gsub(","; ", "))",
         "groups:   \((.metadata_public.groups // []) | join(", ")) (only koshpal uses these)",
         "totp:     \(if (.credentials // {}) | has("totp") then "enrolled" else "NOT enrolled" end)",
         "github:   \(if (.credentials.oidc.identifiers // []) | length > 0 then "linked (\(.credentials.oidc.identifiers | join(", ")))" else "not linked" end)",
         "created:  \(.created_at)"'
}

# Sessions in Kratos first, then logins and consents (refresh tokens) in Hydra. Returns 1 if anything is left.
revoke_everything() {
  local failed=0
  call_lenient DELETE "$KRATOS/admin/identities/$ID/sessions" || failed=1
  hydra
  call_lenient DELETE "$HYDRA/admin/oauth2/auth/sessions/consent?subject=$ID&all=true" || failed=1
  call_lenient DELETE "$HYDRA/admin/oauth2/auth/sessions/login?subject=$ID" || failed=1
  return "$failed"
}
NOT_REVOKED="not everything was revoked (see above); run the command again"

cmd=$1
shift
case $cmd in
  list)
    [[ $# -eq 0 || ($# -eq 1 && $1 == --no-roles) ]] || die "usage: list [--no-roles]"
    all_identities
    held
    invites=$(jq '[.[] | select(.state == "inactive" and (.traits.username | startswith("invite-")))] | length' "$TMP/all.json")
    printf '%-20s %-9s %-13s %-11s %s\n' USERNAME STATE TOTP GITHUB ROLES
    for id in $(jq -r --arg only "${1:-}" --slurpfile held "$TMP/held.json" 'sort_by(.traits.username) | .[]
        | select((.state == "inactive" and (.traits.username | startswith("invite-"))) | not)
        | select($only == "" or ($held[0][.id] == null)) | .id' "$TMP/all.json"); do
      call GET "$KRATOS/admin/identities/$id" |
        jq -r --arg roles "$(held_by "$id")" '[.traits.username, .state,
                (if (.credentials // {}) | has("totp") then "enrolled" else "NOT enrolled" end),
                (if (.credentials.oidc.identifiers // []) | length > 0 then "linked" else "-" end),
                $roles] | @tsv' |
        awk -F'\t' '{ printf "%-20s %-9s %-13s %-11s %s\n", $1, $2, $3, $4, $5 }'
    done
    echo "Invite links not used yet, expired ones included: $invites (https://auth.sanskararora.in/invites)"
    ;;

  show)
    [[ $# -eq 1 ]] || die "usage: show <username>"
    id_of "$1"
    held
    call GET "$KRATOS/admin/identities/$ID" | describe
    ;;

  add)
    [[ $# -ge 1 ]] || die "usage: add <username> --email <email> --roles <r1,r2> [--groups <g1,g2>] [--name <name>] [--github-id <id>]"
    username=$1; shift
    email="" name="" roles="" groups="" github=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --email) need "$@"; email=$2; shift 2 ;;
        --name) need "$@"; name=$2; shift 2 ;;
        --roles) need "$@"; roles=$2; shift 2 ;;
        --groups) need "$@"; groups=$2; shift 2 ;;
        --github-id) need "$@"; github=$2; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    [[ $username =~ $USER_RE ]] || die "username: 3 to 32 of lowercase letters, digits, dot, dash, underscore; starts with a letter or digit"
    [[ $email =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "--email is required"
    [[ -n $roles ]] || die "--roles is required (a person with no role can open nothing)"
    check_groups "$groups"
    held
    known
    check_roles "$roles"
    [[ -z $github || $github =~ ^[0-9]+$ ]] || die "--github-id must be the numeric id, not the username"
    all_identities
    jq -e --arg u "$username" 'all(.[]; .traits.username != $u)' "$TMP/all.json" >/dev/null || die "username $username is taken"
    jq -e --arg e "$email" 'all(.[]; (.traits.email | ascii_downcase) != ($e | ascii_downcase))' "$TMP/all.json" >/dev/null ||
      die "that email already belongs to someone (apps would merge the two accounts)"
    if [[ -n $github ]]; then
      for id in $(jq -r '.[].id' "$TMP/all.json"); do
        call GET "$KRATOS/admin/identities/$id?include_credential=oidc" > "$TMP/cred.json"
        jq -e --arg s "$github" '[.credentials.oidc.config.providers[]? | select(.provider == "github" and .subject == $s)] | length == 0' "$TMP/cred.json" >/dev/null ||
          die "that GitHub account is already linked to someone"
      done
    fi
    jq -n --arg u "$username" --arg e "$email" --arg n "$name" --arg g "$groups" --arg gh "$github" '
      { schema_id: "person", state: "active",
        traits: ({ username: $u, email: $e } + (if $n != "" then { name: $n } else {} end)),
        metadata_public: { groups: ($g | split(",") | map(select(. != "")) | unique) } }
      + (if $gh != "" then { credentials: { oidc: { config: { providers: [{ provider: "github", subject: $gh }] } } } } else {} end)' > "$TMP/new.json"
    call POST "$KRATOS/admin/identities" "$TMP/new.json" > "$TMP/created.json"
    ID=$(jq -r .id "$TMP/created.json")
    log_change person.create "$username" "$ID" "${groups:+koshpal groups: $groups}"
    change_roles "$ID" "$roles" ""
    log_roles "$username" "$roles" ""
    held
    call GET "$KRATOS/admin/identities/$ID" | describe
    echo
    if [[ -n $github ]]; then
      echo "They can sign in with GitHub now. For a password as well: $0 password-link $username"
    else
      echo "Next: $0 password-link $username"
    fi
    echo "Nothing opens for them until they enrol TOTP on the settings page."
    ;;

  roles)
    held
    known
    if [[ $# -eq 0 ]]; then
      jq -r '.apps[] | "\(.title)", (.roles[] | "  \(.name)\t\(.title)\(if .pending then " (PENDING: \(.pending))" else "" end)")' "$TMP/live.json" | awk -F'\t' '{ printf "%-24s %s\n", $1, $2 }'
      echo "Bundles"
      jq -r 'map(select(.subject_set.namespace == "Bundle")) | group_by(.subject_set.object)[] | "  \(.[0].subject_set.object)\t\(map(.object) | unique | join(", "))"' "$TMP/Role.json" |
        awk -F'\t' '{ printf "%-24s %s\n", $1, $2 }'
      exit 0
    fi
    username=$1; shift
    add="" remove=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --add) need "$@"; add=$2; shift 2 ;;
        --remove) need "$@"; remove=$2; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    check_roles "$add"
    check_names "$remove"
    id_of "$username"
    missing=$(jq -nr --arg r "$remove" --arg h "$(held_by "$ID")" '($r | split(",") | map(select(. != ""))) - ($h | split(",")) | join(", ")')
    [[ -z $missing ]] || die "$username was not given: $missing. Nothing was changed"
    if [[ -n $add || -n $remove ]]; then
      new=$(jq -nr --arg a "$add" --arg h "$(held_by "$ID")" '($a | split(",") | map(select(. != "")) | unique) - ($h | split(",")) | join(",")')
      change_roles "$ID" "$add" "$remove"
      log_roles "$username" "$new" "$remove"
      held
      echo "Metrics and logs follow within 5 minutes. Grafana locks out a person without any of its roles just as fast,"
      echo "but a changed role arrives at their next sign-in; to force that now: scripts/17-sso-users.sh signout $username"
      echo "Airflow follows within 15 minutes, for changed roles too."
    fi
    echo "roles: $(held_by "$ID")"
    ;;

  groups)
    [[ $# -ge 1 ]] || die "usage: groups <username> [--add <g1,g2>] [--remove <g1,g2>]"
    username=$1; shift
    add="" remove=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --add) need "$@"; add=$2; shift 2 ;;
        --remove) need "$@"; remove=$2; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    check_groups "$add"
    check_groups "$remove"
    id_of "$username"
    if [[ -z $add && -z $remove ]]; then
      call GET "$KRATOS/admin/identities/$ID" | jq -r '(.metadata_public.groups // []) | join(", ")'
      exit 0
    fi
    call GET "$KRATOS/admin/identities/$ID" > "$TMP/one.json"
    missing=$(jq -r --arg r "$remove" '($r | split(",") | map(select(. != ""))) - (.metadata_public.groups // []) | join(", ")' "$TMP/one.json")
    [[ -z $missing ]] || die "$username is not in: $missing. Nothing was changed"
    jq --arg a "$add" --arg r "$remove" '
      ((.metadata_public.groups // []) + ($a | split(",")) - ($r | split(",")) | map(select(. != "")) | unique) as $g
      | [{ op: "add", path: "/metadata_public", value: ((.metadata_public // {}) + { groups: $g }) }]' "$TMP/one.json" > "$TMP/patch.json"
    call PATCH "$KRATOS/admin/identities/$ID" "$TMP/patch.json" | jq -r '"groups: \((.metadata_public.groups // []) | join(", "))"'
    log_change group.change "$username" "$ID" "${add:++$add}${remove:+ -$remove}"
    echo "Only koshpal uses groups. For every other app: scripts/17-sso-users.sh roles $username"
    ;;

  password-link)
    [[ $# -eq 1 ]] || die "usage: password-link <username>"
    id_of "$1"
    [[ -t 1 ]] || die "refusing to write a login link to a file or pipe; run this in a terminal"
    jq -n --arg id "$ID" '{ identity_id: $id, expires_in: "1h" }' > "$TMP/link.json"
    call POST "$KRATOS/admin/recovery/link" "$TMP/link.json" > "$TMP/linkout.json"
    log_change person.password_link "$1" "$ID"
    echo "One-time link for $1, valid until $(jq -r .expires_at "$TMP/linkout.json"). Whoever opens it first can set the password:"
    echo
    jq -r .recovery_link "$TMP/linkout.json"
    echo
    echo "Send it over a channel you trust. If they already have TOTP, they are asked for the code before the password can be changed."
    ;;

  reset-totp)
    [[ $# -eq 1 ]] || die "usage: reset-totp <username>"
    id_of "$1"
    read -rp "Delete the TOTP of $1? Have you verified it is really them, over another channel? [y/N] " ok
    [[ $ok == y || $ok == Y ]] || die "nothing changed"
    call_lenient DELETE "$KRATOS/admin/identities/$ID/credentials/totp" || die "the TOTP was not deleted; nothing else was changed"
    failed=0; revoke_everything || failed=1
    log_change person.totp_reset "$1" "$ID"
    [[ $failed == 0 ]] || die "the TOTP is deleted, but $NOT_REVOKED"
    echo "TOTP deleted and sessions ended. Until they enrol a new one, nothing opens for them."
    ;;

  signout)
    [[ $# -eq 1 ]] || die "usage: signout <username> | --all"
    if [[ $1 == --all ]]; then
      all_identities
      failed=0
      for ID in $(jq -r '.[].id' "$TMP/all.json"); do revoke_everything || failed=1; done
      log_change person.signout everybody ""
      [[ $failed == 0 ]] || die "$NOT_REVOKED"
      echo "Everyone is signed out: sessions ended and tokens revoked. Metrics, logs and Grafana follow within 5 minutes, Airflow within 15."
    else
      id_of "$1"
      failed=0; revoke_everything || failed=1
      log_change person.signout "$1" "$ID"
      [[ $failed == 0 ]] || die "$NOT_REVOKED"
      echo "$1 is signed out everywhere: sessions ended and tokens revoked. Metrics, logs and Grafana follow within 5 minutes, Airflow within 15."
    fi
    ;;

  disable)
    [[ $# -eq 1 ]] || die "usage: disable <username>"
    id_of "$1"
    echo '[{ "op": "replace", "path": "/state", "value": "inactive" }]' > "$TMP/patch.json"
    call PATCH "$KRATOS/admin/identities/$ID" "$TMP/patch.json" >/dev/null
    failed=0; revoke_everything || failed=1
    log_change person.disable "$1" "$ID"
    [[ $failed == 0 ]] || die "$1 is inactive, but $NOT_REVOKED"
    echo "$1 is inactive; sessions ended and tokens revoked. Metrics, logs and Grafana follow within 5 minutes, Airflow within 15."
    echo "A local account in Grafana or Airflow is not affected."
    ;;

  enable)
    [[ $# -eq 1 ]] || die "usage: enable <username>"
    id_of "$1"
    echo '[{ "op": "replace", "path": "/state", "value": "active" }]' > "$TMP/patch.json"
    call PATCH "$KRATOS/admin/identities/$ID" "$TMP/patch.json" >/dev/null
    log_change person.enable "$1" "$ID"
    echo "$1 is active."
    ;;

  delete)
    [[ $# -eq 1 ]] || die "usage: delete <username>"
    id_of "$1"
    read -rp "Delete $1 for good? Type the username to confirm: " ok
    [[ $ok == "$1" ]] || die "nothing changed"
    revoke_everything || die "$1 was not deleted: $NOT_REVOKED"
    held
    change_roles "$ID" "" "$(held_by "$ID")"
    call DELETE "$KRATOS/admin/identities/$ID" >/dev/null
    log_change person.delete "$1" "$ID" "had: $(held_by "$ID")"
    echo "$1 deleted."
    ;;

  *)
    usage
    exit 1
    ;;
esac
