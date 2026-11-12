#!/usr/bin/env bash
# scripts/install_app.sh, stopped by SIGTERM after it has created the HAF context, fails
# and leaves nothing behind, so a re-run installs the app completely.
#
#   tests/scripts/install_stop_test.sh <postgres url of a database with the l2_framework
#                                       installed and lite_account not>
#
# The install is held after the context's creation by a session that locks
# l2.resolver_registry (l2.register_resolver, later in db/lite_account.sql, writes it),
# so the stop lands at the same point every run instead of racing a fast install.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1

db_url="${1:?usage: $0 <postgres url>}"
app_name=lite_account_install
locker_name=install_stop_test_locker
log="${TMPDIR:-/tmp}/install_stop_test.$$.log"
locker_pid=

q() { psql "$db_url" -v ON_ERROR_STOP=on -tA -c "$1"; }

# A killed psql leaves its backend sleeping (and locking): end the backend instead.
release_lock() {
    [ -n "$locker_pid" ] || return 0
    q "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '$locker_name'" > /dev/null
    wait "$locker_pid" 2>/dev/null
    locker_pid=
}
trap 'release_lock; rm -f "$log"' EXIT
fail() { echo "FAIL: $*"; echo "--- install_app.sh output"; cat "$log"; exit 1; }

psql "$db_url?application_name=$locker_name" -v ON_ERROR_STOP=on -q \
    -c "BEGIN" -c "LOCK TABLE l2.resolver_registry IN ACCESS EXCLUSIVE MODE" \
    -c "SELECT pg_sleep(600)" > /dev/null 2>&1 &
locker_pid=$!
locked="SELECT count(*) FROM pg_stat_activity WHERE application_name = '$locker_name' AND query LIKE '%pg_sleep%'"
for _ in $(seq 40); do
    [ "$(q "$locked")" -eq 1 ] && break
    sleep 0.25
done
[ "$(q "$locked")" -eq 1 ] || fail "could not lock l2.resolver_registry"

scripts/install_app.sh "--postgres-url=$db_url?application_name=$app_name" > "$log" 2>&1 &
pid=$!

# The statement waiting on the lock comes after the DO block that creates the context.
held="SELECT count(*) FROM pg_stat_activity WHERE application_name = '$app_name'
      AND wait_event_type = 'Lock' AND query LIKE '%register_resolver%'"
for _ in $(seq 240); do
    [ "$(q "$held")" -eq 1 ] && break
    kill -0 "$pid" 2>/dev/null || fail "install_app.sh exited before reaching l2.register_resolver"
    sleep 0.5
done
[ "$(q "$held")" -eq 1 ] || { kill -KILL "$pid"; fail "the install never waited at l2.register_resolver"; }

t0=$SECONDS
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
elapsed=$((SECONDS - t0))
echo "SIGTERM after the context's creation: exit $rc after ${elapsed}s"
[ "$rc" -eq 143 ] || fail "an interrupted install exited $rc, expected 143"
[ "$elapsed" -lt 10 ] || fail "stopping took ${elapsed}s"

release_lock
[ "$(q "SELECT hive.app_context_exists('lite_account')")" = f ] \
    || fail "the interrupted install left the context behind"

scripts/install_app.sh "--postgres-url=$db_url" > "$log" 2>&1 || fail "the re-run install failed"
echo "re-run install: exit 0"
if grep -q 'Context lite_account already exists' "$log"; then fail "the re-run install found a context and skipped its creation"; fi
[ "$(q "SELECT hive.app_context_exists('lite_account')")" = t ] || fail "the re-run left no context"
[ "$(q "SELECT resolver_fn FROM l2.resolver_registry WHERE method = 'lite'")" = lite_account.lite_resolve ] \
    || fail "the re-run did not register the lite resolver"
[ "$(q "SELECT to_regprocedure('lite_account.main(hive.context_name, integer)') IS NOT NULL")" = t ] \
    || fail "the re-run did not create lite_account.main"

echo "PASS"
