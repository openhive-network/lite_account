#!/usr/bin/env bash
# The step functions are called indirectly, through `run`.
# shellcheck disable=SC2317,SC2329
# Runs inside the HAF testnet image as the maintenance script of its entrypoint,
# after PostgreSQL is up (.aidev/run-checks.sh starts it):
#
#   L2_CHECK_OUT=<report dir> L2_CHECK_STEPS="install e2e" \
#     /home/hived/docker_entrypoint.sh --execute-maintenance-script=/work/.aidev/db-checks.sh
#
# One case per step is appended to $L2_CHECK_OUT/cases.tsv (see run-checks.sh); the
# e2e step also writes its pytest junit there. The harness (HAF's
# tests/integration/haf-local-tools) is baked into the image at /haf_src and the
# l2_framework this app installs on at /l2_framework by .aidev/runtime/Dockerfile.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
src="$PWD"
out="${L2_CHECK_OUT:?L2_CHECK_OUT must name the report directory}"
cases="$out/cases.tsv"
export PATH="$HOME/.local/bin:$PATH"
harness=/haf_src/tests/integration/haf-local-tools
db_url="postgresql://haf_admin@127.0.0.1:5432/haf_block_log"
admin="${db_url%/*}/postgres"
status=0

run() {  # name command...
    local name="$1"; shift
    local log="$out/$name.log" t0=$SECONDS rc=0
    echo "== $name" >&2
    "$@" > "$log" 2>&1 < /dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
        printf 'case\t%s\tpass\t%s\t\n' "$name" "$((SECONDS - t0))" >> "$cases"
    else
        status=1
        printf 'case\t%s\tfail\t%s\texit %s\t%s\n' "$name" "$((SECONDS - t0))" "$rc" "$log" >> "$cases"
    fi
}

# Installs the framework and the app into a fresh scratch database $1. A scratch copy:
# haf_block_log is the template the e2e harness clones each test's database from, so
# installing there would hand the e2e an installed app.
install_scratch() {
    install_framework_scratch "$1" || return 1
    scripts/install_app.sh "--postgres-url=${db_url%/*}/$1"
}

# A fresh scratch database $1 with only the framework (the app's install needs schema
# l2), installed as the e2e does.
install_framework_scratch() {
    local db="$1" url="${db_url%/*}/$1"
    psql "$admin" -v ON_ERROR_STOP=on -c "DROP DATABASE IF EXISTS $db" \
        -c "CREATE DATABASE $db TEMPLATE haf_block_log" || return 1
    /l2_framework/scripts/install_app.sh "--postgres-url=$url"
}

step_install() {
    local db=install_check url="${db_url%/*}/install_check"
    install_scratch "$db" || return 1
    # Reinstall over an installed framework (what a haf_api_node `up` does): it must
    # notice the context and skip, not fail.
    scripts/install_app.sh "--postgres-url=$url" > "$out/install-again.log" 2>&1 || {
        cat "$out/install-again.log"; echo "second install failed"; return 1; }
    grep -q 'already exists' "$out/install-again.log" || {
        cat "$out/install-again.log"; echo "second install did not report the existing context"; return 1; }
    psql "$admin" -v ON_ERROR_STOP=on -c "DROP DATABASE $db"
}

# An install stopped after creating the context fails and leaves nothing; the re-run
# installs completely, and processing then runs (and stops) on it.
step_install_stop() {
    local db=install_stop_check url="${db_url%/*}/install_stop_check"
    install_framework_scratch "$db" || return 1
    tests/scripts/install_stop_test.sh "$url" || return 1
    tests/scripts/process_blocks_stop_test.sh "$url" || return 1
    psql "$admin" -v ON_ERROR_STOP=on -c "DROP DATABASE $db"
}

step_process_blocks_stop() {
    local db=stop_check
    install_scratch "$db" || return 1
    tests/scripts/process_blocks_stop_test.sh "${db_url%/*}/$db" || return 1
    psql "$admin" -v ON_ERROR_STOP=on -c "DROP DATABASE $db"
}

step_e2e() {
    # As scripts/run_e2e_test.sh: the test modules are staged into the harness's
    # applications dir (it provides the haf_node fixture); only ours are run.
    local apps=/haf_src/tests/integration/system/applications
    cp "$src"/tests/integration/*.py "$apps/" || return 1
    # The staged test finds this repository through LITE_ACCOUNT_DIR and the framework
    # through L2_FRAMEWORK_DIR (its file location would otherwise name the harness tree).
    export LITE_ACCOUNT_DIR="$src" L2_FRAMEWORK_DIR=/l2_framework \
        HIVED_PATH=/home/hived/bin/hived GET_DEV_KEY_PATH=/home/hived/bin/get_dev_key \
        CLI_WALLET_PATH=/home/hived/bin/cli_wallet BLOCK_LOG_UTIL_PATH=/home/hived/bin/block_log_util \
        COMPRESS_BLOCK_LOG_PATH=/home/hived/bin/compress_block_log DB_URL="$db_url"
    cd "$harness" || return 1
    poetry run pytest -p no:cacheprovider -o addopts= --junitxml="$out/e2e.xml" \
        "$apps/test_lite_account.py"
}

for s in ${L2_CHECK_STEPS:?L2_CHECK_STEPS must list the steps}; do
    case "$s" in
        install) run install step_install; run process-blocks-stop step_process_blocks_stop
                 run install-stop step_install_stop ;;
        e2e) run e2e step_e2e ;;
        *) echo "unknown step: $s" >&2; status=1 ;;
    esac
done
exit "$status"
