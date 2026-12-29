# Greengage notes

Currently only Greengage 7 is supported.

## Differences from upstream

pg_partman on Greengage 7 is different from upstream pg_partman 5.5.1 in the items that follow.

- The extension requires PostgreSQL 12 rather than PostgreSQL 14, matching Greengage 7.
- The extension does not create the foreign key from `part_config_sub` to `part_config`. `config_cleanup()`, `drop_partition_id()`, `drop_partition_time()` and `undo_partition()` delete the rows in `part_config_sub` themselves.
- `partition_data_id()`, `partition_data_time()`, `undo_partition()` and `partition_data_async()` move data through `__copy_table()` with `EXECUTE ON INITPLAN`. A common table expression (CTE) in Greengage can have only one writable clause.
- Data movement requires a role for which RLS is inactive on the affected tables. `SET row_security = off` raises an error when RLS applies; it does not bypass security policies.
- Callers take a `SHARE ROW EXCLUSIVE` lock on the source table before each `DELETE` that uses `__copy_table()`, so the statement snapshot is taken after concurrent transactions have committed. `undo_partition()` and `run_maintenance()` also share the `pg_partman partition_maintenance` advisory lock to serialize their work.
- The extension creates the partitions with `INCLUDING ENCODING INCLUDING RELOPT INCLUDING AM` and not with `INCLUDING COMPRESSION`. This option is available only in PostgreSQL 14 and later. Row- and column-oriented append-optimized tables and their storage options are supported.
- Greengage explicitly distributes `part_config` by `parent_table` and `part_config_sub` by `sub_parent`. New ID and time partitions, default partitions, and automatically created template tables explicitly inherit the parent's distribution clause with `pg_get_table_distributedby()`.
- `partition_data_async()` uses a parent-specific temporary table named `partman_tmp_storage_<parent>` rather than the generic upstream temporary table.
- The background worker starts only on the coordinator (`GP_ROLE_DISPATCH`) and uses Greengage-specific portal and SPI execution code.
- Some tests are different on Greengage. For most of these changes, a `-- GGDB:` comment in the test gives the reason. These include differences in parent-level `GRANT` and `REVOKE` behavior, primary key and unique index restrictions, the default sequence cache, and publication support on a partition root. Greengage also has a separate isolation2 suite with global deadlock detector and concurrency tests.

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

Do not run the tests in `test/test_pg17plus/` and `test/not_working_yet/`. The first group is for PostgreSQL 17 and later. The second group contains defective or incomplete tests.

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

### Isolation2 tests

Run the isolation2 suite with `make isolationcheck`. The suite recreates the disposable `pg_partman_isolation2` database, as described in `test/isolation2/README.md`.

The suite also has cluster-wide effects:

- `gdd_prepare.sql` enables `gp_enable_global_deadlock_detector` with `ALTER SYSTEM`, and `gdd_end.sql` disables it with `ALTER SYSTEM`.
- Each script restarts the coordinator once in immediate shutdown mode, so the suite restarts the coordinator twice and interrupts its active connections.
- `gdd_end.sql` always sets GDD to `off`, regardless of its original value. Restore the previous setting manually after the test if necessary.
- The scripts use a utility session on segment 0 and call `pg_ctl` against the coordinator data directory. Segment 0 must be able to access that directory and restart the coordinator process.

Run the suite only on a disposable test cluster where these configuration changes and restarts are acceptable.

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
