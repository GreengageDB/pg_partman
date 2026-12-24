# Greengage notes

Currently only Greengage 7 is supported.

## Background worker

To activate a background worker:

1. Enable it in the `shared_preload_libraries`
```bash
gpconfig --masteronly -c shared_preload_libraries -v 'pg_partman_bgw'
```
2. Set necessary GUCs
```bash
# Coma separated database list in which maintenance will run on
gpconfig --masteronly --skipvalidation -c pg_partman_bgw.dbname -v 'postgres'
# The role that maintenance will run as. Recommended to not be a superuser
gpconfig --masteronly --skipvalidation -c pg_partman_bgw.role -v 'pg_partman_maintenance'
```
3. Restart cluster
```bash
gpstop -raf
```

## Tests

Tests in the pg_partman are using the pgtap extension https://github.com/theory/pgtap

### Audit tests

The audit regression tests require no `dblink` extension or connection configuration. Audit calls use the caller's transaction. The tests use unique schemas or tracked IDs for cleanup and should run in autocommit mode, preferably in a fresh test database:

```bash
pg_prove -d postgres -ovf test/test_ggdb/test-audit.sql
pg_prove -d postgres -ovf test/test_ggdb/test-audit-integration.sql
test/test_ggdb/test-audit-concurrency.sh
test/test_procedure/test-run-maintenance-procedure.sh
```

`test-audit.sql` covers the five audit APIs, one complete transaction/subtransaction rollback lifecycle, validation, atomicity, and coordinator guards. `test-audit-integration.sql` covers real partition operations, nested audit ownership, failure propagation, maintenance, and retention. The procedure test separately covers per-set commit boundaries, persisted failure diagnostics, secondary audit failure, and advisory locking.

The concurrency test requires `psql` on `PATH` (or set `PSQL` to its path) and uses independent client processes to check Greengage locking and parent/step consistency. Set `AUDIT_TEST_TIMEOUT` to change the per-call timeout in seconds.

`run_maintenance_proc()` holds its established session-level advisory lock across per-set commits. It snapshots the parent list before looping to avoid cursor lifetime differences across `COMMIT`. PL/pgSQL subtransactions roll back coordinator and segment work for a failed set, and error diagnostics returned to the coordinator are persisted only after that subtransaction ends. Function-level `search_path` settings remain scoped to their calls. See `doc/pg_partman.md` for durability limitations.

### Basic tests
Prerequirements:
```sql
-- Install the pg_partman extension into the partman schema
create schema partman;
create extension pg_partman with schema partman;
-- Install the pgtap extension
create extension pgtap;
```
For basic tests, the background worker should be disabled.

The basic tests are located in the root of the test directory and can be run with the next command:
```bash
pg_prove -d postgres -ovf test/*.sql
# Greengage specific tests
pg_prove -d postgres -ovf test/test_ggdb/*.sql
```

For most non-basic tests, there are prerequisites for the configuration in the test file header.

### Background worker tests

All background worker tests require `pg_partman_bgw.interval` to be 10.
```bash
gpconfig --masteronly --skipvalidation -c pg_partman_bgw.interval -v 10
gpstop -u
```

#### With superuser
Tests test-id-bgw.sql, test-id-bgw-mixed-case-schema.sql, and test-time-daily-bgw.sql require `pg_partman_bgw.role` to be a superuser.
```bash
gpconfig --masteronly --skipvalidation -c pg_partman_bgw.role -v 'gpadmin'
gpstop -u

pg_prove -d postgres -ovf test/test_bgw/test-id-bgw.sql
pg_prove -d postgres -ovf test/test_bgw/test-time-daily-bgw.sql
# Run in a fresh database without dblink or other automatic partition sets
pg_prove -d postgres -ovf test/test_bgw/test-maintenance-audit-failure-bgw.sql
# For the test-id-bgw-mixed-case-schema.sql test, it is require to create pg_partman 
# extension in the "PartMan" scheme (see test file header).
pg_prove -d postgres -ovf test/test_bgw/test-id-bgw-mixed-case-schema.sql
```

