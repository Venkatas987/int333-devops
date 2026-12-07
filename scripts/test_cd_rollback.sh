#!/usr/bin/env bash
# scripts/test_cd_rollback.sh
# Simulates real deployments and automatic rollbacks of scripts/k8s_deploy_and_verify.sh
# using live Node.js HTTP server instances + a stateful mock kubectl shim.
# Does not require Docker or a live AWS cluster; shellcheck-clean.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP_DIR="$(mktemp -d)"
PORT="${TEST_CD_PORT:-3189}"

cleanup() {
  if [ -f "$STATE_DIR/deploy.json" ] && command -v python3 >/dev/null 2>&1; then
    STATE_FILE="$STATE_DIR/deploy.json" python3 -c '
import json, os, signal
try:
    st = json.load(open(os.environ["STATE_FILE"]))
    if st.get("pid"):
        os.kill(st["pid"], signal.SIGTERM)
except Exception:
    pass
' 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

STATE_DIR="$TMP_DIR/state"
mkdir -p "$STATE_DIR"
MOCK_KUBECTL="$TMP_DIR/mock-kubectl"

cat > "$TMP_DIR/bad_health_server.js" << 'EOF'
const http = require("http");
const port = process.env.PORT || 3189;
const version = process.env.APP_VERSION || "bad";
const srv = http.createServer((req, res) => {
  const path = (req.url || "/").split("?")[0];
  if (path === "/healthz") {
    res.writeHead(503, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ status: "unhealthy" }));
    return;
  }
  if (path === "/api/status") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ version, status: "unhealthy" }));
    return;
  }
  res.writeHead(500);
  res.end("error");
});
srv.listen(port);
EOF

cat > "$MOCK_KUBECTL" << 'PYEOF'
#!/usr/bin/env python3
import json
import os
import signal
import subprocess
import sys
import time
import urllib.request

state_dir = os.environ["MOCK_STATE_DIR"]
repo_dir = os.environ["MOCK_REPO_DIR"]
bad_server = os.environ["MOCK_BAD_SERVER"]
port = int(os.environ["MOCK_PORT"])
state_file = os.path.join(state_dir, "deploy.json")

def load_state():
    if os.path.exists(state_file):
        with open(state_file, "r") as f:
            return json.load(f)
    return {
        "revisions": [],
        "current": {"image": "", "version": "latest"},
        "pid": None,
        "node_port": None,
        "history_log": [],
    }

def save_state(st):
    with open(state_file, "w") as f:
        json.dump(st, f)

def stop_backend(st):
    pid = st.get("pid")
    if pid:
        try:
            os.kill(pid, signal.SIGTERM)
            for _ in range(20):
                try:
                    os.kill(pid, 0)
                    time.sleep(0.05)
                except OSError:
                    break
        except OSError:
            pass
    st["pid"] = None

