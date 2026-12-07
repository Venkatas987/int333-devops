#!/usr/bin/env bash
# nagios/plugins/notify_webhook.sh
# Sends structured JSON alerts for Nagios CRITICAL, WARNING, UNKNOWN, and RECOVERY events.
# Reads NAGIOS_WEBHOOK_URL from environment or /etc/nagios4/webhook.env (never hardcoded),
# masks secret URL paths in logs, and always records an audit line in alerts.jsonl.

set -uo pipefail

ENV_WEBHOOK="${NAGIOS_WEBHOOK_URL:-}"
ENV_ALERT_LOG="${NAGIOS_ALERT_LOG:-}"
ENV_ENV_NAME="${NAGIOS_ENV:-}"

ALERT_TYPE=""
HOST_NAME=""
HOST_ADDR="unknown"
ALERT_STATE=""
SERVICE_DESC=""
ALERT_OUTPUT=""
ALERT_TS=""
ENV_FILE="${NAGIOS_WEBHOOK_ENV:-/etc/nagios4/webhook.env}"
ARG_WEBHOOK=""
ARG_LOG=""
ARG_ENV=""

usage() {
  cat << 'EOF'
Usage: notify_webhook.sh -t <type> -H <host> -S <state> [options]

Required:
  -t  Nagios notification type (e.g., PROBLEM, RECOVERY, ACKNOWLEDGEMENT)
  -H  Monitored host name
  -S  Host or service state (e.g., CRITICAL, WARNING, OK, DOWN, UP)

Options:
  -A  Host address (default: unknown)
  -D  Service description (omit for host-level notifications)
  -O  Plugin output / diagnostic message
  -T  Timestamp string (default: current UTC ISO-8601)
  -e  Environment label (e.g., staging, production)
  -c  Config env file path (default: /etc/nagios4/webhook.env)
  -w  Webhook URL override (default: NAGIOS_WEBHOOK_URL from env/config)
  -l  Local JSONL alert audit log path (default: /var/log/nagios4/alerts.jsonl)
EOF
}

while getopts ":t:H:A:S:D:O:T:e:c:w:l:h" opt; do
  case "$opt" in
    t) ALERT_TYPE="$OPTARG" ;;
    H) HOST_NAME="$OPTARG" ;;
    A) HOST_ADDR="$OPTARG" ;;
    S) ALERT_STATE="$OPTARG" ;;
    D) SERVICE_DESC="$OPTARG" ;;
    O) ALERT_OUTPUT="$OPTARG" ;;
    T) ALERT_TS="$OPTARG" ;;
    e) ARG_ENV="$OPTARG" ;;
    c) ENV_FILE="$OPTARG" ;;
    w) ARG_WEBHOOK="$OPTARG" ;;
    l) ARG_LOG="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) echo "UNKNOWN - Option -$OPTARG requires an argument." >&2; exit 3 ;;
    \?) echo "UNKNOWN - Invalid option -$OPTARG." >&2; exit 3 ;;
  esac
done

if [ -z "$ALERT_TYPE" ] || [ -z "$HOST_NAME" ] || [ -z "$ALERT_STATE" ]; then
  echo "UNKNOWN - Required flags -t, -H, and -S must be provided." >&2
  usage >&2
  exit 3
fi

if [ -z "$ALERT_TS" ]; then
  ALERT_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
fi

FILE_WEBHOOK=""
FILE_LOG=""
FILE_ENV=""

strip_quotes() {
  local s="$1"
  s="${s#\"}"
  s="${s%\"}"
  s="${s#\'}"
  s="${s%\'}"
  printf '%s' "$s"
}

if [ -r "$ENV_FILE" ]; then
  while IFS='=' read -r raw_key raw_val || [ -n "$raw_key" ]; do
    raw_key="${raw_key#"${raw_key%%[![:space:]]*}"}"
    raw_key="${raw_key%"${raw_key##*[![:space:]]}"}"
    case "$raw_key" in
      ""|"#"*) continue ;;
      NAGIOS_WEBHOOK_URL) FILE_WEBHOOK="$(strip_quotes "${raw_val:-}")" ;;
      NAGIOS_ALERT_LOG)   FILE_LOG="$(strip_quotes "${raw_val:-}")" ;;
      NAGIOS_ENV)         FILE_ENV="$(strip_quotes "${raw_val:-}")" ;;
    esac
  done < "$ENV_FILE"
fi

WEBHOOK_URL="${ARG_WEBHOOK:-${ENV_WEBHOOK:-$FILE_WEBHOOK}}"
ALERT_LOG="${ARG_LOG:-${ENV_ALERT_LOG:-${FILE_LOG:-/var/log/nagios4/alerts.jsonl}}}"
ENV_NAME="${ARG_ENV:-${ENV_ENV_NAME:-${FILE_ENV:-unknown}}}"

redact_url() {
  local url="$1"
  if [[ "$url" =~ ^(https?://[^/]+) ]]; then
    printf '%s/***' "${BASH_REMATCH[1]}"
  else
    printf 'invalid-url'
  fi
}

case "$ALERT_STATE" in
  CRITICAL|DOWN) SEVERITY="critical" ;;
  WARNING)       SEVERITY="warning" ;;
  OK|UP)
    if [ "$ALERT_TYPE" = "RECOVERY" ]; then
      SEVERITY="resolved"
    else
      SEVERITY="ok"
    fi
    ;;
  *)             SEVERITY="info" ;;
esac

TARGET_LABEL="$HOST_NAME"
if [ -n "$SERVICE_DESC" ]; then
  TARGET_LABEL="${HOST_NAME} / ${SERVICE_DESC}"
fi

SUMMARY_TEXT="[${ALERT_TYPE}] (${ENV_NAME}) ${TARGET_LABEL} is ${ALERT_STATE}: ${ALERT_OUTPUT}"

