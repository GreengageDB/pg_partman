# Greengage isolation2 tests

These tests use the `pg_isolation2_regress` installation supplied by Greengage. They require a running Greengage cluster, pg_partman installed with `make install`, and `PG_CONFIG` pointing to that installation's `pg_config`. The usual `PGHOST`, `PGPORT`, `PGUSER`, and related connection settings must allow the current user to create and drop databases.

The required isolation2 installation contains `pg_isolation2_regress`, `sql_isolation_testcase.py`, and the standard regression-test helper scripts. Python with the PostgreSQL driver used by that runner (`psycopg2` in current Greengage, or `pygresql.pg` in older versions) and Perl must also be available. pgTAP, dblink, pg_jobmon, gp_inject_fault, and the pg_partman background worker are not used.

## Running

Run the complete suite:

```sh
make isolationcheck
```

Run one test with the required setup and cleanup:

```sh
make isolationcheck ISOLATION2_TESTS=maintenance_lock
```

The default isolation2 installation is `$(pgxsdir)/src/test/isolation2`. Override it when necessary:

```sh
make isolationcheck ISOLATION2_PATH=/path/to/isolation2
```

Generated files go to `test/isolation2_results/`. Override the output directory with an absolute or relative path:

```sh
make isolationcheck ISOLATION2_OUT=/path/to/results
```

Per-test output is written to `results/` beneath the output directory. On failure, `regression.diffs` and `regression.out` are written to the output directory, and the command returns a non-zero status.

Every invocation uses the dedicated `pg_partman_isolation2` database. The regression framework drops and recreates this database before each run, so it must be treated as disposable.

## Adding a test

1. Add `sql/<name>.sql` and `expected/<name>.out`.
2. Add `test: <name>` to `isolation2_schedule` before `cleanup`.
3. Generate the expected output by running the test against Greengage, then review and save the output produced in `test/isolation2_results/results/<name>.out`.

The runner executes `setup.sql` automatically before the schedule. Tests selected through `ISOLATION2_TESTS` run that setup first and `cleanup` last. Use bounded statement timeouts for operations that can block.
