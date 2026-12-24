#!/usr/bin/env bash
# Runs the pg_partman pgTAP tests against the Greengage demo cluster prepared
# by ci/install.bash. Must be run as gpadmin from the repository root.
#
# Usage: ci/test.bash [GROUP...]
#
# Without arguments all groups run, in the order of ALL_GROUPS below. The setup
# each group needs is described in doc/greengage_notes.md. The full pg_prove
# output of each group is saved to $LOG_DIR/<group>.log.
set -euo pipefail

source /usr/local/greengage-db-devel/greengage_path.sh
source /home/gpadmin/gpdb_src/gpAux/gpdemo/gpdemo-env.sh

export PGDATABASE=postgres

LOG_DIR=${LOG_DIR:-/logs}
# The bgw group goes last: the other groups need the background worker to be off.
ALL_GROUPS=(main ggdb no_search_path tablespace procedure nonsuperuser bgw)

last_output=$(mktemp)
trap 'rm -f "$last_output"' EXIT

sql() {
  psql -X -v ON_ERROR_STOP=1 "$@"
}

# prove GROUP [pg_prove option...] FILE...
prove() {
  local group=$1 rc=0
  shift
  pg_prove --comments --verbose --failures "$@" 2>&1 | tee "$last_output" || rc=$?
  cat "$last_output" >> "$LOG_DIR/$group.log"
  return "$rc"
}

# Let the given roles connect to the test database without a password.
allow_login() {
  local hba=$COORDINATOR_DATA_DIRECTORY/pg_hba.conf role
  for role in "$@"; do
    grep -qE "^local\s+$PGDATABASE\s+$role\s" "$hba" && continue
    printf '%s\n' \
      "local   $PGDATABASE   $role                  trust" \
      "host    $PGDATABASE   $role   127.0.0.1/32   trust" >> "$hba"
  done
  gpstop -u
}

install_extension() {
  local schema=$1
  sql -c "CREATE SCHEMA $schema" -c "CREATE EXTENSION pg_partman SCHEMA $schema"
}

uninstall_extension() {
  local schema=$1
  sql -c 'DROP EXTENSION pg_partman' -c "DROP SCHEMA $schema"
}

group_main() {
  prove main test/*.sql
}

group_ggdb() {
  prove ggdb test/test_ggdb/*.sql
}

group_no_search_path() {
  prove no_search_path test/test_no_search_path/*.sql
}

group_tablespace() {
  local rc=0 location
  location=$(mktemp -d)
  sql -c "CREATE TABLESPACE mytablespace LOCATION '$location'" || return 1
  prove tablespace test/test_tablespace/*.sql || rc=1
  sql -c 'DROP TABLESPACE mytablespace' || rc=1
  rm -rf "$location"
  return "$rc"
}

# Each procedure test is split into parts. Every part but the last one ends by
# printing the CALL statement that has to be run before the next part.
group_procedure() {
  local rc=0 first base part call
  for first in test/test_procedure/*-part1.sql; do
    base=${first%-part1.sql}
    call=
    for part in "$base"-part*.sql; do
      if [[ $part != "$first" ]]; then
        if [[ -n $call ]]; then
          echo ">>> $call"
          sql -c "$call" || rc=1
        else
          echo "No CALL statement was printed by the part before $part" >&2
          rc=1
        fi
      fi
      prove procedure "$part" || rc=1
      call=$(sed -n 's/.*please run the following[^"]*"\(CALL [^"]*\)".*/\1/p' "$last_output" | tail -n 1)
    done
  done
  return "$rc"
}

group_nonsuperuser() {
  local rc=0 dir=test/test_nonsuperuser
  allow_login partman_owner partman_basic || return 1
  prove nonsuperuser "$dir/test-nonsuperuser-part1.sql" || rc=1
  prove nonsuperuser -U partman_owner "$dir/test-id-nonsuperuser-part2.sql" || rc=1
  prove nonsuperuser -U partman_basic "$dir/test-time-hourly-nonsuperuser-part2.sql" || rc=1
  prove nonsuperuser "$dir/test-nonsuperuser-part3.sql" || rc=1
  return "$rc"
}

