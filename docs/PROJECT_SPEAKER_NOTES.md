# Project Presentation Speaker Notes (`docs/PROJECT_SPEAKER_NOTES.md`)

**Deck:** [DevOps_CICD_Project_Presentation.pptx](../DevOps_CICD_Project_Presentation.pptx) (12 Slides)  
**Presenter:** Ganesh Reddy (`B.Tech CSE — AI & ML`, Lovely Professional University)  
**Duration:** ~7–8 minutes

---

- **Slide 1 — Title Slide (~35s):** Introduce capstone goal (Git push → tests → Trivy/GHCR → Terraform/Ansible/Puppet → k3s rollout/rollback → Nagios monitoring on real AWS `eu-north-1`). Terms: *Immutable digest (`@sha256`)*, *IaC*. Point to title, credentials card, and 9 bottom tool badges. *Q: Why combine Terraform, Ansible, Puppet, k3s, and Nagios?* Each handles one clean layer: cloud infra, push setup, periodic drift repair, container runtime, and live observability.
- **Slide 2 — Problem Statement (~35s):** Explain manual deploy slowness, configuration drift ("snowflake VMs"), missing CVE/secret gates, and single-container downtime. Point across 4 numbered cards to Solution Goal banner.
- **Slide 3 — Project Objectives (~35s):** Cover 6 concrete objectives (`CI gates`, `UID 1000 read-only container`, `Terraform least-privilege SG`, `Ansible 5-role automation`, `k3s 2-replica rolling/undo`, `Puppet 30m cron + Nagios VPC monitoring`).
- **Slide 4 — Technology Stack (~35s):** Walk left cards (`CI/CD`, `Cloud/IaC`, `Runtime/Sec`) + live GitHub repo screenshot (`main@ff8c083`). Explain k3s (`t3.small` low cost vs EKS `$73/mo` control plane) & 40-char SHA pinning.
- **Slide 5 — System Architecture (~50s):** Point left-to-right across the 3 dashed zones: **Automated CI on GitHub** → **CD Boundary** (`deploy-staging` intentionally skipped to keep SSH off `0.0.0.0/0` & port `6443` closed; Ansible operator SSH live; AWS SSM+OIDC prepared) → **AWS `eu-north-1`** (`app` `t3.small` ↔ `monitor` `t3.micro` over free VPC private IPs).
- **Slide 6 — CI Pipeline (~40s):** Trace 6-step flow diagram (`Push` → `Unit/Lint` → `Infra/Sec` → `Buildx` → `Trivy 0 CVEs` → `GHCR`) plus live Actions Run `#31` & GHCR `:latest`/`sha-ff8c083` screenshots.
- **Slide 7 — Infrastructure & Config Management (~45s):** Contrast Terraform (IaC state `staging` `serial 18`, `0/1/0` SG update), Ansible (push automation + PR #16 fixes), and Puppet `8.10.0` (30m cron drift healing), pointing to live terminal proof `RC1=0` → `/etc/motd` drift → `RC2=2` restore → `RC3=0`.
- **Slide 8 — Kubernetes Rollout & Rollback (~45s):** Walk Track A (`maxUnavailable: 0, maxSurge: 1` + `preStop sleep 5` + `SIGTERM 503` = `47/47` HTTP `200`) and Track B (broken image `25s` timeout → `kubectl rollout undo`), pointing to live `/dashboard` serving `sha-ff8c083`.
- **Slide 9 — Monitoring & Security (~45s):** Show live Digest-protected `/nagios4` (`401`/`200`, 4 green `app1` checks), historical `CRITICAL` capture, CodeQL+Gitleaks screenshot, and structured `alerts.jsonl` (`CRITICAL`, `RECOVERY`, `HOST DOWN`, `HOST UP`, Slack/Discord ready via `NAGIOS_WEBHOOK_URL`).
- **Slide 10 — Testing & Results (~35s):** Distinguish **Local/Container/Kind** tests (`npm test` `9/9`, `test_cd_rollback.sh` `5/5`, `test_nagios_alerts.sh`, `test_jammy.sh`, `ShellCheck v0.11`) cleanly from **Live GitHub Actions & AWS `eu-north-1`** evidence (`47/47` rolling update, live rollback, Puppet `8.10`, Nagios 4/4).
- **Slide 11 — Challenges & Solutions (~45s):** Highlight real live bugs fixed: ShellCheck `v0.11` `SC2329`, Ansible `[privilege_escalation]`, Jinja single-backslash `regex_replace` + assertions, `KUBE_CONFIG_B64` `exit 0`, S3 vs `staging` Terraform state reconciliation, `--check` hang fix, and Nagios flap suppression.
- **Slide 12 — Conclusion, Cost Guardrails & Future Enhancements (~35s):** Summarize verified pipeline, recommend **AWS SSM + GitHub OIDC** (`PR #18`, awaiting IAM admin approval) for hands-free CD with zero open ports, note webhook awaits URL, and stress `$5 / $10 / $15` AWS Budgets + immediate post-demo stop/teardown (`~$11.62` remaining credits estimate).
