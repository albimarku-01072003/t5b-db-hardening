# Topic T5-B: Hardening Without Breaking — CIS-Based Hardening of Containerised Databases

Replication package for the MSc Cybersecurity *Software and Database Security* Group Research Assignment (**Topic T5-B**).

## 1. Study Overview & Research Questions
This repository contains the infrastructure-as-code, CIS compliance auditing scripts, synthetic functional test suite, 5-repetition performance benchmarking harnesses, raw empirical datasets, and GitHub Actions CI/CD workflow evaluating CIS-based hardening on **PostgreSQL 16.4** and **MySQL 8.4.3** running in a 3-node **K3s (`v1.37.3+k3s1`)** cluster over **Multipass Ubuntu 24.04.5 LTS** VMs.

* **RQ1 (Functional Compatibility):** Which CIS Benchmark recommendations can be applied to container deployments without breaking typical applications?
* **RQ2 (Performance Overhead):** What is the throughput and latency overhead of a fully hardened configuration across 5 workload repetitions?
* **RQ3 (Compliance vs. Effort):** How much CIS compliance improvement does each hardening category provide relative to implementation effort?

## 2. Pinned Software Baseline
| Component | Pinned Version | Placement / Role |
| :--- | :--- | :--- |
| Host Virtualisation | Multipass (Ubuntu 24.04.5 LTS, Kernel 6.8.0) | 3 VMs (`k3s-master`, `k3s-worker1`, `k3s-worker2`) |
| Orchestrator | K3s `v1.37.3+k3s1` (`containerd://2.3.7-k3s1`) | Control plane + 2 isolated worker nodes |
| PostgreSQL | `postgres:16.4` | Pinned to `k3s-worker1` |
| MySQL | `mysql:8.4.3` | Pinned to `k3s-worker2` |
| Functional Suite | `python:3.12-slim` (`psycopg2-binary==2.9.9`, `pymysql==1.1.1`) | Pinned to `k3s-master` |
| Workloads | `pgbench` (`postgres:16.4`, scale 10) & `sysbench` (OLTP R/W, 100k rows) | Pinned to `k3s-master` (5 runs x 20s each) |

## 3. Repository Structure
```text
.
├── infra/
│   ├── setup-cluster.ps1             # Multipass 3-VM + K3s provisioning
│   └── generate-tls-secret.ps1       # Ephemeral OpenSSL CA/TLS & K8s Secret generator
├── manifests/
│   ├── default/                      # Out-of-the-box baseline YAMLs (db-baseline)
│   └── hardened/                     # CIS-hardened YAMLs, ConfigMaps & NetworkPolicy (db-hardened)
├── audit/
│   ├── run-cis-audit.ps1             # 24-check automated CIS K8s/Docker/PostgreSQL/MySQL auditor
│   └── analyze-results.ps1           # Reproduces summary statistics from raw CSVs
├── tests/
│   ├── functional/                   # Python CRUD, DDL, rollback & TLS verification harness
│   └── performance/                  # Automated 5-repetition pgbench & sysbench runner
├── results/                          # Raw CSV and JSON measurements from all experiments
├── .github/workflows/                # Self-hosted GitHub Actions CI/CD compliance & test gate
└── Makefile                          # One-command full experiment reproduction (`make all`)
```

## 4. Reproducing All Experiments & Tables
1. **Provision the 3-node K3s cluster (first time only):**
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\infra\setup-cluster.ps1
   ```
2. **Re-run all baseline + hardened deployments, CIS audits, functional tests, and 5x benchmarks:**
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\run-phase4.ps1
   powershell -ExecutionPolicy Bypass -File .\audit\analyze-results.ps1
   ```
   *(Or run `make all` if GNU Make is installed.)*

## 5. Ethics & Defensive Scope Statement
All experiments execute strictly inside isolated local Multipass virtual machines owned by the authors. Every password (`SynthLabPass_2026!`, `SynthRootPass_2026!`, `SynthPgAdmin_2026!`) and X.509 certificate is generated synthetically for ephemeral lab testing; zero real credentials or personal data are stored or processed.
