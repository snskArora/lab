#!/usr/bin/env bash
# One-time move of today's groups (Kratos) to roles (Keto). Run on sunny once the new sso-ui is live and
# before the apps switch. It only adds, after asking, and then checks everybody's result.
# Afterwards, roles are changed with scripts/17-sso-users.sh.
set -euo pipefail

NS=ory
ADDR="127.$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1))"
# What each group gives today. admins is filled by sso-ui itself. koshpal stays on groups.
MEANING='{ "grafana": ["grafana.view"], "airflow": ["airflow.trigger"], "metrics": ["metrics.read"], "logs": ["logs.read"] }'

die() { echo "ERROR: $*" >&2; exit 1; }
for c in jq kubectl curl; do command -v "$c" >/dev/null || die "$c is required"; done

TMP=$(mktemp -d)
PIDS=()
cleanup() {
  local pid
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT
umask 077

forward() { # forward <service> <port>: sets URL
  local log="$TMP/pf-$1.log" port=""
  kubectl -n "$NS" port-forward --address "$ADDR" "svc/$1" ":$2" > "$log" 2>&1 &
  PIDS+=($!)
  for _ in $(seq 75); do
    port=$(sed -n "s/^Forwarding from ${ADDR//./\\.}:\([0-9]*\).*/\1/p" "$log" | head -n1)
    [[ -n $port ]] && { URL="http://$ADDR:$port"; return 0; }
    sleep 0.2
  done
  die "could not reach $NS/$1: $(tr '\n' ' ' < "$log")"
}
call() { curl -sS --fail-with-body --max-time 20 -H 'Content-Type: application/json' "$@"; }

forward kratos-admin 80; KRATOS=$URL
forward keto-read 80; READ=$URL
forward keto-write 80; WRITE=$URL
forward sso-ui 3001
call "$URL/roles" > "$TMP/live.json" || die "sso-ui has no role list: the new version is not live yet"
jq '[.apps[].roles[].name]' "$TMP/live.json" > "$TMP/roles.json"
call "$KRATOS/admin/identities?page_size=500" > "$TMP/people.json" || die "Kratos did not answer"
[[ $(jq length "$TMP/people.json") -lt 500 ]] || die "500 or more people: this script needs paging first"

for ns in Role Bundle; do
  call "$READ/relation-tuples?namespace=$ns&page_size=1000" > "$TMP/$ns.json" || die "Keto did not answer"
  [[ -z $(jq -r '.next_page_token // ""' "$TMP/$ns.json") ]] || die "more than 1000 entries: this script is for the first move only"
done
jq -s 'map(.relation_tuples[]?)' "$TMP/Role.json" "$TMP/Bundle.json" > "$TMP/have.json"
jq -e --slurpfile r "$TMP/roles.json" '[.[] | select(.subject_set.namespace == "Bundle" and .subject_set.object == "admins") | .object] as $a | ($r[0] - $a) == []' "$TMP/have.json" >/dev/null ||
  die "the bundle admins does not hold every role yet: see kubectl -n ory logs deploy/sso-ui"

jq -n --argjson m "$MEANING" --slurpfile p "$TMP/people.json" --slurpfile r "$TMP/roles.json" --slurpfile h "$TMP/have.json" '
  ($m + { admins: $r[0] }) as $gives
  | ([$m[][]] - $r[0]) as $bad | if $bad != [] then error("not a live role: \($bad | join(", "))") else . end
  | [$m | to_entries[] | .key as $g | .value[] | { namespace: "Role", object: ., relation: "members", subject_set: { namespace: "Bundle", object: $g, relation: "members" } }]
    + [$p[0][] | .id as $id | (.metadata_public.groups // [])[] | select($gives[.]) | { namespace: "Bundle", object: ., relation: "members", subject_set: { namespace: "User", object: $id, relation: "" } }]
  | . - $h[0] | map({ action: "insert", relation_tuple: . })' > "$TMP/patch.json" || die "nothing was changed"

jq -r --argjson m "$MEANING" '.[] | .traits.username as $u | ((.metadata_public.groups // []) - ($m | keys) - ["admins"])[] | "note: the group \(.) of \($u) stays a group only"' "$TMP/people.json"
if [[ $(jq length "$TMP/patch.json") -gt 0 ]]; then
  echo "To add:"
  jq -r --slurpfile p "$TMP/people.json" '($p[0] | map({ key: .id, value: .traits.username }) | from_entries) as $n | .[].relation_tuple
    | if .namespace == "Role" then "  bundle \(.subject_set.object) gets the role \(.object)" else "  \($n[.subject_set.object]) gets the bundle \(.object)" end' "$TMP/patch.json"
  read -rp "Add these? [y/N] " ok
  [[ $ok == y || $ok == Y ]] || die "nothing changed"
  call -X PATCH "$WRITE/admin/relation-tuples" --data-binary "@$TMP/patch.json" >/dev/null || die "Keto refused the change; nothing was added"
fi

# Ask Keto what sso-ui asks it, for every person and role.
wrong=0
while IFS=$'\t' read -r id name; do
  jq --arg id "$id" '{ tuples: map({ namespace: "Role", object: ., relation: "members", subject_set: { namespace: "User", object: $id, relation: "" } }) }' "$TMP/roles.json" > "$TMP/ask.json"
  call "$READ/relation-tuples/batch/check" --data-binary "@$TMP/ask.json" > "$TMP/answer.json" || die "Keto could not answer for $name"
  jq -e --slurpfile r "$TMP/roles.json" '(.results | length) == ($r[0] | length) and all(.results[]; (.error // "") == "")' "$TMP/answer.json" >/dev/null || die "Keto could not answer for $name"
  got=$(jq -r --slurpfile r "$TMP/roles.json" '[.results | to_entries[] | select(.value.allowed) | $r[0][.key]] | sort | join(" ")' "$TMP/answer.json")
  need=$(jq -r --arg id "$id" --argjson m "$MEANING" --slurpfile r "$TMP/roles.json" '($m + { admins: $r[0] }) as $g | [.[] | select(.id == $id) | (.metadata_public.groups // [])[] | $g[.] // [] | .[]] | unique | join(" ")' "$TMP/people.json")
  if [[ $got == "$need" ]]; then echo "ok     $name: ${got:-no roles}"; else echo "DIFFERENT  $name: has '${got}', the groups gave '${need}'"; wrong=1; fi
done < <(jq -r '.[] | select(.traits.username | startswith("invite-") | not) | [.id, .traits.username] | @tsv' "$TMP/people.json")
[[ $wrong == 0 ]] || die "roles and groups differ for the people marked above. Expected only if roles were already changed by hand"
echo "Everyone has the same access through roles as through groups."
