#!/usr/bin/env bash
# scripts/k8s_deploy_and_verify.sh
# Deploy or update myapp in Kubernetes/k3s, verify rollout + live HTTP /healthz
# and /api/status APP_VERSION, and automatically roll back on failure.

set -euo pipefail

NAMESPACE=""
IMAGE_REF=""
APP_VERSION=""
MANIFEST_DIR="k8s"
NODE_PORT=""
SMOKE_URL=""
KUBECTL_BIN="kubectl"
TIMEOUT="180s"
RETRIES=10
RETRY_DELAY=3

usage() {
  cat << 'EOF'
Usage: k8s_deploy_and_verify.sh -n <namespace> -i <image_ref> -v <app_version> [options]

Required:
  -n  Kubernetes namespace (e.g., staging, production)
  -i  Immutable image reference (e.g., ghcr.io/org/app@sha256:...)
  -v  Expected APP_VERSION reported by /api/status (e.g., sha-abc1234, v1.2.3)

Options:
  -m  Manifest directory (default: k8s)
  -p  NodePort to preserve via strategic merge-patch (e.g., 30080)
  -u  Base URL for live HTTP smoke verification (e.g., http://127.0.0.1:30080)
  -k  kubectl command string (default: "kubectl", e.g., "sudo k3s kubectl")
  -t  Rollout status timeout (default: 180s)
  -r  Smoke-test retry attempts (default: 10)
  -s  Seconds between smoke-test retries (default: 3)
EOF
}

while getopts ":n:i:v:m:p:u:k:t:r:s:h" opt; do
  case "$opt" in
    n) NAMESPACE="$OPTARG" ;;
    i) IMAGE_REF="$OPTARG" ;;
    v) APP_VERSION="$OPTARG" ;;
    m) MANIFEST_DIR="$OPTARG" ;;
    p) NODE_PORT="$OPTARG" ;;
    u) SMOKE_URL="${OPTARG%/}" ;;
    k) KUBECTL_BIN="$OPTARG" ;;
    t) TIMEOUT="$OPTARG" ;;
    r) RETRIES="$OPTARG" ;;
    s) RETRY_DELAY="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) echo "Error: -$OPTARG requires an argument." >&2; usage; exit 2 ;;
    \?) echo "Error: invalid option -$OPTARG" >&2; usage; exit 2 ;;
  esac
done

if [ -z "$NAMESPACE" ] || [ -z "$IMAGE_REF" ] || [ -z "$APP_VERSION" ]; then
  echo "Error: -n, -i, and -v are required." >&2
  usage
  exit 2
fi

if ! [[ "$RETRIES" =~ ^[0-9]+$ ]] || ! [[ "$RETRY_DELAY" =~ ^[0-9]+$ ]]; then
  echo "Error: -r and -s must be non-negative integers." >&2
  exit 2
fi

if [ ! -f "$MANIFEST_DIR/deployment.yaml" ] || [ ! -f "$MANIFEST_DIR/service.yaml" ]; then
  echo "Error: deployment.yaml or service.yaml not found in $MANIFEST_DIR" >&2
  exit 2
fi

read -r -a KUBECTL_CMD <<< "$KUBECTL_BIN"
kc() {
  "${KUBECTL_CMD[@]}" "$@"
}

check_json_field() {
  local body="$1"
  local field="$2"
  local expected="$3"
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$body" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if str(data.get(sys.argv[1], "")) == sys.argv[2] else 1)
' "$field" "$expected"
  else
    printf '%s' "$body" | grep -q "\"${field}\":\"${expected}\""
  fi
}

verify_smoke() {
  local check_version="$1"
  local attempt=1

  while [ "$attempt" -le "$RETRIES" ]; do
    local health_body status_body
    if health_body=$(curl -fsS --max-time 5 "${SMOKE_URL}/healthz" 2>/dev/null) &&
       check_json_field "$health_body" "status" "ok"; then
      if [ "$check_version" = "false" ]; then
        echo "[OK] Restored endpoint healthy at ${SMOKE_URL}/healthz: $health_body"
        return 0
      fi
      if status_body=$(curl -fsS --max-time 5 "${SMOKE_URL}/api/status" 2>/dev/null) &&
         check_json_field "$status_body" "version" "$APP_VERSION"; then
        echo "[OK] Smoke check passed (attempt $attempt/$RETRIES): /healthz ok, APP_VERSION=$APP_VERSION"
        return 0
      fi
    fi
    echo "[WAIT] Smoke check attempt $attempt/$RETRIES did not pass yet..."
    attempt=$((attempt + 1))
    if [ "$attempt" -le "$RETRIES" ]; then
      sleep "$RETRY_DELAY"
    fi
  done

  echo "[ERROR] Live HTTP smoke check failed at ${SMOKE_URL} (expected APP_VERSION=${APP_VERSION})." >&2
  return 1
}

