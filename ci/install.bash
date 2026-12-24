#!/usr/bin/env bash
# Prepares the Greengage CI container for the pg_partman tests: installs
# Greengage, creates a demo cluster, installs pgTAP with pg_prove and builds
# pg_partman. Must be run as root from /home/gpadmin.
set -xeo pipefail

# pgTAP release to build. The pg_partman test suite needs pgTAP >= 1.2.0.
PGTAP_VERSION=${PGTAP_VERSION:-v1.3.4}

source gpdb_src/concourse/scripts/common.bash
install_and_configure_gpdb
gpdb_src/concourse/scripts/setup_gpadmin_user.bash
make_cluster

source /usr/local/greengage-db-devel/greengage_path.sh
source /home/gpadmin/gpdb_src/gpAux/gpdemo/gpdemo-env.sh

# pg_prove
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  libtap-parser-sourcehandler-pgtap-perl

# pgTAP
pgtap_src=$(mktemp -d)
git clone --depth 1 --branch "$PGTAP_VERSION" https://github.com/theory/pgtap.git "$pgtap_src"
make -C "$pgtap_src" install
rm -rf "$pgtap_src"

pushd "$(dirname "$0")/.."
  make install
  chown -R gpadmin:gpadmin /usr/local/greengage-db-devel
popd

mkdir -p /logs
chown gpadmin:gpadmin /logs
