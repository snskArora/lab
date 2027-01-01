#!/usr/bin/env bash
# Makes the tables of sso-ui in the database sso_ui: the change log, where sso-ui can add and read entries only,
# and the custom roles with the last check of every role, which it can change.
# Run on sunny once Flux has made the database, and again after a rebuild. Running it again keeps what is there.
#
# The change log belongs to postgres, so sso-ui can never change, delete or backdate an entry. Every row records
# which database role wrote it: sso_ui for the pages, postgres for scripts/17-sso-users.sh.
set -euo pipefail

NS=databases
die() { echo "ERROR: $*" >&2; exit 1; }
[[ $# -eq 0 ]] || { echo "Usage: scripts/22-sso-change-log.sh" >&2; exit 1; }
command -v kubectl >/dev/null || die "kubectl is required"

pod=$(kubectl -n "$NS" get pod -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || true
[[ -n $pod ]] || die "no primary Postgres pod found in namespace $NS"
pg() { kubectl -n "$NS" exec -i "$pod" -c postgres -- psql -U postgres -X -q -v ON_ERROR_STOP=1 "$@"; }

[[ $(pg -At <<< "select count(*) from pg_database where datname = 'sso_ui'") == 1 && $(pg -At <<< "select count(*) from pg_roles where rolname = 'sso_ui'") == 1 ]] ||
  die "the database or the role sso_ui does not exist yet. Wait for Flux: kubectl -n $NS get database pg-sso-ui"

pg -d sso_ui <<'SQL'
set client_min_messages = warning;
begin;
revoke temporary on database sso_ui from public;
revoke all on schema public from public;
grant usage on schema public to sso_ui;
create table if not exists public.change_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  written_by name not null default current_user,
  actor text not null check (length(actor) <= 200),
  actor_id text not null default '' check (length(actor_id) <= 64),
  action text not null check (length(action) <= 64),
  person text not null default '' check (length(person) <= 200),
  person_id text not null default '' check (length(person_id) <= 64),
  detail text not null default '' check (length(detail) <= 20000)
);
create index if not exists change_log_person on public.change_log (person_id, id desc);
create index if not exists change_log_actor on public.change_log (actor_id, id desc);
revoke all on public.change_log from public, sso_ui;
grant select, insert (actor, actor_id, action, person, person_id, detail) on public.change_log to sso_ui;
create table if not exists public.custom_role (
  name text primary key check (length(name) <= 64),
  app text not null,
  title text not null check (length(title) <= 200),
  base text not null,
  permissions jsonb not null check (jsonb_typeof(permissions) = 'array'),
  changed_at timestamptz not null default now()
);
create table if not exists public.role_check (
  name text primary key,
  print text not null,
  ok boolean not null,
  reason text not null default '',
  checked_at timestamptz not null default now()
);
revoke all on public.custom_role, public.role_check from public, sso_ui;
grant select, insert, update, delete on public.custom_role, public.role_check to sso_ui;
commit;
SQL

ok=$(pg -d sso_ui -At <<'SQL'
select (select r.rolname = 'postgres' from pg_database d join pg_roles r on r.oid = d.datdba where d.datname = 'sso_ui')
  and (select tableowner = 'postgres' from pg_tables where schemaname = 'public' and tablename = 'change_log')
  and has_table_privilege('sso_ui', 'public.change_log', 'select')
  and has_column_privilege('sso_ui', 'public.change_log', 'detail', 'insert')
  and not has_column_privilege('sso_ui', 'public.change_log', 'at', 'insert')
  and not has_column_privilege('sso_ui', 'public.change_log', 'written_by', 'insert')
  and not has_any_column_privilege('sso_ui', 'public.change_log', 'update')
  and not has_table_privilege('sso_ui', 'public.change_log', 'delete, truncate, references, trigger')
  and has_table_privilege('sso_ui', 'public.custom_role', 'select') and has_table_privilege('sso_ui', 'public.custom_role', 'delete')
  and has_table_privilege('sso_ui', 'public.role_check', 'update') and has_table_privilege('sso_ui', 'public.role_check', 'insert')
  and not has_schema_privilege('sso_ui', 'public', 'create')
  and not exists (select from pg_roles r where r.rolname = 'sso_ui' and (rolsuper or rolcreaterole or rolcreatedb or rolbypassrls))
  and not exists (select from pg_auth_members m join pg_roles r on r.oid = m.member where r.rolname = 'sso_ui');
SQL
)
[[ $ok == t ]] || die "the tables exist, but sso-ui can do more or less with them than it should"
echo "The tables are ready. Change log entries: $(pg -d sso_ui -At <<< 'select count(*) from public.change_log') (sso-ui can only add and read). Custom roles: $(pg -d sso_ui -At <<< 'select count(*) from public.custom_role')"
