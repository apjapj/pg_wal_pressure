# defects: re-injecting the bugs the tests already caught

Each pair is one defect: `<id>.patch` reverses the fix against `pg_wal_pressure--0.1.0.sql`, and
`<id>.meta` names the test that must fail while the patch is applied. `scripts/check-defects.sh` runs
the named test on the pristine tree and on the patched tree, then reports how many recorded defects
are still caught.

| id | found | test |
|---|---|---|
| `text-no-finding` | Stage 2 text-rendering review, 2026-11-07 | `test/01_primary.sql` |
