#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Configures RabbitMQ objects through the Management HTTP API.
# Because the brokers are private, every API call is executed ON a jump host
# inside the same VPC, via AWS Systems Manager (no SSH, no public broker access).
#
#   ./configure-rabbitmq.sh         # Steps 7-9: schema, TTL policy, federation
#   ./configure-rabbitmq.sh test    # Steps 10-11: federation status + message test
#
set -euo pipefail
cd "$(dirname "$0")"
source ./config.sh
source ./lib/common.sh
require_cmd aws python3
require_password
load_state

U="${RABBITMQ_USER}"; P="${RABBITMQ_PASSWORD}"
# These are only the base URLs of the broker Management API. They are never
# called from this machine; they are embedded in a curl command that runs ON
# the in-VPC jump host via SSM (see the api() function below).
PRIMARY_API="https://${PRIMARY_BROKER_HOST}/api"
STANDBY_API="https://${STANDBY_BROKER_HOST}/api"
VHOST="%2F"   # default vhost "/"

# role_env ROLE -> sets REGION, JUMP, BASE for "primary" or "standby"
role_env() {
  if [ "$1" = "primary" ]; then REGION="${PRIMARY_REGION}"; JUMP="${PRIMARY_JUMP}"; BASE="${PRIMARY_API}"
  else REGION="${STANDBY_REGION}"; JUMP="${STANDBY_JUMP}"; BASE="${STANDBY_API}"; fi
}

# api ROLE METHOD PATH [JSON]
# Runs `curl` against the broker Management API FROM that Region's jump host,
# over SSM. The operator machine never reaches the private broker directly; it
# only calls the SSM API, and the jump host (inside the VPC) calls the broker.
api() {
  local role="$1" method="$2" path="$3" data="${4:-}"
  role_env "${role}"
  local cmd="curl -sS --fail-with-body -u '${U}:${P}' -H 'content-type: application/json' -X ${method} '${BASE}${path}'"
  [ -n "${data}" ] && cmd="${cmd} -d '${data}'"
  # Let a failed request fail the SSM command so the step stops instead of
  # silently continuing.
  ssm_run "${REGION}" "${JUMP}" "${cmd} && echo ' OK'" \
    || die "[${role}] ${method} ${path} failed (see error above)."
}

# queue_depth ROLE -> prints the message count of the demo queue (just the number)
queue_depth() {
  local role="$1"; role_env "${role}"
  local cmd="curl -sS -u '${U}:${P}' '${BASE}/queues/${VHOST}/${RMQ_QUEUE}?columns=messages' | python3 -c \"import sys,json; print(json.load(sys.stdin).get('messages','?'))\""
  ssm_run "${REGION}" "${JUMP}" "${cmd}" 2>/dev/null | tr -d '[:space:]'
}

# purge_queue ROLE -> empties the demo queue (so the test starts from a clean state)
purge_queue() {
  local role="$1"; role_env "${role}"
  local cmd="curl -sS -u '${U}:${P}' -X DELETE '${BASE}/queues/${VHOST}/${RMQ_QUEUE}/contents'"
  ssm_run "${REGION}" "${JUMP}" "${cmd}" >/dev/null 2>&1 || true
}

# get_message ROLE -> prints the payload of the first message (peek; requeues it)
get_message() {
  local role="$1"; role_env "${role}"
  local body='{"count":1,"ackmode":"ack_requeue_true","encoding":"auto"}'
  local py="import sys,json; M=json.load(sys.stdin); print(M[0]['payload'] if M else '(no message)')"
  local cmd="curl -sS -u '${U}:${P}' -H 'content-type: application/json' -X POST '${BASE}/queues/${VHOST}/${RMQ_QUEUE}/get' -d '${body}' | python3 -c \"${py}\""
  ssm_run "${REGION}" "${JUMP}" "${cmd}" 2>/dev/null
}