bgw_role() {
  gpconfig --masteronly --skipvalidation -c pg_partman_bgw.role -v "$1" && gpstop -u
}

group_bgw() {
  local rc=0 dir=test/test_bgw guc
  gpconfig --masteronly -c shared_preload_libraries -v pg_partman_bgw &&
    gpconfig --masteronly --skipvalidation -c pg_partman_bgw.dbname -v "$PGDATABASE" &&
    gpconfig --masteronly --skipvalidation -c pg_partman_bgw.interval -v 10 &&
    gpconfig --masteronly --skipvalidation -c pg_partman_bgw.role -v "$(id -un)" &&
    gpstop -raf || return 1

  # undo_partition() locks part_config first and the partitions after that,
  # while the maintenance started by the background worker does it the other
  # way around, so the two deadlock if they overlap. The tests wait longer for
  # the deadlock check, so that the maintenance is the one to be cancelled: it
  # is simply repeated on the next run of the background worker.
  local deadlock_timeout=20s
  local options="-c deadlock_timeout=$deadlock_timeout"

  # Maintenance run by a superuser
  PGOPTIONS=$options prove bgw "$dir/test-id-bgw.sql" "$dir/test-time-daily-bgw.sql" || rc=1

  # The same with pg_partman installed to a mixed case schema
  if uninstall_extension partman && install_extension '"PartMan"'; then
    PGOPTIONS=$options prove bgw "$dir/test-id-bgw-mixed-case-schema.sql" || rc=1
  else
    rc=1
  fi
  { uninstall_extension '"PartMan"' && install_extension partman; } || rc=1

  # Maintenance run by a non-superuser. partman_owner is created by part1 and
  # is not allowed to set deadlock_timeout itself.
  if sql -c 'CREATE ROLE partman_maintainer WITH LOGIN' &&
      bgw_role partman_maintainer && allow_login partman_owner; then
    prove bgw "$dir/test-id-nonsuperuser-bgw-part1.sql" || rc=1
    sql -c "ALTER ROLE partman_owner SET deadlock_timeout = '$deadlock_timeout'" || rc=1
    prove bgw -U partman_owner "$dir/test-id-nonsuperuser-bgw-part2.sql" || rc=1
    prove bgw "$dir/test-id-nonsuperuser-bgw-part3.sql" || rc=1
  else
    rc=1
  fi

  # Turn the background worker off again
  for guc in shared_preload_libraries pg_partman_bgw.dbname pg_partman_bgw.interval pg_partman_bgw.role; do
    gpconfig --masteronly --skipvalidation -r "$guc" || rc=1
  done
  gpstop -raf || rc=1
  sql -c 'DROP OWNED BY partman_maintainer' -c 'DROP ROLE partman_maintainer' || rc=1
  return "$rc"
}

if (( $# > 0 )); then
  groups=("$@")
else
  groups=("${ALL_GROUPS[@]}")
fi
for group in "${groups[@]}"; do
  if ! declare -F "group_$group" > /dev/null; then
    echo "Unknown test group: $group (known groups: ${ALL_GROUPS[*]})" >&2
    exit 2
  fi
done

mkdir -p "$LOG_DIR"
sql -c 'CREATE EXTENSION IF NOT EXISTS pgtap'
if [[ -z $(sql -Atc "SELECT 1 FROM pg_extension WHERE extname = 'pg_partman'") ]]; then
  install_extension partman
fi

failed=()
for group in "${groups[@]}"; do
  echo "::group::Test group: $group"
  rc=0
  "group_$group" || rc=$?
  echo "::endgroup::"
  if (( rc != 0 )); then
    echo "Test group $group FAILED"
    failed+=("$group")
  else
    echo "Test group $group passed"
  fi
done

if (( ${#failed[@]} > 0 )); then
  echo "Failed test groups: ${failed[*]}"
  exit 1
fi
echo "All test groups passed: ${groups[*]}"
