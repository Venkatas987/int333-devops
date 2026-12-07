#!/usr/bin/env bash
# scripts/ssm_deploy.sh
# Dispatches k8s_deploy_and_verify.sh over AWS Systems Manager Run Command
# (no inbound SSH port 22 or Kubernetes API port 6443 required).
# Intended for GitHub Actions OIDC -> IAM role -> SSM -> k3s staging EC2.

set -euo pipefail

DEPLOY_NAMESPACE="${DEPLOY_NAMESPACE:-staging}"
IMAGE_REF="${IMAGE_REF:-}"
APP_VERSION="${APP_VERSION:-}"
APP_NODE_PORT="${APP_NODE_PORT:-30080}"
SMOKE_URL="${SMOKE_URL:-}"
SSM_APP_INSTANCE_ID="${SSM_APP_INSTANCE_ID:-}"
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-eu-north-1}}"
SSM_TIMEOUT_SECONDS="${SSM_TIMEOUT_SECONDS:-300}"
SSM_POLL_INTERVAL="${SSM_POLL_INTERVAL:-5}"
SSM_POLL_MAX="${SSM_POLL_MAX:-65}"

if [ -z "$SSM_APP_INSTANCE_ID" ] || [ -z "$IMAGE_REF" ] || [ -z "$APP_VERSION" ]; then
  echo "Error: SSM_APP_INSTANCE_ID, IMAGE_REF, and APP_VERSION are required." >&2
  exit 2
fi

if ! [[ "$SSM_APP_INSTANCE_ID" =~ ^i-[0-9a-f]{8,17}$ ]]; then
  echo "Error: SSM_APP_INSTANCE_ID must be a valid EC2 instance ID (e.g. i-0123456789abcdef0)." >&2
  exit 2
fi

if ! [[ "$APP_NODE_PORT" =~ ^[0-9]+$ ]] || [ "$APP_NODE_PORT" -lt 30000 ] || [ "$APP_NODE_PORT" -gt 32767 ]; then
  echo "Error: APP_NODE_PORT must be a valid NodePort integer (30000-32767)." >&2
  exit 2
fi

if [ ! -f "k8s/deployment.yaml" ] || [ ! -f "k8s/service.yaml" ] || [ ! -f "scripts/k8s_deploy_and_verify.sh" ]; then
  echo "Error: Required k8s/ manifests or scripts/k8s_deploy_and_verify.sh missing." >&2
  exit 2
fi

if ! command -v aws >/dev/null 2>&1; then
  echo "Error: aws CLI is required for SSM deployment." >&2
  exit 2
fi

umask 077
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

# Bundle the exact checked-out k8s/ manifests and deployment verifier cleanly
PAYLOAD_B64=$(tar -czf - k8s scripts/k8s_deploy_and_verify.sh | base64 | tr -d '\n')
PARAMS_FILE="$TMP_DIR/ssm_params.json"

DEPLOY_NAMESPACE="$DEPLOY_NAMESPACE" \
IMAGE_REF="$IMAGE_REF" \
APP_VERSION="$APP_VERSION" \
APP_NODE_PORT="$APP_NODE_PORT" \
PAYLOAD_B64="$PAYLOAD_B64" \
python3 - << 'PYJSON' > "$PARAMS_FILE"
import json
import os
import shlex

ns = shlex.quote(os.environ["DEPLOY_NAMESPACE"])
img = shlex.quote(os.environ["IMAGE_REF"])
ver = shlex.quote(os.environ["APP_VERSION"])
port = shlex.quote(os.environ["APP_NODE_PORT"])
b64 = shlex.quote(os.environ["PAYLOAD_B64"])

script = "\n".join([
    "#!/usr/bin/env bash",
    "set -euo pipefail",
    "export PATH=\"/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}\"",
    "WORK_DIR=$(mktemp -d /tmp/int333-ssm-XXXXXX)",
    "trap 'rm -rf \"$WORK_DIR\"' EXIT",
    f"printf '%s' {b64} | base64 -d | tar -xzf - -C \"$WORK_DIR\"",
    "chmod +x \"$WORK_DIR/scripts/k8s_deploy_and_verify.sh\"",
    (
        "\"$WORK_DIR/scripts/k8s_deploy_and_verify.sh\""
        f" -n {ns} -i {img} -v {ver}"
        " -m \"$WORK_DIR/k8s\""
        f" -p {port} -u http://127.0.0.1:{port} -k 'k3s kubectl'"
    ),
])

print(json.dumps({"commands": [script]}))
PYJSON

echo "=== Dispatching immutable rollout via AWS SSM (${AWS_REGION}) to ${SSM_APP_INSTANCE_ID} ==="
COMMAND_ID=$(aws ssm send-command \
  --region "$AWS_REGION" \
  --instance-ids "$SSM_APP_INSTANCE_ID" \
  --document-name "AWS-RunShellScript" \
  --comment "CI/CD immutable rollout to ${DEPLOY_NAMESPACE} (${APP_VERSION})" \
  --timeout-seconds "$SSM_TIMEOUT_SECONDS" \
  --parameters "file://${PARAMS_FILE}" \
  --query "Command.CommandId" \
  --output text)

if [ -z "$COMMAND_ID" ] || [ "$COMMAND_ID" = "None" ]; then
  echo "Error: Failed to retrieve SSM CommandId." >&2
  exit 1
fi
echo "SSM CommandId: ${COMMAND_ID}"

STATUS="Pending"
ATTEMPT=0
INVOCATION_JSON=""

while [ "$ATTEMPT" -lt "$SSM_POLL_MAX" ]; do
  ATTEMPT=$((ATTEMPT + 1))
  if INVOCATION_JSON=$(aws ssm get-command-invocation \
    --region "$AWS_REGION" \
    --command-id "$COMMAND_ID" \
    --instance-id "$SSM_APP_INSTANCE_ID" \
    --output json 2>/dev/null); then
    STATUS=$(printf '%s' "$INVOCATION_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("Status","Pending"))')
    case "$STATUS" in
      Success|Failed|TimedOut|Cancelled|Undeliverable|Terminated)
        break
        ;;
    esac
  fi
  sleep "$SSM_POLL_INTERVAL"
done

sanitize_and_print() {
  python3 -c '
import json, re, sys
data = json.load(sys.stdin)
for key in ("StandardOutputContent", "StandardErrorContent"):
    txt = (data.get(key) or "").strip()
    if txt:
        txt = re.sub(r"(AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9_]+|https://[^\s]*/services/[^\s]+|NAGIOS_ADMIN_PASSWORD=\S+)", "<REDACTED>", txt)
        label = "STDOUT" if key == "StandardOutputContent" else "STDERR"
        print(f"--- SSM {label} ---")
        print(txt)
'
}

if [ -n "$INVOCATION_JSON" ]; then
  printf '%s' "$INVOCATION_JSON" | sanitize_and_print
fi

echo "SSM Final Status: ${STATUS}"
if [ "$STATUS" != "Success" ]; then
  echo "Error: SSM deployment failed with status=${STATUS}." >&2
  exit 1
fi

if [ -n "$SMOKE_URL" ]; then
  echo "=== Optional external endpoint check: ${SMOKE_URL%/}/healthz ==="
  curl -fsS --max-time 10 "${SMOKE_URL%/}/healthz" | grep -q '"status":"ok"'
fi
