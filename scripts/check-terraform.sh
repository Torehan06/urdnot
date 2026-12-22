#!/usr/bin/env bash
# No cloud credentials. Providers are real for schema checks, mocked in tests.
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n infra/week10/shared/bootstrap.sh infra/week12/shared/install-k3s.sh
terraform fmt -check -recursive infra/week10
terraform fmt -check -recursive infra/week12
for root in infra/week10/aws infra/week10/gcp infra/week12/gcp; do
  terraform -chdir="$root" init -backend=false -input=false -lockfile=readonly
  terraform -chdir="$root" validate
  terraform -chdir="$root" test
done
