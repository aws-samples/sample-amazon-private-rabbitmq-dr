#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Shared configuration for the cross-region RabbitMQ DR automation.
# Source this file from the other scripts: `source config.sh`
#
# Override any value by exporting it before running a script, e.g.:
#   export STANDBY_REGION=ap-southeast-2
#   ./deploy.sh all

# --- Project naming ---------------------------------------------------------
export PROJECT="${PROJECT:-mqdr}"

# --- Regions (default: Tokyo primary, Sydney standby, matching the blog) -----
export PRIMARY_REGION="${PRIMARY_REGION:-ap-northeast-1}"   # Tokyo  (VPC-A)
export STANDBY_REGION="${STANDBY_REGION:-ap-southeast-2}"   # Sydney (VPC-B)

# --- Non-overlapping CIDRs (required for cross-region VPC peering) ----------
export PRIMARY_VPC_CIDR="${PRIMARY_VPC_CIDR:-10.0.0.0/16}"
export PRIMARY_PRIVATE_SUBNET1_CIDR="${PRIMARY_PRIVATE_SUBNET1_CIDR:-10.0.1.0/24}"
export PRIMARY_PRIVATE_SUBNET2_CIDR="${PRIMARY_PRIVATE_SUBNET2_CIDR:-10.0.2.0/24}"

export STANDBY_VPC_CIDR="${STANDBY_VPC_CIDR:-10.1.0.0/16}"
export STANDBY_PRIVATE_SUBNET1_CIDR="${STANDBY_PRIVATE_SUBNET1_CIDR:-10.1.1.0/24}"
export STANDBY_PRIVATE_SUBNET2_CIDR="${STANDBY_PRIVATE_SUBNET2_CIDR:-10.1.2.0/24}"

# --- Broker settings --------------------------------------------------------
# DEPLOYMENT_MODE: SINGLE_INSTANCE (cheapest, 1 AZ) or CLUSTER_MULTI_AZ (3 nodes).
export DEPLOYMENT_MODE="${DEPLOYMENT_MODE:-SINGLE_INSTANCE}"
export BROKER_INSTANCE_TYPE="${BROKER_INSTANCE_TYPE:-mq.m7g.medium}"
# Pinned: the scripts are tested only with RabbitMQ 4.3 (not overridable).
export BROKER_ENGINE_VERSION="4.3"
export RABBITMQ_USER="${RABBITMQ_USER:-admin}"
# Password must be 12-250 chars, no commas. Provide via env, do not commit secrets.
export RABBITMQ_PASSWORD="${RABBITMQ_PASSWORD:-}"

# --- RabbitMQ demo objects (match the blog) ---------------------------------
export RMQ_EXCHANGE="${RMQ_EXCHANGE:-example_exchange}"
export RMQ_QUEUE="${RMQ_QUEUE:-example_queue}"
export RMQ_ROUTING_KEY="${RMQ_ROUTING_KEY:-1}"
export RMQ_TTL_MS="${RMQ_TTL_MS:-86400000}"   # 24h, a key factor in your RPO

# --- Derived stack names ----------------------------------------------------
export PRIMARY_NET_STACK="${PROJECT}-net-primary"
export STANDBY_NET_STACK="${PROJECT}-net-standby"
export PRIMARY_BROKER_STACK="${PROJECT}-broker-primary"
export STANDBY_BROKER_STACK="${PROJECT}-broker-standby"
export PRIVATE_NET_STACK="${PROJECT}-privatenet"

# --- Paths ------------------------------------------------------------------
export IAC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CFN_DIR="${IAC_DIR}/cloudformation"
export STATE_DIR="${IAC_DIR}/.state"
export STATE_FILE="${STATE_DIR}/${PROJECT}.env"
