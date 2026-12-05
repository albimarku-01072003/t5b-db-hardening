$ErrorActionPreference = "Stop"

if (-not (Test-Path "results/cis_audit_db-baseline.csv")) {
    Write-Host "=== Step 1/6: Ensure db-baseline is running and run CIS Audit ===" -ForegroundColor Cyan
    kubectl apply -f manifests/default/ | Out-Null
    kubectl -n db-baseline scale deploy postgres mysql --replicas=1 | Out-Null
    kubectl -n db-baseline rollout status deployment/postgres --timeout=180s
    kubectl -n db-baseline rollout status deployment/mysql --timeout=180s
    powershell -ExecutionPolicy Bypass -File .\audit\run-cis-audit.ps1 -Namespace db-baseline
} else {
    Write-Host "=== Step 1/6: Baseline CIS Audit already saved (results/cis_audit_db-baseline.csv) ===" -ForegroundColor Green
}

Write-Host "=== Step 2/6: Scale down db-baseline so worker VMs have identical free CPU/RAM ===" -ForegroundColor Cyan
kubectl -n db-baseline scale deploy postgres mysql --replicas=0

Write-Host "=== Step 3/6: Provision TLS Secrets & Deploy CIS-Hardened PostgreSQL and MySQL ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\infra\generate-tls-secret.ps1
kubectl -n db-hardened delete deploy postgres mysql --ignore-not-found | Out-Null
kubectl apply -f manifests/hardened/
kubectl -n db-hardened rollout status deployment/postgres --timeout=180s
kubectl -n db-hardened rollout status deployment/mysql --timeout=180s

Write-Host "=== Step 4/6: Run CIS Compliance Audit on db-hardened ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\audit\run-cis-audit.ps1 -Namespace db-hardened -PgAdminUser pgadmin -PgAdminPass "SynthPgAdmin_2026!" -AppUser benchuser

Write-Host "=== Step 5/6: Run RQ1 Functional Tests (Plaintext Rejected vs TLS Accepted) ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\tests\functional\run-functional-tests.ps1 -Namespace db-hardened -Suffix "_legacy_plaintext"
powershell -ExecutionPolicy Bypass -File .\tests\functional\run-functional-tests.ps1 -Namespace db-hardened -RequireTls -Suffix "_tls"

Write-Host "=== Step 6/6: Run RQ2 5x Performance Benchmarks on db-hardened ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\tests\performance\run-benchmarks.ps1 -Namespace db-hardened -Runs 5 -DurationSec 20 -RequireTls

Write-Host "=== ALL PHASE 4 EXPERIMENTS COMPLETED SUCCESSFULLY ===" -ForegroundColor Green
