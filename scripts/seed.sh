#!/usr/bin/env bash
# Seed a fresh, running n8n instance from a local export folder (made by pull.sh).
#
#   scripts/seed.sh exports/n8n-export-2026-12-21_15-40-30Z          # default: import flows + credentials
#   scripts/seed.sh exports/n8n-export-2026-12-21_15-40-30Z --full   # 1:1 DB restore incl. history
#
# Default (robust): imports workflows.json + credentials.json. n8n re-encrypts
# the credentials with the NEW instance's own key, so no key needs to match.
#
# --full: pg_restore of n8n.dump (flows + encrypted creds + execution history)
# and pins the instance's N8N_ENCRYPTION_KEY to the one in encryption-key.txt so
# the restored credentials decrypt. This OVERWRITES the instance DB and key.
#
# Transport: your machine uploads the files to the bucket (default SSE-KMS),
# presigns them, the instance HTTPS-GETs them (same pattern as restore.sh).
#
# Requires: AWS CLI with a profile that can ssm:SendCommand + read/write the
# bucket. The target instance must be RUNNING and fully booted.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

FOLDER="${1:-}"; MODE="${2:-}"
{ [ -n "$FOLDER" ] && [ -d "$FOLDER" ]; } || { echo "usage: seed.sh <export-folder> [--full]"; exit 1; }
FOLDER="$(cd "$FOLDER" && pwd)"
BUCKET="$(tf_out backup_bucket)"
TS="$(date -u +%Y-%m-%d_%H-%M-%SZ)"
S3PFX="seed/$TS"

# upload a local file to the seed prefix and echo a 10-minute presigned GET URL
upload_and_presign() {
  local f="$1" key="$S3PFX/$(basename "$1")"
  aws s3 cp "$f" "s3://$BUCKET/$key" --region "$REGION" >&2
  aws s3 presign "s3://$BUCKET/$key" --expires-in 600 --region "$REGION"
}

# Presigned URLs are full of '&'. bash 5.1+ makes '&' special in the replacement
# of ${var/pat/repl} (it means "the matched text"), which silently corrupts the
# URL and makes S3 answer 400 AuthorizationQueryParametersError. So every URL is
# passed base64-encoded (base64's alphabet has no '&') and decoded on the box.
b64() { printf '%s' "$1" | base64 -w0; }

if [ "$MODE" = "--full" ]; then
  for f in n8n.dump encryption-key.txt; do
    [ -f "$FOLDER/$f" ] || { echo "missing $f in $FOLDER"; exit 1; }
  done
  echo "FULL restore from $FOLDER -> OVERWRITES the instance DB and encryption key."
  read -r -p "Continue? [y/N] " ok; [ "$ok" = "y" ] || { echo "Aborted."; exit 0; }
  DUMP_B64="$(b64 "$(upload_and_presign "$FOLDER/n8n.dump")")"
  KEY_B64="$(b64 "$(upload_and_presign "$FOLDER/encryption-key.txt")")"
  # Note: the key travels as a file (downloaded on the box), never inside the
  # command string, so special characters in it cannot break the shell.
  read -r -d '' REMOTE <<'REMOTE_EOF' || true
