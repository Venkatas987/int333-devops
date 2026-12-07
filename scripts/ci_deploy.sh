#!/usr/bin/env bash
# scripts/ci_deploy.sh
# Unified CI/CD deployment dispatcher for staging and production jobs.
# Supports:
#   1. AWS SSM Run Command (SSM_APP_INSTANCE_ID + AWS OIDC credentials): zero open inbound SSH/6443.
#   2. SSH -> EC2/k3s mode (SSH_PRIVATE_KEY + SSH_HOST): keeps Kubernetes API 6443 private.
#   3. Direct Kubeconfig mode (KUBE_CONFIG_B64): works over VPN/tunnel or self-hosted runners.

set -euo pipefail

DEPLOY_NAMESPACE="${DEPLOY_NAMESPACE:-}"
IMAGE_REF="${IMAGE_REF:-}"
APP_VERSION="${APP_VERSION:-}"
APP_NODE_PORT="${APP_NODE_PORT:-30080}"
SMOKE_URL="${SMOKE_URL:-}"
SSM_APP_INSTANCE_ID="${SSM_APP_INSTANCE_ID:-}"
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-eu-north-1}}"
SSH_HOST="${SSH_HOST:-}"
SSH_USER="${SSH_USER:-ubuntu}"
SSH_PRIVATE_KEY="${SSH_PRIVATE_KEY:-}"
SSH_KNOWN_HOSTS="${SSH_KNOWN_HOSTS:-}"
KUBE_CONFIG_B64="${KUBE_CONFIG_B64:-}"

if [ -z "$DEPLOY_NAMESPACE" ] || [ -z "$IMAGE_REF" ] || [ -z "$APP_VERSION" ]; then
  echo "Error: DEPLOY_NAMESPACE, IMAGE_REF, and APP_VERSION must be set." >&2
  exit 2
fi

umask 077
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

if [ -n "$SSM_APP_INSTANCE_ID" ]; then
  export DEPLOY_NAMESPACE IMAGE_REF APP_VERSION APP_NODE_PORT SMOKE_URL SSM_APP_INSTANCE_ID AWS_REGION
  bash scripts/ssm_deploy.sh
  exit $?
fi

if [ -n "$SSH_PRIVATE_KEY" ] && [ -n "$SSH_HOST" ]; then
  echo "=== Deploying via SSH to ${SSH_USER}@${SSH_HOST} (port 6443 stays closed) ==="
  KEY_FILE="$TMP_DIR/id_deploy"
  printf '%s\n' "$SSH_PRIVATE_KEY" > "$KEY_FILE"
  chmod 600 "$KEY_FILE"

  KNOWN_HOSTS_FILE="$TMP_DIR/known_hosts"
  SSH_OPTS=(
    -i "$KEY_FILE"
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o UserKnownHostsFile="$KNOWN_HOSTS_FILE"
  )
  if [ -n "$SSH_KNOWN_HOSTS" ]; then
    printf '%s\n' "$SSH_KNOWN_HOSTS" > "$KNOWN_HOSTS_FILE"
    chmod 600 "$KNOWN_HOSTS_FILE"
    SSH_OPTS+=(-o StrictHostKeyChecking=yes)
  else
    echo "[WARN] SSH_KNOWN_HOSTS secret not set; falling back to StrictHostKeyChecking=accept-new."
    SSH_OPTS+=(-o StrictHostKeyChecking=accept-new)
  fi

  REMOTE_DIR=$(ssh "${SSH_OPTS[@]}" "${SSH_USER}@${SSH_HOST}" "mktemp -d /tmp/int333-deploy-XXXXXX")
  echo "Using remote staging directory: $REMOTE_DIR"
  scp "${SSH_OPTS[@]}" -r k8s scripts/k8s_deploy_and_verify.sh "${SSH_USER}@${SSH_HOST}:${REMOTE_DIR}/"

  REMOTE_RC=0
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${SSH_HOST}" \
    DEPLOY_NAMESPACE="$DEPLOY_NAMESPACE" \
    IMAGE_REF="$IMAGE_REF" \
    APP_VERSION="$APP_VERSION" \
    APP_NODE_PORT="$APP_NODE_PORT" \
    REMOTE_DIR="$REMOTE_DIR" \
    'bash -s' << 'REMOTEOF' || REMOTE_RC=$?
set -euo pipefail
trap 'rm -rf "$REMOTE_DIR"' EXIT
chmod +x "${REMOTE_DIR}/k8s_deploy_and_verify.sh"
"${REMOTE_DIR}/k8s_deploy_and_verify.sh" \
  -n "$DEPLOY_NAMESPACE" \
  -i "$IMAGE_REF" \
  -v "$APP_VERSION" \
  -m "${REMOTE_DIR}/k8s" \
  -p "$APP_NODE_PORT" \
  -u "http://127.0.0.1:${APP_NODE_PORT}" \
  -k "sudo k3s kubectl"
REMOTEOF

  if [ "$REMOTE_RC" -ne 0 ]; then
    exit "$REMOTE_RC"
  fi

  if [ -n "$SMOKE_URL" ]; then
    echo "=== Optional external endpoint check: ${SMOKE_URL%/}/healthz ==="
    curl -fsS --max-time 10 "${SMOKE_URL%/}/healthz" | grep -q '"status":"ok"'
  fi
  exit 0
fi

if [ -n "$KUBE_CONFIG_B64" ]; then
  echo "=== Deploying via KUBE_CONFIG_B64 to namespace '${DEPLOY_NAMESPACE}' ==="
  KCFG_FILE="$TMP_DIR/kubeconfig"
  printf '%s' "$KUBE_CONFIG_B64" | base64 -d > "$KCFG_FILE"
  chmod 600 "$KCFG_FILE"
  export KUBECONFIG="$KCFG_FILE"

  CMD_ARGS=(
    -n "$DEPLOY_NAMESPACE"
    -i "$IMAGE_REF"
    -v "$APP_VERSION"
    -m "k8s"
  )
  if [ -n "$APP_NODE_PORT" ]; then
    CMD_ARGS+=(-p "$APP_NODE_PORT")
  fi
  if [ -n "$SMOKE_URL" ]; then
    CMD_ARGS+=(-u "$SMOKE_URL")
  fi
  bash scripts/k8s_deploy_and_verify.sh "${CMD_ARGS[@]}"
  exit $?
fi

echo "Error: Set SSM_APP_INSTANCE_ID, SSH secrets (APP_HOST + SSH_PRIVATE_KEY), or KUBE_CONFIG_B64 to enable CD deployment." >&2
exit 1
