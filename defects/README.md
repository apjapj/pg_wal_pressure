# defects: re-injecting the bugs the tests already caught

Each pair is one defect: `<id>.patch` reverses the fix against `pg_wal_pressure--0.3.0.sql`, and
`<id>.meta` names the test that must fail while the patch is applied. `scripts/check-defects.sh` runs
the named test on the pristine tree and on the patched tree, then reports how many recorded defects
are still caught.

| id | found | test |
|---|---|---|
| `text-no-finding` | Stage 2 text-rendering review, 2026-11-07 | `test/01_primary.sql` |
| `rung-not-doubled` | 0.2.0 build, 2026-12-28 | `test/06_detect_review.sql` |
| `slot-clear-no-hysteresis` | 0.2.0 build, 2026-12-28 | `test/06_detect_review.sql` |
| `standby-replay-rung` | 0.2.0 build, 2026-12-28 | `test/06_detect_review.sql` |
| `reset-inside-window` | 0.2.0 build, 2026-12-28 | `test/06_detect_review.sql` |
| `checkpoint-requested-only` | 0.2.0 build, 2026-12-28 | `test/05_archive_checkpoints.sql` |
| `ready-null-as-zero` | 0.2.0 build, 2026-12-28 | `test/05_archive_checkpoints.sql` |
| `search-path-catalog-last` | 0.2.0 build, 2026-12-28 | `test/05_archive_checkpoints.sql` |