# federation_status ROLE -> prints a concise status line (no upstream URI, which
# contains the broker password). De-duplicates the per-node entries the
# Management API returns.
federation_status() {
  local role="$1"; role_env "${role}"
  local py="import sys,json; L=json.load(sys.stdin); s=sorted(set((x.get('upstream','?'),x.get('status','?')) for x in L)); print(chr(10).join('  '+u+': '+st for u,st in s) or '  (no federation links yet)'); print('ACTIVE' if any(st=='running' for _,st in s) else 'NOT ACTIVE')"
  local cmd="curl -sS -u '${U}:${P}' '${BASE}/federation-links/${VHOST}' | python3 -c \"${py}\""
  ssm_run "${REGION}" "${JUMP}" "${cmd}"
}

# policy_on_standby -> prints the policy name applied to the standby demo queue
policy_on_standby() {
  role_env standby
  local cmd="curl -sS -u '${U}:${P}' '${BASE}/queues/${VHOST}/${RMQ_QUEUE}?columns=policy' | python3 -c \"import sys,json; print(json.load(sys.stdin).get('policy') or '(none)')\""
  ssm_run "${REGION}" "${JUMP}" "${cmd}" 2>/dev/null | tr -d '[:space:]'
}

# ttl_on_standby -> prints the effective message-ttl (ms) on the standby demo queue
ttl_on_standby() {
  role_env standby
  local py="import sys,json; q=json.load(sys.stdin); eff=q.get('effective_policy_definition') or {}; print(eff.get('message-ttl', (q.get('arguments') or {}).get('x-message-ttl','')))"
  local cmd="curl -sS -u '${U}:${P}' '${BASE}/queues/${VHOST}/${RMQ_QUEUE}?columns=effective_policy_definition,arguments' | python3 -c \"${py}\""
  ssm_run "${REGION}" "${JUMP}" "${cmd}" 2>/dev/null | tr -d '[:space:]'
}

configure_schema() { # ROLE - create exchange, queue, binding (Step 7)
  local role="$1"
  log "[$role] Creating exchange '${RMQ_EXCHANGE}', queue '${RMQ_QUEUE}', binding (rk=${RMQ_ROUTING_KEY})"
  api "${role}" PUT  "/exchanges/${VHOST}/${RMQ_EXCHANGE}" '{"type":"direct","durable":true}'
  api "${role}" PUT  "/queues/${VHOST}/${RMQ_QUEUE}" '{"durable":true}'
  api "${role}" POST "/bindings/${VHOST}/e/${RMQ_EXCHANGE}/q/${RMQ_QUEUE}" "{\"routing_key\":\"${RMQ_ROUTING_KEY}\"}"
}

do_configure() {
  wait_ssm_online "${PRIMARY_REGION}" "${PRIMARY_JUMP}"
  wait_ssm_online "${STANDBY_REGION}" "${STANDBY_JUMP}"

  # Step 7: identical schema on both brokers
  configure_schema primary
  configure_schema standby

  # Step 8: message TTL policy on the standby (a key factor in your RPO)
  log "[standby] Creating TTL policy 'dr-message-ttl' (${RMQ_TTL_MS} ms)"
  api standby PUT "/policies/${VHOST}/dr-message-ttl" \
    "{\"pattern\":\".*\",\"apply-to\":\"queues\",\"priority\":2,\"definition\":{\"message-ttl\":${RMQ_TTL_MS}}}"

  # Step 9: federation upstream + policy on the standby (downstream pulls from primary)
  # URL-encode the credentials: passwords may contain URI-reserved characters
  # (@ : / # ? etc.) that would otherwise corrupt the amqps:// URI.
  local enc_user enc_pass
  enc_user=$(printf '%s' "${U}" | python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.stdin.read(), safe=""))')
  enc_pass=$(printf '%s' "${P}" | python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.stdin.read(), safe=""))')
  local upstream_uri="amqps://${enc_user}:${enc_pass}@${PRIMARY_PRIVATE_DNS}:5671"
  log "[standby] Creating federation upstream 'dr-primary-upstream' -> ${PRIMARY_PRIVATE_DNS}"
  api standby PUT "/parameters/federation-upstream/${VHOST}/dr-primary-upstream" \
    "{\"value\":{\"uri\":\"${upstream_uri}\",\"ack-mode\":\"on-confirm\",\"reconnect-delay\":5}}"
  log "[standby] Creating federation policy 'dr-federate-exchanges' (exchanges)"
  api standby PUT "/policies/${VHOST}/dr-federate-exchanges" \
    '{"pattern":".*","apply-to":"exchanges","priority":1,"definition":{"federation-upstream-set":"all"}}'

  log "RabbitMQ configuration complete. Run './configure-rabbitmq.sh test' to verify."
}