perform_rollback() {
  local reason="$1"
  echo "[ROLLBACK] Triggering automatic rollback in namespace '$NAMESPACE' (reason: $reason)" >&2
  kc get pods -n "$NAMESPACE" -o wide >&2 || true
  kc rollout history deployment/myapp -n "$NAMESPACE" >&2 || true

  if kc rollout undo deployment/myapp -n "$NAMESPACE"; then
    echo "[ROLLBACK] Waiting for rolled-back Deployment to stabilize..."
    if ! kc rollout status deployment/myapp -n "$NAMESPACE" --timeout="$TIMEOUT"; then
      echo "[ROLLBACK][WARN] Rollback rollout status did not cleanly finish within $TIMEOUT." >&2
    elif [ -n "$SMOKE_URL" ]; then
      if ! verify_smoke "false"; then
        echo "[ROLLBACK][WARN] Post-rollback /healthz smoke verification failed at $SMOKE_URL." >&2
      fi
    fi
    echo "[ROLLBACK] Undo executed for deployment/myapp in '$NAMESPACE'."
  else
    echo "[ROLLBACK][ERROR] No previous revision available or undo failed." >&2
  fi
}

render_deployment_manifest() {
  local deploy_file="$MANIFEST_DIR/deployment.yaml"
  if command -v python3 >/dev/null 2>&1; then
    DEPLOY_FILE="$deploy_file" IMAGE_REF_VAL="$IMAGE_REF" APP_VER_VAL="$APP_VERSION" python3 - << 'PYRENDER'
import os, re, sys
text = open(os.environ["DEPLOY_FILE"], "r", encoding="utf-8").read()
img = os.environ["IMAGE_REF_VAL"]
ver = os.environ["APP_VER_VAL"]
text, n_img = re.subn(r"(?m)^(\s*image:\s*)\S+.*$", lambda m: m.group(1) + img, text, count=1)
if n_img != 1:
    print("Error: failed to substitute container image in deployment.yaml", file=sys.stderr)
    sys.exit(2)
escaped_ver = ver.replace("\\", "\\\\").replace('"', '\\"')
text, n_ver = re.subn(
    r"(?ms)(-\s*name:\s*APP_VERSION\s*\n\s*value:\s*)(?:\"[^\"]*\"|'[^']*'|\S+)",
    lambda m: m.group(1) + f'"{escaped_ver}"',
    text,
    count=1,
)
if n_ver != 1:
    print("Error: failed to substitute APP_VERSION in deployment.yaml", file=sys.stderr)
    sys.exit(2)
sys.stdout.write(text)
PYRENDER
    return $?
  fi
  return 1
}

render_service_manifest() {
  local svc_file="$MANIFEST_DIR/service.yaml"
  if [ -z "$NODE_PORT" ]; then
    cat "$svc_file"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    SVC_FILE="$svc_file" NODE_PORT_VAL="$NODE_PORT" python3 - << 'PYSVC'
import os, re, sys
text = open(os.environ["SVC_FILE"], "r", encoding="utf-8").read()
np = os.environ["NODE_PORT_VAL"]
text = re.sub(r"(?m)^(\s*type:\s*)\S+.*$", lambda m: m.group(1) + "NodePort", text, count=1)
if not re.search(r"(?m)^\s*nodePort:", text):
    text = re.sub(r"(?m)^(\s*targetPort:\s*\S+.*)$", lambda m: m.group(1) + f"\n      nodePort: {np}", text, count=1)
sys.stdout.write(text)
PYSVC
    return $?
  fi
  return 1
}

echo "=== Applying manifests in namespace '$NAMESPACE' ==="
kc create namespace "$NAMESPACE" --dry-run=client -o yaml | kc apply -f -
if RENDERED_SVC=$(render_service_manifest 2>/dev/null) && [ -n "$RENDERED_SVC" ]; then
  printf '%s\n' "$RENDERED_SVC" | kc apply -n "$NAMESPACE" -f -
else
  kc apply -n "$NAMESPACE" -f "$MANIFEST_DIR/service.yaml"
  if [ -n "$NODE_PORT" ]; then
    kc patch service myapp -n "$NAMESPACE" --type=merge \
      -p="{\"spec\":{\"type\":\"NodePort\",\"ports\":[{\"name\":\"http\",\"port\":80,\"targetPort\":3000,\"nodePort\":${NODE_PORT}}]}}"
  fi
fi

echo "=== Applying Deployment atomically (image=${IMAGE_REF}, APP_VERSION=${APP_VERSION}) ==="
if RENDERED_DEPLOY=$(render_deployment_manifest 2>/dev/null) && [ -n "$RENDERED_DEPLOY" ]; then
  printf '%s\n' "$RENDERED_DEPLOY" | kc apply -n "$NAMESPACE" -f -
else
  kc apply -n "$NAMESPACE" -f "$MANIFEST_DIR/deployment.yaml"
  kc set image deployment/myapp "myapp=${IMAGE_REF}" -n "$NAMESPACE"
  kc set env deployment/myapp "APP_VERSION=${APP_VERSION}" -n "$NAMESPACE"
fi

echo "=== Waiting for Deployment rollout (${TIMEOUT}) ==="
if ! kc rollout status deployment/myapp -n "$NAMESPACE" --timeout="$TIMEOUT"; then
  perform_rollback "rollout status timed out or failed"
  exit 1
fi

if [ -n "$SMOKE_URL" ]; then
  echo "=== Running live HTTP smoke + version verification against ${SMOKE_URL} ==="
  if ! verify_smoke "true"; then
    perform_rollback "live HTTP health/version smoke check failed"
    exit 1
  fi
fi

echo "=== Deployment succeeded: image=${IMAGE_REF} APP_VERSION=${APP_VERSION} namespace=${NAMESPACE} ==="
