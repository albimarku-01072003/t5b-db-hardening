$ErrorActionPreference = "Stop"

Write-Host "=== 1/4: Deploy Fixed CIS-Hardened MySQL 8.4.3 ===" -ForegroundColor Cyan
kubectl apply -f manifests/hardened/mysql-hardened.yaml
kubectl -n db-hardened rollout status deployment/mysql --timeout=180s

Write-Host "=== 2/4: Re-run CIS Compliance Audit on db-hardened (PostgreSQL + MySQL) ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\audit\run-cis-audit.ps1 -Namespace db-hardened -PgAdminUser pgadmin -PgAdminPass "SynthPgAdmin_2026!" -AppUser benchuser

Write-Host "=== 3/4: Re-run RQ1 Functional Tests (Plaintext Rejected vs TLS Accepted) ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\tests\functional\run-functional-tests.ps1 -Namespace db-hardened -Suffix "_legacy_plaintext"
powershell -ExecutionPolicy Bypass -File .\tests\functional\run-functional-tests.ps1 -Namespace db-hardened -RequireTls -Suffix "_tls"

Write-Host "=== 4/4: Run 5x MySQL Hardened Benchmarks (Preserving PostgreSQL Hardened Results) ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\tests\performance\run-benchmarks.ps1 -Namespace db-hardened -Runs 5 -DurationSec 20 -RequireTls -OnlyDbms MySQL

Write-Host "=== ALL HARDENED DATABASES & BENCHMARKS COMPLETE ===" -ForegroundColor Green
