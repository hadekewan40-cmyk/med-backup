#!/usr/bin/env bash
# MEDFLOW — encrypted logical backup of the Supabase "MED" database.
#
# Follows Supabase's official "Backup and Restore using the CLI" guide:
# roles.sql + schema.sql + data.sql (+ migration history), produced by
# `supabase db dump`, which filters Supabase-managed internals so the
# files restore cleanly into a fresh Supabase project.
#
# The plaintext never leaves the runner: files are checked, bundled,
# then encrypted with `age` to a PUBLIC key. The private key is kept
# offline by the owner, so nobody with access to the stored backups
# (GitHub, the bucket, a leaked token) can read patient data.
#
# Required env:
#   SUPABASE_DB_URL        Session-pooler connection string (port 5432).
#   BACKUP_AGE_RECIPIENT   age public key, starts with "age1".
# Optional env:
#   OUT_DIR                Where the encrypted file is written (default ./out).
#   MIN_DATA_BYTES         Fail if data.sql is smaller (default 1024).
#   EXPECT_SCHEMAS         Space-separated schemas that must appear in schema.sql.
#   QUIET                  1 = keep logs minimal (for a public repository).
set -Eeuo pipefail
umask 077

: "${SUPABASE_DB_URL:?SUPABASE_DB_URL is not set}"
: "${BACKUP_AGE_RECIPIENT:?BACKUP_AGE_RECIPIENT is not set}"
OUT_DIR="${OUT_DIR:-./out}"
MIN_DATA_BYTES="${MIN_DATA_BYTES:-1024}"
EXPECT_SCHEMAS="${EXPECT_SCHEMAS:-clinical identity billing org}"

case "$BACKUP_AGE_RECIPIENT" in
  age1*) ;;
  *) echo "BACKUP_AGE_RECIPIENT must be an age public key (age1...)" >&2; exit 2 ;;
esac

for bin in supabase age tar sha256sum gzip; do
  command -v "$bin" >/dev/null || { echo "missing tool: $bin" >&2; exit 2; }
done

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
DUMP="$WORK/med-$STAMP"
mkdir -p "$DUMP" "$OUT_DIR"

echo "== Dumping roles"
supabase db dump --db-url "$SUPABASE_DB_URL" -f "$DUMP/roles.sql" --role-only

echo "== Dumping schema"
supabase db dump --db-url "$SUPABASE_DB_URL" -f "$DUMP/schema.sql"

echo "== Dumping data"
supabase db dump --db-url "$SUPABASE_DB_URL" -f "$DUMP/data.sql" \
  --use-copy --data-only \
  -x "storage.buckets_vectors" -x "storage.vector_indexes"

echo "== Dumping migration history"
supabase db dump --db-url "$SUPABASE_DB_URL" -f "$DUMP/history_schema.sql" \
  --schema supabase_migrations
supabase db dump --db-url "$SUPABASE_DB_URL" -f "$DUMP/history_data.sql" \
  --use-copy --data-only --schema supabase_migrations

echo "== Sanity checks"
fail=0
for f in roles.sql schema.sql data.sql history_schema.sql history_data.sql; do
  [[ -s "$DUMP/$f" ]] || { echo "empty or missing: $f" >&2; fail=1; }
done
data_bytes=$(stat -c %s "$DUMP/data.sql" 2>/dev/null || echo 0)
if (( data_bytes < MIN_DATA_BYTES )); then
  echo "data.sql is only $data_bytes bytes (< $MIN_DATA_BYTES)" >&2; fail=1
fi
for s in $EXPECT_SCHEMAS; do
  grep -qE "CREATE TABLE (IF NOT EXISTS )?\"?${s}\"?\." "$DUMP/schema.sql" \
    || { echo "schema.sql has no tables for schema: $s" >&2; fail=1; }
done
grep -qE '^COPY "?auth"?\."?users"? ' "$DUMP/data.sql" \
  || { echo "data.sql has no auth.users data block" >&2; fail=1; }
(( fail == 0 )) || { echo "Sanity checks failed; not producing a backup." >&2; exit 1; }

{
  echo "created_utc=$STAMP"
  echo "source=supabase db dump ($(supabase --version 2>/dev/null | head -1))"
  echo "tables_in_schema=$(grep -cE '^CREATE TABLE' "$DUMP/schema.sql")"
  echo "copy_blocks_in_data=$(grep -c '^COPY ' "$DUMP/data.sql")"
} > "$DUMP/MANIFEST.txt"
( cd "$DUMP" && sha256sum ./*.sql > SHA256SUMS )

echo "== Bundling and encrypting"
ARCHIVE="$OUT_DIR/med-$STAMP.tar.gz.age"
tar -C "$WORK" -czf - "med-$STAMP" | age -r "$BACKUP_AGE_RECIPIENT" -o "$ARCHIVE"

# The encrypted file must be non-trivial and start with the age header.
head -c 21 "$ARCHIVE" | grep -q 'age-encryption.org/v1' \
  || { echo "output is not an age file" >&2; exit 1; }

sha256sum "$ARCHIVE" > "$ARCHIVE.sha256"
if [[ "${QUIET:-0}" != "1" ]]; then cat "$DUMP/MANIFEST.txt"; fi
echo "encrypted_bytes=$(stat -c %s "$ARCHIVE")"
if [[ -n "${GITHUB_ENV:-}" ]]; then echo "BACKUP_FILE=$ARCHIVE" >> "$GITHUB_ENV"; fi
echo "Done: $ARCHIVE"
