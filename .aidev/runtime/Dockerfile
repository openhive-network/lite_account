# The image AIDEV runs this project's checks in (`environment.image` in
# .aidev/project.yaml): the HAF *testnet* image itself, as hive/haf's own runtime is
# the HAF image, so the checks run against the PostgreSQL, extension (with the L2
# primitives) and hived the app and the l2_framework it consumes target. Only the entrypoint is cleared, so
# AIDEV's argv (.aidev/run-checks.sh …) runs as given; run-checks.sh starts PostgreSQL
# through /home/hived/docker_entrypoint.sh, as the e2e script does in CI.
#
# On top of the base, what scripts/run_e2e_test.sh installs into the container at run
# time (the suites run with --network none, so it has to be here): git, shellcheck,
# sqlfluff (CI's lint_sql_scripts, at a release that runs on the image's Python 3.14), rfc8785 + psycopg (tests/jcs), pipx + poetry and the
# HAF test-tools harness (haf_src/tests/integration/haf-local-tools) of HAF_COMMIT, installed as the image's `hived` user (uid 1000, the
# uid AIDEV runs the container as) — and the l2_framework checkout the e2e installs first
# (CI's L2_FRAMEWORK_PROJECT/_COMMIT clone), pinned here by commit.
#
# Base: hive/haf/testnet:c7f79db4 (kept by aidev as pin-v-l2-c7f79db4) = HAF develop c7f79db4
# (hive develop 03e81875, PostgreSQL 18.7; the L2 digest/pubkey C functions). HAF_COMMIT is
# newer than the base: HAF develop b6540cd9, at or after haf#568/haf#587, whose harness
# installs the wax-built hiveio-test-tools (hiveio_api) in place of hiveio-schemas. Moving
# the FROM keeps HAF_COMMIT at or after the base's HAF commit. L2_FRAMEWORK_COMMIT follows
# hive/l2_framework master. Build with .aidev/runtime/build.sh.
FROM registry.gitlab.syncad.com/hive/haf/testnet:pin-v-l2-c7f79db4@sha256:b4640649f8464cb5d3daa18dce1dd8630ce7f816bc3c90b817b105bf02051459

ARG HAF_COMMIT=b6540cd90b89017017ed3de711e8a9c8f928f4b8
ARG L2_FRAMEWORK_COMMIT=52b71823aecb3b9e087d4e8087b58bea3d25b7d4
ARG POETRY_VERSION=2.1.3
ARG SQLFLUFF_VERSION=4.4.0

USER root
# The base image's pip is pointed at an internal cache (pypi-cache.syncad.com) that
# only CI hosts reach; build from public PyPI. poetry has its own sources.
ENV PIP_INDEX_URL=https://pypi.org/simple PIP_TRUSTED_HOST=
RUN apt-get update \
    && apt-get install -y --no-install-recommends git shellcheck \
    && rm -rf /var/lib/apt/lists/* \
    && python3.14 -m pip install -q --break-system-packages "sqlfluff==${SQLFLUFF_VERSION}" rfc8785 "psycopg[binary]" \
    && mkdir /haf_src /l2_framework && chown hived:users /haf_src /l2_framework

# The suites reach PostgreSQL over localhost TCP as haf_admin (test-tools' DB_URL);
# the entrypoint renders this into pg_hba.conf, as run_e2e_test.sh patches it in CI.
ENV PG_ACCESS="host all all 127.0.0.1/32 trust\nhost all all ::1/128 trust"

USER hived
# The harness tree is written into at run time (generated_during_* dirs, the staged
# test modules), so it is cloned and owned by hived.
RUN cd /haf_src \
    && git init -q && git remote add origin https://gitlab.syncad.com/hive/haf.git \
    && git fetch -q --depth 1 origin "${HAF_COMMIT}" && git checkout -q FETCH_HEAD \
    && rm -rf .git
# The l2_framework this app depends on (hive/l2_framework master at L2_FRAMEWORK_COMMIT):
# the e2e installs it before the app, as CI's test_e2e does from a clone.
RUN cd /l2_framework \
    && git init -q && git remote add origin https://gitlab.syncad.com/hive/l2_framework.git \
    && git fetch -q --depth 1 origin "${L2_FRAMEWORK_COMMIT}" && git checkout -q FETCH_HEAD \
    && rm -rf .git
RUN python3.14 -m pip install -q --user --break-system-packages pipx \
    && python3.14 -m pipx install "poetry==${POETRY_VERSION}" \
    && cd /haf_src/tests/integration/haf-local-tools \
    && "$HOME/.local/bin/poetry" install \
    && "$HOME/.local/bin/poetry" run pip install -q rfc8785 "psycopg[binary]"

ENTRYPOINT []
CMD ["bash"]
