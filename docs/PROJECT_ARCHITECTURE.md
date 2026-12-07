# Project Architecture Deep Dive

**Project:** End-to-End DevOps CI/CD Pipeline (`https://github.com/Venkatas987/int333-devops`)  
**Target Environment:** AWS `eu-north-1` (`staging`)

---

## 1. End-to-End Architecture & Control Planes

```
Developer Laptop / Operator WSL (~/int333_check)
   │
   ├── git push / PR ──────────────────────► GitHub Platform (CI AUTOMATED)
   │                                           ├─ ci-cd.yml      : npm test (9/9) -> Docker Buildx -> Trivy (0 CVE) -> GHCR (@sha256:fefa2826...)
   │                                           ├─ infra.yml      : terraform fmt/validate + Trivy, ansible-lint, puppet-lint, kubeconform, ShellCheck
   │                                           └─ security.yml   : CodeQL (JS SAST) + Gitleaks (fetch-depth: 0)
   │
   ├── Active CD Path (Operator SSH) ──────► AWS eu-north-1 Security Group (sg-0effad817eb4b9e6d)
   │    ansible-playbook /                     ├─ TCP 22, 80  : Operator /32 IP ONLY (never 0.0.0.0/0)
   │    scripts/k8s_deploy_and_verify.sh       ├─ TCP 30080   : Public NodePort (App & /dashboard)
   │                                           ├─ TCP 6443    : CLOSED to public internet
   │                                           └─ SG self=true: Internal ICMP, SSH, 30080 between EC2s
   │
   └── Planned Hands-Free CD (PR #18) ─────► GitHub OIDC (id-token: write) ──► AWS IAM OIDC Role (staging env only)
        Gated by ENABLE_SSM_DEPLOY='true'                                        └──► SSM Run Command -> EC2 App (no inbound 22/6443)
```

---

## 2. Cloud Compute & Security Architecture (`AWS eu-north-1`)

| Host | Instance Type / Storage | Key Role & Software Stack | Security Posture |
|---|---|---|---|
| `devops-proj-staging-app` (`i-0160631a8f1ca8f4e`) | `t3.small` (2 vCPU, 2 GB RAM, 20 GiB encrypted `gp3`) | Single-node `k3s v1.37.2+k3s1`, `myapp` `2/2` replicas (`NodePort 30080`), Puppet `8.10.0` (30m drift cron) | IMDSv2 required (`hop_limit=1`), non-root pods (`UID 1000`, `roRoot=true`, `cap drop ALL`), port `6443` closed |
| `devops-proj-staging-monitor` (`i-0813910be27aad71e`) | `t3.micro` (2 vCPU, 1 GB RAM, 20 GiB encrypted `gp3`) | Nagios Core `4.4.6`, Apache2 Digest UI (`/nagios4`), `check_app_health.sh`, `notify_webhook.sh`, `/var/log/nagios4/alerts.jsonl`, Puppet `8.10.0` | TCP `80` locked to operator `/32`; HTTP Digest Auth (`htdigest.users` `0640`); private VPC monitoring |
| `puppet-master` (`i-0341d685e66c6267c`) | `t3.micro` (8 GiB `gp3`, separate SG) | Pre-existing standalone Puppet Server lab VM | Outside Terraform/Ansible scope — **never modified** |

---

## 3. Data & Execution Flows

1. **Continuous Integration (`.github/workflows/`):**
   - Third-party actions are pinned to **40-character commit SHAs** to neutralize upstream tag hijacking.
   - `ci-cd.yml`: `test` (`npm ci` + `node --test`, `9/9`) → `build` (main/tag pushes only: multi-stage Alpine build → push `:latest` + `:sha-<short>` to GHCR → Trivy scan `--exit-code 1` on `CRITICAL,HIGH` + SARIF upload).
   - `infra.yml`: validates Terraform (`validate` + Trivy), `ansible-lint`, `puppet parser validate` + `puppet-lint`, strict `kubeconform`, `ShellCheck` (`v0.11`), `test_cd_rollback.sh` (`5/5`), and `test_nagios_alerts.sh`.
   - `security.yml`: runs CodeQL semantic SAST + full-history Gitleaks (`fetch-depth: 0`).
2. **Configuration Management & Container Rollout (`ansible/` + `k8s/`):**
   - `common`: `sshd_config` hardening (`PermitRootLogin no`, `PasswordAuthentication no`), `chrony`, hostnames (`app-staging-1`, `monitor-staging-1`).
   - `puppet_agent`: Puppet 8 standalone catalog (`motd.epp` + custom Ruby function `baseline::env_label`) + 30-min cron drift repair (`--detailed-exitcodes`: `0` clean, `2` repaired).
   - `k3s` + `app`: renders `service.yaml` (`NodePort 30080`) & `deployment.yaml` (`@sha256:...` + `APP_VERSION`), asserts rendered content, applies atomically, verifies `/healthz` + `/api/status`, and runs `k3s kubectl rollout undo` inside Ansible `block`/`rescue` (and `scripts/k8s_deploy_and_verify.sh`) on failure.
3. **Observability & Alerting (`nagios/` + `ansible/roles/nagios_server/`):**
   - Monitors `app1` over VPC `private_ip` (`PING`, `SSH`, HTTP `/healthz`, response time latency plugin).
   - State machine filters transient soft glitches (`max_check_attempts=4` service / `3` host) before hard `webhook_oncall` alerts write structured JSONL lines to `/var/log/nagios4/alerts.jsonl` (`delivery: "local_log_only"` until Slack/Discord `NAGIOS_WEBHOOK_URL` is configured).
4. **Planned Hands-Free CD (`PR #18`: AWS SSM + GitHub OIDC):**
   - GitHub `deploy-staging` (`environment: staging`, `id-token: write`) assumes a narrow IAM role trusting strictly `repo:Venkatas987/int333-devops:environment:staging` (`aud=sts.amazonaws.com`), executes `ssm:SendCommand` (`AWS-RunShellScript`) scoped solely to `devops-proj-staging-app`, unpacks checked-out `k8s/` + `scripts/k8s_deploy_and_verify.sh`, and verifies live health + auto-rollback.
