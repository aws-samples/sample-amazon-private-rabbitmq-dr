#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Shared helper functions for the DR automation scripts.

# --- Logging ----------------------------------------------------------------
log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# --- Preconditions ----------------------------------------------------------
require_cmd() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "Required command not found: $c"
  done
}

require_password() {
  [ -n "${RABBITMQ_PASSWORD}" ] || die "Set RABBITMQ_PASSWORD (12-250 chars) before running. Example: read -rs -p 'RabbitMQ password: ' RABBITMQ_PASSWORD && export RABBITMQ_PASSWORD"
  [ "${#RABBITMQ_PASSWORD}" -ge 12 ] || die "RABBITMQ_PASSWORD must be at least 12 characters."
  case "${RABBITMQ_PASSWORD}" in
    *,*|*\'*) die "RABBITMQ_PASSWORD must not contain commas or single quotes." ;;
  esac
}

# The broker resource-share association requires a recent AWS CLI v2 that
# includes the Amazon MQ private networking parameters (GA June 2026).
require_mq_private_networking_cli() {
  if ! aws mq update-broker help 2>/dev/null | grep -q -- '--resource-share-arns'; then
    err "Your AWS CLI does not support 'mq update-broker --resource-share-arns'."
    err "Detected: $(aws --version 2>&1)"
    err "Amazon MQ private networking needs the latest AWS CLI v2. Upgrade it and"
    err "ensure that version is first on your PATH (a v1 install can shadow v2):"
    err "  https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
    die "Upgrade the AWS CLI and re-run this step."
  fi
}

# --- Simple key/value state store -------------------------------------------
# Persists CloudFormation outputs and IDs across step-by-step runs.
state_init() { mkdir -p "${STATE_DIR}"; touch "${STATE_FILE}"; }

put_state() { # put_state KEY VALUE
  local key="$1" val="$2"
  state_init
  grep -v "^export ${key}=" "${STATE_FILE}" > "${STATE_FILE}.tmp" 2>/dev/null || true
  mv "${STATE_FILE}.tmp" "${STATE_FILE}"
  printf 'export %s=%q\n' "${key}" "${val}" >> "${STATE_FILE}"
}

load_state() { state_init; # shellcheck disable=SC1090
  source "${STATE_FILE}"; }

require_state() { # require_state STEP KEY... -> dies if a prior step's output is missing
  local step="$1"; shift
  load_state
  for k in "$@"; do
    eval "[ -n \"\${$k:-}\" ]" || die "${k} is not set. Run './deploy.sh ${step}' first (it may not have finished)."
  done
}

get_state() { # get_state KEY -> prints value (empty if unset)
  load_state; eval "printf '%s' \"\${$1:-}\""
}

# --- CloudFormation helpers -------------------------------------------------
cfn_deploy() { # cfn_deploy REGION STACK TEMPLATE "Key=Val Key=Val ..."
  local region="$1" stack="$2" template="$3"; shift 3
  # A stack left in ROLLBACK_COMPLETE (or a failed create/review) cannot be
  # updated; it must be deleted before redeploying. Handle that automatically so
  # re-running a step after a failure just works.
  local status
  status=$(aws cloudformation describe-stacks --region "${region}" --stack-name "${stack}" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "NONE")
  case "${status}" in
    ROLLBACK_COMPLETE|ROLLBACK_FAILED|CREATE_FAILED|REVIEW_IN_PROGRESS)
      warn "Stack ${stack} is in ${status}; deleting it before redeploy ..."
      aws cloudformation delete-stack --region "${region}" --stack-name "${stack}"
      aws cloudformation wait stack-delete-complete --region "${region}" --stack-name "${stack}" 2>/dev/null || true
      ;;
  esac
  log "Deploying stack ${stack} in ${region} ..."
  aws cloudformation deploy \
    --region "${region}" \
    --stack-name "${stack}" \
    --template-file "${template}" \
    --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset \
    ${*:+--parameter-overrides "$@"}
}

