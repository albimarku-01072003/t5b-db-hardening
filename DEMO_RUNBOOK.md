# Topic T5-B: 10-Minute Live Demonstration & Final Defence Runbook

This runbook provides the exact, tested command sequence for demonstrating our 4-VM Multipass + K3s architecture, 24-check CIS compliance improvement, functional compatibility (including `verify-full` TLS and negative security tests), statistical performance benchmarks, and UFW-sandboxed GitHub Actions CI/CD pipeline within 10 minutes.

## Pre-Demo Checklist (Run 2 Minutes Before Presentation)
If the laptop was rebooted or switched to a new Wi-Fi/hotspot network, run the dynamic IP and UFW sync script first:
```powershell
Set-Location "C:\Users\bosko\Desktop\t5b-db-hardening"
powershell -ExecutionPolicy Bypass -File .\infra\sync-network-for-demo.ps1
```
Confirm all 4 VMs (`k3s-master`, `k3s-worker1`, `k3s-worker2`, `ci-runner`) are `Running` and both `db-baseline` and `db-hardened` pods are `1/1 Running`.

---

## Minute-by-Minute Live Demo Script

### [Minutes 0:00 – 2:00] Isolated 4-VM Architecture & Hardened Kubernetes Controls
Show that each DBMS runs on a dedicated worker VM, client harnesses run on `k3s-master`, and `ci-runner` is isolated from the host:
```powershell
multipass list
kubectl get nodes -o wide
kubectl -n db-baseline get pods -o wide
kubectl -n db-hardened get pods,svc,networkpolicy -o wide
```
*Talking point:* Highlight `runAsNonRoot: true` (`UID 999`), `readOnlyRootFilesystem: true`, `seccompProfile: RuntimeDefault`, `capabilities.drop: ["ALL"]`, `SecretKeyRef` (zero plaintext passwords), and `restrict-db-ingress` `NetworkPolicy`.

### [Minutes 2:00 – 4:00] Live 24-Check CIS Compliance Audit (4.2% Default vs. 100.0% Hardened)
Run the automated CIS auditor back-to-back against both namespaces (emitting both table output and JSON/CSV artifacts):
```powershell
powershell -ExecutionPolicy Bypass -File .\audit\run-cis-audit.ps1 -Namespace db-baseline
powershell -ExecutionPolicy Bypass -File .\audit\run-cis-audit.ps1 -Namespace db-hardened
```
*Talking point:* Show PostgreSQL jumping from `0/12 (0.0%)` to `12/12 (100.0%)` and MySQL jumping from `1/12 (8.3%)` to `12/12 (100.0%)`, eliminating all 15 baseline High-Severity deviations.

### [Minutes 4:00 – 6:30] RQ1 Functional Compatibility, `verify-full` TLS & Negative Security Tests
Demonstrate that unencrypted legacy clients are blocked at the wire boundary, while TLS clients (`sslmode=verify-full` validating server hostname against `T5B-Lab-CA`) pass all CRUD/DDL checks and runtime least-privilege boundaries hold:
```powershell
# 1. Legacy plaintext client -> Deterministically blocked (pg_hba.conf reject / MySQL Error 3159)
powershell -ExecutionPolicy Bypass -File .\tests\functional\run-functional-tests.ps1 -Namespace db-hardened -Suffix "_demo_plain"

# 2. Verified TLS client (verify-full) + negative privilege checks -> 100% PASS
powershell -ExecutionPolicy Bypass -File .\tests\functional\run-functional-tests.ps1 -Namespace db-hardened -RequireTls -VerifyFull -Suffix "_demo_tls"
```

### [Minutes 6:30 – 8:30] RQ2 & RQ3 Statistical Results & Ablation Summary
Display the reproducible summary statistics computed directly from the committed 5-repetition CSV datasets (`results/perf_db-baseline.csv` and `results/perf_db-hardened.csv`):
```powershell
powershell -ExecutionPolicy Bypass -File .\audit\analyze-results.ps1
Get-Content .\results\SHA256SUMS.txt
```
*Talking point:* Explain why MySQL shows practical equivalence within $\pm 5\%$ ($-1.98\%$, $p_{\text{TOST}} = 0.0102$) while PostgreSQL isolates its overhead in initial TLS + `log_connections` session setup ($+48.08\%$, Holm $p < 0.0001$), motivating connection pooling (`PgBouncer`).

### [Minutes 8:30 – 10:00] Sandboxed CI/CD Runner & Automated Compliance Gate
Show the UFW firewall rules inside `ci-runner` (`10.97.0.246`) blocking RFC1918 host/LAN access, and trigger/inspect the green GitHub Actions run:
```powershell
multipass exec ci-runner -- sudo ufw status numbered
```
Open GitHub $\rightarrow$ **Actions** $\rightarrow$ **T5-B CIS Database Hardening and Verification Pipeline** to show the SHA-pinned, least-privilege `ServiceAccount` workflow passing all gates.
