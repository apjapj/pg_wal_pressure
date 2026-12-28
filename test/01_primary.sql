-- 01_primary.sql: a physical slot holding WAL is a certain retention finding.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(5);

SELECT pg_create_physical_replication_slot('wal_pressure_slot_test', true);

SELECT is(
    (SELECT cause FROM wal_pressure() WHERE object = 'wal_pressure_slot_test'),
    'slot holding WAL',
    'the slot is named as a retention cause'
);

SELECT is(
    (SELECT certainty FROM wal_pressure() WHERE object = 'wal_pressure_slot_test'),
    'certain',
    'the retained bytes are certain'
);

SELECT ok(
    (SELECT retained_bytes FROM wal_pressure() WHERE object = 'wal_pressure_slot_test') >= 0,
    'the retained byte count is measured'
);

SELECT ok(
    wal_pressure_text() LIKE '%slot holding WAL%',
    'the text renderer names the slot'
);

SELECT ok(
    NOT EXISTS (SELECT 1 FROM wal_pressure() WHERE cause = 'archive failing'),
    'archive is not falsely reported when archive_mode is off'
);

SELECT pg_drop_replication_slot('wal_pressure_slot_test');

SELECT * FROM finish();
ROLLBACK;
