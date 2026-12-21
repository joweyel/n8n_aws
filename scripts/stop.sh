#!/usr/bin/env bash
# Stop the n8n instance. The EBS volumes (root + data) persist, so flows, login,
# and the n8n account all survive. After this you pay only for EBS storage.
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

echo "Stopping $INSTANCE_ID ..."
aws ec2 stop-instances --instance-ids "$INSTANCE_ID" --region "$REGION" >/dev/null
aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID" --region "$REGION"
echo "Stopped. Compute billing paused; EBS storage still bills (~a few EUR/month)."
