#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Cross-region RabbitMQ DR - step-by-step deployment.
# Mirrors the blog walkthrough. Run a single step or the whole flow.
#
#   ./deploy.sh network              # VPCs, subnets, jump hosts, peering, routes (prereq)
#   ./deploy.sh brokers              # private RabbitMQ brokers in both Regions (prereq)
#   ./deploy.sh verify-connectivity  # Step 1: standby jump host reaches primary broker
#   ./deploy.sh private-networking   # Steps 2-4: resource gateway, config, RAM share
#   ./deploy.sh associate            # Steps 5-6: associate share, reboot, get DNS name
#   ./deploy.sh configure            # Steps 7-9: schema, TTL, federation (via jump hosts)
#   ./deploy.sh test                 # Steps 10-11: verify federation and replicate a message
#   ./deploy.sh all                  # everything, in order
#
set -euo pipefail
cd "$(dirname "$0")"
source ./config.sh
source ./lib/common.sh
require_cmd aws python3
require_password

# ---------------------------------------------------------------------------
# Prerequisite: networks in both Regions + cross-region peering + routes
# ---------------------------------------------------------------------------
do_network() {
  cfn_deploy "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}" "${CFN_DIR}/network.yaml" \
    "ProjectName=${PROJECT}" "RoleName=primary" \
    "VpcCidr=${PRIMARY_VPC_CIDR}" \
    "PrivateSubnet1Cidr=${PRIMARY_PRIVATE_SUBNET1_CIDR}" "PrivateSubnet2Cidr=${PRIMARY_PRIVATE_SUBNET2_CIDR}" \
    "PeerVpcCidr=${STANDBY_VPC_CIDR}"
  cfn_deploy "${STANDBY_REGION}" "${STANDBY_NET_STACK}" "${CFN_DIR}/network.yaml" \
    "ProjectName=${PROJECT}" "RoleName=standby" \
    "VpcCidr=${STANDBY_VPC_CIDR}" \
    "PrivateSubnet1Cidr=${STANDBY_PRIVATE_SUBNET1_CIDR}" "PrivateSubnet2Cidr=${STANDBY_PRIVATE_SUBNET2_CIDR}" \
    "PeerVpcCidr=${PRIMARY_VPC_CIDR}"

  # Capture outputs
  put_state PRIMARY_VPC_ID       "$(cfn_output "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}" VpcId)"
  put_state PRIMARY_PRIV1        "$(cfn_output "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}" PrivateSubnet1Id)"
  put_state PRIMARY_BROKER_SG    "$(cfn_output "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}" BrokerSecurityGroupId)"
  put_state PRIMARY_PRIV_RT      "$(cfn_output "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}" PrivateRouteTableId)"
  put_state PRIMARY_JUMP         "$(cfn_output "${PRIMARY_REGION}" "${PRIMARY_NET_STACK}" JumpHostInstanceId)"
  put_state STANDBY_VPC_ID       "$(cfn_output "${STANDBY_REGION}" "${STANDBY_NET_STACK}" VpcId)"
  put_state STANDBY_PRIV1        "$(cfn_output "${STANDBY_REGION}" "${STANDBY_NET_STACK}" PrivateSubnet1Id)"
  put_state STANDBY_PRIV2        "$(cfn_output "${STANDBY_REGION}" "${STANDBY_NET_STACK}" PrivateSubnet2Id)"
  put_state STANDBY_BROKER_SG    "$(cfn_output "${STANDBY_REGION}" "${STANDBY_NET_STACK}" BrokerSecurityGroupId)"
  put_state STANDBY_PRIV_RT      "$(cfn_output "${STANDBY_REGION}" "${STANDBY_NET_STACK}" PrivateRouteTableId)"
  put_state STANDBY_JUMP         "$(cfn_output "${STANDBY_REGION}" "${STANDBY_NET_STACK}" JumpHostInstanceId)"

  setup_peering
}