build_payload() {
  local is_discord=0
  if [[ "$WEBHOOK_URL" == *"discord.com/api/webhooks"* && "$WEBHOOK_URL" != *"/slack" ]]; then
    is_discord=1
  fi
  if command -v python3 >/dev/null 2>&1; then
    A_TYPE="$ALERT_TYPE" \
    A_HOST="$HOST_NAME" \
    A_ADDR="$HOST_ADDR" \
    A_SVC="$SERVICE_DESC" \
    A_STATE="$ALERT_STATE" \
    A_SEV="$SEVERITY" \
    A_ENV="$ENV_NAME" \
    A_OUT="$ALERT_OUTPUT" \
    A_TS="$ALERT_TS" \
    A_TEXT="$SUMMARY_TEXT" \
    A_IS_DISCORD="$is_discord" \
    python3 -c '
import json, os
payload = {
    "source": "nagios4",
    "type": os.environ["A_TYPE"],
    "severity": os.environ["A_SEV"],
    "environment": os.environ["A_ENV"],
    "host": os.environ["A_HOST"],
    "address": os.environ["A_ADDR"],
    "service": os.environ["A_SVC"] or "HOST",
    "state": os.environ["A_STATE"],
    "output": os.environ["A_OUT"],
    "timestamp": os.environ["A_TS"],
    "text": os.environ["A_TEXT"],
}
if os.environ.get("A_IS_DISCORD") == "1":
    payload["content"] = os.environ["A_TEXT"]
print(json.dumps(payload, separators=(",", ":")))
'
  else
    local esc_out esc_text
    esc_out="${ALERT_OUTPUT//\\/\\\\}"
    esc_out="${esc_out//\"/\\\"}"
    esc_text="${SUMMARY_TEXT//\\/\\\\}"
    esc_text="${esc_text//\"/\\\"}"
    printf '{"source":"nagios4","type":"%s","severity":"%s","environment":"%s","host":"%s","address":"%s","service":"%s","state":"%s","output":"%s","timestamp":"%s","text":"%s"}' \
      "$ALERT_TYPE" "$SEVERITY" "$ENV_NAME" "$HOST_NAME" "$HOST_ADDR" "${SERVICE_DESC:-HOST}" "$ALERT_STATE" "$esc_out" "$ALERT_TS" "$esc_text"
  fi
}

append_audit_log() {
  local delivery="$1"
  local http_code="$2"
  local detail="$3"
  local log_dir
  log_dir="$(dirname "$ALERT_LOG")"
  mkdir -p "$log_dir" 2>/dev/null || true

  if command -v python3 >/dev/null 2>&1; then
    A_PAYLOAD="$PAYLOAD" A_DELIV="$delivery" A_CODE="$http_code" A_DETAIL="$detail" \
    python3 -c '
import json, os
rec = json.loads(os.environ["A_PAYLOAD"])
rec["delivery"] = os.environ["A_DELIV"]
rec["http_status"] = os.environ["A_CODE"]
if os.environ["A_DETAIL"]:
    rec["detail"] = os.environ["A_DETAIL"]
print(json.dumps(rec, separators=(",", ":")))
' >> "$ALERT_LOG" 2>/dev/null || true
  else
    printf '%s\n' "$PAYLOAD" >> "$ALERT_LOG" 2>/dev/null || true
  fi
}

PAYLOAD="$(build_payload)"

if [ -z "$WEBHOOK_URL" ]; then
  if ! append_audit_log "local_log_only" "none" "NAGIOS_WEBHOOK_URL not configured"; then
    echo "ERROR: NAGIOS_WEBHOOK_URL unset and failed writing audit log ${ALERT_LOG}" >&2
    exit 1
  fi
  if [ ! -f "$ALERT_LOG" ]; then
    echo "ERROR: NAGIOS_WEBHOOK_URL unset and alert log ${ALERT_LOG} was not created." >&2
    exit 1
  fi
  echo "ALERT_LOGGED_LOCALLY: ${SUMMARY_TEXT} -> ${ALERT_LOG}"
  exit 0
fi

if ! [[ "$WEBHOOK_URL" =~ ^https?:// ]]; then
  append_audit_log "webhook_failed" "invalid_url" "Webhook URL must start with http:// or https://"
  echo "ERROR: Invalid webhook URL scheme; refusing request." >&2
  exit 2
fi

SAFE_TARGET="$(redact_url "$WEBHOOK_URL")"
HTTP_CODE="000"
ATTEMPT=1
MAX_ATTEMPTS=2

while [ "$ATTEMPT" -le "$MAX_ATTEMPTS" ]; do
  HTTP_CODE=$(curl -sS -o /dev/null -w "%{http_code}" \
    --connect-timeout 5 \
    --max-time 8 \
    -X POST \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD" \
    "$WEBHOOK_URL" 2>/dev/null) || true
  HTTP_CODE="${HTTP_CODE:-000}"

  if [[ "$HTTP_CODE" =~ ^2[0-9]{2}$ ]]; then
    append_audit_log "webhook_sent" "$HTTP_CODE" "$SAFE_TARGET"
    echo "WEBHOOK_SENT (${HTTP_CODE}) to ${SAFE_TARGET}: ${SUMMARY_TEXT}"
    exit 0
  fi

  if [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; then
    sleep 1
  fi
  ATTEMPT=$((ATTEMPT + 1))
done

append_audit_log "webhook_failed" "$HTTP_CODE" "POST to ${SAFE_TARGET} returned HTTP ${HTTP_CODE}"
echo "WEBHOOK_FAILED (HTTP ${HTTP_CODE}) delivering alert to ${SAFE_TARGET}" >&2
exit 1
