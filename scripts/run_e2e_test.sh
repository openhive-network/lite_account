#!/bin/bash
# Run the lite_account integration test (tests/integration/test_lite_account.py) under
# the HAF test-tools harness, inside a testnet HAF container.
#
# lite_account is a consumer of the l2_framework, so this needs BOTH checkouts:
#   - this repo (the lite_account app + its test)
#   - an l2_framework checkout (installed first; provides schema `l2`)
# and a testnet HAF image that contains the l2_framework crypto C functions
# (hive.l2_transaction_digest / l2_pubkey_to_bytea).
#
# Env:
#   HAF_TESTNET_IMAGE  (required) testnet HAF image with the l2 crypto functions
#   HAF_SRC_DIR        (required) path to a HAF checkout (provides haf-local-tools)
#   L2_FRAMEWORK_DIR   (required) path to an l2_framework checkout
#   LITE_ACCOUNT_DIR   (default: repo root of this script)
#   KEEP_CONTAINER     (optional) if set, don't remove the container on exit
#   LITE_ACCOUNT_APP_ID (optional) custom_json id override: run the test in a separate on-chain namespace
set -euo pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
LITE_ACCOUNT_DIR="${LITE_ACCOUNT_DIR:-$(cd "${SCRIPTPATH}/.." && pwd)}"
: "${HAF_TESTNET_IMAGE:?set HAF_TESTNET_IMAGE to a testnet HAF image with the l2 crypto functions}"
: "${HAF_SRC_DIR:?set HAF_SRC_DIR to a HAF checkout (for tests/integration/haf-local-tools)}"
: "${L2_FRAMEWORK_DIR:?set L2_FRAMEWORK_DIR to an l2_framework checkout}"

CONTAINER="${CONTAINER_NAME:-lite-account-e2e-$$}"

cleanup() { [ -n "${KEEP_CONTAINER:-}" ] || docker rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "Starting testnet HAF container ($HAF_TESTNET_IMAGE) as $CONTAINER ..."
docker run -d --name "$CONTAINER" \
  -e LITE_ACCOUNT_APP_ID \
  -e L2_FRAMEWORK_DIR=/l2_framework \
  -e LITE_ACCOUNT_DIR=/lite_account \
  -v "${HAF_SRC_DIR}:/haf_src:rw" \
  -v "${L2_FRAMEWORK_DIR}:/l2_framework:ro" \
  -v "${LITE_ACCOUNT_DIR}:/lite_account:ro" \
  "$HAF_TESTNET_IMAGE" --skip-hived >/dev/null

echo "Waiting for PostgreSQL ..."
for _ in $(seq 1 30); do
  if docker exec "$CONTAINER" pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then break; fi
  sleep 2
done

echo "Preparing the container (git, pg_hba trust for local TCP) ..."
docker exec -u 0 "$CONTAINER" bash -lc '
  set -e
  command -v git >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq git >/dev/null; }
  HBA=$(su postgres -c "psql -tAc \"SHOW hba_file\"")
  grep -q "127.0.0.1/32 trust" "$HBA" || { echo "host all all 127.0.0.1/32 trust" >> "$HBA"; echo "host all all ::1/128 trust" >> "$HBA"; }
  su postgres -c "psql -tAc \"SELECT pg_reload_conf()\"" >/dev/null
'

echo "Installing the test-tools (poetry) environment ..."
docker exec "$CONTAINER" bash -lc '
  set -e
  export PATH="$HOME/.local/bin:$PATH"
  # PEP 668: Debian-managed Python in the HAF image; throwaway container. The image points
  # pip at an internal cache whose name resolves flakily (IPv6-only record), so retry and
  # finally fall back to the public index. pipx is pinned: 1.19.3+ needs a newer packaging
  # than the Debian one, and 1.20+ rejects the group-writable ~/.local/share.
  pip_install() { python3.14 -m pip install -q --break-system-packages pipx==1.19.2; }
  pip_install || { sleep 5; pip_install; } || { sleep 10; pip_install; } || {
    echo "pip via ${PIP_INDEX_URL:-default index} failed; falling back to public PyPI"
    unset PIP_INDEX_URL PIP_TRUSTED_HOST
    pip_install
  }
  python3.14 -m pipx install poetry==2.1.3 >/dev/null
  cd /haf_src/tests/integration/haf-local-tools && poetry install
'

echo "Staging the test ..."
docker exec "$CONTAINER" bash -lc '
  cp /lite_account/tests/integration/*.py /haf_src/tests/integration/system/applications/
'

echo "Running pytest ..."
docker exec "$CONTAINER" bash -lc '
  export PATH="$HOME/.local/bin:$PATH"
  export HIVED_PATH=/home/hived/bin/hived GET_DEV_KEY_PATH=/home/hived/bin/get_dev_key CLI_WALLET_PATH=/home/hived/bin/cli_wallet
  export BLOCK_LOG_UTIL_PATH=/home/hived/bin/block_log_util COMPRESS_BLOCK_LOG_PATH=/home/hived/bin/compress_block_log
  export DB_URL=postgresql://haf_admin@127.0.0.1:5432/haf_block_log
  export L2_FRAMEWORK_DIR=/l2_framework
  export LITE_ACCOUNT_DIR=/lite_account
  APPS=/haf_src/tests/integration/system/applications
  cd /haf_src/tests/integration/haf-local-tools
  poetry run pytest -p no:cacheprovider -o addopts= \
    --junitxml=/tmp/lite_account_e2e_report.xml \
    "$APPS/test_lite_account.py"
'

docker cp "$CONTAINER:/tmp/lite_account_e2e_report.xml" "${LITE_ACCOUNT_DIR}/lite_account_e2e_report.xml" 2>/dev/null || true
echo "E2E test passed."
