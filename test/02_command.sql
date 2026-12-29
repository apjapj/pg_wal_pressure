-- 02_command.sql: the Act reader on a primary with one inactive physical slot.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(7);

SELECT is((SELECT count(*) FROM wal_pressure_command() WHERE command IS NOT NULL), 0::bigint, 'a clean primary has no command');
SELECT pg_create_physical_replication_slot('wal_pressure_command_test', true);
SELECT is((SELECT count(*) FROM wal_pressure_command() WHERE command IS NOT NULL), 1::bigint, 'the inactive slot produces one command row');
SELECT ok((SELECT command FROM wal_pressure_command() WHERE object = 'wal_pressure_command_test') LIKE '%pg_drop_replication_slot%', 'the command is the drop');
SELECT ok((SELECT cost FROM wal_pressure_command() WHERE object = 'wal_pressure_command_test') LIKE '%rebuilt or resynchronised%', 'the cost states the rebuild');
SELECT is((SELECT certainty FROM wal_pressure_command() WHERE object = 'wal_pressure_command_test'), 'certain', 'the inactive slot command is certain');
SELECT is((SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'wal_pressure_command_test'), 1::bigint, 'the command was printed, not run: the slot still exists');
SELECT pg_drop_replication_slot('wal_pressure_command_test');
SELECT is((SELECT count(*) FROM wal_pressure_command() WHERE command IS NOT NULL), 0::bigint, 'the command disappears after the slot is gone');

SELECT * FROM finish();
ROLLBACK;
