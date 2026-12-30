#!/bin/sh
set -eu
umask 077
src=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# This script never connects to an existing database. It always creates its own.
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGPASSFILE PGPASSWORD PGOPTIONS PGPORT PGDATABASE PGUSER
work=$(mktemp -d /tmp/slots.XXXXXXXX)
export PGHOST=127.0.0.1 PGDATABASE=postgres PGUSER=proof
PGPORT=$((24000 + $(od -An -N2 -tu2 /dev/urandom) % 30000))
export PGPORT
export PGSSLMODE=disable PGCONNECT_TIMEOUT=4 PGPASSFILE="$work/passfile"
export PGDATA="$work/cluster" LC_ALL=C
cd "$work"
cleanup() {
    if [ -s "$PGDATA/postmaster.pid" ]; then
        pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null || return
    fi
    cd /
    case "$work" in /tmp/slots.????????) rm -rf -- "$work";; esac
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
case "$(postgres -V)" in *' 16.'*) ;; *) echo 'PostgreSQL 16 required' >&2; exit 1;; esac
postgres -V
od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > auth.tmp
printf '\n' >> auth.tmp
printf '127.0.0.1:%s:*:proof:' "$PGPORT" > "$PGPASSFILE"
cat auth.tmp >> "$PGPASSFILE"
initdb -U proof -D "$PGDATA" -E UTF8 --no-locale --pwfile=auth.tmp --auth-local=reject --auth-host=scram-sha-256 >/dev/null
rm auth.tmp
pg_ctl -D "$PGDATA" -o "-h 127.0.0.1 -k '' -p $PGPORT -c shared_buffers=32MB -c jit=off -c plpgsql.check_asserts=on" -l "$work/server.log" -w start >/dev/null || { cat "$work/server.log" >&2; exit 1; }
psql -X -q -v ON_ERROR_STOP=1 -f "$src/schema.sql" -f "$src/setup.sql"
# Hold a single exclusive test lock while all 50 request sessions queue up.
psql -X -qAt -v ON_ERROR_STOP=1 -f "$src/gate.sql" >gate.log &
gate_pid=$!
i=0
until test -f gate-ready; do
    i=$((i+1))
    if test "$i" -gt 100; then echo "gate did not start" >&2; exit 1; fi
    sleep 0.05
done
pgbench -n -c 50 -j 2 -t 1 -f "$src/race.sql" >race.log
wait "$gate_pid"
grep -F 'PASS simultaneous_waiters=50' gate.log
psql -X -qAt -v ON_ERROR_STOP=1 -f "$src/verify.sql"
psql -X -qAt -v ON_ERROR_STOP=1 -c "SELECT jsonb_build_object('id','event-'||seq,'type',kind,'candidate_id',person_id)::text FROM event_queue ORDER BY seq LIMIT 1" > actual-event.json
test "$(cat actual-event.json)" = "$(cat "$src/event.json")"
echo 'PASS webhook_fixture=first_committed_event'