#### With non-superuser
Firstly, create the user `partman_maintainer`:
```sql
CREATE ROLE partman_maintainer WITH LOGIN;
```
Secondly, add `partman_owner` to the coordinator's `pg_hba.conf`. This role is created in the first part of the test.
```
local   postgres   partman_owner                  trust
host    postgres   partman_owner   127.0.0.1/32   trust
```

Then run tests:
```bash
# Run the first part as a superuser
pg_prove -d postgres -ovf test/test_bgw/test-id-nonsuperuser-bgw-part1.sql
# Run the second part as partman_owner
pg_prove -d postgres -U partman_owner -ovf test/test_bgw/test-id-nonsuperuser-bgw-part2.sql
# Run the third part as a superuser again
pg_prove -d postgres -ovf test/test_bgw/test-id-nonsuperuser-bgw-part3.sql
```

### Manual tests
Tests test-id-public-schema.sql and test-time-public-schema.sql require pg_partman installed in the public scheme.

Test test-time-30sec.sql can be quite flaky (see test file header).

#### Procedures
After each part test, print a message with the query that needs to be executed before running the next part.

#### RLS
The first part must be run as a superuser; it will create two roles (`partman_alpha` and `partman_beta`) that need to be added to `pg_hba.conf`.
```
local   postgres   partman_alpha                  trust
host    postgres   partman_alpha   127.0.0.1/32   trust
local   postgres   partman_beta                   trust
host    postgres   partman_beta    127.0.0.1/32   trust
```
```bash
pg_prove -d postgres -ovf test/test_manual/rls/test-part1-rls.sql
pg_prove -d postgres -U partman_alpha -ovf test/test_manual/rls/test-part2-rls-alpha.sql
pg_prove -d postgres -U partman_beta -ovf test/test_manual/rls/test-part3-rls-beta.sql
pg_prove -d postgres -U partman_alpha -ovf test/test_manual/rls/test-part4-rls-alpha.sql
pg_prove -d postgres -U partman_beta -ovf test/test_manual/rls/test-part5-rls-beta.sql
pg_prove -d postgres -U partman_alpha -ovf test/test_manual/rls/test-part6-rls-alpha.sql
pg_prove -d postgres -U partman_beta -ovf test/test_manual/rls/test-part7-rls-beta.sql
pg_prove -d postgres -ovf test/test_manual/rls/test-part8-rls.sql
```

### No search path
The single test in this group can be run as usual with pg_partman in the partman scheme.

### Non superuser
This test group is required to add roles `partman_basic` and `partman_owner` to `pg_hba.conf`:
```
local   postgres   partman_owner                  trust
host    postgres   partman_owner   127.0.0.1/32   trust
local   postgres   partman_basic                  trust
host    postgres   partman_basic   127.0.0.1/32   trust
```
```bash
pg_prove -d postgres -ovf test/test_nonsuperuser/test-nonsuperuser-part1.sql
pg_prove -d postgres -U partman_owner -ovf test/test_nonsuperuser/test-id-nonsuperuser-part2.sql
pg_prove -d postgres -U partman_basic -ovf test/test_nonsuperuser/test-time-hourly-nonsuperuser-part2.sql
pg_prove -d postgres -ovf test/test_nonsuperuser/test-nonsuperuser-part3.sql
```

### Procedure

Tests in this test group are divided into subgroups, and after each part, a test print query must be executed before starting the next part.

### Tablespace

The single test in this directory is requiring a tablespace named `mytablespace` to exist in database.
```bash
mkdir -p /tmp/mytablespace
```
```sql
CREATE TABLESPACE mytablespace LOCATION '/tmp/mytablespace';
```
```bash
pg_prove -d postgres -ovf test/test_tablespace/test-time-daily-native-tablespace.sql
```
