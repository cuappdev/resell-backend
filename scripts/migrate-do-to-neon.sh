#!/usr/bin/env bash
# Copy the old DigitalOcean Postgres into a Neon branch, then bring it up to
# the current schema with the repo's TypeORM migrations.
#
#   ./scripts/migrate-do-to-neon.sh            # interactive, asks before wiping
#   ./scripts/migrate-do-to-neon.sh --dry-run  # preflight + row counts only
#
# Connection URLs (first one set wins; .env is read for the DO_/NEON_ names):
#   source: SOURCE_DATABASE_URL, DO_PROD_DATABASE_URL
#   target: TARGET_DATABASE_URL, NEON_TARGET_DATABASE_URL
# The target must be a Neon *direct* (unpooled) URL.
#
# What it does:
#   1. Preflight: tools, versions, connectivity, pending migrations.
#   2. Backs up the target (pg_dump -Fc) to BACKUP_DIR (default ../db-backups).
#   3. Dumps the source to BACKUP_DIR.
#   4. Drops and recreates the target's public schema, restores the source
#      dump into it in a single transaction.
#   5. Runs `npm run db:migrate` against the target.
#   6. Compares per-table row counts between source and target.
#
# The target's existing data is REPLACED. Stop writes to the old backend
# before running this for the real cutover, or anything written after the
# dump is lost.

set -euo pipefail

DRY_RUN=false
SKIP_MIGRATE=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --skip-migrate) SKIP_MIGRATE=true ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

cd "$(dirname "$0")/.."

# Read a single key from .env without sourcing the whole file.
env_file_value() {
  [ -f .env ] || return 0
  grep -E "^$1=" .env | tail -n1 | cut -d= -f2- | sed -E 's/^["'\'']//; s/["'\'']$//'
}

SOURCE_URL="${SOURCE_DATABASE_URL:-${DO_PROD_DATABASE_URL:-$(env_file_value DO_PROD_DATABASE_URL)}}"
TARGET_URL="${TARGET_DATABASE_URL:-${NEON_TARGET_DATABASE_URL:-$(env_file_value NEON_TARGET_DATABASE_URL)}}"
BACKUP_DIR="${BACKUP_DIR:-../db-backups}"

die() { echo "ERROR: $*" >&2; exit 1; }
mask() { printf '%s' "$1" | sed -E 's#(://[^:/@]+):[^@]*@#\1:***@#; s#\?.*##'; }
host_of() { printf '%s' "$1" | sed -E 's#^[a-z]+://([^@]*@)?([^:/?]+).*#\2#'; }
q() { psql "$1" -X -v ON_ERROR_STOP=1 -At -c "$2"; }

[ -n "$SOURCE_URL" ] || die "No source URL. Set SOURCE_DATABASE_URL or DO_PROD_DATABASE_URL."
[ -n "$TARGET_URL" ] || die "No target URL. Set TARGET_DATABASE_URL or NEON_TARGET_DATABASE_URL."
[ "$SOURCE_URL" != "$TARGET_URL" ] || die "Source and target are the same database."
case "$TARGET_URL" in
  *-pooler.*) die "Target is a pooled Neon URL. Use the direct (unpooled) URL for dump/restore and migrations." ;;
esac

for tool in pg_dump pg_restore psql npm; do
  command -v "$tool" >/dev/null || die "$tool not found on PATH."
done

echo "== Preflight"
SRC_VER=$(q "$SOURCE_URL" "SHOW server_version_num") || die "Cannot connect to source."
TGT_VER=$(q "$TARGET_URL" "SHOW server_version_num") || die "Cannot connect to target."
DUMP_MAJOR=$(pg_dump --version | sed -E 's/[^0-9]*([0-9]+).*/\1/')
for v in "$SRC_VER" "$TGT_VER"; do
  [ "$DUMP_MAJOR" -ge $((v / 10000)) ] || die "pg_dump $DUMP_MAJOR is older than server $((v / 10000)). Install a newer client."
done

echo "Source: $(mask "$SOURCE_URL")  (Postgres $((SRC_VER / 10000)))"
echo "Target: $(mask "$TARGET_URL")  (Postgres $((TGT_VER / 10000)))"
echo "Backups: $BACKUP_DIR"

TABLES_SQL="SELECT quote_ident(table_name) FROM information_schema.tables
            WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY 1"

# Prints "table<TAB>rowcount" for every public table.
row_counts() {
  local url="$1" t
  for t in $(q "$url" "$TABLES_SQL"); do
    printf '%s\t%s\n' "$t" "$(q "$url" "SELECT count(*) FROM public.$t")"
  done
}

