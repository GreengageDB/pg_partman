EXTENSION = pg_partman
EXTVERSION = $(shell grep default_version $(EXTENSION).control | \
               sed -e "s/default_version[[:space:]]*=[[:space:]]*'\([^']*\)'/\1/")

PG_CONFIG ?= pg_config
PG_VER = $(shell $(PG_CONFIG) --version | sed "s/^[^ ]* \([0-9]*\).*$$/\1/" 2>/dev/null)

PG_VER_min = 12

ifeq ($(shell expr "$(PG_VER_min)" \<=  "$(PG_VER)"), 0)
$(error Minimum version of PostgreSQL required is $(PG_VER_min) (but have $(PG_VER)))
endif

DOCS = $(wildcard doc/*.md)
MODULES = src/pg_partman_bgw

# If user does not want the background worker, run: make NO_BGW=1
ifneq ($(NO_BGW),)
	MODULES=
endif

.PHONY: all
all: sql/$(EXTENSION)--$(EXTVERSION).sql

SCRIPTS = bin/common/*.py

sql/$(EXTENSION)--$(EXTVERSION).sql: $(wildcard sql/types/*.sql sql/tables/*.sql sql/functions/*.sql sql/procedures/*.sql)
	cat $^ > $@

DATA = $(wildcard updates/*--*.sql) sql/$(EXTENSION)--$(EXTVERSION).sql
EXTRA_CLEAN = sql/$(EXTENSION)--$(EXTVERSION).sql

PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

ISOLATION2_PATH ?= $(pgxsdir)/src/test/isolation2
ISOLATION2_PATH := $(abspath $(ISOLATION2_PATH))
ISOLATION2_OUT ?= $(CURDIR)/test/isolation2_results
ISOLATION2_OUT := $(abspath $(ISOLATION2_OUT))
ISOLATION2_TESTS ?=
ISOLATION2_SCHEDULE = $(if $(strip $(ISOLATION2_TESTS)),$(ISOLATION2_OUT)/isolation2_schedule,$(CURDIR)/test/isolation2/isolation2_schedule)
ISOLATION2_BINDIR = $(shell $(PG_CONFIG) --bindir)

.PHONY: isolationcheck
isolationcheck:
	@if [ ! -x "$(ISOLATION2_PATH)/pg_isolation2_regress" ]; then \
		echo "error: pg_isolation2_regress not found at $(ISOLATION2_PATH)/pg_isolation2_regress; set ISOLATION2_PATH to the Greengage isolation2 installation directory" >&2; \
		exit 1; \
	fi
	@mkdir -p "$(ISOLATION2_OUT)"
	@if [ -n "$(strip $(ISOLATION2_TESTS))" ]; then \
		{ for test in $(ISOLATION2_TESTS); do echo "test: $$test"; done; echo 'test: cleanup'; } > "$(ISOLATION2_SCHEDULE)"; \
	fi
	@cd "$(ISOLATION2_PATH)" && ./pg_isolation2_regress \
		--init-file="$(CURDIR)/test/isolation2/init_file" \
		--inputdir="$(CURDIR)/test/isolation2" \
		--outputdir="$(ISOLATION2_OUT)" \
		--bindir="$(ISOLATION2_BINDIR)" \
		--dbname="pg_partman_isolation2" \
		--schedule="$(ISOLATION2_SCHEDULE)"

.PHONY: lint # Lint the project
lint: .pre-commit-config.yaml
	@pre-commit run --show-diff-on-failure --color=always --all-files

## .git/hooks/pre-commit: Install the pre-commit hook
.git/hooks/pre-commit:
	@printf "#!/bin/sh\nmake lint\n" > $@
	@chmod +x $@
