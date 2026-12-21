#!/usr/bin/env bash
# Pull the current n8n state (database + flows + credentials) from the running
# instance into a local, UNENCRYPTED folder you can re-seed later with seed.sh.
#
# Transport: the instance exports into a temp dir and uploads to the backup
# bucket (it has write-only S3); your machine then downloads with its own
# read + KMS-decrypt credentials and deletes the temp copies. No SSH, no open
# ports (same SSM pattern as restore.sh).
#
# Output: exports/n8n-export-YYYY-MM-DD_HH-MM-SSZ/
#   n8n.dump            full pg_dump (-Fc): flows + encrypted creds + history
#   workflows.json      all flows (readable, no secrets)
#   credentials.json    credentials DECRYPTED (plaintext secrets!) -> portable
#   encryption-key.txt  the n8n encryption key (needed only for a --full restore)
#   meta.txt            when/where this came from
#
# Requires: AWS CLI with a profile that can ssm:SendCommand on the instance and
# read + KMS-decrypt the bucket (your admin profile). The instance must be
# RUNNING and fully booted. No Session Manager plugin needed (send-command, not
# an interactive shell).
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

BUCKET="$(tf_out backup_bucket)"
TS="$(date -u +%Y-%m-%d_%H-%M-%SZ)"
DEST_DIR="$SCRIPT_DIR/../exports/n8n-export-$TS"

echo "Pulling n8n state from $INSTANCE_ID (export -> S3 -> local) ..."

# --- what runs ON the instance: export everything, upload to s3://bucket/exports/<ts>/
read -r -d '' REMOTE <<'REMOTE_EOF' || true
set -euo pipefail
cd /opt/n8n
set -a; source ./.env; set +a
TS="__TS__"
DEST="s3://$BACKUP_BUCKET/exports/$TS"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
C="docker compose -f /opt/n8n/docker-compose.yml"
# flows (no secrets); credentials DECRYPTED; full DB dump.
# n8n prints startup log lines to stdout, so write to a file INSIDE the
# container (--output) and cat that back -> the JSON files stay clean.
$C exec -T n8n n8n export:workflow --all --output=/tmp/wf.json < /dev/null
$C exec -T n8n sh -c 'cat /tmp/wf.json' < /dev/null > "$TMP/workflows.json"
$C exec -T n8n n8n export:credentials --all --decrypted --output=/tmp/cr.json < /dev/null
$C exec -T n8n sh -c 'cat /tmp/cr.json' < /dev/null > "$TMP/credentials.json"
$C exec -T n8n sh -c 'rm -f /tmp/wf.json /tmp/cr.json' < /dev/null
$C exec -T postgres pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB" < /dev/null > "$TMP/n8n.dump"
printf '%s\n' "$N8N_ENCRYPTION_KEY" > "$TMP/encryption-key.txt"
{ echo "exported_at=$(date -u +%FT%TZ)"; echo "postgres_db=$POSTGRES_DB"; } > "$TMP/meta.txt"
RG=(${AWS_DEFAULT_REGION:+--region "$AWS_DEFAULT_REGION"})
for f in workflows.json credentials.json n8n.dump encryption-key.txt meta.txt; do
  aws "${RG[@]}" s3 cp "$TMP/$f" "$DEST/$f" --sse aws:kms --sse-kms-key-id "$BACKUP_KMS_KEY_ID"
done
echo "PULL_UPLOAD_OK $DEST"
REMOTE_EOF
REMOTE="${REMOTE/__TS__/$TS}"

# Encode the script as base64 so no quotes/newlines reach the AWS CLI parser;
# the instance decodes and runs it. Parameters go as clean JSON.
B64="$(printf '%s' "$REMOTE" | base64 -w0)"
CMD_ID="$(aws ssm send-command --instance-ids "$INSTANCE_ID" --region "$REGION" \
  --document-name "AWS-RunShellScript" \
  --parameters "{\"commands\":[\"printf %s $B64 | base64 -d > /tmp/_n8n_task.sh && bash /tmp/_n8n_task.sh\"]}" \
  --query 'Command.CommandId' --output text)"
echo "Waiting for export command $CMD_ID ..."
aws ssm wait command-executed --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" || true
OUT="$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" --query 'StandardOutputContent' --output text)"
ERR="$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" --query 'StandardErrorContent' --output text)"
echo "$OUT"
if ! grep -q "PULL_UPLOAD_OK" <<<"$OUT"; then
  echo "ERROR: export did not complete on the instance." >&2
  [ -n "$ERR" ] && { echo "--- stderr ---" >&2; echo "$ERR" >&2; }
  exit 1
fi

mkdir -p "$DEST_DIR"
echo "Downloading to $DEST_DIR ..."
aws s3 cp --recursive "s3://$BUCKET/exports/$TS/" "$DEST_DIR/" --region "$REGION"
# tidy the temp copies off S3 (best effort; needs s3:DeleteObject)
aws s3 rm --recursive "s3://$BUCKET/exports/$TS/" --region "$REGION" \
  || echo "note: could not delete temp objects under s3://$BUCKET/exports/$TS/ (remove by hand if you like)"

echo
echo "Done. Local offline copy:"
ls -la "$DEST_DIR"
echo
echo "WARNING: credentials.json holds PLAINTEXT secrets. Keep this folder private."
