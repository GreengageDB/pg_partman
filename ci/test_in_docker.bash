#!/usr/bin/env bash
# Entry point for running the tests locally in the Greengage CI image, see
# ci/README.md. Arguments are passed to ci/test.bash.
set -eo pipefail

cd /home/gpadmin
bash /home/gpadmin/pg_partman/ci/install.bash
cd /home/gpadmin/pg_partman
su gpadmin -c 'bash ci/test.bash "$@"' -- bash "$@"
