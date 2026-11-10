#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Tears down everything created by deploy.sh, in reverse dependency order.
# Uses CloudFormation for the stacks and the AWS CLI for everything created
# outside CloudFormation (broker resource-share association, MQ-managed
# PrivateLink endpoints, cross-region peering, and any leftover routes).
#
#   ./cleanup.sh          # delete all resources and the saved state
#
set -uo pipefail   # not -e: best-effort cleanup should continue past errors
cd "$(dirname "$0")"
source ./config.sh
source ./lib/common.sh
require_cmd aws
load_state

log "Starting cleanup. This removes brokers, private networking, peering, and the demo VPCs."

# ---------------------------------------------------------------------------
# 1. Disassociate the resource share from the standby broker (CLI).
#    This makes Amazon MQ remove the managed PrivateLink endpoints it created in
#    the broker VPC, so the resource gateway/configuration can be deleted later.
#    Deleting the broker (step 2) also removes them, but disassociating first
#    avoids a dependency error if the broker delete is slow.
# ---------------------------------------------------------------------------
if [ -n "${STANDBY_BROKER_ID:-}" ] && aws mq describe-broker --region "${STANDBY_REGION}" --broker-id "${STANDBY_BROKER_ID}" >/dev/null 2>&1; then
  log "Disassociating resource share from standby broker ${STANDBY_BROKER_ID} ..."
  # An empty list clears the association; the bare flag cannot express that.
  if aws mq update-broker --region "${STANDBY_REGION}" \
      --cli-input-json "{\"BrokerId\":\"${STANDBY_BROKER_ID}\",\"ResourceShareArns\":[]}" >/dev/null; then
    aws mq reboot-broker --region "${STANDBY_REGION}" \
      --broker-id "${STANDBY_BROKER_ID}" >/dev/null 2>&1 || true
    sleep 30
    # Run in a subshell: wait_broker_running calls die (exit) on timeout, which
    # would otherwise abort the whole cleanup.
    ( wait_broker_running "${STANDBY_REGION}" "${STANDBY_BROKER_ID}" ) \
      || warn "Standby broker did not return to RUNNING; continuing."
  else
    warn "Disassociation failed; continuing (deleting the broker also removes it)."
  fi
fi

# ---------------------------------------------------------------------------
# 2. Brokers in both Regions (CloudFormation). Deleting the brokers removes the
#    Amazon MQ ENIs and any MQ-managed endpoints, which must be gone before the
#    VPCs and the resource gateway can be deleted.
# ---------------------------------------------------------------------------
cfn_delete "${PRIMARY_REGION}" "${PRIMARY_BROKER_STACK}"
cfn_delete "${STANDBY_REGION}" "${STANDBY_BROKER_STACK}"

# ---------------------------------------------------------------------------
# 3. Private networking stack: resource gateway, resource configuration, RAM
#    share (CloudFormation).
# ---------------------------------------------------------------------------
cfn_delete "${STANDBY_REGION}" "${PRIVATE_NET_STACK}"

# ---------------------------------------------------------------------------
# 4. Cross-region VPC peering (CLI). Must be deleted before the VPCs. Falls back
#    to tag-based discovery if the local state file is missing.
# ---------------------------------------------------------------------------
delete_peering() {
  local pcx="${PCX_ID:-}"
  if [ -z "${pcx}" ] || [ "${pcx}" = "None" ]; then
    log "No peering ID in state; searching by tag in ${STANDBY_REGION} ..."
    pcx=$(aws ec2 describe-vpc-peering-connections --region "${STANDBY_REGION}" \
      --filters "Name=tag:Project,Values=${PROJECT}" \
                "Name=status-code,Values=active,pending-acceptance,provisioning" \
      --query 'VpcPeeringConnections[].VpcPeeringConnectionId' --output text 2>/dev/null || echo "")
  fi
  for id in ${pcx}; do
    [ -z "${id}" ] || [ "${id}" = "None" ] && continue
    log "Deleting VPC peering ${id} ..."
    # The requester side is the standby Region; deleting there removes it for both.
    aws ec2 delete-vpc-peering-connection --region "${STANDBY_REGION}" \
      --vpc-peering-connection-id "${id}" >/dev/null 2>&1 \
      || aws ec2 delete-vpc-peering-connection --region "${PRIMARY_REGION}" \
           --vpc-peering-connection-id "${id}" >/dev/null 2>&1 || true
  done
}
delete_peering

# ---------------------------------------------------------------------------
# 5. Network stacks: VPCs, subnets, route tables, jump hosts, IAM roles
#    (CloudFormation). Routes added by the CLI live in these route tables and
#    are removed automatically when the stacks delete.
# ---------------------------------------------------------------------------
cfn_delete "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}"
cfn_delete "${STANDBY_REGION}" "${STANDBY_NET_STACK}"

# ---------------------------------------------------------------------------
# 6. Best-effort sweep: warn about anything left that could incur charges, so a
#    failed stack delete does not leave silent costs behind.
# ---------------------------------------------------------------------------
sweep_check() {
  local left
  left=$(aws mq list-brokers --region "${STANDBY_REGION}" \
    --query "BrokerSummaries[?starts_with(BrokerName, '${PROJECT}-')].BrokerId" --output text 2>/dev/null || echo "")
  [ -n "${left}" ] && warn "Brokers still present in ${STANDBY_REGION}: ${left}"
  left=$(aws mq list-brokers --region "${PRIMARY_REGION}" \
    --query "BrokerSummaries[?starts_with(BrokerName, '${PROJECT}-')].BrokerId" --output text 2>/dev/null || echo "")
  [ -n "${left}" ] && warn "Brokers still present in ${PRIMARY_REGION}: ${left}"
  left=$(aws ec2 describe-vpc-peering-connections --region "${STANDBY_REGION}" \
    --filters "Name=tag:Project,Values=${PROJECT}" "Name=status-code,Values=active,pending-acceptance" \
    --query 'VpcPeeringConnections[].VpcPeeringConnectionId' --output text 2>/dev/null || echo "")
  [ -n "${left}" ] && warn "Peering connections still present: ${left}"
}
log "Verifying teardown ..."
sweep_check

# ---------------------------------------------------------------------------
# 7. Local state.
# ---------------------------------------------------------------------------
if [ -f "${STATE_FILE}" ]; then
  rm -f "${STATE_FILE}"
  log "Removed local state file."
fi

log "Cleanup complete. Review any WARN lines above for resources that need manual deletion."
