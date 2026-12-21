#!/usr/bin/env bash
# Daily backup of the n8n stack to S3 (SSE-KMS, customer-managed key).
#
# Produces two objects per run under timestamped keys (no bucket versioning):
#   flows/YYYY/MM/DD/workflows-<ts>.json   -> all workflows as JSON, NO secrets
#   dumps/YYYY/MM/DD/n8n-<ts>.dump         -> full pg_dump (-Fc), flows + encrypted
#                                             credentials + login + execution history
# A lifecycle rule on the bucket expires both prefixes after the retention period.
#
# Run from the instance by cron (see /etc/cron.d/n8n-backup, installed by user-data).
# Reads config + DB creds from /opt/n8n/.env.
set -euo pipefail

COMPOSE_DIR="/opt/n8n"
ENV_FILE="$COMPOSE_DIR/.env"
LOG_TAG="n8n-backup"

log() { logger -t "$LOG_TAG" -- "$*"; echo "[$(date -u +%FT%TZ)] $*"; }

# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

: "${BACKUP_BUCKET:?BACKUP_BUCKET missing from .env}"
: "${BACKUP_KMS_KEY_ID:?BACKUP_KMS_KEY_ID missing from .env}"
: "${POSTGRES_USER:?}"; : "${POSTGRES_DB:?}"
AWS_REGION_ARG=(${AWS_DEFAULT_REGION:+--region "$AWS_DEFAULT_REGION"})

TS="$(date -u +%Y%m%dT%H%M%SZ)"
DATE_PATH="$(date -u +%Y/%m/%d)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cd "$COMPOSE_DIR"
COMPOSE="docker compose -f $COMPOSE_DIR/docker-compose.yml"

# 1) Flows-only JSON export (no credentials). If your n8n version needs an
#    explicit --output path instead of stdout, adjust this line.
log "exporting workflows (flows-only JSON)"
$COMPOSE exec -T n8n n8n export:workflow --all > "$TMP/workflows.json"

# 2) Full database dump (custom format): flows + encrypted creds + login + history.
log "running pg_dump (full recovery dump)"
$COMPOSE exec -T postgres pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB" > "$TMP/n8n.dump"

# 3) Upload, server-side encrypted with the customer-managed KMS key.
log "uploading flows + dump to s3://$BACKUP_BUCKET"
aws "${AWS_REGION_ARG[@]}" s3 cp "$TMP/workflows.json" \
  "s3://$BACKUP_BUCKET/flows/$DATE_PATH/workflows-$TS.json" \
  --sse aws:kms --sse-kms-key-id "$BACKUP_KMS_KEY_ID"
aws "${AWS_REGION_ARG[@]}" s3 cp "$TMP/n8n.dump" \
  "s3://$BACKUP_BUCKET/dumps/$DATE_PATH/n8n-$TS.dump" \
  --sse aws:kms --sse-kms-key-id "$BACKUP_KMS_KEY_ID"

log "backup complete: workflows-$TS.json + n8n-$TS.dump"
