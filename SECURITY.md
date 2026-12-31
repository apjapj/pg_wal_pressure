# Security policy

## Supported versions

| Version | Supported | Why |
|---|---|---|
| 0.3.0 | **yes** | the current release |
| 0.2.0 | no | reports healthy replication as a finding (fixed in 0.3.0); run `ALTER EXTENSION pg_wal_pressure UPDATE` |
| 0.1.0 | no | its functions put the extension's schema ahead of `pg_catalog` in `search_path` (fixed in 0.2.0); run `ALTER EXTENSION pg_wal_pressure UPDATE` |

Fixes are made on `main` and released as a new version. Released tags are not edited.

## Reporting a vulnerability

**Do not open a public issue.** There are two ways to report privately, and either is fine.

**By e-mail: security@slonik.vip.** This works today, and it keeps working: the
address does not depend on anything about this repository.

**By GitHub:** the **Report a vulnerability** button, on this repository's Security tab, under
Advisories. A report there is a private advisory that only you and the maintainers can see, and you
are credited on it. GitHub offers this on public repositories only; the e-mail above is the channel
that works either way.

Either way, please include the pg_wal_pressure version (`SELECT extversion FROM pg_extension WHERE
extname = 'pg_wal_pressure'`), the PostgreSQL major version, the roles the statements ran as and its
grants, and the smallest set of statements that shows the problem.

You will get an acknowledgement within 7 days. This is a small project maintained in spare time, so
there is no fixed date for a fix; you will be told what is planned, and credited in the CHANGELOG
unless you ask not to be.

## What counts

pg_wal_pressure is pure SQL and runs inside the database with the privileges INSTALL.md describes, so
the issues that matter most are about privilege and plan handling:

- a role reading catalog or reader data its grants should hide;
- a caller able to make an optional sibling lookup exceed its documented read-only surface or its
  grants;
- a role able to execute a reader without the `EXECUTE` grant INSTALL.md says it needs;
- an extension function that runs with more privilege than the caller (`SECURITY DEFINER`) or changes
  a grant silently.

Data shown to a role that is entitled to see it is not a vulnerability, and neither is the
reader's cost; those are ordinary issues.
