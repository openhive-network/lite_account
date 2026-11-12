#! /bin/bash
# Install the lite_account HAF app into a database that already has a running HAF
# instance AND the l2_framework app installed (schema/context `l2`): lite_account is a
# consumer of the framework -- it uses l2.app_main, l2.setup_app_tables, and registers
# its authority resolver via l2.register_resolver. It also needs a HAF built with the
# l2_framework crypto C functions (hive.l2_pubkey_to_bytea / l2_transaction_digest).
#
# The schema and HAF context are `lite_account` (fixed: the resolver registration
# hardcodes `lite_account.lite_resolve`); the resolver is registered under the DID method
# `lite` (did:lite:<name>). The custom_json id this installation listens on (= the
# in-body `app` field) defaults to `lite_account` and can be overridden with --app-id so
# a test deployment uses its own on-chain namespace (e.g. lite_account_test) and the
# release never has to filter test data out.
set -e
set -o pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit 1; pwd -P )"
SRCPATH="${SCRIPTPATH}/.."
# A stopped install is an incomplete one: fail, so nothing gated on it starts.
STOP_FAILS=1
# shellcheck source=scripts/stop_forwarding.sh
. "$SCRIPTPATH/stop_forwarding.sh"

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo "  --host=VALUE              PostgreSQL host (default: haf)"
    echo "  --port=NUMBER             PostgreSQL port (default: 5432)"
    echo "  --postgres-url=URL        Full PostgreSQL URL (overrides host/port)"
    echo "  --is_forking=TRUE/FALSE   Whether the app context is forking (default: true)"
    echo "  --app-id=NAME             custom_json id (= in-body app) to listen on (default: lite_account);"
    echo "                            use e.g. lite_account_test to keep test traffic out of the release namespace"
    echo "  --start-block=NUMBER|head first block to scan (default: 1 = genesis). Blocks before it are"
    echo "                            never processed: only for a fresh deployment / new custom_json namespace"
    echo "  --help"
}

POSTGRES_USER=${POSTGRES_USER:-"haf_admin"}
POSTGRES_HOST=${POSTGRES_HOST:-"haf"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_URL=${POSTGRES_URL:-""}
IS_FORKING=${IS_FORKING:-"true"}
APP_ID=${APP_ID:-""}
START_BLOCK=${START_BLOCK:-""}
SCHEMA="lite_account"
POSTGRES_APP_NAME=lite_account_install

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)         POSTGRES_HOST="${1#*=}" ;;
    --port=*)         POSTGRES_PORT="${1#*=}" ;;
    --postgres-url=*) POSTGRES_URL="${1#*=}" ;;
    --is_forking=*)   IS_FORKING="${1#*=}" ;;
    --app-id=*)       APP_ID="${1#*=}" ;;
    --start-block=*)  START_BLOCK="${1#*=}" ;;
    --help)           print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=${POSTGRES_APP_NAME}"}

echo "Installing lite_account into schema/context '${SCHEMA}' (custom_json id '${APP_ID:-$SCHEMA}')..."

run_stoppable psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "CREATE SCHEMA IF NOT EXISTS ${SCHEMA};"

# One transaction (-1): a stop or failure part-way leaves no context behind, so the next
# run installs from scratch instead of finding the context and skipping its creation.
run_stoppable psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -1 \
  -c "SET custom.is_forking = '$IS_FORKING'; SET custom.app_id = '$APP_ID'; SET custom.start_block = '$START_BLOCK'; SET SEARCH_PATH TO ${SCHEMA};" \
  -f "$SRCPATH/db/lite_account.sql"

echo "lite_account installed."
