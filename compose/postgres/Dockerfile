# Postgres 18 with the extensions Baseveo ships. pgvector and pg_cron come from the PGDG
# packages, already an apt source of the official image; pgcrypto, uuid-ossp and
# pg_stat_statements come with Postgres. None is enabled: a project runs CREATE EXTENSION for
# the ones it needs. postgis and pg_net come after v1 (issue #7).
# The minor version is named, so that a server that already has an older image gets the fixes
# with `up --build`. The digest, for both architectures, is what CI tested. Dependabot proposes the next
# ones.
FROM postgres:18.7@sha256:6ffe8a1f493d046f17c6ba72238347d9b9c63bf90d1dd385ecee394942eaf8bc

RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
        "postgresql-${PG_MAJOR}-pgvector" \
        "postgresql-${PG_MAJOR}-cron" \
    && rm -rf /var/lib/apt/lists/*
