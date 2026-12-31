EXTENSION = pg_corruption_scope
DATA      = pg_corruption_scope--0.2.0.sql pg_corruption_scope--0.1.0--0.2.0.sql previous/pg_corruption_scope--0.1.0.sql
PGFILEDESC = "pg_corruption_scope - what is damaged, and how far does it go"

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

defects:
	./scripts/check-defects.sh $(PG)

.PHONY: prove lint check-contract defects