LAST_SRC_MIGRATION=$(q "$SOURCE_URL" "SELECT name FROM migrations ORDER BY timestamp DESC, id DESC LIMIT 1" 2>/dev/null || echo "(no migrations table)")
TARGET_TABLES=$(q "$TARGET_URL" "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'")
echo "Source latest recorded migration: $LAST_SRC_MIGRATION"
echo "Target currently has $TARGET_TABLES public tables (these will be replaced)."

if $DRY_RUN; then
  echo
  echo "== Source row counts"
  row_counts "$SOURCE_URL" | column -t -s $'\t'
  echo
  echo "Dry run: nothing was changed."
  exit 0
fi

TARGET_HOST=$(host_of "$TARGET_URL")
echo
echo "This REPLACES everything in the public schema of:"
echo "    $TARGET_HOST"
read -r -p "Type the target host to continue: " CONFIRM
[ "$CONFIRM" = "$TARGET_HOST" ] || die "Confirmation did not match. Nothing changed."

umask 077
mkdir -p "$BACKUP_DIR"
STAMP=$(date +"%Y%m%d_%H%M%S")
TARGET_BACKUP="$BACKUP_DIR/neon_before_import_${STAMP}.dump"
SOURCE_DUMP="$BACKUP_DIR/do_source_${STAMP}.dump"

echo
echo "== 1/5 Backing up target -> $TARGET_BACKUP"
pg_dump "$TARGET_URL" -Fc --no-owner --no-privileges -f "$TARGET_BACKUP"

echo "== 2/5 Dumping source -> $SOURCE_DUMP"
pg_dump "$SOURCE_URL" -Fc --no-owner --no-privileges -f "$SOURCE_DUMP"

rollback_hint() {
  echo >&2
  echo "The target may be partially changed. To put back its previous contents:" >&2
  echo "  psql \"\$TARGET_DATABASE_URL\" -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;'" >&2
  echo "  pg_restore --no-owner --no-privileges --single-transaction -d \"\$TARGET_DATABASE_URL\" $TARGET_BACKUP" >&2
}
trap rollback_hint ERR

echo "== 3/5 Replacing target schema with source dump"
q "$TARGET_URL" "DROP SCHEMA public CASCADE; CREATE SCHEMA public;" >/dev/null
pg_restore --no-owner --no-privileges --single-transaction --exit-on-error \
  -d "$TARGET_URL" "$SOURCE_DUMP"

if $SKIP_MIGRATE; then
  echo "== 4/5 Skipping migrations (--skip-migrate)"
else
  echo "== 4/5 Running migrations on target"
  # Explicit env wins over .env / .env.local in src/utils/loadEnv.ts.
  DATABASE_URL="$TARGET_URL" DATABASE_URL_UNPOOLED="$TARGET_URL" npm run --silent db:migrate
fi
trap - ERR

echo "== 5/5 Comparing row counts (source vs target)"
SRC_COUNTS=$(row_counts "$SOURCE_URL")
TGT_COUNTS=$(row_counts "$TARGET_URL")
DIFFS=0
{
  printf 'table\tsource\ttarget\tnote\n'
  while IFS=$'\t' read -r t n; do
    m=$(printf '%s\n' "$TGT_COUNTS" | awk -F'\t' -v t="$t" '$1 == t { print $2 }')
    note=""
    if [ -z "$m" ]; then m="-"; note="missing in target"; DIFFS=$((DIFFS + 1))
    elif [ "$t" = "migrations" ]; then [ "$m" = "$n" ] || note="+$((m - n)) applied"
    elif [ "$m" != "$n" ]; then note="DIFFERS"; DIFFS=$((DIFFS + 1)); fi
    printf '%s\t%s\t%s\t%s\n' "$t" "$n" "$m" "$note"
  done <<< "$SRC_COUNTS"
  while IFS=$'\t' read -r t m; do
    printf '%s\n' "$SRC_COUNTS" | awk -F'\t' -v t="$t" '$1 == t { f = 1 } END { exit !f }' ||
      printf '%s\t%s\t%s\t%s\n' "$t" "-" "$m" "new in target"
  done <<< "$TGT_COUNTS"
} | column -t -s $'\t'

echo
if [ "$DIFFS" -gt 0 ]; then
  echo "$DIFFS table(s) differ. Migrations can legitimately change counts"
  echo "(e.g. the integrity cleanup removes orphaned rows); check each one."
fi
echo "Done. Target backup: $TARGET_BACKUP"
echo "Embeddings were cleared by ClearUseEmbeddings if it ran; refill with:"
echo "  DATABASE_URL=<target> npm run embeddings:backfill"