# Cross-region VPC peering is created by the CLI (CloudFormation cannot accept a
# peering request in the peer Region, and cross-region route wiring is awkward).
setup_peering() {
  load_state
  local existing pcx
  existing=$(aws ec2 describe-vpc-peering-connections --region "${STANDBY_REGION}" \
    --filters "Name=requester-vpc-info.vpc-id,Values=${STANDBY_VPC_ID}" \
              "Name=accepter-vpc-info.vpc-id,Values=${PRIMARY_VPC_ID}" \
              "Name=status-code,Values=active,pending-acceptance,provisioning" \
    --query 'VpcPeeringConnections[0].VpcPeeringConnectionId' --output text 2>/dev/null || echo "None")

  if [ "${existing}" = "None" ] || [ -z "${existing}" ]; then
    log "Creating cross-region VPC peering (Sydney -> Tokyo) ..."
    pcx=$(aws ec2 create-vpc-peering-connection --region "${STANDBY_REGION}" \
      --vpc-id "${STANDBY_VPC_ID}" --peer-vpc-id "${PRIMARY_VPC_ID}" \
      --peer-region "${PRIMARY_REGION}" \
      --tag-specifications "ResourceType=vpc-peering-connection,Tags=[{Key=Name,Value=${PROJECT}-peering},{Key=Project,Value=${PROJECT}}]" \
      --query 'VpcPeeringConnection.VpcPeeringConnectionId' --output text)
  else
    pcx="${existing}"; log "Reusing existing peering ${pcx}."
  fi
  put_state PCX_ID "${pcx}"

  log "Accepting peering ${pcx} in ${PRIMARY_REGION} ..."
  for _ in $(seq 1 20); do
    aws ec2 accept-vpc-peering-connection --region "${PRIMARY_REGION}" \
      --vpc-peering-connection-id "${pcx}" >/dev/null 2>&1 && break
    sleep 5
  done
  local pstatus
  for _ in $(seq 1 24); do
    pstatus=$(aws ec2 describe-vpc-peering-connections --region "${PRIMARY_REGION}" \
      --vpc-peering-connection-ids "${pcx}" \
      --query 'VpcPeeringConnections[0].Status.Code' --output text 2>/dev/null || echo "unknown")
    [ "${pstatus}" = "active" ] && break
    sleep 5
  done
  [ "${pstatus}" = "active" ] || die "Peering ${pcx} is '${pstatus}', not active. Check it in the ${PRIMARY_REGION} console."

  # Enable cross-VPC DNS resolution on both sides.
  aws ec2 modify-vpc-peering-connection-options --region "${STANDBY_REGION}" \
    --vpc-peering-connection-id "${pcx}" \
    --requester-peering-connection-options AllowDnsResolutionFromRemoteVpc=true >/dev/null 2>&1 || true
  aws ec2 modify-vpc-peering-connection-options --region "${PRIMARY_REGION}" \
    --vpc-peering-connection-id "${pcx}" \
    --accepter-peering-connection-options AllowDnsResolutionFromRemoteVpc=true >/dev/null 2>&1 || true

  # Routes: the private route tables (broker, resource gateway, and jump host
  # subnets) need a route to the peer VPC CIDR over the peering connection.
  log "Adding peering routes in both Regions ..."
  aws ec2 create-route --region "${STANDBY_REGION}" \
    --route-table-id "${STANDBY_PRIV_RT}" \
    --destination-cidr-block "${PRIMARY_VPC_CIDR}" \
    --vpc-peering-connection-id "${pcx}" >/dev/null 2>&1 || warn "Standby route may already exist."
  aws ec2 create-route --region "${PRIMARY_REGION}" \
    --route-table-id "${PRIMARY_PRIV_RT}" \
    --destination-cidr-block "${STANDBY_VPC_CIDR}" \
    --vpc-peering-connection-id "${pcx}" >/dev/null 2>&1 || warn "Primary route may already exist."
  log "Peering ${pcx} active with routes and DNS resolution."
}

