# Final Project Status Report (`int333-devops`)

**Repository:** `https://github.com/Venkatas987/int333-devops`  
**Main Branch Commit:** `ff8c083` (after normal merges of PR #15 & PR #16)  
**Open Pull Requests (Unmerged Pending Review):**
- **PR #17 (`docs/final-verification-and-runbook`):** Final documentation, Slack/Discord webhook setup, AWS Budget guide, and architecture/interview/demo deliverables.
- **PR #18 (`feat/aws-ssm-oidc-cd`):** Least-privilege AWS SSM + GitHub OIDC staging CD workflow, `scripts/ssm_deploy.sh`, `scripts/ci_deploy.sh` (`KUBE_CONFIG_B64` `exit 0` fix), `scripts/test_cd_rollback.sh` (5/5 suite), and feature-flagged `terraform/iam_ssm_oidc.tf` (`enable_ssm_oidc_cd = false`).

---

## 1. End-to-End Component Status

| Component | Status | Verified Evidence | Notes / Pending Items |
|---|---|---|---|
| **Application (`server.js`)** | Completed & live tested | `npm test` `9/9` passed; `/healthz`, `/api/status` (`sha-ff8c083`), `/dashboard` (`CSP: default-src 'self'`), graceful `SIGTERM` `503` drain | Zero runtime npm dependencies |
| **Docker & GHCR** | Completed & live tested | Multi-stage Alpine runtime (`USER node`, `UID 1000`); published `latest` & `sha-ff8c083` at `@sha256:fefa2826361916d5a0748705658723b19abd2853507f6d549f530c7d29e87e3f` | Trivy `CRITICAL,HIGH` = `0` CVEs |
| **GitHub Actions CI** | Completed & live tested | `main@ff8c083`: `CI / CD` (`47851986830`), `Infrastructure Validation` (`47851987012`), `Security Scans` (`47851986842`) all `success` | All third-party actions pinned to 40-char commit SHAs |
| **GitHub Actions CD** | Prepared (Awaiting IAM approval) | SSM OIDC architecture prepared in PR #18 (`ENABLE_SSM_DEPLOY=true` gate, mock SSM & `KUBE_CONFIG_B64` tests passing `5/5`) | `deploy-staging` & `deploy-production` remain `skipped`; needs IAM OIDC/instance profile attachment (`IAM` permissions missing on `user/Kavish`) |
| **Terraform & AWS EC2** | Completed & live tested | `eu-north-1` `staging` workspace (`serial=18`): `devops-proj-staging-app` (`t3.small`) + `devops-proj-staging-monitor` (`t3.micro`) running; in-place SG update (`0` add / `1` change / `0` destroy); `6443` closed; `22`/`80` `/32` only | `puppet-master` (`t3.micro`) untouched; older S3 state (`serial=10`) untouched |
| **Ansible** | Completed & live tested | `site.yml` live run across `app1` & `mon1` (`failed=0`); `[privilege_escalation]` & Jinja `regex_replace` fixes merged in PR #16 | `NAGIOS_ADMIN_PASSWORD` generated outside Git (`0600`) |
| **Kubernetes (k3s)** | Completed & live tested | `v1.37.2+k3s1`, `2/2` Ready pods pinned to `@sha256:fefa2826...`, `NodePort 30080`, `roRoot=true`, `47/47` HTTP `200` rolling update (`0` drops), auto-rollback tested | Production namespace intentionally disabled |
| **Puppet 8 (`8.10.0`)** | Completed & live tested | Masterless `puppet apply` + 30m cron on both EC2 nodes; `RC1=0` → `/etc/motd` drift → `RC2=2` restore → `RC3=0` | `puppet-master` EC2 untouched |
| **Nagios Core (`4.4.6`)** | Completed & live tested | Apache Digest Auth (`401`/`200`), active checks (`PING`, `SSH`, `/healthz`, latency) all `OK`; live engine `CRITICAL`, `RECOVERY`, `HOST DOWN`, `HOST UP` verified in `alerts.jsonl` | External Slack/Discord webhook disabled (`NAGIOS_WEBHOOK_URL` unset; `local_log_only`) pending URL |
| **AWS Budgets (`$5/$10/$15`)** | Blocked by IAM | `user/Kavish` returned `AccessDeniedException` on `budgets:ViewBudget`, `ce:GetCostAndUsage`, `account:GetAlternateContact` | Needs Root / Billing-admin Console setup (`$5`, `$10`, `$15` alerts) |

---

## 2. Slack / Discord Webhook Setup Summary

External notifications currently run safely in local JSONL mode (`/var/log/nagios4/alerts.jsonl`, `delivery: "local_log_only"`). When ready to deliver alerts to Slack or Discord:
1. Export `NAGIOS_WEBHOOK_URL` (Slack `https://hooks.slack.com/services/...` or Discord `https://discord.com/api/webhooks/...`) plus `NAGIOS_ADMIN_PASSWORD` in your WSL environment (never commit URLs to Git) and run `ansible-playbook -i inventory/hosts.ini site.yml --tags nagios`, OR edit `/etc/nagios4/webhook.env` (`chmod 0640`, `root:nagios`) on `mon1`.
2. Validate config with `sudo nagios4 -v /etc/nagios4/nagios.cfg && sudo systemctl restart nagios4`.
3. Trigger an authorized test notification and verify `alerts.jsonl` records HTTP `200`/`204` with secret token masking (`https://host/***`).

---

## 3. AWS Cost Governance Summary

- **Provided Billing Figures:** `$120.00` credits issued, `$108.38` used, `~$11.62` remaining estimate, `$9.28` December MTD cost, `$48.09` estimated December total (estimate only — updates periodically).
- **Important Billing Warning:** Promotional credits cover eligible usage only up to the remaining balance and validity window; **do not assume an absent/unverified payment method prevents future charges**.
- **AWS Budgets Setup (`$5`, `$10`, `$15`):** Must be created from the Root / Billing-admin Console under **Billing and Cost Management → Budgets → Create budget (Monthly Cost)** targeting your verified billing contact email (reminder: Budgets send email alerts only and never stop EC2 instances automatically).
- **Post-Presentation Savings (Keep running until presentation finishes):** Stop compute via `aws ec2 stop-instances --region eu-north-1 --instance-ids i-0160631a8f1ca8f4e i-0813910be27aad71e`, or destroy staging infra via `terraform workspace select staging && terraform destroy` (leaves unrelated `puppet-master` untouched).
