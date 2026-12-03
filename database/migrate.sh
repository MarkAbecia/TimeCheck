#!/usr/bin/env bash
# Applies database/supabase/migrations to a hosted Supabase project that several apps share (ADR 0010).
# `supabase db push` keeps one history per project and refuses when another app has pushed migrations it doesn't know,
# so each app records its own history in platform.schema_migrations, keyed by app.
#
#   DATABASE_URL=postgresql://postgres.<ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/postgres ./database/migrate.sh
#
# Use the session pooler (port 5432). GitHub runners have no IPv6, and the direct db.<ref>.supabase.co host is IPv6 only.
# Each file runs in one transaction together with its history row, so a failed file leaves nothing half-applied.
set -euo pipefail

APP=timecheck
DIR="$(cd "$(dirname "$0")" && pwd)/supabase/migrations"
: "${DATABASE_URL:?set DATABASE_URL}"
psql_() { psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -X "$@"; }

psql_ <<SQL
create schema if not exists platform;
create table if not exists platform.schema_migrations (
  app text not null,
  version text not null,
  applied_at timestamptz not null default now(),
  primary key (app, version)
);
alter table platform.schema_migrations enable row level security;
revoke all on platform.schema_migrations from public;

-- A project migrated with \`supabase db push\` before this runner existed: take over that history, once.
do \$\$
begin
  if to_regclass('supabase_migrations.schema_migrations') is not null
     and not exists (select 1 from platform.schema_migrations where app = '$APP') then
    insert into platform.schema_migrations (app, version)
    select '$APP', version from supabase_migrations.schema_migrations on conflict do nothing;
  end if;
end \$\$;
SQL

applied="$(psql_ -At -c "select version from platform.schema_migrations where app = '$APP'")"

count=0
for file in "$DIR"/*.sql; do
  version="$(basename "$file" | cut -d_ -f1)"
  grep -qx "$version" <<<"$applied" && continue
  echo "applying $(basename "$file")"
  { cat "$file"; echo; echo "insert into platform.schema_migrations (app, version) values ('$APP', '$version');"; } |
    psql_ --single-transaction -f -
  count=$((count + 1))
done
echo "$count migration(s) applied for $APP"
