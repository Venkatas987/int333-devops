# AWS Deployment & Operations Runbook

This runbook describes the staged deployment process for the INT333 DevOps platform on AWS EC2, the manual verification checklist, cleanup procedures, and a comprehensive troubleshooting guide for common operational failure modes.

---

## 1. Staged AWS Deployment Procedure

Deploying the full infrastructure in discrete, tagged stages provides clear isolation of failures and avoids monolithic, hard-to-debug runs.

### Prerequisites
- AWS CLI credentials configured or passed via environment variables (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_DEFAULT_REGION`). Note: `terraform/variables.tf` defaults `region` to `"ap-south-1"`, while the live staging environment operates in `"eu-north-1"` configured via git-ignored `terraform/terraform.tfvars` (`staging` workspace).
- SSH keypair generated at `~/.ssh/id_rsa` and `~/.ssh/id_rsa.pub`.
- `terraform.tfvars` configured with your public IP CIDR:
  ```hcl
  my_ip_cidr = "203.0.113.4/32"
  ```

---

### Step 1: Provision Cloud Infrastructure (Terraform)
Run Terraform with Ansible provisioning disabled (`run_ansible=false`) to isolate EC2 instance, VPC security group, and dynamic inventory generation:

```bash
cd terraform
terraform init
terraform plan -out=tfplan -var run_ansible=false
terraform apply tfplan
cd ..
```
*Artifacts produced:* `ansible/inventory/hosts.ini` generated automatically from `inventory.tpl`.

---

### Step 2: Verify SSH Connectivity
Poll the provisioned instances until sshd is ready and accept host fingerprints:

```bash
ansible -i ansible/inventory/hosts.ini all -m ping -u ubuntu --private-key ~/.ssh/id_rsa
```
*Expected Result:* `SUCCESS => {"changed": false, "ping": "pong"}` for both `app1` and `monitor1`.

---

### Step 3: Configure Base System (`--tags common`)
Apply SSH hardening, hostname assignment (`app-<env>-1`, `monitor-<env>-1`), package repository updates, and chrony time synchronization:

```bash
ansible-playbook -i ansible/inventory/hosts.ini ansible/site.yml --tags common
```
*Verification:* Check `/etc/ssh/sshd_config` for `PermitRootLogin no` and `PasswordAuthentication no`.

---

### Step 4: Apply Puppet Baseline (`--tags puppet`)
Install Puppet 8 agent, synchronize manifests and custom ruby functions, apply local catalog, and establish the 30-minute drift correction cron:

```bash
ansible-playbook -i ansible/inventory/hosts.ini ansible/site.yml --tags puppet
```
*Verification:* Inspect `/etc/motd` for the dynamically generated banner displaying the classification label (`PRODUCTION`, `STAGING`, or `DEVELOPMENT`).

---

### Step 5: Install & Configure Monitoring (`--tags monitor`)
Install Nagios Core 4, Apache 2, monitoring plugins, custom `check_app_health` plugin, and `notify_webhook` notifier, render `app.cfg`, `nagios4-cgi.conf`, and `/etc/nagios4/webhook.env`, configure HTTP digest authentication, and run pre-restart syntax validation:

```bash
export NAGIOS_ADMIN_PASSWORD="<your-strong-password>"
# Optional: Slack/Discord/HTTPS webhook for CRITICAL/RECOVERY alerts (never commit URLs)
export NAGIOS_WEBHOOK_URL="https://hooks.slack.com/services/..."
ansible-playbook -i ansible/inventory/hosts.ini ansible/site.yml --tags monitor
```
*Verification:* Confirm Nagios daemon is active with `sudo systemctl status nagios4`, validate config with `sudo nagios4 -v /etc/nagios4/nagios.cfg`, and check `/var/log/nagios4/alerts.jsonl` is initialized with `nagios:nagios` `0640` permissions.

---

### Step 6: Deploy Kubernetes & Application (`--tags k3s,app`)
Install single-node k3s, create application namespace, deploy Kubernetes manifests, patch Service to NodePort 30080, set `APP_VERSION`, verify `/healthz` and `/api/status` version, and wait for deployment rollout:

```bash
ansible-playbook -i ansible/inventory/hosts.ini ansible/site.yml \
  --tags k3s,app \
  -e app_image=ghcr.io/<owner>/int333-devops:latest \
  -e app_version=latest
```
*Rollback Guarantee:* If the container fails readiness probes within 180 seconds or fails live `/healthz` / `/api/status` version checks, Ansible's `rescue` block automatically triggers `k3s kubectl rollout undo deployment/myapp -n <ns>` and waits for the previous ReplicaSet to stabilize. Automated GitHub Actions CD (`ci-cd.yml` via `scripts/ci_deploy.sh`) enforces the same health/version verification and rollback flow over SSH (`APP_HOST` + `SSH_PRIVATE_KEY`, keeping port `6443` closed) or `KUBE_CONFIG_B64`.

---

## 2. Post-Deployment Verification Checklist

Verify all services end-to-end before declaring the environment healthy:

1. **Application Health via NodePort (Port 30080):**
   ```bash
   APP_IP=$(ansible-inventory -i ansible/inventory/hosts.ini --host app1 | jq -r .ansible_host)
   curl -i http://${APP_IP}:30080/healthz
   ```
   *Expected Output:* `HTTP/1.1 200 OK`, JSON body: `{"status":"ok"}`.

2. **Nagios Web Dashboard:**
   - URL: `http://<monitor-server-public-ip>/nagios4`
   - Authentication: Username `nagiosadmin`, password from `nagios_admin_password`.
   - Real-Time Webhook & Audit Trail: Inspect `/var/log/nagios4/alerts.jsonl` on `monitor` and trigger a test CRITICAL/RECOVERY cycle if verifying `NAGIOS_WEBHOOK_URL` delivery.
   - Verify Service States:
     - `PING`: OK (latency < 100ms)
     - `SSH`: OK (OpenSSH responding)
     - `App HTTP /healthz`: OK (HTTP 200 returned)
     - `App response time`: OK (< 0.5s response latency)

3. **Puppet Configuration Drift Correction:**
   ```bash
   ssh -i ~/.ssh/id_rsa ubuntu@${APP_IP} "sudo rm -f /etc/motd"
   ssh -i ~/.ssh/id_rsa ubuntu@${APP_IP} "sudo /opt/puppetlabs/bin/puppet apply --modulepath=/opt/puppet-demo/modules /opt/puppet-demo/manifests/site.pp"
   ssh -i ~/.ssh/id_rsa ubuntu@${APP_IP} "cat /etc/motd"
   ```
   *Expected Output:* Exit code 2 on drift correction; `/etc/motd` restored.

---

## 3. Teardown Procedure

To avoid unnecessary AWS cloud charges, always destroy the infrastructure when finished:

```bash
cd terraform
terraform destroy -auto-approve
cd ..
rm -f ansible/inventory/hosts.ini
```

---

## 4. Comprehensive Troubleshooting Guide

| Symptom | Probable Cause | Diagnostic Command | Remediation / Fix |
|---------|----------------|-------------------|-------------------|
| **SSH timeout / connection refused** | Security group port 22 not open to caller IP; EC2 instance still booting; wrong SSH key path. | `curl -s https://checkip.amazonaws.com`<br>`aws ec2 describe-security-groups` | Update `my_ip_cidr` in `terraform.tfvars` with current public IP. Wait 60s for instance cloud-init to complete. Verify `-i ~/.ssh/id_rsa`. |
| **apt lock (`Could not get lock /var/lib/apt/lists/lock`)** | Ubuntu `unattended-upgrades` running in background immediately after initial boot. | `ssh ubuntu@<ip> "ps aux \| grep -E 'apt\|dpkg'"` | The Ansible `common` role sets `cache_valid_time: 3600` and retries. Alternatively, wait 90 seconds for automatic package upgrade to finish: `systemctl status unattended-upgrades`. |
| **k3s node NotReady** | Kubelet initializing; node out of memory; system swap enabled; insufficient disk. | `ssh ubuntu@<app_ip> "k3s kubectl get nodes"`<br>`journalctl -u k3s -n 50` | Verify memory with `free -m`. Ensure `t3.small` (2GB RAM) is used for `app`. Disable swap if active: `sudo swapoff -a`. Check `/var/log/syslog`. |
| **`ImagePullBackOff` / `ErrImagePull`** | GHCR image is private and no `imagePullSecrets` or Docker credentials configured in k8s. | `k3s kubectl describe pod -l app=myapp -n staging` | Change GHCR package visibility to **Public** in GitHub Package settings, OR create docker-registry secret: `k3s kubectl create secret docker-registry ghcr-pull --docker-server=ghcr.io --docker-username=<user> --docker-password=<token> -n staging` and keep `imagePullSecrets` (`ghcr-pull`) in `deployment.yaml`. |
| **Nagios 401 Unauthorized / Blank UI** | Digest auth file missing or credentials mismatch; Apache `auth_digest` module disabled; cgi not enabled. | `curl -I http://<ip>/nagios4/`<br>`apache2ctl -M \| grep -E 'cgi\|digest'` | Run `a2enmod auth_digest cgi authz_groupfile && systemctl restart apache2`. Verify `/etc/nagios4/htdigest.users` format: `<user>:Nagios4:<md5sum>`. |
| **Nagios Host / Service DOWN (PING fails)** | AWS security group missing internal VPC traffic rule (`self = true`); ICMP blocked. | `ssh ubuntu@<monitor_ip> "ping -c 3 <app_private_ip>"` | Verify `terraform/main.tf` has SG ingress rule with `protocol = "icmp"`, `from_port = -1`, `to_port = -1`, `self = true`. Do not use public IP for VPC monitoring. |
| **Puppet exit codes confusion (exit 2 treated as failure)** | Puppet apply returns detailed exit codes (`--detailed-exitcodes`): `0` = no changes, `2` = changes applied successfully, `4` = failures, `6` = changes + failures. | `/opt/puppetlabs/bin/puppet apply --detailed-exitcodes ...; echo $?` | Configure CI/Ansible scripts to accept both `0` and `2` as success (`failed_when: result.rc not in [0, 2]`). |
| **Terraform: "no file exists at ~/.ssh/id_rsa.pub"** | Local SSH public key has not been generated before running Terraform. | `ls -la ~/.ssh/id_rsa.pub` | Generate standard RSA keypair: `ssh-keygen -t rsa -b 4096 -f ~/.ssh/id_rsa -N ""`. |
| **AWS vCPU / Instance Quota Error (`VcpuLimitExceeded`)** | AWS account default limit on running On-Demand `t3.small` / `t3.micro` instances in region. | `aws service-quotas get-service-quota ...` | Request quota increase in AWS Service Quotas console, or switch `aws_region` to an alternate supported region (e.g. `ap-south-1`, `eu-west-1`). |
| **IP Address Changed on EC2 instance** | EC2 instance was stopped and restarted, allocating a new public IPv4. | `aws ec2 describe-instances --query 'Reservations[*].Instances[*].[InstanceId,PublicIpAddress,PrivateIpAddress]'` | Re-run `terraform refresh` to update state and regenerate `ansible/inventory/hosts.ini`. Note: Private VPC IPs do NOT change across reboots; internal Nagios checks remain unaffected. |

---

## 5. Secure Automated CD Evaluation & AWS Cost Protection

### Automated GitHub-to-AWS CD Comparison (Without Exposing SSH `0.0.0.0/0` or Port `6443`)

| Option | Security Posture | Additional AWS Cost | Complexity | Reliability | Verdict |
|---|---|---|---|---|---|
| **1. AWS SSM Run Command + GitHub OIDC** | **Highest** — zero inbound port `22` or `6443`; short-lived OIDC IAM tokens; no SSH private keys stored in GitHub | **$0** (SSM Standard Tier free) | Low–Medium (attach `AmazonSSMManagedInstanceCore` instance profile + OIDC IAM trust role) | High (no runner IP drift; full CloudTrail/SSM command audit) | **Recommended** for this public repo (pending approval to modify IAM) |
| **2. Self-Hosted Runner in VPC** (`mon1` `t3.micro` → `app1` private IP) | Medium — zero public `22`/`6443`, relies on SG `self=true`; requires strict environment isolation on public repos | **$0** on existing `mon1` | Low (register runner strictly scoped to protected `staging` env) | Medium (`mon1` `t3.micro` has ~914 MB RAM alongside Nagios/Apache/Puppet — keep builds on `ubuntu-latest`) | Viable fallback if runner restricted strictly to post-merge deploy job |
| **3. Existing SSH CD (`scripts/ci_deploy.sh`)** | High when host/IP restricted (`SSH_KNOWN_HOSTS` strict check, `6443` closed); unsuitable for dynamic GitHub-hosted runner IPs without `0.0.0.0/0` or VPN/bastion | **$0** | Already implemented & tested | Low with dynamic hosted-runner IPs unless tunneled | Keep `ENABLE_SSH_DEPLOY` disabled until Bastion/VPN or Option 1 is adopted |

### Webhook Status & Slack/Discord Configuration (`NAGIOS_WEBHOOK_URL`)

- External Slack/Discord webhooks remain intentionally **disabled** (`NAGIOS_WEBHOOK_URL=` empty in `/etc/nagios4/webhook.env`, `0640 root:nagios`).
- `notify_webhook` writes structured audit events cleanly to `/var/log/nagios4/alerts.jsonl` (`delivery: "local_log_only"`). Webhook delivery failures never stop Nagios monitoring checks.
- **How to Enable Slack or Discord Webhooks Later (Without Committing Secrets to Git):**
  1. Generate an Incoming Webhook URL in Slack (`https://hooks.slack.com/services/...`) or Discord (`https://discord.com/api/webhooks/...`). Note that `nagios/plugins/notify_webhook.sh` auto-detects Discord URLs and formats `{"content": ...}` JSON payloads safely while redacting webhook tokens in logs.
  2. Export the secret cleanly at runtime before running Ansible (or store via Ansible Vault):
     ```bash
     export NAGIOS_ADMIN_PASSWORD="<strong-unique-password>"
     export NAGIOS_WEBHOOK_URL="<your-slack-or-discord-webhook-url>"
     cd ~/int333_check/ansible
     ansible-playbook -i inventory/hosts.ini site.yml --tags nagios
     ```
  3. Or update `/etc/nagios4/webhook.env` directly on `mon1` (`0640 root:nagios`), keep line `NAGIOS_WEBHOOK_URL=<url>`, and run:
     ```bash
     sudo nagios4 -v /etc/nagios4/nagios.cfg && sudo systemctl restart nagios4
     ```
  4. Send one authorized test notification and verify `http_status: 200` (Slack) or `204` (Discord) with URL masking in `/var/log/nagios4/alerts.jsonl`.

### AWS Cost Protection, Manual Budget Setup (`$5`, `$10`, `$15`) & Savings

- **Billing & Credit Risk Note:** Promotional credits only cover eligible usage up to their remaining balance and expiration date (`$120.00` issued, `$108.38` used, `~$11.62` remaining estimate, `$9.28` Dec MTD, `$48.09` est. Dec total). Never assume an absent/unverified payment method stops charges or future bills.
- **Configured `eu-north-1` Workloads:** `devops-proj-staging-app` (`t3.small`, `20 GiB gp3`) + `devops-proj-staging-monitor` (`t3.micro`, `20 GiB gp3`); `puppet-master` (`t3.micro`, `8 GiB gp3`) is unrelated pre-existing infrastructure (`do not modify`).
- **Missing IAM Permissions Observed on `user/Kavish`:** `budgets:ViewBudget`, `budgets:ModifyBudget`, `ce:GetCostAndUsage`, `account:GetAlternateContact`, `account:GetContactInformation`.
- **Step-by-Step AWS Console Budget Creation (`$5`, `$10`, `$15` Monthly Thresholds):**
  1. Sign in as the **AWS Account Root user** (or IAM user granted Billing access + `budgets:ViewBudget`/`budgets:ModifyBudget`). Ensure **IAM user/role access to Billing** is enabled under *Account Settings* if delegating.
  2. Navigate to **AWS Billing and Cost Management → Cost Management → Budgets** (`us-east-1` global billing console) and verify existing budgets to avoid duplicates.
  3. Click **Create budget → Customize (advanced) → Cost budget → Next**:
     - Repeat cleanly for **3 monthly recurring budgets**:
       - `int333-monthly-5usd`: Period `Monthly`, Budgeting method `Fixed`, Budgeted amount **`$5.00`**, Alert thresholds **`80%` Actual** and **`100%` Actual / `100%` Forecasted** → email recipient: your verified billing contact email.
       - `int333-monthly-10usd`: Budgeted amount **`$10.00`**, Alert threshold **`100%` Actual** & **`100%` Forecasted** → verified billing contact email.
       - `int333-monthly-15usd`: Budgeted amount **`$15.00`**, Alert threshold **`100%` Actual** & **`100%` Forecasted** → verified billing contact email.
  4. **Important:** AWS Budgets send notifications only — they **never automatically stop EC2 instances**.
- **After Presentation Cost-Saving Commands (DO NOT run before demo):**
  - **Pause compute (~80% savings, keeps EBS & private IPs intact; public IPs will rotate on restart):**
    ```bash
    aws ec2 stop-instances --region eu-north-1 --instance-ids i-0160631a8f1ca8f4e i-0813910be27aad71e
    ```
  - **Full project teardown (`$0` ongoing project EC2/EBS charges; leaves unrelated `puppet-master` untouched):**
    ```bash
    cd ~/int333_check/terraform && terraform workspace select staging && terraform destroy
    ```
