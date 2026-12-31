EXTENSION = pg_wal_pressure
DATA      = pg_wal_pressure--0.3.0.sql pg_wal_pressure--0.2.0--0.3.0.sql pg_wal_pressure--0.1.0--0.2.0.sql previous/pg_wal_pressure--0.2.0.sql previous/pg_wal_pressure--0.1.0.sql
PGFILEDESC = "pg_wal_pressure - why is WAL piling up?"

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

TESTDB ?= postgres
PG ?= 18

prove:
	pg_prove --dbname $(TESTDB) test/*.sql

lint:
	./scripts/lint.sh

check-contract:
	./scripts/check-contract.sh

bench-overhead:
	./scripts/bench-overhead.sh --force $(if $(N),--repeat=$(N),)

check-upgrade:
	./scripts/check-upgrade.sh

check-uninstall:
	./scripts/check-uninstall.sh

defects:
	./scripts/check-defects.sh $(PG)

check-release:
	./scripts/check-release-tag.sh --pre-tag v0.3.0

.PHONY: prove lint check-contract bench-overhead check-upgrade check-uninstall defects check-release
