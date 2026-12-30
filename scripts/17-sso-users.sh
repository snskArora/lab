#!/usr/bin/env bash
# People in the SSO (Ory Kratos): add, list, groups, password link, sign-out, lost TOTP, disable, delete.
# Run on sunny. Guide: runbooks/sso-users-and-roles.md
#
# Kratos' and Hydra's admin APIs have no route on any Gateway. This script reaches them through a
# kubectl port-forward that lives only while the script runs, so whoever can run it needs cluster
# access, not an SSO login.
set -euo pipefail

NS=ory
# Port-forwards listen on a random loopback address, so that a page open in a browser cannot find them
# (other programs running on this machine still can).
ADDR="127.$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1))"
GROUPS_RE='^[a-z0-9][a-z0-9-]{0,31}(,[a-z0-9][a-z0-9-]{0,31})*$'
USER_RE='^[a-z0-9][a-z0-9._-]{2,31}$'

usage() {
  cat <<'USAGE'
Usage: scripts/17-sso-users.sh <command>

  list [--no-groups]                     everyone, or only people without a group: username, state, TOTP, GitHub, groups
  show <username>                        one person in detail
  add <username> --email <email> --groups <g1,g2> [--name <name>] [--github-id <numeric id>]
  groups <username> [--add <g1,g2>] [--remove <g1,g2>]
  password-link <username>               one-time link (1 hour) to set a new password
  signout <username> | --all             end sessions and revoke tokens, account stays active
  reset-totp <username>                  delete a lost TOTP and end their sessions
  disable <username>                     switch off, end sessions, revoke tokens
  enable <username>
  delete <username>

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

check_groups() {
  [[ -z $1 || $1 =~ $GROUPS_RE ]] || die "not a valid group list: '$1' (names of lowercase letters, digits and dashes, separated by single commas)"
}

describe() { # one identity JSON on stdin
  jq -r '"username: \(.traits.username)",
         "name:     \(.traits.name // "")",
         "email:    \(.traits.email)\(if (.metadata_public // {} | has("email_verified") | not) then " (set by the admin)" elif .metadata_public.email_verified == .traits.email then " (verified)" else " (NOT verified)" end)",
         "id:       \(.id)",
         "state:    \(.state)",
         "groups:   \((.metadata_public.groups // []) | join(", "))",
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
    [[ $# -eq 0 || ($# -eq 1 && $1 == --no-groups) ]] || die "usage: list [--no-groups]"
    all_identities
    invites=$(jq '[.[] | select(.state == "inactive" and (.traits.username | startswith("invite-")))] | length' "$TMP/all.json")
    printf '%-20s %-9s %-13s %-11s %s\n' USERNAME STATE TOTP GITHUB GROUPS
    for id in $(jq -r --arg only "${1:-}" 'sort_by(.traits.username) | .[]
        | select((.state == "inactive" and (.traits.username | startswith("invite-"))) | not)
        | select($only == "" or ((.metadata_public.groups // []) | length == 0)) | .id' "$TMP/all.json"); do
      call GET "$KRATOS/admin/identities/$id" |
        jq -r '[.traits.username, .state,
                (if (.credentials // {}) | has("totp") then "enrolled" else "NOT enrolled" end),
                (if (.credentials.oidc.identifiers // []) | length > 0 then "linked" else "-" end),
                ((.metadata_public.groups // []) | join(","))] | @tsv' |
        awk -F'\t' '{ printf "%-20s %-9s %-13s %-11s %s\n", $1, $2, $3, $4, $5 }'
    done
    echo "Invite links not used yet, expired ones included: $invites (https://auth.sanskararora.in/invites)"
    ;;

  show)
    [[ $# -eq 1 ]] || die "usage: show <username>"
    id_of "$1"
    call GET "$KRATOS/admin/identities/$ID" | describe
    ;;

  add)
    [[ $# -ge 1 ]] || die "usage: add <username> --email <email> --groups <g1,g2> [--name <name>] [--github-id <id>]"
    username=$1; shift
    email="" name="" groups="" github=""
    while [[ $# -gt 0 ]]; do
      case $1 in
        --email) need "$@"; email=$2; shift 2 ;;
        --name) need "$@"; name=$2; shift 2 ;;
        --groups) need "$@"; groups=$2; shift 2 ;;
        --github-id) need "$@"; github=$2; shift 2 ;;
        *) die "unknown option $1" ;;
      esac
    done
    [[ $username =~ $USER_RE ]] || die "username: 3 to 32 of lowercase letters, digits, dot, dash, underscore; starts with a letter or digit"
    [[ $email =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "--email is required"
    [[ -n $groups ]] || die "--groups is required (a person with no group can open nothing)"
    check_groups "$groups"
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
    call GET "$KRATOS/admin/identities/$ID" | describe
    echo
    if [[ -n $github ]]; then
      echo "They can sign in with GitHub now. For a password as well: $0 password-link $username"
    else
      echo "Next: $0 password-link $username"
    fi
    echo "Nothing opens for them until they enrol TOTP on the settings page."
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
    echo "Metrics and logs follow within 5 minutes. Grafana locks out a person without any of its groups just as fast,"
    echo "but a changed role arrives at their next sign-in; to force that now: scripts/17-sso-users.sh signout $username"
    echo "Airflow follows within 15 minutes, for roles too."
    ;;

  password-link)
    [[ $# -eq 1 ]] || die "usage: password-link <username>"
    id_of "$1"
    [[ -t 1 ]] || die "refusing to write a login link to a file or pipe; run this in a terminal"
    jq -n --arg id "$ID" '{ identity_id: $id, expires_in: "1h" }' > "$TMP/link.json"
    call POST "$KRATOS/admin/recovery/link" "$TMP/link.json" > "$TMP/linkout.json"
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
    revoke_everything || die "the TOTP is deleted, but $NOT_REVOKED"
    echo "TOTP deleted and sessions ended. Until they enrol a new one, nothing opens for them."
    ;;

  signout)
    [[ $# -eq 1 ]] || die "usage: signout <username> | --all"
    if [[ $1 == --all ]]; then
      all_identities
      failed=0
      for ID in $(jq -r '.[].id' "$TMP/all.json"); do revoke_everything || failed=1; done
      [[ $failed == 0 ]] || die "$NOT_REVOKED"
      echo "Everyone is signed out: sessions ended and tokens revoked. Metrics, logs and Grafana follow within 5 minutes, Airflow within 15."
    else
      id_of "$1"
      revoke_everything || die "$NOT_REVOKED"
      echo "$1 is signed out everywhere: sessions ended and tokens revoked. Metrics, logs and Grafana follow within 5 minutes, Airflow within 15."
    fi
    ;;

  disable)
    [[ $# -eq 1 ]] || die "usage: disable <username>"
    id_of "$1"
    echo '[{ "op": "replace", "path": "/state", "value": "inactive" }]' > "$TMP/patch.json"
    call PATCH "$KRATOS/admin/identities/$ID" "$TMP/patch.json" >/dev/null
    revoke_everything || die "$1 is inactive, but $NOT_REVOKED"
    echo "$1 is inactive; sessions ended and tokens revoked. Metrics, logs and Grafana follow within 5 minutes, Airflow within 15."
    echo "A local account in Grafana or Airflow is not affected."
    ;;

  enable)
    [[ $# -eq 1 ]] || die "usage: enable <username>"
    id_of "$1"
    echo '[{ "op": "replace", "path": "/state", "value": "active" }]' > "$TMP/patch.json"
    call PATCH "$KRATOS/admin/identities/$ID" "$TMP/patch.json" >/dev/null
    echo "$1 is active."
    ;;

  delete)
    [[ $# -eq 1 ]] || die "usage: delete <username>"
    id_of "$1"
    read -rp "Delete $1 for good? Type the username to confirm: " ok
    [[ $ok == "$1" ]] || die "nothing changed"
    revoke_everything || die "$1 was not deleted: $NOT_REVOKED"
    call DELETE "$KRATOS/admin/identities/$ID" >/dev/null
    echo "$1 deleted."
    ;;

  *)
    usage
    exit 1
    ;;
esac
