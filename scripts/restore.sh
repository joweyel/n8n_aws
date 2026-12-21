#!/usr/bin/env bash
# Restore a full pg_dump backup from S3 into the running instance.
#
# The instance IAM role is WRITE-ONLY on the bucket by design, so the download
# does NOT happen with the instance's permissions. Instead this script (run on
# YOUR machine, with read + KMS-decrypt rights) generates a short-lived presigned
# URL; the instance simply HTTPS-GETs it and runs pg_restore. No read grant on
# the instance, no SSH, no open ports.
#
# Usage:
#   scripts/restore.sh                         # restore the most recent dump
#   scripts/restore.sh dumps/2026/10/26/n8n-20261026T030000Z.dump   # specific key
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

BUCKET="$(tf_out backup_bucket)"
KEY="${1:-}"

if [ -z "$KEY" ]; then
  echo "Finding most recent dump in s3://$BUCKET/dumps/ ..."
  KEY="$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "dumps/" --region "$REGION" \
          --query 'reverse(sort_by(Contents,&LastModified))[0].Key' --output text)"
  [ "$KEY" != "None" ] && [ -n "$KEY" ] || { echo "No dumps found."; exit 1; }
fi
echo "Restoring from: s3://$BUCKET/$KEY"
read -r -p "This OVERWRITES the current n8n database. Continue? [y/N] " ok
[ "$ok" = "y" ] || { echo "Aborted."; exit 0; }

# 10-minute presigned GET URL (uses YOUR credentials; KMS decrypt is transparent).
# base64-encode the presigned URL: it is full of '&', which bash 5.1+ treats as
# special in the replacement of ${var/pat/repl} (it means "the matched text") and
# would corrupt the URL (S3 -> 400 AuthorizationQueryParametersError). base64 has
# no '&', so it survives the substitution; we decode it on the instance.
URL_B64="$(aws s3 presign "s3://$BUCKET/$KEY" --expires-in 600 --region "$REGION" | base64 -w0)"

# Run the restore on the instance via SSM. Postgres creds are read from its .env.
read -r -d '' REMOTE <<'REMOTE_EOF' || true
set -euo pipefail
cd /opt/n8n
set -a; source ./.env; set +a
URL="$(printf %s '__URL_B64__' | base64 -d)"
curl -fsSL "$URL" -o /tmp/n8n-restore.dump
echo "Stopping n8n so no writes race the restore..."
docker compose stop n8n n8n-runner
docker compose exec -T postgres pg_restore --clean --if-exists --no-owner \
  -U "$POSTGRES_USER" -d "$POSTGRES_DB" < /tmp/n8n-restore.dump || true
docker compose start n8n n8n-runner
rm -f /tmp/n8n-restore.dump
echo "Restore finished."
REMOTE_EOF
REMOTE="${REMOTE/__URL_B64__/$URL_B64}"

echo "Sending restore command to $INSTANCE_ID ..."
# Encode as base64 so no quotes/newlines reach the AWS CLI parser, and run from a
# file (not piped into bash's stdin) so inner docker/pg commands can't swallow the
# rest of the script.
B64="$(printf '%s' "$REMOTE" | base64 -w0)"
CMD_ID="$(aws ssm send-command --instance-ids "$INSTANCE_ID" --region "$REGION" \
  --document-name "AWS-RunShellScript" \
  --parameters "{\"commands\":[\"printf %s $B64 | base64 -d > /tmp/_n8n_task.sh && bash /tmp/_n8n_task.sh\"]}" \
  --query 'Command.CommandId' --output text)"

echo "Waiting for command $CMD_ID ..."
aws ssm wait command-executed --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" || true
aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
  --region "$REGION" --query 'StandardOutputContent' --output text
