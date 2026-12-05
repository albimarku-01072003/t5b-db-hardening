# Topic T5-B: Hardening Without Breaking — CIS-Based Hardening of Containerised Databases

Replication package for the MSc Cybersecurity *Software and Database Security* Group Research Assignment (**Topic T5-B**).

## 1. Study Overview & Research Questions
This repository contains the infrastructure-as-code, CIS compliance auditing scripts, synthetic functional test suite, 5-repetition performance benchmarking harnesses, raw empirical datasets, and sandboxed GitHub Actions CI/CD workflow evaluating CIS-based hardening on **PostgreSQL 16.4** and **MySQL 8.4.3** running across a 4-VM **Multipass Ubuntu 24.04 LTS** environment (a 3-node **K3s `v1.37.3+k3s1`** cluster plus a dedicated, firewall-isolated `ci-runner` VM).

* **RQ1 (Functional Compatibility):** Which CIS Benchmark recommendations can be applied to container deployments without breaking typical applications?
* **RQ2 (Performance Overhead):** What is the throughput and latency overhead of a fully hardened configuration across 5 workload repetitions?
* **RQ3 (Compliance vs. Effort):** How much CIS compliance improvement does each hardening category provide relative to implementation effort?

## 2. Pinned 4-VM Lab Architecture
| VM / Component | Pinned Version / IP | Isolation & Experimental Role |
| :--- | :--- | :--- |
| `ci-runner` | Ubuntu 24.04 LTS (`10.97.0.246`, 2 vCPU, 2 GB) | Dedicated GitHub Actions Runner (`k3s-ci-runner`), unprivileged `ghrunner` (`NoNewPrivileges=true`), zero host mounts, UFW blocking host & VM SSH |
| `k3s-master` | K3s `v1.37.3+k3s1` (`10.97.0.82`, 2 vCPU, 2 GB) | Control plane + isolated test pods (`func-test-runner`, `pgbench`, `sysbench`) |
| `k3s-worker1` | `postgres:16.4` (`10.97.0.161`, 2 vCPU, 3 GB) | Dedicated PostgreSQL worker node |
| `k3s-worker2` | `mysql:8.4.3` (`10.97.0.162`, 2 vCPU, 3 GB) | Dedicated MySQL worker node |

## 3. Reproducing All Experiments & Sandboxed CI Runner
1. **Provision the 3-node K3s cluster:**
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\infra\setup-cluster.ps1
   ```
2. **Provision the isolated CI runner VM (zero host access):**
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\infra\setup-isolated-runner.ps1 -RunnerToken "<GITHUB_LINUX_RUNNER_TOKEN>"
   ```
3. **Re-run all deployments, 24 CIS checks, functional tests, and 5x benchmarks:**
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\run-phase4.ps1
   powershell -ExecutionPolicy Bypass -File .\audit\analyze-results.ps1
   ```

## 4. Ethics & Defensive Scope Statement
All experiments execute strictly inside isolated local Multipass virtual machines with zero host filesystem mounts and UFW egress filtering blocking access to the host computer. All database credentials (`SynthLabPass_2026!`, `SynthRootPass_2026!`, `SynthPgAdmin_2026!`) and X.509 certificates are synthetic lab artifacts.
