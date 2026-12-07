# Project Technical Interview & Viva Preparation Guide

---

## 1. Two-Minute Elevator Pitch (Memorize & Deliver Smoothly)

> *"I built a complete, production-style End-to-End DevOps CI/CD platform for a containerized Node.js microservice with zero runtime npm dependencies. Every commit or pull request triggers three automated GitHub Actions workflows whose actions are all pinned to exact 40-character commit SHAs: `ci-cd.yml` runs unit tests (`9/9` passing), builds a multi-stage non-root Alpine Docker image, publishes immutable `@sha256` digests to GHCR, and blocks builds with any HIGH or CRITICAL Trivy CVEs; `infra.yml` validates Terraform, Ansible, Puppet, Kubernetes manifests (`kubeconform`), and Bash scripts (`ShellCheck v0.11` plus simulated rollback and Nagios daemon suites); and `security.yml` executes CodeQL static analysis and full-history Gitleaks secret scanning.*
>
> *In AWS Stockholm (`eu-north-1`), modular Terraform manages two encrypted Ubuntu 22.04 EC2 instances (`t3.small` for k3s and `t3.micro` for Nagios) with IMDSv2 enforced, port `6443` kept closed to the public internet, and SSH/Nagios UI locked strictly to my `/32` IP. Ansible configures baseline hardening, masterless Puppet 8 with custom Ruby environment labeling and 30-minute drift healing, single-node k3s running two `readOnlyRootFilesystem` UID-1000 replicas behind `NodePort 30080`, zero-downtime `RollingUpdate` (`47/47` HTTP `200`), and automatic `kubectl rollout undo` recovery. Nagios Core 4 monitors host and app latency over free internal VPC IPs behind Apache Digest auth and writes structured `CRITICAL`/`RECOVERY`/`HOST DOWN`/`HOST UP` alerts via `notify_webhook.sh` to `/var/log/nagios4/alerts.jsonl`. Finally, to enable automated CD without exposing SSH port `22`, I designed and tested a least-privilege AWS SSM + GitHub OIDC deployment workflow (`PR #18`), kept production gated, and established AWS billing credit protections."*

---

## 2. Core System Explanations

