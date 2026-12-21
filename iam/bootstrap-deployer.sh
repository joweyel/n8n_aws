#!/usr/bin/env bash
# Bootstrap a least-privilege Terraform deployer for the n8n stack.
#
# Run this ONCE, authenticated as a principal that can manage IAM (your admin
# user/role - i.e. configure that account BEFORE running this). It:
#   1. creates IAM user n8n-deployer            (if it does not exist)
#   2. creates/updates customer-managed policy "n8n-deploy" and attaches it
#   3. creates an access key and stores it in a local AWS CLI profile
# Afterwards: `export AWS_PROFILE=n8n-deployer` and continue with Terraform.
#
# Idempotent: re-running updates the policy and only makes a new key if room
# exists (IAM allows max 2 keys per user). The secret key is written straight
# into ~/.aws/credentials via `aws configure set` - it is never printed.
#
# Usage:   iam/bootstrap-deployer.sh [user_name] [profile_name]
#          AWS_REGION=eu-central-1 iam/bootstrap-deployer.sh
set -euo pipefail

USER_NAME="${1:-n8n-deployer}"
PROFILE="${2:-n8n-deployer}"
REGION="${AWS_REGION:-eu-central-1}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY_FILE="$SCRIPT_DIR/operator-policy.json"

[ -f "$POLICY_FILE" ] || { echo "ERROR: $POLICY_FILE not found"; exit 1; }

echo "== running as (must be able to manage IAM) =="
aws sts get-caller-identity --output table

echo "== 1. ensure IAM user '$USER_NAME' exists =="
if aws iam get-user --user-name "$USER_NAME" >/dev/null 2>&1; then
  echo "   exists - leaving it."
else
  aws iam create-user --user-name "$USER_NAME" >/dev/null
  echo "   created."
fi

echo "== 2. attach operator policy (customer-managed 'n8n-deploy') =="
# An inline USER policy is capped at 2048 chars; this policy is larger, so use a
# customer-managed policy (6144-char limit, whitespace not counted) and attach it.
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/n8n-deploy"
# operator-policy.json ships with an __ACCOUNT_ID__ placeholder (so no real account id
# is committed to the repo); fill it in with this caller's account id before use.
RENDERED_POLICY="$(mktemp)"
trap 'rm -f "$RENDERED_POLICY"' EXIT
sed "s/__ACCOUNT_ID__/${ACCOUNT_ID}/g" "$POLICY_FILE" > "$RENDERED_POLICY"
if aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
  echo "   policy exists - setting a fresh default version"
  # IAM keeps max 5 versions; drop the non-default ones before adding a new default.
  for V in $(aws iam list-policy-versions --policy-arn "$POLICY_ARN" \
      --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text); do
    aws iam delete-policy-version --policy-arn "$POLICY_ARN" --version-id "$V" || true
  done
  aws iam create-policy-version --policy-arn "$POLICY_ARN" \
    --policy-document "file://$RENDERED_POLICY" --set-as-default >/dev/null
else
  aws iam create-policy --policy-name n8n-deploy \
    --policy-document "file://$RENDERED_POLICY" >/dev/null
  echo "   created managed policy $POLICY_ARN"
fi
# Remove any stale inline policy from an earlier run (ignore if none exists).
aws iam delete-user-policy --user-name "$USER_NAME" --policy-name n8n-deploy >/dev/null 2>&1 || true
aws iam attach-user-policy --user-name "$USER_NAME" --policy-arn "$POLICY_ARN"
echo "   attached $POLICY_ARN"

echo "== 3. access key -> ~/.aws profile '$PROFILE' =="
KEY_COUNT="$(aws iam list-access-keys --user-name "$USER_NAME" \
  --query 'length(AccessKeyMetadata)' --output text)"
if [ "$KEY_COUNT" -ge 2 ]; then
  echo "   WARNING: '$USER_NAME' already has $KEY_COUNT access keys (max 2)."
  echo "   Delete one (aws iam delete-access-key ...) or reuse an existing key."
  echo "   Skipping key creation."
else
  # One call returns both fields; avoids a second create and avoids needing jq.
  read -r AKID SECRET < <(aws iam create-access-key --user-name "$USER_NAME" \
    --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text)
  aws configure set aws_access_key_id     "$AKID"   --profile "$PROFILE"
  aws configure set aws_secret_access_key "$SECRET" --profile "$PROFILE"
  aws configure set region                "$REGION" --profile "$PROFILE"
  unset SECRET
  echo "   stored key $AKID in ~/.aws (profile '$PROFILE', region $REGION)."
  echo "   waiting ~10s for IAM to propagate the new key..."
  sleep 10
fi

echo
echo "Done. Continue with:"
echo "  export AWS_PROFILE=$PROFILE"
echo "  aws sts get-caller-identity          # should now show user/$USER_NAME"
echo "  cd \"$SCRIPT_DIR/../infra\""
echo "  cp terraform.tfvars.example terraform.tfvars   # paste ngrok_authtoken"
echo "  terraform init && terraform plan     # proves the restricted policy works"
