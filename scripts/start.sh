#!/usr/bin/env bash
# Start the n8n instance and wait until it is running. Billing for compute
# resumes now; while stopped you pay only for EBS storage.
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

echo "Starting $INSTANCE_ID ..."
aws ec2 start-instances --instance-ids "$INSTANCE_ID" --region "$REGION" >/dev/null
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID" --region "$REGION"
echo "Running. n8n will be reachable at: $(terraform -chdir="$(dirname "${BASH_SOURCE[0]}")/../infra" output -raw n8n_url)"
echo "(Give the stack ~30-60s to boot and reconnect the ngrok tunnel.)"
