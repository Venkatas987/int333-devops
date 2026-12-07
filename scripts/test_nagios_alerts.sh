#!/usr/bin/env bash
# scripts/test_nagios_alerts.sh
# Tests Nagios real-time webhook alerting across two layers:
#   Layer 1: notify_webhook.sh unit/HTTP checks (missing URL, HTTP 200 CRITICAL/RECOVERY, HTTP 500 failure, conn refused)
#   Layer 2: Real local nagios4 daemon (if installed) validating rendered app.cfg.j2 and firing genuine
#            CRITICAL + RECOVERY webhook alerts on simulated Node.js crash & recovery.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WEBHOOK_SCRIPT="$REPO_DIR/nagios/plugins/notify_webhook.sh"

TMP_DIR="$(mktemp -d)"
MOCK_HOOK_PID=""
APP_PID=""
HOST_PROBE_PID=""
NAGIOS_PID=""

# shellcheck disable=SC2317
cleanup() {
  for pvar in "$APP_PID" "$HOST_PROBE_PID" "$MOCK_HOOK_PID" "$NAGIOS_PID"; do
    if [ -n "$pvar" ] && kill -0 "$pvar" 2>/dev/null; then
      kill "$pvar" 2>/dev/null || true
      wait "$pvar" 2>/dev/null || true
    fi
  done
  if [ -f "$TMP_DIR/nagios/var/nagios4.pid" ]; then
    LPID=$(cat "$TMP_DIR/nagios/var/nagios4.pid" 2>/dev/null || true)
    if [ -n "$LPID" ] && kill -0 "$LPID" 2>/dev/null; then
      kill "$LPID" 2>/dev/null || true
    fi
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

chmod +x "$WEBHOOK_SCRIPT" "$REPO_DIR/nagios/plugins/check_app_health.sh"

# Pick three free local TCP ports via Python
PORTS=$(python3 -c '
import socket
socks = []
for _ in range(3):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    socks.append(s)
print(socks[0].getsockname()[1], socks[1].getsockname()[1], socks[2].getsockname()[1])
for s in socks:
    s.close()
')
read -r HOOK_PORT APP_PORT HOST_PORT <<< "$PORTS"
EVENTS_FILE="$TMP_DIR/webhook_received.jsonl"
touch "$EVENTS_FILE"

cat > "$TMP_DIR/mock_webhook.py" << 'PYEOF'
from http.server import HTTPServer, BaseHTTPRequestHandler
import json
import os
import sys

EVENTS_FILE = os.environ["EVENTS_FILE"]

class WebhookHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8", errors="replace")
        if self.path.startswith("/fail"):
            self.send_response(500)
            self.end_headers()
            self.wfile.write(b'{"error":"simulated 500"}')
            return
        with open(EVENTS_FILE, "a", encoding="utf-8") as fp:
            fp.write(raw.strip() + "\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"ok":true}')

    def log_message(self, format, *args):
        pass

server = HTTPServer(("127.0.0.1", int(sys.argv[1])), WebhookHandler)
server.serve_forever()
PYEOF

EVENTS_FILE="$EVENTS_FILE" python3 "$TMP_DIR/mock_webhook.py" "$HOOK_PORT" &
MOCK_HOOK_PID=$!
sleep 0.6

ALERT_LOG="$TMP_DIR/alerts.jsonl"
EMPTY_ENV="$TMP_DIR/webhook_empty.env"
cat > "$EMPTY_ENV" << EOF
NAGIOS_WEBHOOK_URL=
NAGIOS_ALERT_LOG=$ALERT_LOG
NAGIOS_ENV=staging
EOF

echo "======================================================================"
echo "Layer 1: notify_webhook.sh Delivery, Error-Handling & Redaction Tests"
echo "======================================================================"

echo "=== Case 1: Missing webhook configuration (falls back cleanly to alerts.jsonl) ==="
OUT1=$(env -u NAGIOS_WEBHOOK_URL bash "$WEBHOOK_SCRIPT" \
  -t PROBLEM -H app1 -A 10.0.1.10 -S CRITICAL -D "App HTTP /healthz" \
  -O "CRITICAL - Connection refused" -c "$EMPTY_ENV")
echo "  $OUT1"
echo "$OUT1" | grep -q "ALERT_LOGGED_LOCALLY"
grep -q '"delivery":"local_log_only"' "$ALERT_LOG"

echo "=== Case 2: Successful HTTP 200 webhook (CRITICAL) + token path redaction ==="
SECRET_WEBHOOK="http://127.0.0.1:${HOOK_PORT}/services/T000/SECRET_TOKEN_XYZ"
OUT2=$(bash "$WEBHOOK_SCRIPT" \
  -t PROBLEM -H app1 -A 10.0.1.10 -S CRITICAL -D "App HTTP /healthz" \
  -O "Connection refused on port 30080" -e staging -w "$SECRET_WEBHOOK" -l "$ALERT_LOG")
echo "  $OUT2"
echo "$OUT2" | grep -q "WEBHOOK_SENT (200)"
if echo "$OUT2" | grep -q "SECRET_TOKEN_XYZ"; then
  echo "ERROR: Secret token path leaked in stdout!" >&2
  exit 1
fi
grep -q '"type":"PROBLEM"' "$EVENTS_FILE"
grep -q '"severity":"critical"' "$EVENTS_FILE"

echo "=== Case 3: Successful HTTP 200 webhook (RECOVERY) ==="
OUT3=$(bash "$WEBHOOK_SCRIPT" \
  -t RECOVERY -H app1 -A 10.0.1.10 -S OK -D "App HTTP /healthz" \
  -O "HTTP OK: HTTP/1.1 200 OK" -e staging -w "$SECRET_WEBHOOK" -l "$ALERT_LOG")
echo "  $OUT3"
echo "$OUT3" | grep -q "WEBHOOK_SENT (200)"
grep -q '"type":"RECOVERY"' "$EVENTS_FILE"
grep -q '"severity":"resolved"' "$EVENTS_FILE"

echo "=== Case 4: Failed HTTP 500 webhook response -> exits non-zero & logs failure safely ==="
FAIL_WEBHOOK="http://127.0.0.1:${HOOK_PORT}/fail/SECRET_FAIL_TOKEN"
set +e
OUT4=$(bash "$WEBHOOK_SCRIPT" \
  -t PROBLEM -H app1 -A 10.0.1.10 -S CRITICAL -D "App HTTP /healthz" \
  -O "HTTP 503 Service Unavailable" -w "$FAIL_WEBHOOK" -l "$ALERT_LOG" 2>&1)
RC4=$?
set -e
echo "  rc=$RC4 | $OUT4"
test "$RC4" -eq 1
if echo "$OUT4" | grep -q "SECRET_FAIL_TOKEN"; then
  echo "ERROR: Secret token path leaked on error output!" >&2
  exit 1
fi
grep -q '"delivery":"webhook_failed"' "$ALERT_LOG"
grep -q '"http_status":"500"' "$ALERT_LOG"

echo "=== Case 5: Unreachable webhook URL -> exits non-zero & records http_status 000 ==="
UNREACH_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); p=s.getsockname()[1]; s.close(); print(p)')
set +e
OUT5=$(bash "$WEBHOOK_SCRIPT" \
  -t PROBLEM -H app1 -A 10.0.1.10 -S CRITICAL -D "App response time" \
  -O "CRITICAL - timeout" -w "http://127.0.0.1:${UNREACH_PORT}/hook" -l "$ALERT_LOG" 2>&1)
RC5=$?
set -e
echo "  rc=$RC5 | $OUT5"
test "$RC5" -eq 1
grep -q '"http_status":"000"' "$ALERT_LOG"

echo "=== Case 6: Successful HTTP 200 webhook (WARNING) ==="
OUT6=$(bash "$WEBHOOK_SCRIPT" \
  -t PROBLEM -H app1 -A 10.0.1.10 -S WARNING -D "App response time" \
  -O "WARNING - HTTP 200 but slow: 0.750s" -e staging -w "$SECRET_WEBHOOK" -l "$ALERT_LOG")
echo "  $OUT6"
echo "$OUT6" | grep -q "WEBHOOK_SENT (200)"
grep -q '"state":"WARNING"' "$EVENTS_FILE"
grep -q '"severity":"warning"' "$EVENTS_FILE"

echo "=== Case 7: Successful HTTP 200 webhook (HOST DOWN and HOST UP recovery) ==="
OUT7_DOWN=$(bash "$WEBHOOK_SCRIPT" \
  -t PROBLEM -H app1 -A 10.0.1.10 -S DOWN \
  -O "CRITICAL - Host Unreachable" -e staging -w "$SECRET_WEBHOOK" -l "$ALERT_LOG")
echo "  $OUT7_DOWN"
echo "$OUT7_DOWN" | grep -q "WEBHOOK_SENT (200)"
grep -q '"service":"HOST"' "$EVENTS_FILE"
grep -q '"state":"DOWN"' "$EVENTS_FILE"

OUT7_UP=$(bash "$WEBHOOK_SCRIPT" \
  -t RECOVERY -H app1 -A 10.0.1.10 -S UP \
  -O "PING OK - Packet loss = 0%" -e staging -w "$SECRET_WEBHOOK" -l "$ALERT_LOG")
echo "  $OUT7_UP"
echo "$OUT7_UP" | grep -q "WEBHOOK_SENT (200)"
grep -q '"service":"HOST"' "$EVENTS_FILE"
grep -q '"state":"UP"' "$EVENTS_FILE"

echo "Layer 1 passed (7/7 webhook script cases)!"

if ! command -v nagios4 >/dev/null 2>&1 || [ ! -d /etc/nagios4/objects ]; then
  echo ""
  echo "[SKIP] Layer 2 skipped: nagios4 binary or /etc/nagios4/objects not available in this environment."
  exit 0
fi

echo ""
echo "======================================================================"
echo "Layer 2: Simulated Failure & Recovery via Real Local Nagios Core Daemon"
echo "  NOTE: Uses isolated local Nagios 4 + localhost Node.js process"
echo "        (not live AWS EC2 instances)."
echo "======================================================================"

NDIR="$TMP_DIR/nagios"
PDIR="$TMP_DIR/plugins"
mkdir -p "$NDIR/conf.d" "$NDIR/objects" "$NDIR/var/spool/checkresults" "$NDIR/var/rw" "$PDIR"

cp /etc/nagios4/objects/*.cfg "$NDIR/objects/"
cp /usr/lib/nagios/plugins/* "$PDIR/" 2>/dev/null || true
cp "$REPO_DIR/nagios/plugins/check_app_health.sh" "$PDIR/check_app_health"
chmod 0755 "$PDIR/check_app_health"

REAL_ALERT_LOG="$TMP_DIR/nagios_real_alerts.jsonl"
REAL_HOOK_ENV="$TMP_DIR/nagios_real_webhook.env"
cat > "$REAL_HOOK_ENV" << EOF
NAGIOS_WEBHOOK_URL=http://127.0.0.1:${HOOK_PORT}/nagios-live
NAGIOS_ALERT_LOG=$REAL_ALERT_LOG
NAGIOS_ENV=staging
EOF

cat > "$PDIR/notify_webhook" << EOF
#!/usr/bin/env bash
exec bash "$WEBHOOK_SCRIPT" -c "$REAL_HOOK_ENV" "\$@"
EOF
chmod 0755 "$PDIR/notify_webhook"

cat > "$NDIR/resource.cfg" << EOF
\$USER1\$=$PDIR
EOF

CUR_USER=$(id -un)
CUR_GROUP=$(id -gn)

python3 - << PYEOF
import os

ndir = "$NDIR"
repo = "$REPO_DIR"
user = "$CUR_USER"
group = "$CUR_GROUP"
app_port = "$APP_PORT"

with open("/etc/nagios4/nagios.cfg", "r", encoding="utf-8", errors="replace") as f:
    ncfg = f.read()

replacements = {
    "cfg_dir=/etc/nagios4/conf.d": f"cfg_dir={ndir}/conf.d",
    "cfg_file=/etc/nagios4/objects/localhost.cfg": "# disabled localhost",
    "/etc/nagios4/objects/": f"{ndir}/objects/",
    "/etc/nagios4/resource.cfg": f"{ndir}/resource.cfg",
    "/var/log/nagios4/nagios.log": f"{ndir}/var/nagios.log",
    "/var/log/nagios4/nagios.debug": f"{ndir}/var/nagios.debug",
    "/var/log/nagios4/archives": f"{ndir}/var/archives",
    "/var/lib/nagios4/retention.dat": f"{ndir}/var/retention.dat",
    "/var/lib/nagios4/status.dat": f"{ndir}/var/status.dat",
    "/var/lib/nagios4/objects.cache": f"{ndir}/var/objects.cache",
    "/var/lib/nagios4/objects.precache": f"{ndir}/var/objects.precache",
    "/var/lib/nagios4/spool/checkresults": f"{ndir}/var/spool/checkresults",
    "/var/lib/nagios4/rw/nagios.cmd": f"{ndir}/var/rw/nagios.cmd",
    "/var/lib/nagios4/nagios.tmp": f"{ndir}/var/nagios.tmp",
    "/var/cache/nagios4/objects.cache": f"{ndir}/var/objects.cache",
    "/var/cache/nagios4/nagios.debug": f"{ndir}/var/nagios.debug",
    "/var/run/nagios4/nagios4.pid": f"{ndir}/var/nagios4.pid",
    "/var/run/nagios4/nagios.lock": f"{ndir}/var/nagios4.pid",
    "/run/nagios4/nagios.lock": f"{ndir}/var/nagios4.pid",
    "nagios_user=nagios": f"nagios_user={user}",
    "nagios_group=nagios": f"nagios_group={group}",
}
for old, new in replacements.items():
    ncfg = ncfg.replace(old, new)

ncfg = ncfg.replace("interval_length=60", "interval_length=1")
ncfg = ncfg.replace("status_update_interval=10", "status_update_interval=1")
ncfg = ncfg.replace("check_result_reaper_frequency=10", "check_result_reaper_frequency=1")
ncfg += f"\nquery_socket={ndir}/var/rw/nagios.qh\n"
os.makedirs(f"{ndir}/var/archives", exist_ok=True)
with open(f"{ndir}/nagios.cfg", "w", encoding="utf-8") as f:
    f.write(ncfg)

with open(f"{repo}/ansible/roles/nagios_server/templates/app.cfg.j2", "r", encoding="utf-8") as f:
    app_cfg = f.read()

app_cfg = app_cfg.replace("{{ hostvars[groups['app'][0]]['private_ip'] }}", "127.0.0.1")
app_cfg = app_cfg.replace("{{ app_node_port }}", app_port)
app_cfg = app_cfg.replace("{{ env_name | default('staging') }}", "staging")

# Validate the exact rendered app.cfg before tuning timers for fast daemon simulation
with open(f"{ndir}/conf.d/app.cfg", "w", encoding="utf-8") as f:
    f.write(app_cfg)
PYEOF

echo "=== Running nagios4 -v on exact rendered app.cfg.j2 ==="
NAGIOS_VER_OUT=$(nagios4 -v "$NDIR/nagios.cfg")
echo "$NAGIOS_VER_OUT" | grep -E "Total (Warnings|Errors)"
echo "$NAGIOS_VER_OUT" | grep -q "Total Warnings: 0"
echo "$NAGIOS_VER_OUT" | grep -q "Total Errors:   0"

# Tune intervals inside isolated test copy for fast (<20s) real daemon cycle and host check safety
python3 - << PYEOF
p = "$NDIR/conf.d/app.cfg"
cfg = open(p, encoding="utf-8").read()
cfg = cfg.replace("check_interval          5", "check_interval          2")
cfg = cfg.replace("max_check_attempts      4", "max_check_attempts      2")
cfg = cfg.replace("max_check_attempts      3", "max_check_attempts      2")
cfg = cfg.replace("notification_interval   60", "notification_interval   1")
cfg += """
define host {
    use                     linux-server
    host_name               app-host-test
    alias                   Simulated Host Probe Target
    address                 127.0.0.1
    check_period            24x7
    max_check_attempts      2
    check_interval          2
    retry_interval          1
    check_command           check_app_http!127.0.0.1!${HOST_PORT}
    notifications_enabled   1
    notification_options    d,u,r
    notification_interval   1
    notification_period     24x7
    contact_groups          admins,ops_webhook
}
"""
open(p, "w", encoding="utf-8").write(cfg)
PYEOF

: > "$EVENTS_FILE"
PORT="$APP_PORT" APP_VERSION="v1.0.0-nagios-test" node "$REPO_DIR/server.js" >/dev/null 2>&1 &
APP_PID=$!
PORT="$HOST_PORT" APP_VERSION="v1.0.0-host-probe" node "$REPO_DIR/server.js" >/dev/null 2>&1 &
HOST_PROBE_PID=$!
for _ in $(seq 1 20); do
  if curl -fsS "http://127.0.0.1:${APP_PORT}/healthz" >/dev/null 2>&1 &&
     curl -fsS "http://127.0.0.1:${HOST_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

echo "=== Starting isolated Nagios Core daemon (interval_length=1s) ==="
nagios4 -d "$NDIR/nagios.cfg"
for _ in $(seq 1 20); do
  if [ -f "$NDIR/var/nagios4.pid" ] && [ -f "$NDIR/var/status.dat" ]; then
    NAGIOS_PID=$(cat "$NDIR/var/nagios4.pid" 2>/dev/null || true)
    break
  fi
  sleep 0.25
done

echo "Waiting for initial App HTTP /healthz OK state in status.dat..."
OK_SEEN=0
for _ in $(seq 1 40); do
  if STATUS_FILE="$NDIR/var/status.dat" python3 - << 'PYOK' 2>/dev/null
import os, re, sys
content = open(os.environ["STATUS_FILE"], errors="replace").read()
for blk in re.findall(r"servicestatus\s*\{([^}]+)\}", content):
    if "service_description=App HTTP /healthz" in blk:
        if "has_been_checked=1" in blk and "current_state=0" in blk:
            sys.exit(0)
sys.exit(1)
PYOK
  then
    OK_SEEN=1
    break
  fi
  sleep 0.5
done
if [ "$OK_SEEN" -ne 1 ]; then
  echo "--- nagios.log ---" >&2
  cat "$NDIR/var/nagios.log" >&2 || true
  echo "--- status.dat ---" >&2
  cat "$NDIR/var/status.dat" >&2 || true
  exit 1
fi
echo "  Verified initial OK state for App HTTP /healthz."

echo "=== Stopping Node.js app to simulate outage -> expecting CRITICAL webhook ==="
kill "$APP_PID"
wait "$APP_PID" 2>/dev/null || true
APP_PID=""

CRIT_SEEN=0
for _ in $(seq 1 60); do
  if EVENTS_FILE="$EVENTS_FILE" python3 - << 'PYCRIT' 2>/dev/null
import json, os, sys
for line in open(os.environ["EVENTS_FILE"], encoding="utf-8"):
    ev = json.loads(line)
    if ev.get("service") in ("App HTTP /healthz", "App response time") and ev.get("type") == "PROBLEM" and ev.get("state") == "CRITICAL":
        sys.exit(0)
sys.exit(1)
PYCRIT
  then
    CRIT_SEEN=1
    break
  fi
  sleep 0.5
done
if [ "$CRIT_SEEN" -ne 1 ]; then
  echo "CRITICAL notification not observed. Events:" >&2
  cat "$EVENTS_FILE" >&2 || true
  cat "$NDIR/var/nagios.log" >&2 || true
  exit 1
fi
echo "  Captured real Nagios CRITICAL webhook alert(s):"
grep '"state":"CRITICAL"' "$EVENTS_FILE" | head -n 2

echo "=== Restarting Node.js app to simulate recovery -> expecting RECOVERY webhook ==="
PORT="$APP_PORT" APP_VERSION="v1.0.0-nagios-test" node "$REPO_DIR/server.js" >/dev/null 2>&1 &
APP_PID=$!

REC_SEEN=0
for _ in $(seq 1 60); do
  if EVENTS_FILE="$EVENTS_FILE" python3 - << 'PYREC' 2>/dev/null
import json, os, sys
for line in open(os.environ["EVENTS_FILE"], encoding="utf-8"):
    ev = json.loads(line)
    if ev.get("service") in ("App HTTP /healthz", "App response time") and ev.get("type") == "RECOVERY" and ev.get("state") == "OK":
        sys.exit(0)
sys.exit(1)
PYREC
  then
    REC_SEEN=1
    break
  fi
  sleep 0.5
done
if [ "$REC_SEEN" -ne 1 ]; then
  echo "RECOVERY notification not observed. Events:" >&2
  cat "$EVENTS_FILE" >&2 || true
  cat "$NDIR/var/nagios.log" >&2 || true
  exit 1
fi
echo "  Captured real Nagios RECOVERY webhook alert(s):"
grep '"type":"RECOVERY"' "$EVENTS_FILE" | head -n 2

echo "=== Simulating Host outage -> expecting HOST DOWN then HOST UP webhook ==="
kill "$HOST_PROBE_PID"
wait "$HOST_PROBE_PID" 2>/dev/null || true
HOST_PROBE_PID=""

HDOWN_SEEN=0
for _ in $(seq 1 60); do
  if EVENTS_FILE="$EVENTS_FILE" python3 - << 'PYHDN' 2>/dev/null
import json, os, sys
for line in open(os.environ["EVENTS_FILE"], encoding="utf-8"):
    ev = json.loads(line)
    if ev.get("host") == "app-host-test" and ev.get("service") == "HOST" and ev.get("state") == "DOWN":
        sys.exit(0)
sys.exit(1)
PYHDN
  then
    HDOWN_SEEN=1
    break
  fi
  sleep 0.5
done
test "$HDOWN_SEEN" -eq 1
echo "  Captured real Nagios HOST DOWN webhook:"
grep '"state":"DOWN"' "$EVENTS_FILE" | head -n 1

PORT="$HOST_PORT" APP_VERSION="v1.0.0-host-probe" node "$REPO_DIR/server.js" >/dev/null 2>&1 &
HOST_PROBE_PID=$!

HUP_SEEN=0
for _ in $(seq 1 60); do
  if EVENTS_FILE="$EVENTS_FILE" python3 - << 'PYHUP' 2>/dev/null
import json, os, sys
for line in open(os.environ["EVENTS_FILE"], encoding="utf-8"):
    ev = json.loads(line)
    if ev.get("host") == "app-host-test" and ev.get("service") == "HOST" and ev.get("state") == "UP" and ev.get("type") == "RECOVERY":
        sys.exit(0)
sys.exit(1)
PYHUP
  then
    HUP_SEEN=1
    break
  fi
  sleep 0.5
done
test "$HUP_SEEN" -eq 1
echo "  Captured real Nagios HOST UP webhook:"
grep '"state":"UP"' "$EVENTS_FILE" | head -n 1

echo "=== Verifying Nagios notification log & alerts.jsonl audit trail ==="
grep -E "(SERVICE|HOST) NOTIFICATION:.*webhook_oncall" "$NDIR/var/nagios.log" | head -n 6
echo "Alerts audit entries recorded: $(wc -l < "$REAL_ALERT_LOG")"
echo "Layer 2 PASSED: Real Nagios4 daemon fired CRITICAL, RECOVERY, and HOST DOWN/UP webhook notifications!"