# ---------------------------------------------------------------------------
# Prerequisite: private RabbitMQ brokers in both Regions
# ---------------------------------------------------------------------------
do_brokers() {
  require_state network PRIMARY_PRIV1 PRIMARY_BROKER_SG STANDBY_PRIV1 STANDBY_BROKER_SG
  cfn_deploy "${PRIMARY_REGION}" "${PRIMARY_BROKER_STACK}" "${CFN_DIR}/broker.yaml" \
    "ProjectName=${PROJECT}" "RoleName=primary" "EngineVersion=${BROKER_ENGINE_VERSION}" \
    "HostInstanceType=${BROKER_INSTANCE_TYPE}" "DeploymentMode=${DEPLOYMENT_MODE}" \
    "SubnetId=${PRIMARY_PRIV1}" "SecurityGroupId=${PRIMARY_BROKER_SG}" \
    "Username=${RABBITMQ_USER}" "Password=${RABBITMQ_PASSWORD}"
  cfn_deploy "${STANDBY_REGION}" "${STANDBY_BROKER_STACK}" "${CFN_DIR}/broker.yaml" \
    "ProjectName=${PROJECT}" "RoleName=standby" "EngineVersion=${BROKER_ENGINE_VERSION}" \
    "HostInstanceType=${BROKER_INSTANCE_TYPE}" "DeploymentMode=${DEPLOYMENT_MODE}" \
    "SubnetId=${STANDBY_PRIV1}" "SecurityGroupId=${STANDBY_BROKER_SG}" \
    "Username=${RABBITMQ_USER}" "Password=${RABBITMQ_PASSWORD}"

  put_state PRIMARY_BROKER_ID "$(cfn_output "${PRIMARY_REGION}" "${PRIMARY_BROKER_STACK}" BrokerId)"
  put_state STANDBY_BROKER_ID "$(cfn_output "${STANDBY_REGION}" "${STANDBY_BROKER_STACK}" BrokerId)"
  load_state
  wait_broker_running "${PRIMARY_REGION}" "${PRIMARY_BROKER_ID}"
  wait_broker_running "${STANDBY_REGION}" "${STANDBY_BROKER_ID}"
  put_state PRIMARY_BROKER_HOST "$(broker_console_host "${PRIMARY_REGION}" "${PRIMARY_BROKER_ID}")"
  put_state STANDBY_BROKER_HOST "$(broker_console_host "${STANDBY_REGION}" "${STANDBY_BROKER_ID}")"
  log "Primary broker host: $(get_state PRIMARY_BROKER_HOST)"
  log "Standby broker host: $(get_state STANDBY_BROKER_HOST)"
}

# ---------------------------------------------------------------------------
# Step 1: verify cross-region connectivity from the standby jump host
# ---------------------------------------------------------------------------
do_verify_connectivity() {
  require_state brokers STANDBY_JUMP PRIMARY_BROKER_HOST
  wait_ssm_online "${STANDBY_REGION}" "${STANDBY_JUMP}"
  local host="${PRIMARY_BROKER_HOST}"
  log "Testing DNS + TCP 5671 from standby jump host to primary broker (${host}) ..."
  ssm_run "${STANDBY_REGION}" "${STANDBY_JUMP}" \
    "set -e; getent hosts ${host} || nslookup ${host} || true; timeout 5 bash -c '</dev/tcp/${host}/5671' && echo 'TCP 5671 OK' || echo 'TCP 5671 FAILED (expected before private networking is set up)'"
}

