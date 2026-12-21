#!/bin/sh
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d /tmp/drive-pg.XXXXXX)
trap 'pg_ctl -D "$tmp/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
initdb --no-locale -E UTF8 -D "$tmp/data" -A trust -U postgres >/dev/null
pg_ctl -D "$tmp/data" -o "-k $tmp -h ''" -l "$tmp/log" -w start >/dev/null
psql -h "$tmp" -U postgres -d postgres -Xq -v ON_ERROR_STOP=1 -f test.sql -f test-current-drive.sql -f test-archive.sql -f test-cost.sql
echo "Disposable PostgreSQL checks passed"
