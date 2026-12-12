#!/usr/bin/env bash
# MEDFLOW — restore an encrypted MED backup into a NEW Supabase project.
# Never point this at production: restore into a fresh project, check it,
# then switch over deliberately.
#
# Usage:
#   scripts/restore.sh <backup.tar.gz.age> <age-identity-file> "<TARGET_DB_URL>"
#   scripts/restore.sh --verify-only <backup.tar.gz.age> <age-identity-file>
#
# Follows Supabase's "Backup and Restore using the CLI" restore steps.
set -Eeuo pipefail
umask 077

VERIFY_ONLY=0
if [[ "${1:-}" == "--verify-only" ]]; then VERIFY_ONLY=1; shift; fi

BACKUP="${1:?backup file}"
IDENTITY="${2:?age identity (private key) file}"
TARGET="${3:-}"
(( VERIFY_ONLY == 1 )) || [[ -n "$TARGET" ]] || { echo "target DB URL required" >&2; exit 2; }

case "$TARGET" in
  *acdgbqikklptlfdaqmvd*)
    echo "Refusing: target looks like the production MED project." >&2; exit 3 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

echo "== Decrypting"
age -d -i "$IDENTITY" "$BACKUP" | tar -C "$WORK" -xzf -
DIR="$(find "$WORK" -mindepth 1 -maxdepth 1 -type d -name 'med-*' | head -1)"
[[ -n "$DIR" ]] || { echo "unexpected archive layout" >&2; exit 1; }

echo "== Verifying checksums"
( cd "$DIR" && sha256sum -c SHA256SUMS )
cat "$DIR/MANIFEST.txt"

if (( VERIFY_ONLY == 1 )); then
  echo "Verify-only: archive decrypts and checksums match."
  exit 0
fi

read -r -p "Restore into the target above? This overwrites data there. Type RESTORE: " ok
[[ "$ok" == "RESTORE" ]] || { echo "Cancelled."; exit 1; }

echo "== Restoring"
psql \
  --single-transaction \
  --variable ON_ERROR_STOP=1 \
  --file "$DIR/roles.sql" \
  --file "$DIR/schema.sql" \
  --command 'SET session_replication_role = replica' \
  --file "$DIR/data.sql" \
  --dbname "$TARGET"

echo "== Restoring migration history"
psql \
  --single-transaction \
  --variable ON_ERROR_STOP=1 \
  --file "$DIR/history_schema.sql" \
  --file "$DIR/history_data.sql" \
  --dbname "$TARGET"

echo "== Quick check"
psql --dbname "$TARGET" -Atc \
  "select table_schema, count(*) from information_schema.tables
   where table_schema not in ('pg_catalog','information_schema')
   group by 1 order by 1;"
psql --dbname "$TARGET" -Atc "select count(*) as auth_users from auth.users;"
echo "Done. Re-enable non-default extensions, webhooks and Realtime publications if used, and reset custom LOGIN role passwords."