set -euo pipefail
cd /opt/n8n
set -a; source ./.env; set +a
C="docker compose -f /opt/n8n/docker-compose.yml"
DUMP_URL="$(printf %s '__DUMP_B64__' | base64 -d)"
KEY_URL="$(printf %s '__KEY_B64__' | base64 -d)"
curl -fsSL "$DUMP_URL" -o /tmp/seed.dump
curl -fsSL "$KEY_URL"  -o /tmp/seed.key
NEWKEY="$(tr -d '\r\n' < /tmp/seed.key)"
# pin the old encryption key so the restored credentials decrypt
grep -v '^N8N_ENCRYPTION_KEY=' ./.env > ./.env.new
printf 'N8N_ENCRYPTION_KEY=%s\n' "$NEWKEY" >> ./.env.new
mv ./.env.new ./.env
$C stop n8n n8n-runner
# Restore into a CLEAN schema. The fresh instance already ran n8n once, so it
# created its own tables; pg_restore --clean does not reliably drop them and n8n
# then crashes on next boot with 'relation "migrations" already exists'. Dropping
# and recreating the public schema guarantees an empty target for the dump.
$C exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;'
$C exec -T postgres pg_restore --no-owner -U "$POSTGRES_USER" -d "$POSTGRES_DB" < /tmp/seed.dump || true
$C up -d
rm -f /tmp/seed.dump /tmp/seed.key
echo "SEED_FULL_OK"
REMOTE_EOF
  REMOTE="${REMOTE/__DUMP_B64__/$DUMP_B64}"
  REMOTE="${REMOTE/__KEY_B64__/$KEY_B64}"
  MARKER="SEED_FULL_OK"
else
  for f in workflows.json credentials.json; do
    [ -f "$FOLDER/$f" ] || { echo "missing $f in $FOLDER"; exit 1; }
  done
  WF_B64="$(b64 "$(upload_and_presign "$FOLDER/workflows.json")")"
  CR_B64="$(b64 "$(upload_and_presign "$FOLDER/credentials.json")")"
  read -r -d '' REMOTE <<'REMOTE_EOF' || true
set -euo pipefail
cd /opt/n8n
C="docker compose -f /opt/n8n/docker-compose.yml"
WF_URL="$(printf %s '__WF_B64__' | base64 -d)"
CR_URL="$(printf %s '__CR_B64__' | base64 -d)"
curl -fsSL "$WF_URL" -o /tmp/seed-wf.json
curl -fsSL "$CR_URL" -o /tmp/seed-cr.json
# move the files into the n8n container, then import
$C exec -T n8n sh -c 'cat > /tmp/wf.json' < /tmp/seed-wf.json
$C exec -T n8n sh -c 'cat > /tmp/cr.json' < /tmp/seed-cr.json
$C exec -T n8n n8n import:workflow --input=/tmp/wf.json < /dev/null
$C exec -T n8n n8n import:credentials --input=/tmp/cr.json < /dev/null
rm -f /tmp/seed-wf.json /tmp/seed-cr.json
echo "SEED_IMPORT_OK"
REMOTE_EOF
  REMOTE="${REMOTE/__WF_B64__/$WF_B64}"
  REMOTE="${REMOTE/__CR_B64__/$CR_B64}"
  MARKER="SEED_IMPORT_OK"
fi

echo "Sending seed command to $INSTANCE_ID ..."
# Encode as base64 so no quotes/newlines reach the AWS CLI parser.
B64="$(printf '%s' "$REMOTE" | base64 -w0)"
CMD_ID="$(aws ssm send-command --instance-ids "$INSTANCE_ID" --region "$REGION" \
  --document-name "AWS-RunShellScript" \
  --parameters "{\"commands\":[\"printf %s $B64 | base64 -d > /tmp/_n8n_task.sh && bash /tmp/_n8n_task.sh\"]}" \
  --query 'Command.CommandId' --output text)"
aws ssm wait command-executed --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" || true
OUT="$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" --query 'StandardOutputContent' --output text)"
ERR="$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --region "$REGION" --query 'StandardErrorContent' --output text)"
echo "$OUT"
# tidy the seed temp copies off S3 (best effort)
aws s3 rm --recursive "s3://$BUCKET/$S3PFX/" --region "$REGION" >/dev/null 2>&1 || true
if ! grep -q "$MARKER" <<<"$OUT"; then
  echo "ERROR: seed did not complete on the instance." >&2
  [ -n "$ERR" ] && { echo "--- stderr ---" >&2; echo "$ERR" >&2; }
  exit 1
fi
echo "Seed complete. Re-check webhook URLs / anything tied to the new domain."
