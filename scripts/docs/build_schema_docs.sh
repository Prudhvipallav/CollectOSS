#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Generate the database schema reference that the docs build includes
# (docs/source/schema/generated). It creates an empty CollectOSS database the
# same way a new install does, then has tbls document it: one page and diagram
# per table, plus the slices ("viewpoints") defined in scripts/docs/tbls.yml.
#
# Nothing here is committed: `make docs` runs this script before Sphinx, so the
# docs check fails if the schema or the generated pages break.
#
# Usage:
#   scripts/docs/build_schema_docs.sh [OUTPUT_DIR]
#
# Environment:
#   COLLECTOSS_DOCS_DB  host:port of an existing Postgres server to use instead
#                       of starting a throwaway one. It needs an `augur` role
#                       that can create databases; the script creates and drops
#                       its own `collectoss_schema_docs` database there. Set
#                       PGPASSWORD if that role needs a password.
#   TBLS                path to the tbls binary (default: `tbls` on PATH).
#                       Install it with: go install github.com/k1LoW/tbls@v1.98.0

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="${1:-$ROOT/docs/source/schema/generated}"
TBLS="${TBLS:-tbls}"
DB_NAME="collectoss_schema_docs"
DB_USER="augur"

if ! command -v "$TBLS" >/dev/null 2>&1; then
    echo "tbls not found. Install it with: go install github.com/k1LoW/tbls@v1.98.0" >&2
    exit 1
fi

TMP_DIR=""
PG_BIN=""

cleanup() {
    if [ -n "$TMP_DIR" ]; then
        "$PG_BIN/pg_ctl" -D "$TMP_DIR/data" -m immediate stop >/dev/null 2>&1 || true
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

find_pg_bin() {
    if command -v initdb >/dev/null 2>&1; then
        dirname "$(command -v initdb)"
        return
    fi
    # Debian/Ubuntu (GitHub runners, Read the Docs) keep the server binaries here.
    local dir
    dir="$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -n 1)"
    if [ -z "$dir" ]; then
        echo "PostgreSQL server binaries (initdb, pg_ctl) not found." >&2
        exit 1
    fi
    echo "$dir"
}

start_throwaway_postgres() {
    if [ "$(id -u)" = "0" ]; then
        echo "Postgres refuses to run as root. Run this as a normal user, or set COLLECTOSS_DOCS_DB." >&2
        exit 1
    fi
    PG_BIN="$(find_pg_bin)"
    TMP_DIR="$(mktemp -d)"
    local port
    port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
    "$PG_BIN/initdb" -D "$TMP_DIR/data" -U "$DB_USER" --auth=trust -E UTF8 --locale=C >/dev/null
    "$PG_BIN/pg_ctl" -D "$TMP_DIR/data" -l "$TMP_DIR/postgres.log" -w \
        -o "-p $port -k $TMP_DIR -c listen_addresses=127.0.0.1" start >/dev/null
    PG_HOSTPORT="127.0.0.1:$port"
}

db_userinfo() {
    if [ -n "${PGPASSWORD:-}" ]; then
        printf '%s:%s' "$DB_USER" "$PGPASSWORD"
    else
        printf '%s' "$DB_USER"
    fi
}

# Build the schema the way a new install does. Keep this in step with
# check_init_schema() and check_update_schema() in collectoss/util/startup.py:
# once check_init_schema() creates the schema itself, call that here instead of
# loading the SQL dump.
create_schema() {
    local host="${PG_HOSTPORT%:*}" port="${PG_HOSTPORT##*:}"
    psql -h "$host" -p "$port" -U "$DB_USER" -d postgres -q -v ON_ERROR_STOP=1 \
        -c "DROP DATABASE IF EXISTS $DB_NAME" \
        -c "CREATE DATABASE $DB_NAME ENCODING 'UTF8' TEMPLATE template0"
    psql -h "$host" -p "$port" -U "$DB_USER" -d "$DB_NAME" -q -v ON_ERROR_STOP=1 \
        -f "$ROOT/docker/database/collectoss-new-schema.sql" >/dev/null
    (cd "$ROOT" && COLLECTOSS_DB="postgresql+psycopg2://$(db_userinfo)@$PG_HOSTPORT/$DB_NAME" \
        PYTHONPATH="$ROOT${PYTHONPATH:+:$PYTHONPATH}" alembic upgrade head)
}

drop_schema() {
    local host="${PG_HOSTPORT%:*}" port="${PG_HOSTPORT##*:}"
    psql -h "$host" -p "$port" -U "$DB_USER" -d postgres -q \
        -c "DROP DATABASE IF EXISTS $DB_NAME" >/dev/null 2>&1 || true
}

if [ -n "${COLLECTOSS_DOCS_DB:-}" ]; then
    PG_HOSTPORT="$COLLECTOSS_DOCS_DB"
    trap 'drop_schema; cleanup' EXIT
else
    start_throwaway_postgres
fi

create_schema

mkdir -p "$OUT"
"$TBLS" doc --rm-dist -c "$ROOT/scripts/docs/tbls.yml" \
    "postgres://$(db_userinfo)@$PG_HOSTPORT/$DB_NAME?sslmode=disable" "$OUT"

# Clean up the generated markdown for Sphinx, which builds with -W:
#  - the index page's diagram of every table at once is unreadable at this
#    size, so drop it (and its section) and rely on the per-table pages;
#  - tbls sometimes reads column references in view definitions as table
#    names and links to pages that don't exist, so unlink those.
rm -f "$OUT/schema.svg"
python3 - "$OUT" <<'EOF'
import os
import re
import sys

out = sys.argv[1]
pages = {name for name in os.listdir(out) if name.endswith(".md")}
link = re.compile(r"\[([^\]]+)\]\(([^)#]+\.md)\)")

for name in pages:
    path = os.path.join(out, name)
    with open(path, encoding="utf-8") as f:
        text = f.read()
    if name == "README.md":
        drop = {"## Relations", "![er](schema.svg)", "---"}
        text = "\n".join(l for l in text.splitlines() if l.strip() not in drop) + "\n"
    text = link.sub(lambda m: m.group(0) if m.group(2) in pages else m.group(1), text)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
EOF

# Sphinx needs every page in a toctree.
cat > "$OUT/index.rst" <<'EOF'
Generated schema reference
==========================

Generated from the Alembic migrations on every docs build. Start with the
:doc:`table list and slices <README>`.

.. toctree::
   :hidden:
   :glob:

   *
EOF

echo "Schema docs written to $OUT"
