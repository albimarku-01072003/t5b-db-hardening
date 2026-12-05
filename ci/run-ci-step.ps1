param(
    [Parameter(Mandatory=$true)]
    [ValidateSet("VerifyCluster", "DeployAndAudit", "EnforceCisGate", "FunctionalGate", "OptionalBenchmarks", "SummaryTable")]
    [string]$Step
)

$ErrorActionPreference = "Continue"

# Ensure kubectl and multipass are on PATH and KUBECONFIG is set for the runner process
$candidatePaths = @(
    "$env:LOCALAPPDATA\Microsoft\WinGet\Links",
    "$env:USERPROFILE\AppData\Local\Microsoft\WinGet\Links",
    "C:\Users\bosko\AppData\Local\Microsoft\WinGet\Links",
    "C:\Program Files\Multipass\bin",
    "C:\Program Files\Docker\Docker\resources\bin"
)
foreach ($p in $candidatePaths) {
    if (Test-Path $p) { $env:PATH = "$p;$env:PATH" }
}
if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
    $found = Get-ChildItem -Path "$env:USERPROFILE\AppData\Local\Microsoft\WinGet\Packages" -Filter "kubectl.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $found) { $env:PATH = "$($found.DirectoryName);$env:PATH" }
}

foreach ($kc in @("$env:USERPROFILE\.kube\config", "C:\Users\bosko\.kube\config")) {
    if (Test-Path $kc) {
        $env:KUBECONFIG = $kc
        break
    }
}

switch ($Step) {
    "VerifyCluster" {
        Write-Host "Checking K3s cluster nodes using KUBECONFIG=$env:KUBECONFIG ..." -ForegroundColor Cyan
        kubectl get nodes -o wide
        if ($LASTEXITCODE -ne 0) {
            Write-Error "kubectl failed to connect to the K3s cluster."
            exit 1
        }
        exit 0
    }

    "DeployAndAudit" {
        New-Item -ItemType Directory -Force -Path "results" | Out-Null
        kubectl -n db-baseline scale deploy postgres mysql --replicas=0 --ignore-not-found | Out-Null

        kubectl -n db-hardened get secret db-tls-certs db-credentials >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Generating ephemeral TLS and credential Secrets in db-hardened..." -ForegroundColor Yellow
            powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ".\infra\generate-tls-secret.ps1"
            if ($LASTEXITCODE -ne 0) { exit 1 }
        }

        kubectl apply -f manifests/hardened/
        kubectl -n db-hardened rollout status deployment/postgres --timeout=180s
        if ($LASTEXITCODE -ne 0) { exit 1 }
        kubectl -n db-hardened rollout status deployment/mysql --timeout=180s
        if ($LASTEXITCODE -ne 0) { exit 1 }

        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ".\audit\run-cis-audit.ps1" -Namespace db-hardened -PgAdminUser pgadmin -PgAdminPass "SynthPgAdmin_2026!" -AppUser benchuser
        if (-not (Test-Path "results/cis_audit_db-hardened.csv")) {
            Write-Error "Audit CSV results/cis_audit_db-hardened.csv was not generated."
            exit 1
        }
        exit 0
    }

    "EnforceCisGate" {
        $audit = Import-Csv "results/cis_audit_db-hardened.csv"
        $failed = @($audit | Where-Object { $_.Status -ne "PASS" })
        if ($failed.Count -gt 0) {
            Write-Host "CIS Compliance Gate FAILED ($($failed.Count) non-compliant controls):" -ForegroundColor Red
            $failed | Format-Table -AutoSize
            exit 1
        }
        Write-Host "CIS Gate PASSED: $($audit.Count)/$($audit.Count) (100.0%) CIS controls compliant." -ForegroundColor Green
        exit 0
    }

    "FunctionalGate" {
        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ".\tests\functional\run-functional-tests.ps1" -Namespace db-hardened -Suffix "_legacy_plaintext"
        $plain = Get-Content -Raw "results/functional_db-hardened_legacy_plaintext.json" | ConvertFrom-Json
        if ($plain.databases.PostgreSQL.passed -or $plain.databases.MySQL.passed) {
            Write-Error "Security regression: unencrypted client succeeded against db-hardened!"
            exit 1
        }

        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ".\tests\functional\run-functional-tests.ps1" -Namespace db-hardened -RequireTls -Suffix "_tls"
        $tls = Get-Content -Raw "results/functional_db-hardened_tls.json" | ConvertFrom-Json
        if (-not ($tls.databases.PostgreSQL.passed -and $tls.databases.MySQL.passed)) {
            Write-Error "Functional regression: TLS-enabled client failed CRUD/DDL checks!"
            exit 1
        }

        Write-Host "Functional Gate PASSED: Plaintext rejected & TLS CRUD/DDL verified 100% on PostgreSQL and MySQL." -ForegroundColor Green
        exit 0
    }

    "OptionalBenchmarks" {
        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ".\tests\performance\run-benchmarks.ps1" -Namespace db-hardened -Runs 5 -DurationSec 20 -RequireTls
        exit $LASTEXITCODE
    }

    "SummaryTable" {
        if ((Test-Path "results/perf_db-baseline.csv") -and (Test-Path "results/perf_db-hardened.csv")) {
            powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ".\audit\analyze-results.ps1"
        }
        exit 0
    }
}
