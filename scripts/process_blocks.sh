#! /bin/bash
# Start lite_account block processing (the app's main loop). Run after install_app.sh.
set -e
set -o pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit 1; pwd -P )"
# shellcheck source=scripts/stop_forwarding.sh
. "$SCRIPTPATH/stop_forwarding.sh"

# LOG_FILE (set by haf_api_node) keeps a copy of the output in the datadir. tee -i
# leaves signals to the stop forwarding above; an unwritable LOG_FILE fails only tee,
# and the output still reaches stdout. On exit, wait for tee to drain the pipe so the
# last lines are not lost when the container (this script is its PID 1) ends.
if [ -n "${LOG_FILE:-}" ]; then
    exec > >(tee -a -i "$LOG_FILE") 2>&1
    _log_tee_pid=$!
    trap 'exec >&- 2>&-; wait "$_log_tee_pid" 2>/dev/null || true' EXIT
fi

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo "  --host=VALUE          PostgreSQL host (default: haf)"
    echo "  --port=NUMBER         PostgreSQL port (default: 5432)"
    echo "  --user=NAME           PostgreSQL role (default: haf_admin)"
    echo "  --postgres-url=URL    Full PostgreSQL URL (overrides host/port/user)"
    echo "  --stop-at-block=NUM   Stop after this block (default: run indefinitely)"
    echo "  --help"
}

POSTGRES_USER=${POSTGRES_USER:-"haf_admin"}
POSTGRES_HOST=${POSTGRES_HOST:-"haf"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_URL=${POSTGRES_URL:-""}
SCHEMA="lite_account"
BLOCK_LIMIT=${BLOCK_LIMIT:-null}

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)          POSTGRES_HOST="${1#*=}" ;;
    --port=*)          POSTGRES_PORT="${1#*=}" ;;
    --user=*)          POSTGRES_USER="${1#*=}" ;;
    --postgres-url=*)  POSTGRES_URL="${1#*=}" ;;
    --stop-at-block=*) BLOCK_LIMIT="${1#*=}" ;;
    --help)            print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=lite_account_processing"}

echo "Starting lite_account processing (stop-at=${BLOCK_LIMIT})..."

# Record startup time so a container healthcheck can confirm the processor started.
date -uIseconds > /tmp/lite_account_startup_time.txt

run_stoppable psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "\timing" \
  -c "SET SEARCH_PATH TO ${SCHEMA}, hive, hafd, public;" \
  -c "CALL main('${SCHEMA}'::hive.context_name, ${BLOCK_LIMIT});"
