$ErrorActionPreference = "Stop"

Write-Host "=== 1/2: Re-running CIS Audit on db-hardened with fixed NULL check ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\audit\run-cis-audit.ps1 -Namespace db-hardened -PgAdminUser pgadmin -PgAdminPass "SynthPgAdmin_2026!" -AppUser benchuser

Write-Host "=== 2/2: Computing Final Summary Statistics Table ===" -ForegroundColor Cyan
powershell -ExecutionPolicy Bypass -File .\audit\analyze-results.ps1
