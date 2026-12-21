#!/usr/bin/env bash
# Shared helpers: read instance id + region from terraform outputs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../infra"

tf_out() { terraform -chdir="$INFRA_DIR" output -raw "$1"; }

INSTANCE_ID="$(tf_out instance_id)"
REGION="$(terraform -chdir="$INFRA_DIR" output -raw connect_hint | sed -n 's/.*--region \([^ ]*\).*/\1/p')"
: "${REGION:=eu-central-1}"