# ---------------------------------------------------------------------------
# Steps 2-4: VPC Lattice resource gateway, resource configuration, RAM share
# ---------------------------------------------------------------------------
do_private_networking() {
  require_state brokers STANDBY_VPC_ID STANDBY_PRIV1 STANDBY_PRIV2 STANDBY_BROKER_SG PRIMARY_BROKER_HOST
  cfn_deploy "${STANDBY_REGION}" "${PRIVATE_NET_STACK}" "${CFN_DIR}/private-networking.yaml" \
    "ProjectName=${PROJECT}" "VpcId=${STANDBY_VPC_ID}" \
    "SubnetIds=${STANDBY_PRIV1},${STANDBY_PRIV2}" \
    "SecurityGroupId=${STANDBY_BROKER_SG}" \
    "PrimaryBrokerEndpoint=${PRIMARY_BROKER_HOST}"
  put_state RESOURCE_SHARE_ARN "$(cfn_output "${STANDBY_REGION}" "${PRIVATE_NET_STACK}" ResourceShareArn)"
  log "Resource share ARN: $(get_state RESOURCE_SHARE_ARN)"
}

# ---------------------------------------------------------------------------
# Steps 5-6: associate the share with the standby broker, reboot, get DNS name
# ---------------------------------------------------------------------------
do_associate() {
  require_state private-networking STANDBY_BROKER_ID RESOURCE_SHARE_ARN
  require_mq_private_networking_cli
  log "Associating resource share with standby broker (UpdateBroker) ..."
  aws mq update-broker --region "${STANDBY_REGION}" \
    --broker-id "${STANDBY_BROKER_ID}" \
    --resource-share-arns "${RESOURCE_SHARE_ARN}" >/dev/null
  log "Rebooting standby broker to apply the network path ..."
  aws mq reboot-broker --region "${STANDBY_REGION}" --broker-id "${STANDBY_BROKER_ID}" >/dev/null
  sleep 30
  wait_broker_running "${STANDBY_REGION}" "${STANDBY_BROKER_ID}"

  log "Retrieving the private DNS name via describe-shared-resources ..."
  local dns
  for _ in $(seq 1 20); do
    dns=$(aws mq describe-shared-resources --region "${STANDBY_REGION}" \
      --broker-id "${STANDBY_BROKER_ID}" \
      --query "SharedResources[?Type=='RESOURCE'].DnsNames[]|[?contains(@,'.mq.')]|[0]" \
      --output text 2>/dev/null || echo "")
    [ -n "${dns}" ] && [ "${dns}" != "None" ] && break
    sleep 15
  done
  [ -n "${dns}" ] && [ "${dns}" != "None" ] || die "Could not obtain the private DNS name. Check describe-shared-resources output."
  put_state PRIMARY_PRIVATE_DNS "${dns}"
  log "Primary reachable from standby via private DNS: ${dns}"
}

# ---------------------------------------------------------------------------
# Steps 7-9: schema on both brokers, TTL on standby, federation on standby
# ---------------------------------------------------------------------------
do_configure() {
  require_state associate PRIMARY_BROKER_HOST STANDBY_BROKER_HOST PRIMARY_JUMP STANDBY_JUMP PRIMARY_PRIVATE_DNS
  ./configure-rabbitmq.sh
}

# ---------------------------------------------------------------------------
# Steps 10-11: verify federation status and replicate a test message
# ---------------------------------------------------------------------------
do_test() {
  load_state
  ./configure-rabbitmq.sh test
}

do_all() {
  do_network
  do_brokers
  do_verify_connectivity || true
  do_private_networking
  do_associate
  do_configure
  do_test
  log "Done. The standby in ${STANDBY_REGION} is now federating from the primary in ${PRIMARY_REGION}."
}

usage() {
  sed -n '2,20p' "$0"
}

case "${1:-}" in
  network)             do_network ;;
  brokers)             do_brokers ;;
  verify-connectivity) do_verify_connectivity ;;
  private-networking)  do_private_networking ;;
  associate)           do_associate ;;
  configure)           do_configure ;;
  test)                do_test ;;
  all)                 do_all ;;
  *)                   usage; exit 1 ;;
esac