cfn_output() { # cfn_output REGION STACK OUTPUT_KEY
  aws cloudformation describe-stacks \
    --region "$1" --stack-name "$2" \
    --query "Stacks[0].Outputs[?OutputKey=='$3'].OutputValue" \
    --output text 2>/dev/null
}

cfn_delete() { # cfn_delete REGION STACK
  local region="$1" stack="$2"
  if aws cloudformation describe-stacks --region "${region}" --stack-name "${stack}" >/dev/null 2>&1; then
    log "Deleting stack ${stack} in ${region} ..."
    aws cloudformation delete-stack --region "${region}" --stack-name "${stack}"
    aws cloudformation wait stack-delete-complete --region "${region}" --stack-name "${stack}" 2>/dev/null \
      && log "Deleted ${stack}." || warn "Stack ${stack} delete wait timed out; check the console."
  else
    log "Stack ${stack} not found in ${region}; skipping."
  fi
}

# --- Broker helpers ---------------------------------------------------------
wait_broker_running() { # wait_broker_running REGION BROKER_ID
  local region="$1" id="$2" state
  log "Waiting for broker ${id} (${region}) to reach RUNNING ..."
  for _ in $(seq 1 60); do
    state=$(aws mq describe-broker --region "${region}" --broker-id "${id}" \
      --query 'BrokerState' --output text 2>/dev/null || echo "UNKNOWN")
    [ "${state}" = "RUNNING" ] && { log "Broker ${id} is RUNNING."; return 0; }
    printf '  broker state: %s\n' "${state}"
    sleep 30
  done
  die "Broker ${id} did not reach RUNNING in time."
}

broker_console_host() { # broker_console_host REGION BROKER_ID -> b-xxx.mq.region.amazonaws.com
  aws mq describe-broker --region "$1" --broker-id "$2" \
    --query 'BrokerInstances[0].ConsoleURL' --output text 2>/dev/null \
    | sed -E 's#^https?://##; s#/.*$##'
}

# --- SSM run-on-jump-host helper --------------------------------------------
ssm_run() { # ssm_run REGION INSTANCE_ID "shell command"  -> prints stdout
  local region="$1" instance="$2" cmd="$3" cid status
  cid=$(aws ssm send-command \
    --region "${region}" \
    --instance-ids "${instance}" \
    --document-name "AWS-RunShellScript" \
    --parameters "commands=[$(printf '%s' "$cmd" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')]" \
    --query 'Command.CommandId' --output text) || die "ssm send-command failed"
  for _ in $(seq 1 40); do
    status=$(aws ssm get-command-invocation --region "${region}" \
      --command-id "${cid}" --instance-id "${instance}" \
      --query 'Status' --output text 2>/dev/null || echo "Pending")
    case "${status}" in
      Success) aws ssm get-command-invocation --region "${region}" --command-id "${cid}" \
                 --instance-id "${instance}" --query 'StandardOutputContent' --output text; return 0;;
      Failed|Cancelled|TimedOut) aws ssm get-command-invocation --region "${region}" --command-id "${cid}" \
                 --instance-id "${instance}" --query 'StandardErrorContent' --output text >&2; return 1;;
    esac
    sleep 5
  done
  die "ssm command ${cid} did not finish in time"
}

wait_ssm_online() { # wait_ssm_online REGION INSTANCE_ID
  local region="$1" instance="$2" ping
  log "Waiting for SSM agent on ${instance} (${region}) ..."
  for _ in $(seq 1 40); do
    ping=$(aws ssm describe-instance-information --region "${region}" \
      --filters "Key=InstanceIds,Values=${instance}" \
      --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || echo "None")
    [ "${ping}" = "Online" ] && { log "SSM online for ${instance}."; return 0; }
    sleep 15
  done
  die "SSM agent for ${instance} never came online."
}
