# ci/Dockerfile: the scratch server for one PostgreSQL major.
ARG PG_MAJOR=18
ARG APT_MAJOR=18
FROM postgres:${PG_MAJOR}
ARG PG_MAJOR
ARG APT_MAJOR
RUN apt-get update \
 && apt-get install -y --no-install-recommends "postgresql-${APT_MAJOR}-pgtap" patch \
 && rm -rf /var/lib/apt/lists/*
