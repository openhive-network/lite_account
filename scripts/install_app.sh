#! /bin/bash
# Install the lite_account HAF app into a database that already has a running HAF
# instance AND the l2_framework app installed (schema/context `l2`): lite_account is a
# consumer of the framework -- it uses l2.app_main, l2.setup_app_tables, and registers
# its authority resolver via l2.register_resolver. It also needs a HAF built with the
# l2_framework crypto C functions (hive.l2_pubkey_to_bytea / l2_transaction_digest).
#
# The schema, HAF context, custom_json id, and in-body `app` field are all
# `lite_account` (the framework's generic driver requires them equal); the resolver is
# registered under the DID method `lite` (did:lite:<name>). The schema name is fixed
# because the resolver registration hardcodes `lite_account.lite_resolve`.
set -e
set -o pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit 1; pwd -P )"
SRCPATH="${SCRIPTPATH}/.."

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo "  --host=VALUE              PostgreSQL host (default: haf)"
    echo "  --port=NUMBER             PostgreSQL port (default: 5432)"
    echo "  --postgres-url=URL        Full PostgreSQL URL (overrides host/port)"
    echo "  --is_forking=TRUE/FALSE   Whether the app context is forking (default: true)"
    echo "  --help"
}

POSTGRES_USER=${POSTGRES_USER:-"haf_admin"}
POSTGRES_HOST=${POSTGRES_HOST:-"haf"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_URL=${POSTGRES_URL:-""}
IS_FORKING=${IS_FORKING:-"true"}
SCHEMA="lite_account"
POSTGRES_APP_NAME=lite_account_install

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)         POSTGRES_HOST="${1#*=}" ;;
    --port=*)         POSTGRES_PORT="${1#*=}" ;;
    --postgres-url=*) POSTGRES_URL="${1#*=}" ;;
    --is_forking=*)   IS_FORKING="${1#*=}" ;;
    --help)           print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=${POSTGRES_APP_NAME}"}

echo "Installing lite_account into schema/context '${SCHEMA}'..."

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "CREATE SCHEMA IF NOT EXISTS ${SCHEMA};"

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "SET custom.is_forking = '$IS_FORKING'; SET SEARCH_PATH TO ${SCHEMA};" \
  -f "$SRCPATH/db/lite_account.sql"

echo "lite_account installed."
