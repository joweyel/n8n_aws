#!/usr/bin/env bash
# Open a root shell on the instance via SSM Session Manager (no SSH, no open
# ports). Requires the Session Manager plugin for the AWS CLI installed locally.
# Useful commands once inside:
#   sudo -i
#   cd /opt/n8n && docker compose ps
#   docker compose logs -f n8n
#   tail -f /var/log/n8n-bootstrap.log
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

echo "Opening SSM session to $INSTANCE_ID ..."
aws ssm start-session --target "$INSTANCE_ID" --region "$REGION"