do_test() {
  wait_ssm_online "${PRIMARY_REGION}" "${PRIMARY_JUMP}"
  wait_ssm_online "${STANDBY_REGION}" "${STANDBY_JUMP}"

  # Step 10: federation link status on the standby (concise)
  log "[standby] Federation link status:"
  federation_status standby

  # Step 11: publish on the primary and prove the same message lands on both
  # brokers. Purge first so the test starts clean and the read-back is the
  # message we just published.
  log "Queue '${RMQ_QUEUE}' current depth:  primary=$(queue_depth primary)  standby=$(queue_depth standby)"
  if [ "${PURGE_CONFIRM:-}" = "yes" ]; then
    log "PURGE_CONFIRM=yes set; purging without prompting."
  else
    printf '\033[1;33m[CONFIRM]\033[0m This will PURGE all messages from "%s" on BOTH brokers. Continue? [y/N] ' "${RMQ_QUEUE}"
    read -r reply
    case "${reply}" in
      y|Y|yes|YES) ;;
      *) die "Aborted by user. No messages were purged." ;;
    esac
  fi
  log "Purging '${RMQ_QUEUE}' on both brokers for a clean test ..."
  purge_queue primary
  purge_queue standby
  sleep 2
  log "Queue '${RMQ_QUEUE}' depth BEFORE publish:  primary=$(queue_depth primary)  standby=$(queue_depth standby)"

  local payload="dr-test-$(date -u +%Y%m%dT%H%M%SZ)-${RANDOM}"
  log "[primary] Publishing message to '${RMQ_EXCHANGE}' (rk=${RMQ_ROUTING_KEY}): ${payload}"
  api primary POST "/exchanges/${VHOST}/${RMQ_EXCHANGE}/publish" \
    "{\"properties\":{},\"routing_key\":\"${RMQ_ROUTING_KEY}\",\"payload\":\"${payload}\",\"payload_encoding\":\"string\"}"

  log "Waiting a few seconds for federation to replicate ..."
  sleep 8
  log "Queue '${RMQ_QUEUE}' depth AFTER publish:   primary=$(queue_depth primary)  standby=$(queue_depth standby)"

  local pmsg smsg
  pmsg=$(get_message primary)
  smsg=$(get_message standby)
  log "Message content on primary: \"${pmsg}\""
  log "Message content on standby: \"${smsg}\""
  if [ -n "${pmsg}" ] && [ "${pmsg}" = "${smsg}" ] && [ "${pmsg}" = "${payload}" ]; then
    log "MATCH: both brokers hold the identical message content - replicated successfully across Regions."
  else
    warn "Messages do not match yet (federation may still be catching up)."
    warn "  expected=\"${payload}\" primary=\"${pmsg}\" standby=\"${smsg}\""
  fi

  # Verify the message TTL policy is active on the standby (a key factor in your RPO and
  # bounds queue growth).
  log "Verifying message TTL on the standby queue ..."
  local pol ttl
  pol=$(policy_on_standby)
  ttl=$(ttl_on_standby)
  log "  standby '${RMQ_QUEUE}': policy=${pol}  message-ttl=${ttl} ms"
  if [ "${ttl}" = "${RMQ_TTL_MS}" ]; then
    log "TTL OK: standby messages expire after ${RMQ_TTL_MS} ms (~$(( RMQ_TTL_MS / 3600000 ))h), bounding the queue (a key factor in your RPO)."
  else
    warn "Standby TTL is '${ttl}', expected '${RMQ_TTL_MS}'. Check the 'dr-message-ttl' policy from Step 8."
  fi
}

case "${1:-configure}" in
  configure) do_configure ;;
  test)      do_test ;;
  *)         echo "usage: $0 [configure|test]"; exit 1 ;;
esac