- **Architecture:** Clear split between **CI** (100% automated on GitHub Actions through GHCR `@sha256:fefa2826...`) and **CD** (currently operator-initiated via Ansible/SSH over `/32` SG rule; SSM + OIDC staging automation implemented in PR #18 awaiting IAM admin role setup; `deploy-production` intentionally disabled).
- **Complete Tool Roles:** Git/GitHub (branch/PR workflows), GitHub Actions (SHA-pinned CI/Security/Infra checks), Docker & GHCR (multi-stage Alpine non-root OCI images), AWS EC2 & SG (VPC compute & strict firewalling), Terraform (modular IaC, workspaces, `inventory.tpl`, gated `iam_ssm_oidc.tf`), Ansible (`common`, `puppet_agent`, `k3s`, `app`, `nagios_server`), Puppet 8 (`motd.epp`, Ruby `baseline::env_label`, 30m cron), Kubernetes k3s (`Deployment`, `Service`, `HPA`, probes), Nagios Core 4 (`check_app_health.sh`, `notify_webhook.sh`, Apache Digest), Trivy + CodeQL + Gitleaks + ShellCheck (defense-in-depth).
- **Security Controls:** Non-root container (`UID 1000`), `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, IMDSv2 enforced, SSH `PermitRootLogin no` / `PasswordAuthentication no`, port `6443` closed, `0` Trivy CRITICAL/HIGH CVEs, `0` CodeQL alerts, `0` Gitleaks secrets, `NAGIOS_ADMIN_PASSWORD` generated outside Git (`0600`), webhook tokens redacted in logs (`https://host/***`).
- **Monitoring & Alerting Setup:** Checks `PING`, `SSH`, `/healthz`, and custom latency plugin every 5m over private VPC IP (`self=true`). Supports optional Slack/Discord via `NAGIOS_WEBHOOK_URL` in `/etc/nagios4/webhook.env` (`0640 root:nagios`) and always logs JSONL locally to `/var/log/nagios4/alerts.jsonl`.
- **Two-Layer Rollback:** Ansible `block`/`rescue` and `scripts/k8s_deploy_and_verify.sh` apply atomic rendered YAML, verify `kubectl rollout status` + `/healthz` (`200`) + `/api/status` version match, and run `k3s kubectl rollout undo deployment/myapp` on any failure while `preStop: sleep 5` + `SIGTERM` `503` drain prevent active connection drops.
- **Real Challenges Fixed Live:**
  1. ShellCheck `v0.11.0` `SC2329` on `ubuntu-26.04` runners in `ci_deploy.sh` & `test_plugin.sh`.
  2. `ci_deploy.sh` missing `exit 0` after `KUBE_CONFIG_B64` (would fall through to `exit 1` after replacing `exec`).
  3. `ansible.cfg` placing `become = True` under `[defaults]` instead of `[privilege_escalation]`.
  4. Jinja single-quoted `'\\s'` double-backslashes inside `>-` scalars silently failing to patch `ClusterIP` → `NodePort` and image digests in `roles/app/tasks/main.yml` (fixed + guarded with `assert`).
  5. AWS `eu-north-1` S3 (`serial 10`) vs local `staging` (`serial 18`) Terraform state mismatch + stale SG IP (`Plan: 0 add, 1 change, 0 destroy`).
  6. Ansible `--check` hanging 300s on `k3s` readiness poll (`when: not ansible_check_mode`), plus Nagios flap suppression (`24.2%`) during rapid recovery testing.

---

## 3. 40 Project-Specific Technical Interview Q&As

1. **Q: How is CI separated from CD in `.github/workflows/ci-cd.yml`?**  
   *A:* `test` runs on PRs and pushes; `build` runs only on branch/tag pushes (`github.event_name != 'pull_request'`) to scan and push images to GHCR; `deploy-staging` and `deploy-production` remain skipped unless explicit CD feature variables (`ENABLE_SSM_DEPLOY`, `ENABLE_SSH_DEPLOY`, `ENABLE_K8S_DEPLOY`) are enabled.

2. **Q: Why does `ci-cd.yml` deploy by `@sha256` digest AND set `APP_VERSION` separately?**  
   *A:* Immutable digests prevent tag mutation races and guarantee k3s pulls the exact scanned image, while passing `APP_VERSION` (e.g. `sha-ff8c083`) lets `/api/status` verify the exact running commit hash.

3. **Q: Why do all GitHub Actions use 40-character commit SHAs?**  
   *A:* Version tags like `@v4` can be moved upstream cleanly; SHA pinning locks execution to an exact immutable commit verified via Dependabot.

4. **Q: How did you resolve ShellCheck `v0.11.0` failure in `scripts/ci_deploy.sh`?**  
   *A:* Ubuntu 26.04 runners flagged `SC2329` on `cleanup()`. Replacing it with inline `trap 'rm -rf "$TMP_DIR"' EXIT INT TERM` fixed the lint error cleanly, and replacing `exec bash` + adding explicit `exit 0` ensured temp kubeconfig directories delete cleanly on exit.

5. **Q: Why does `server.js` strip query strings from `req.url`?**  
   *A:* Using `(req.url || "/").split("?")[0]` ensures `/healthz?probe=1` and `/api/status?check=1` match cleanly instead of returning HTTP `404`.

6. **Q: How does `server.js` achieve graceful shutdown in Kubernetes?**  
   *A:* Handling `SIGTERM`/`SIGINT` flips `shuttingDown = true`, returning HTTP `503` on `/healthz` while existing HTTP connections drain (`terminationGracePeriodSeconds: 30` paired with `preStop: sleep 5`).

7. **Q: Why does your `Dockerfile` include `apk upgrade --no-cache`?**  
   *A:* Base `node:22-alpine` packages periodically carry OpenSSL/BusyBox HIGH CVEs; `apk upgrade --no-cache` patches all 7 reported Alpine CVEs so Trivy passes with `0` CRITICAL/HIGH vulnerabilities.

8. **Q: How did you prove live containers are non-root and read-only?**  
   *A:* `kubectl exec` against the running AWS pod showed `uid=1000(node)` and `touch /ro_probe: Read-only file system`, backed by `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, and `capabilities.drop: ["ALL"]`.

9. **Q: Why does `k8s/deployment.yaml` keep `terminationGracePeriodSeconds: 30` alongside `preStop: sleep 5`?**  
   *A:* Endpoints propagate asynchronously through `kube-proxy`/iptables; sleeping 5s on `preStop` removes the pod from Service endpoints before Node closes connections cleanly.

10. **Q: What happens during a Kubernetes `RollingUpdate` with `maxUnavailable: 0, maxSurge: 1`?**  
    *A:* Kubernetes creates 1 extra new pod first (3 total briefly), waits for its `/healthz` readiness probe, drains and terminates 1 old pod, then repeats — proven live with `47/47` HTTP `200` (`0` drops).

11. **Q: How do you test load balancing across both replicas?**  
    *A:* `scripts/verify_deployment.sh` queries `http://<APP_IP>:30080/api/status` 10 times and verifies both distinct pod hostnames (e.g., `myapp-5756bd6b56-6v68j` & `myapp-5756bd6b56-bt5d4`) respond.

12. **Q: Why keep Kubernetes API port `6443` closed in AWS Security Group `sg-0effad817eb4b9e6d`?**  
    *A:* Public `6443` exposes the cluster control plane to credential/CVE scans; k3s `kubectl` executes locally on the EC2 node via SSH (`ci_deploy.sh`) or SSM (`ssm_deploy.sh`).

13. **Q: Explain every rule inside `sg-0effad817eb4b9e6d`.**  
    *A:* TCP `22` & `80` allow only the operator `/32` (`my_ip_cidr`); TCP `30080` allows `0.0.0.0/0` (public demo app); SG self-referencing rules (`self=true`) allow internal ICMP, SSH, and `30080` between `app1` and `mon1`; outbound egress `0.0.0.0/0` allows `apt`/GHCR/SSM; `6443` is omitted/closed.

14. **Q: Why does `Nagios` check `app1` over VPC `private_ip` instead of `public_ip`?**  
    *A:* Private VPC routing avoids AWS public data-transfer fees, lowers latency, stays off the public internet, and remains stable if ephemeral public IPs rotate on reboot.

15. **Q: Why did `terraform.tfstate` exist in both S3 (`serial 10`) and WSL (`staging` `serial 18`), and how did you handle it?**  
    *A:* `versions.tf` commented out `backend "s3"`, so Nov 8 EC2 launches landed in local workspace `staging` (`serial 18`) while S3 held Nov 7 terminated IDs (`serial 10`). Preserving local `staging` and running a gated SG-only update (`0 add, 1 change, 0 destroy`) avoided replacing live VMs.

16. **Q: Why does `terraform/variables.tf` enforce a `validation` rule on `my_ip_cidr`?**  
    *A:* It blocks `0.0.0.0/0` and malformed CIDRs at plan time so SSH port `22` and Nagios port `80` can never be opened globally via Terraform.

17. **Q: What does `terraform/modules/ec2` do for storage and metadata security?**  
    *A:* Enables KMS/EBS encryption at rest (`encrypted = true` on `gp3` volumes), enforces IMDSv2 (`http_tokens = "required"`, `hop_limit = 1`) against SSRF, and uses `ignore_changes = [ami]` so upstream Ubuntu AMI updates don't destroy running servers.

18. **Q: Why did Ansible tasks initially fail with apt `Permission denied` despite `ansible.cfg` containing `become = True`?**  
    *A:* `become = True` was under `[defaults]` rather than `[privilege_escalation]`, which `ansible-core 2.21` ignores unless placed under `[privilege_escalation]`.

19. **Q: What subtle Ansible template bug occurred inside `roles/app/tasks/main.yml`?**  
    *A:* Using `'\\s'` double-backslashes inside a single-quoted Jinja `regex_replace` inside a YAML folded scalar (`>-`) searched literally for `\s`, leaving `ClusterIP` and `:latest` unchanged until fixed to single-backslash `\s` and guarded with fail-fast `assert` checks.

20. **Q: Why did `ansible-playbook site.yml --check` hang for 300s before your fix?**  
    *A:* `k3s/tasks/main.yml` polled `k3s kubectl get node` (`20 retries × 15s = 300s`) without `when: not ansible_check_mode`, while `command` tasks skip in `--check` mode leaving `stdout` empty.

21. **Q: How are Puppet `8.10.0` manifests structured on EC2 vs the lab?**  
    *A:* Production/staging EC2s run masterless `puppet apply` via Ansible (`puppet_agent` role) + a 30-min root cron (`puppet-drift-correction`), using `motd.epp` and custom Ruby `baseline::env_label`. The separate `puppet-master` EC2 belongs to Practical 5 and stays untouched.

22. **Q: What do Puppet's `--detailed-exitcodes` values (`0`, `2`, `4`, `6`) mean?**  
    *A:* `0` = already in desired state (no changes), `2` = drift detected and fixed cleanly, `4` = failure, `6` = mixed changes and failures. Ansible treats `rc not in [0, 2]` as failure.

23. **Q: How does `baseline::env_label` classify EC2 hostnames?**  
    *A:* Because EC2 defaults to `ip-*`, `roles/common` sets explicit hostnames (`app-staging-1`, `monitor-staging-1`) first; `env_label` checks regex (`prod` → `PRODUCTION`, `staging` → `STAGING`, `dev` → `DEVELOPMENT`, role fallback → `STAGING`, else `DEVELOPMENT`).

24. **Q: How is Nagios HTTP `/nagios4` web UI protected from unauthorized access?**  
    *A:* Configured via Apache HTTP Digest Auth (`mod_auth_digest`, `/etc/nagios4/htdigest.users` `0640 root:www-data`) using MD5 digest hashing in Ansible (`no_log: true`) plus CGI authentication (`use_authentication=1`), returning `401` unauthenticated.

25. **Q: Why was `NAGIOS_ADMIN_PASSWORD` NOT defaulted in `group_vars/all.yml`?**  
    *A:* Hardcoding `"ChangeMe123!"` is an insecure anti-pattern; `roles/nagios_server` asserts length `>= 8` and non-default at task step 0 before installing packages.

26. **Q: Explain soft vs hard states and flap detection in Nagios.**  
    *A:* Initial check failures enter `SOFT` retries (`max_check_attempts=4`) without paging. Reaching 4 consecutive failures becomes `HARD CRITICAL` and triggers `webhook_oncall`. If states toggle rapidly (`>= 20%` change), flap detection suppresses repeated alerts until stable.

27. **Q: How does `nagios/plugins/notify_webhook.sh` stay safe with and without an external webhook URL?**  
    *A:* It reads `/etc/nagios4/webhook.env` (`0640 root:nagios`) via a strict key-allowlist parser (never `source`ing arbitrary code), always appends structured audit JSON to `/var/log/nagios4/alerts.jsonl` (`delivery: "local_log_only"` when URL is empty), redacts webhook secret paths in logs (`https://host/***`), and never crashes Nagios checks if delivery fails.

28. **Q: Why does `localhost` `Swap Usage` show `CRITICAL` in Nagios?**  
    *A:* Cloud Ubuntu AMIs omit swap partitions (`0 MB`), so the stock Debian localhost template flags `SWAP CRITICAL`; `app1` services (`PING`, `SSH`, `App HTTP /healthz`, `App response time`) remain completely green.

29. **Q: Why use `kubeconform` alongside `kubectl apply --dry-run`?**  
    *A:* `kubeconform -strict` validates all Kubernetes object schemas (`v1.31.0`) offline in GitHub Actions CI without requiring a live Kubernetes API server or cluster credentials.

30. **Q: How does `scripts/test_cd_rollback.sh` test deployments without a live cluster?**  
    *A:* It injects a stateful Python-backed mock `kubectl` controlling real background `node server.js` HTTP processes, verifying 5 cases: healthy deploy, `CrashLoopBackOff` rollback, `/healthz` smoke-fail rollback, mock `aws ssm` OIDC dispatch/failure propagation, and `KUBE_CONFIG_B64` `exit 0` + temp dir cleanup.

31. **Q: Why is `terraform/.trivyignore` acceptable here without violating security?**  
    *A:* It ignores only `AVD-AWS-0104` (outbound `0.0.0.0/0` egress required for `apt`, GitHub, GHCR, and AWS SSM API access) with explicit justification; zero inbound rules or high/critical CVEs are suppressed.

32. **Q: Why run CodeQL and Gitleaks in a dedicated workflow (`security.yml`)?**  
    *A:* Separates security auditing from build speed, runs Gitleaks across full Git history (`fetch-depth: 0` catches deleted commits), and keeps JavaScript SAST active on every PR cleanly.

33. **Q: How does `tests/server.test.js` verify `/api/status` and `/dashboard` security?**  
    *A:* Asserts secret keys (`process.env`, AWS credentials, private keys, tokens) are never exposed in `/api/status`, verifies `CSP: default-src 'self'`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store` on `/dashboard`, confirms `POST /` returns `405`, and verifies `SIGTERM` drain (`503`).

34. **Q: Compare AWS SSM + OIDC vs VPC Self-Hosted Runner vs SSH Deploy for GitHub-to-AWS CD.**  
    *A:* SSM + OIDC needs zero inbound `22`/`6443`, zero stored SSH keys, and works safely on public repos at `$0` extra AWS cost. Self-hosted runners risk untrusted PR/fork exposure on public repos and squeeze `mon1` (`914 MB` RAM). Hosted-runner SSH requires dynamic Azure IPs unless routed through VPN/Bastion.

35. **Q: How does `terraform/iam_ssm_oidc.tf` enforce least privilege when enabled?**  
    *A:* Trusts ONLY `token.actions.githubusercontent.com` where `aud == sts.amazonaws.com` and `sub == repo:Venkatas987/int333-devops:environment:staging` (blocking PRs/forks), grants `ssm:SendCommand` ONLY on `AWS-RunShellScript` and `module.app.arn`, and attaches `AmazonSSMManagedInstanceCore` ONLY to the staging app EC2.

36. **Q: Why wasn't `ssm_oidc_cd` applied live to AWS automatically?**  
    *A:* Read-only audit showed `app1` has `"IamProfile": null` and IAM `user/Kavish` lacks `iam:List*`, `iam:Create*`, `ec2:AssociateIamInstanceProfile`, and `ssm:DescribeInstanceInformation` — plus rule 6 strictly forbids creating IAM resources or applying Terraform without explicit approval.

37. **Q: What bug existed in `scripts/ci_deploy.sh` when using `KUBE_CONFIG_B64`?**  
    *A:* Removing `exec` so `trap` could clean `$TMP_DIR` left control flow falling through past the `KUBE_CONFIG_B64` `if` block into `exit 1` unless `exit 0` was placed cleanly after `k8s_deploy_and_verify.sh`.

38. **Q: Why must Windows users run Terraform/Ansible inside WSL (`~/int333_check`) rather than `/mnt/d`?**  
    *A:* Windows NTFS/DrvFs mounts don't enforce POSIX `chmod 600` on SSH keys cleanly (Ansible/SSH rejects `0777` keys), and CRLF line endings break Bash scripts in Linux/CI.

39. **Q: Why won't an account without a payment method or with remaining AWS credits avoid all billing risks?**  
    *A:* AWS promotional credits (`~$11.62` remaining out of `$120`) cover only eligible services before expiration; ongoing `t3.small` + `t3.micro` + EBS charges (`~$48.09/mo` est.) continue accruing once credits exhaust, which is why `$5`, `$10`, `$15` Budgets and post-demo EC2 stop/teardown are mandatory.

40. **Q: How can you verify your live EC2 app is running the exact GitHub `main` build right now?**  
    *A:* Check `curl http://<APP_IP>:30080/api/status` (`version: "sha-ff8c083"`) and compare `k3s kubectl get deploy myapp -n staging -o jsonpath='{.spec.template.spec.containers[0].image}'` (`@sha256:fefa2826...`) against the digest pushed by `CI / CD` Run `47851986830` on `main@ff8c083`.
