#!/usr/bin/env bash
set -uo pipefail

# Ghi lại toàn bộ phiên thao tác SSH (typescript + timing phát lại + metadata JSONL)
SID="sess-$(date -u +%Y%m%dT%H%M%SZ)-$$"
LOG_DIR="/var/log/his-audit/sessions"
TRANSCRIPT="${LOG_DIR}/${SID}.typescript"
TIMING="${LOG_DIR}/${SID}.timing"
JSONL="/var/log/his-audit/bastion-sessions.jsonl"
TS_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
CMD_STR="${SSH_ORIGINAL_COMMAND:-interactive}"
CLIENT_STR="${SSH_CONNECTION:-unknown}"

mkdir -p "${LOG_DIR}"

RC=0
if [[ -n "${SSH_ORIGINAL_COMMAND:-}" ]]; then
  script -q -e -f -T "${TIMING}" -c "${SSH_ORIGINAL_COMMAND}" "${TRANSCRIPT}"
  RC=$?
else
  script -q -e -f -T "${TIMING}" "${TRANSCRIPT}"
  RC=$?
fi

jq -cn \
  --arg timestamp "${TS_START}" \
  --arg session_id "${SID}" \
  --arg user "${USER:-ops}" \
  --arg client "${CLIENT_STR}" \
  --arg command "${CMD_STR}" \
  --arg transcript "${TRANSCRIPT}" \
  --arg timing "${TIMING}" \
  --argjson exit_code "${RC}" \
  '{timestamp: $timestamp, event: "bastion_session", session_id: $session_id, user: $user, client: $client, command: $command, transcript: $transcript, timing: $timing, exit_code: $exit_code}' \
  >> "${JSONL}"

exit "${RC}"
