#!/usr/bin/env bash
# No cloud credentials. Providers are real for schema checks, mocked in tests.
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n infra/week10/shared/bootstrap.sh
terraform fmt -check -recursive infra/week10
for cloud in aws gcp; do
  root="infra/week10/$cloud"
  terraform -chdir="$root" init -backend=false -input=false -lockfile=readonly
  terraform -chdir="$root" validate
  terraform -chdir="$root" test
done
