#!/usr/bin/env bash
# Makes the local Airflow account that iam-reconciler uses to read and make roles, or sets its password again.
# Run on sunny after scripts/16-ory-secrets.sh, while Airflow runs; again after a rebuild, after the loss of
# Airflow's database, and after changing the password. Nothing secret is printed or put on a command line.
#
# It works inside the api-server pod, because Airflow's API cannot create accounts here (SSO sign-in).
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
[[ $# -eq 0 ]] || { echo "Usage: scripts/23-airflow-reconciler-account.sh" >&2; exit 1; }
for c in jq kubectl; do command -v "$c" >/dev/null || die "$c is required"; done
FILE=$(cd "$(dirname "$0")/.." && pwd)/passwords.json
[[ -s $FILE ]] || die "$FILE is missing"
jq -e '.ory.iam_reconciler.airflow_password // "" | length >= 32' "$FILE" >/dev/null ||
  die "no password for iam-reconciler in $FILE; run scripts/16-ory-secrets.sh first"

code='
import sys

from airflow.providers.fab.auth_manager.cli_commands.utils import get_application_builder

NAME = "iam-reconciler"
password = sys.stdin.read().strip()
if len(password) < 32:
    sys.exit("no password received")
with get_application_builder() as appbuilder:
    sm = appbuilder.sm
    admin = sm.find_role("Admin")
    user = sm.find_user(username=NAME)
    if user is None:
        made = sm.add_user(NAME, "IAM", "reconciler", f"{NAME}@example.com", admin, password=password)
        if not made:
            sys.exit("Airflow did not create the account")
        print("RESULT created")
    else:
        if not sm.reset_password(user.id, password):
            sys.exit("Airflow did not set the password")
        user.roles = [admin]
        user.active = True
        if not sm.update_user(user):
            sys.exit("Airflow did not update the account")
        print("RESULT password set again")
    if not sm.auth_user_db(NAME, password, rotate_session_id=False):
        sys.exit("the account exists, but its password is refused")
'
out=$(jq -j '.ory.iam_reconciler.airflow_password' "$FILE" |
  kubectl -n airflow exec -i deploy/airflow-api-server -c api-server -- python -c "$code" 2>&1) ||
  die "$(tail -n 5 <<< "$out")"
result=$(sed -n 's/^RESULT //p' <<< "$out")
[[ -n $result ]] || die "unexpected answer: $(tail -n 5 <<< "$out")"
echo "Airflow account iam-reconciler: $result. It is an Airflow Admin and can sign in on the LAN name only."