def start_backend(st):
    stop_backend(st)
    cur = st["current"]
    img = cur["image"]
    ver = cur["version"]
    env = os.environ.copy()
    env["PORT"] = str(port)
    env["APP_VERSION"] = ver
    if "bad-health" in img:
        proc = subprocess.Popen(["node", bad_server], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    elif "crash-rollout" in img:
        return
    else:
        proc = subprocess.Popen(["node", os.path.join(repo_dir, "server.js")], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    st["pid"] = proc.pid
    save_state(st)
    for _ in range(30):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{port}/api/status", timeout=0.5)
            return
        except Exception:
            time.sleep(0.05)

args = sys.argv[1:]
st = load_state()

if args[:2] == ["create", "namespace"]:
    print("apiVersion: v1\nkind: Namespace\nmetadata:\n  name: staging")
    sys.exit(0)

if args[0] == "apply":
    if "-" in args:
        payload = sys.stdin.read()
        if "kind: Deployment" in payload:
            import re
            m_img = re.search(r"(?m)^\s*image:\s*(\S+)", payload)
            m_ver = re.search(r'(?ms)-\s*name:\s*APP_VERSION\s*\n\s*value:\s*"([^"]*)"', payload)
            if m_img:
                new_img = m_img.group(1)
                new_ver = m_ver.group(1) if m_ver else st["current"]["version"]
                if st["current"]["image"] and (st["current"]["image"] != new_img or st["current"]["version"] != new_ver):
                    st["revisions"].append(dict(st["current"]))
                if st["current"]["image"] != new_img or st["current"]["version"] != new_ver:
                    st["history_log"].append(f"set image {new_img}")
                st["current"] = {"image": new_img, "version": new_ver}
                start_backend(st)
                save_state(st)
    print("deployment.apps/myapp configured")
    print("service/myapp configured")
    sys.exit(0)

if args[0] == "patch" and args[1] == "service":
    st["node_port"] = 30080
    save_state(st)
    print("service/myapp patched")
    sys.exit(0)

if args[:2] == ["set", "image"]:
    for a in args:
        if a.startswith("myapp="):
            if st["current"]["image"]:
                st["revisions"].append(dict(st["current"]))
            st["current"]["image"] = a.split("=", 1)[1]
            st["history_log"].append(f"set image {st['current']['image']}")
    save_state(st)
    print("deployment.apps/myapp image updated")
    sys.exit(0)

if args[:2] == ["set", "env"]:
    for a in args:
        if a.startswith("APP_VERSION="):
            st["current"]["version"] = a.split("=", 1)[1]
    start_backend(st)
    save_state(st)
    print("deployment.apps/myapp env updated")
    sys.exit(0)

if args[:2] == ["rollout", "status"]:
    img = st["current"]["image"]
    if "crash-rollout" in img:
        print("error: deployment \"myapp\" exceeded its progress deadline (CrashLoopBackOff simulation)", file=sys.stderr)
        sys.exit(1)
    print("deployment \"myapp\" successfully rolled out")
    sys.exit(0)

if args[:2] == ["rollout", "undo"]:
    if not st["revisions"]:
        print("error: no rollout history found for deployment \"myapp\"", file=sys.stderr)
        sys.exit(1)
    prev = st["revisions"].pop()
    st["current"] = prev
    st["history_log"].append(f"rollout undo -> {prev['image']} ({prev['version']})")
    start_backend(st)
    save_state(st)
    print("deployment.apps/myapp rolled back")
    sys.exit(0)

if args[:2] == ["rollout", "history"]:
    print("REVISION  CHANGE-CAUSE")
    for idx, rev in enumerate(st["revisions"] + [st["current"]], 1):
        print(f"{idx}         {rev['image']} ({rev['version']})")
    sys.exit(0)

if args[:2] == ["get", "pods"]:
    print(f"NAME                    READY   STATUS")
    print(f"myapp-sim-1             1/1     Running ({st['current']['version']})")
    sys.exit(0)

print(f"Unsupported mock kubectl command: {args}", file=sys.stderr)
sys.exit(1)
PYEOF
chmod 0755 "$MOCK_KUBECTL"

export MOCK_STATE_DIR="$STATE_DIR"
export MOCK_REPO_DIR="$REPO_DIR"
export MOCK_BAD_SERVER="$TMP_DIR/bad_health_server.js"
export MOCK_PORT="$PORT"

DEPLOY_SCRIPT="$REPO_DIR/scripts/k8s_deploy_and_verify.sh"
PASS=0

echo "=== Case 1: Healthy release v1.0.0 deploy + smoke & version verify ==="
bash "$DEPLOY_SCRIPT" \
  -n staging \
  -i "ghcr.io/venkatas987/int333-devops@sha256:1111111111111111111111111111111111111111111111111111111111111111" \
  -v "v1.0.0" \
  -m "$REPO_DIR/k8s" \
  -p 30080 \
  -u "http://127.0.0.1:${PORT}" \
  -k "$MOCK_KUBECTL" \
  -t 30s -r 5 -s 1

LIVE_V1=$(curl -fsS "http://127.0.0.1:${PORT}/api/status")
echo "Live /api/status after v1.0.0: $LIVE_V1"
echo "$LIVE_V1" | grep -q '"version":"v1.0.0"'
PASS=$((PASS + 1))

echo ""
echo "=== Case 2: Failed rollout (CrashLoopBackOff simulation) -> auto rollback to v1.0.0 ==="
set +e
bash "$DEPLOY_SCRIPT" \
  -n staging \
  -i "ghcr.io/venkatas987/int333-devops:crash-rollout-v2" \
  -v "v2.0.0-crash" \
  -m "$REPO_DIR/k8s" \
  -p 30080 \
  -u "http://127.0.0.1:${PORT}" \
  -k "$MOCK_KUBECTL" \
  -t 30s -r 3 -s 1
RC2=$?
set -e
test "$RC2" -ne 0
RESTORED_2=$(curl -fsS "http://127.0.0.1:${PORT}/api/status")
echo "Restored /api/status after crash rollback: $RESTORED_2"
echo "$RESTORED_2" | grep -q '"version":"v1.0.0"'
STATE_FILE="$STATE_DIR/deploy.json" python3 -c '
import json, os
st = json.load(open(os.environ["STATE_FILE"]))
hist = st.get("history_log", [])
assert any("crash-rollout-v2" in h for h in hist), f"Case 2 did not attempt image update: {hist}"
assert any("rollout undo" in h for h in hist), f"Case 2 did not execute rollout undo: {hist}"
print("Verified deploy.json history_log for Case 2:", hist[-2:])
'
PASS=$((PASS + 1))

echo ""
echo "=== Case 3: Failed live /healthz smoke verification -> auto rollback to v1.0.0 ==="
set +e
bash "$DEPLOY_SCRIPT" \
  -n staging \
  -i "ghcr.io/venkatas987/int333-devops:bad-health-v3" \
  -v "v3.0.0-bad" \
  -m "$REPO_DIR/k8s" \
  -p 30080 \
  -u "http://127.0.0.1:${PORT}" \
  -k "$MOCK_KUBECTL" \
  -t 30s -r 2 -s 1
RC3=$?
set -e
test "$RC3" -ne 0
RESTORED_3=$(curl -fsS "http://127.0.0.1:${PORT}/api/status")
echo "Restored /api/status after smoke rollback: $RESTORED_3"
echo "$RESTORED_3" | grep -q '"version":"v1.0.0"'
STATE_FILE="$STATE_DIR/deploy.json" python3 -c '
import json, os
st = json.load(open(os.environ["STATE_FILE"]))
hist = st.get("history_log", [])
assert any("bad-health-v3" in h for h in hist), f"Case 3 did not attempt image update: {hist}"
assert sum("rollout undo" in h for h in hist) == 2, f"Expected 2 total rollout undos, got: {hist}"
print("Verified deploy.json history_log for Case 3:", hist[-2:])
'
PASS=$((PASS + 1))

# Shut down mock-managed background Node process before temp dir cleanup
python3 - << 'PYSTOP'
import json, os, signal
st_path = os.path.join(os.environ["MOCK_STATE_DIR"], "deploy.json")
if os.path.exists(st_path):
    st = json.load(open(st_path))
    if st.get("pid"):
        try:
            os.kill(st["pid"], signal.SIGTERM)
        except OSError:
            pass
PYSTOP

echo ""
echo "=== Case 4: Unified ci_deploy.sh -> ssm_deploy.sh OIDC/SSM dispatch (mock aws CLI) ==="
MOCK_BIN_DIR="$TMP_DIR/mock-bin"
mkdir -p "$MOCK_BIN_DIR"
MOCK_AWS="$MOCK_BIN_DIR/aws"
cat << 'MOCKAWS' > "$MOCK_AWS"
#!/usr/bin/env bash
set -euo pipefail
python3 - "$@" << 'PYAWS'
import json, os, sys
args = sys.argv[1:]
state_file = os.environ["MOCK_SSM_STATE"]
if "send-command" in args:
    p_idx = args.index("--parameters") + 1
    params_arg = args[p_idx]
    assert params_arg.startswith("file://")
    params = json.load(open(params_arg[7:]))
    cmds = params["commands"]
    assert len(cmds) == 1 and cmds[0].startswith("#!/usr/bin/env bash\nset -euo pipefail") and "k8s_deploy_and_verify.sh" in cmds[0]
    with open(state_file, "w") as f:
        json.dump({"cmd": cmds[0], "mode": os.environ.get("MOCK_SSM_MODE", "success")}, f)
    print("ssm-cmd-0001")
elif "get-command-invocation" in args:
    st = json.load(open(state_file))
    if st["mode"] == "fail":
        print(json.dumps({
            "Status": "Failed",
            "StandardOutputContent": "[ROLLBACK] Undo executed for deployment/myapp",
            "StandardErrorContent": "Smoke verification failed after simulated broken release"
        }))
    else:
        print(json.dumps({
            "Status": "Success",
            "StandardOutputContent": "[OK] Smoke check passed: APP_VERSION=sha-ssm123",
            "StandardErrorContent": ""
        }))
else:
    sys.exit(2)
PYAWS
MOCKAWS
chmod +x "$MOCK_AWS"

export MOCK_SSM_STATE="$TMP_DIR/ssm_state.json"

# 4a: Invalid EC2 instance ID fails fast (rc=2)
set +e
PATH="$MOCK_BIN_DIR:$PATH" DEPLOY_NAMESPACE=staging IMAGE_REF="ghcr.io/venkatas987/int333-devops@sha256:2222222222222222222222222222222222222222222222222222222222222222" \
  APP_VERSION="sha-ssm123" SSM_APP_INSTANCE_ID="bad-id" bash "$REPO_DIR/scripts/ci_deploy.sh" >/dev/null 2>&1
RC_BAD_ID=$?
set -e
test "$RC_BAD_ID" -eq 2

# 4b: Valid SSM dispatch succeeds
MOCK_SSM_MODE=success PATH="$MOCK_BIN_DIR:$PATH" SSM_POLL_INTERVAL=0 SSM_POLL_MAX=3 \
  DEPLOY_NAMESPACE=staging IMAGE_REF="ghcr.io/venkatas987/int333-devops@sha256:2222222222222222222222222222222222222222222222222222222222222222" \
  APP_VERSION="sha-ssm123" SSM_APP_INSTANCE_ID="i-0160631a8f1ca8f4e" \
  bash "$REPO_DIR/scripts/ci_deploy.sh"

# 4c: Failed remote SSM invocation exits non-zero
set +e
MOCK_SSM_MODE=fail PATH="$MOCK_BIN_DIR:$PATH" SSM_POLL_INTERVAL=0 SSM_POLL_MAX=3 \
  DEPLOY_NAMESPACE=staging IMAGE_REF="ghcr.io/venkatas987/int333-devops@sha256:3333333333333333333333333333333333333333333333333333333333333333" \
  APP_VERSION="sha-bad999" SSM_APP_INSTANCE_ID="i-0160631a8f1ca8f4e" \
  bash "$REPO_DIR/scripts/ci_deploy.sh"
RC_SSM_FAIL=$?
set -e
test "$RC_SSM_FAIL" -ne 0
PASS=$((PASS + 1))

echo ""
echo "=== Case 5: KUBE_CONFIG_B64 deploy exits 0 and cleans temp kubeconfig dir ==="
KCFG_BIN="$TMP_DIR/kcfg-bin"
KCFG_TMP="$TMP_DIR/kcfg-tmp"
mkdir -p "$KCFG_BIN" "$KCFG_TMP"
cat << 'MOCKKC' > "$KCFG_BIN/kubectl"
#!/usr/bin/env bash
echo "mock kubectl: $*"
MOCKKC
chmod +x "$KCFG_BIN/kubectl"

RC_KCFG=0
(
  cd "$REPO_DIR"
  PATH="$KCFG_BIN:$PATH" \
  TMPDIR="$KCFG_TMP" \
  DEPLOY_NAMESPACE=staging \
  IMAGE_REF="ghcr.io/venkatas987/int333-devops@sha256:4444444444444444444444444444444444444444444444444444444444444444" \
  APP_VERSION="sha-kcfg000" \
  KUBE_CONFIG_B64="YXBpVmVyc2lvbjogdjEK" \
  bash "$REPO_DIR/scripts/ci_deploy.sh"
) || RC_KCFG=$?
test "$RC_KCFG" -eq 0
LEFTOVER_COUNT=$(find "$KCFG_TMP" -mindepth 1 | wc -l)
test "$LEFTOVER_COUNT" -eq 0
PASS=$((PASS + 1))

echo ""
echo "CD Rollback Simulation Summary: $PASS/5 cases passed!"
