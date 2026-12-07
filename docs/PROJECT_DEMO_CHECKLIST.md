# Project Live Demo Checklist (`docs/PROJECT_DEMO_CHECKLIST.md`)

**Repo:** `Venkatas987/int333-devops` (`main@ff8c083`, PR #17 & PR #18 open)  
**Rule During Viva:** Never run destructive live commands (`replicas=0`, broken images, `terraform destroy`) during a 5-minute demo; show live healthy state read-only and demonstrate rollback/failure using verified logs & screenshots.

---

## Pre-Demo Prep (5 Minutes Before Entering Room)

1. Verify current Wi-Fi IP (`curl -s https://checkip.amazonaws.com`). If IP changed, run gated SG update (`cd ~/int333_check/terraform && terraform plan && terraform apply` verifying `0 add, 1 change, 0 destroy`) so SSH `22` & Nagios `80` stay accessible cleanly. Port `30080` works globally.
2. Pre-open browser tabs:
   - GitHub Repo: `https://github.com/Venkatas987/int333-devops`
   - Actions CI/CD Run: `https://github.com/Venkatas987/int333-devops/actions/runs/47851986830`
   - GHCR Image: `https://github.com/Venkatas987/int333-devops/pkgs/container/int333-devops`
   - Live Dashboard: `http://<APP_IP>:30080/dashboard` (`terraform -chdir=~/int333_check/terraform output -raw app_url`)
   - Live Nagios UI: `http://<MON_IP>/nagios4` (`nagiosadmin`, password in `~/.config/int333/nagios_admin.env`)
3. Pre-load read-only variables in WSL:
   ```bash
   cd ~/int333_check
   APP_IP=$(terraform -chdir=terraform output -raw app_public_ip)
   ```

---

## 5-Minute 9-Step Demo Script

1. **GitHub Repository (`0:30`):** Open GitHub repo showing modular structure (`k8s/`, `terraform/`, `ansible/`, `puppet/`, `nagios/`, `.github/workflows/`), `main@ff8c083`, merged PR #15 & PR #16.
2. **GitHub Actions Workflows (`0:35`):** Open `CI / CD` (`47851986830`), `Infrastructure Validation` (`47851987012`), `Security Scans` (`47851986842`); show green `Lint & Test`, `Build, Push & Scan`, and gated `Deploy → Staging`/`Deploy → Production`.
3. **GHCR Package (`0:30`):** Show public image `sha-ff8c083` & `latest` (`@sha256:fefa2826...`).
4. **AWS EC2 & Security (`0:35`):** Run read-only `aws ec2 describe-instances --region eu-north-1 --filters "Name=tag:Project,Values=devops-proj"` showing only `devops-proj-staging-app` (`t3.small`) and `devops-proj-staging-monitor` (`t3.micro`) running cleanly (`puppet-master` untouched, `6443` closed).
5. **Kubernetes Pods & Digest (`0:40`):** `ansible app -i ansible/inventory/hosts.ini -b -m shell -a "k3s kubectl get deploy,pods,svc -n staging -o wide"` showing `2/2` Ready pods pinned to `@sha256:fefa2826...` on `NodePort 30080`.
6. **Live Health & Load Balancing (`0:40`):** Open `/dashboard` (`HEALTHY`, `sha-ff8c083`), plus `curl -s http://${APP_IP}:30080/healthz` and `curl -s http://${APP_IP}:30080/api/status`.
7. **Live Nagios & Audit Logs (`0:40`):** Open `/nagios4` (`app1` `UP`, all 4 services `OK` over private VPC IP) + `ansible mon1 -i ansible/inventory/hosts.ini -b -m shell -a "tail -n 4 /var/log/nagios4/alerts.jsonl"`.
8. **Rollback Evidence (`0:25`):** Show `k3s kubectl rollout history deploy/myapp -n staging` and Slide 8 explaining our verified `47/47` HTTP 200 rolling update + broken-image `kubectl rollout undo`.
9. **Security Scans (`0:25`):** Show GitHub `Security` tab (`0` CodeQL alerts), Trivy `0` CVEs, `python3 scripts/secret_scan.py`, and conclude cleanly.

---

## Post-Demo AWS Cost Protection & Pending Approvals Checklist

- Configure **$5**, **$10**, and **$15** AWS Budget alerts in the Billing Console (root/billing admin).
- Stop EC2s immediately post-demo (`aws ec2 stop-instances --region eu-north-1 --instance-ids i-0160631a8f1ca8f4e i-0813910be27aad71e`) or run `terraform destroy` on `staging` (`puppet-master` remains untouched).
- Review & approve PR #17 (`docs`) and PR #18 (`SSM + OIDC` prep) when ready.
