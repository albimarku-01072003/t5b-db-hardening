param(
    [Parameter(Mandatory=$true)]
    [ValidateSet("VerifyCluster", "DeployAndAudit", "EnforceCisGate", "FunctionalGate", "OptionalBenchmarks", "SummaryTable")]
    [string]$Step
)

$onUnix = ($PSVersionTable.Platform -eq "Unix")
if (-not $onUnix) {
    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
}
$ErrorActionPreference = "Continue"
$pwshCmd = if ($onUnix) { "pwsh" } else { "powershell.exe" }

if ($onUnix) {
    $env:PATH = "/usr/local/bin:/usr/bin:/bin:$env:PATH"
    if (Test-Path "$HOME/.kube/config") {
        $env:KUBECONFIG = "$HOME/.kube/config"
    }
} else {
    $candidatePaths = @(
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links",
        "C:\Program Files\Multipass\bin"
    )
    foreach ($p in $candidatePaths) {
        if (Test-Path $p) { $env:PATH = "$p;$env:PATH" }
    }
    if (Test-Path "$env:USERPROFILE\.kube\config") {
        $env:KUBECONFIG = "$env:USERPROFILE\.kube\config"
    }
}

switch ($Step) {
    "VerifyCluster" {
        Write-Host "Runner Host: $(hostname) | User: $(whoami) | KUBECONFIG=$env:KUBECONFIG" -ForegroundColor Cyan
        kubectl -n db-hardened get deploy,pods -o wide
        if ($LASTEXITCODE -ne 0) {
            Write-Error "kubectl failed to connect to namespace db-hardened using scoped ServiceAccount."
            exit 1
        }
        exit 0
    }

    "DeployAndAudit" {
        New-Item -ItemType Directory -Force -Path "results" | Out-Null
        kubectl -n db-baseline apply -f manifests/default/mysql-default.yaml | Out-Null
        kubectl -n db-baseline apply -f manifests/default/postgres-default.yaml | Out-Null
        kubectl -n db-baseline scale deploy postgres mysql --replicas=1 | Out-Null

        kubectl -n db-hardened get secret db-tls-certs db-credentials >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Generating ephemeral TLS and credential Secrets in db-hardened..." -ForegroundColor Yellow
            & "./infra/generate-tls-secret.ps1"
            if ($LASTEXITCODE -ne 0) { exit 1 }
        }

        kubectl -n db-hardened apply -f manifests/hardened/01-networkpolicy.yaml
        kubectl -n db-hardened apply -f manifests/hardened/postgres-hardened.yaml
        kubectl -n db-hardened apply -f manifests/hardened/mysql-hardened.yaml
        kubectl -n db-hardened rollout status deployment/postgres --timeout=180s
        if ($LASTEXITCODE -ne 0) { exit 1 }
        kubectl -n db-hardened rollout status deployment/mysql --timeout=180s
        if ($LASTEXITCODE -ne 0) { exit 1 }

        & "./audit/run-cis-audit.ps1" -Namespace "db-hardened" -FailOnHigh
        if ($LASTEXITCODE -ne 0) { exit 1 }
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
        Write-Host "CIS Gate PASSED: $($audit.Count)/$($audit.Count) (100.0%) selected CIS controls compliant." -ForegroundColor Green
        exit 0
    }

    "FunctionalGate" {
        & $pwshCmd -NoProfile -NonInteractive -File "./tests/functional/run-functional-tests.ps1" -Namespace "db-hardened" -Suffix "_legacy_plaintext"
        $plain = Get-Content -Raw "results/functional_db-hardened_legacy_plaintext.json" | ConvertFrom-Json
        if ($plain.databases.PostgreSQL.passed -or $plain.databases.MySQL.passed) {
            Write-Error "Security regression: unencrypted client succeeded against db-hardened!"
            exit 1
        }

        & $pwshCmd -NoProfile -NonInteractive -File "./tests/functional/run-functional-tests.ps1" -Namespace "db-hardened" -RequireTls -VerifyFull -Suffix "_tls"
        $tls = Get-Content -Raw "results/functional_db-hardened_tls.json" | ConvertFrom-Json
        if (-not ($tls.databases.PostgreSQL.passed -and $tls.databases.MySQL.passed -and ($tls.networkpolicy_block_unlabelled -eq "PASS"))) {
            Write-Error "Functional regression: verified-TLS client or NetworkPolicy negative check failed!"
            exit 1
        }

        Write-Host "Functional Gate PASSED: Plaintext rejected, verify-full TLS verified, runtime DDL/OS-exec & unlabelled pod blocked." -ForegroundColor Green
        exit 0
    }

    "OptionalBenchmarks" {
        $mode = if ($env:BENCHMARK_MODE) { $env:BENCHMARK_MODE } else { "standard" }
        if ($mode -eq "ablation") {
            & $pwshCmd -NoProfile -NonInteractive -File "./tests/performance/run-ablation.ps1"
        } else {
            & $pwshCmd -NoProfile -NonInteractive -File "./tests/performance/run-benchmarks.ps1" -Namespace "db-hardened" -Runs 5 -DurationSec 20 -RequireTls
        }
        exit $LASTEXITCODE
    }

    "SummaryTable" {
        if ((Test-Path "results/perf_db-baseline.csv") -and (Test-Path "results/perf_db-hardened.csv")) {
            & "./audit/analyze-results.ps1"
        }
        exit 0
    }
}
