param(
    [string]$Namespace = "db-baseline",
    [string]$AppUser = "benchuser",
    [switch]$FailOnHigh,
    [switch]$SkipKubectl
)

$ErrorActionPreference = "Continue"
$results = @()

function Get-SecretValue([string]$Ns, [string]$SecretName, [string]$Key, [string]$Fallback) {
    if ($SkipKubectl) { return $Fallback }
    $b64 = (kubectl -n $Ns get secret $SecretName -o "jsonpath={.data.$Key}" 2>$null)
    if ($b64) {
        return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64.Trim()))
    }
    return $Fallback
}

$PgAdminUser   = if ($env:PG_ADMIN_USER)   { $env:PG_ADMIN_USER }   elseif ($Namespace -eq "db-hardened") { Get-SecretValue $Namespace "db-credentials" "pg-admin-user" "pgadmin" } else { "benchuser" }
$PgAdminPass   = if ($env:PG_ADMIN_PASS)   { $env:PG_ADMIN_PASS }   elseif ($Namespace -eq "db-hardened") { Get-SecretValue $Namespace "db-credentials" "pg-admin-password" "SynthPgAdmin_2026!" } else { "SynthLabPass_2026!" }
$MysqlRootPass = if ($env:MYSQL_ROOT_PASS) { $env:MYSQL_ROOT_PASS } elseif ($Namespace -eq "db-hardened") { Get-SecretValue $Namespace "db-credentials" "mysql-root-password" "SynthRootPass_2026!" } else { "SynthRootPass_2026!" }

function Add-Check($Dbms, $Id, $BenchmarkVer, $Severity, $Category, $Description, [bool]$Passed, $Actual) {
    $script:results += [PSCustomObject]@{
        Namespace        = $Namespace
        DBMS             = $Dbms
        CheckID          = $Id
        BenchmarkVersion = $BenchmarkVer
        Severity         = $Severity
        Category         = $Category
        Description      = $Description
        Status           = if ($Passed) { "PASS" } else { "FAIL" }
        Observed         = "$Actual".Trim()
    }
}

if (-not $SkipKubectl) {
    $netPolJson = (kubectl -n $Namespace get networkpolicy -o json 2>$null) -join "`n"
    $netPolCount = 0
    if ($netPolJson) {
        $parsedPol = $netPolJson | ConvertFrom-Json
        if ($null -ne $parsedPol.items) { $netPolCount = $parsedPol.items.Count }
    }

    function Invoke-ContainerChecks($DbLabel, $DeployName) {
        $depJson = (kubectl -n $Namespace get deploy $DeployName -o json 2>$null) -join "`n"
        $dep = $depJson | ConvertFrom-Json
        $podSpec = $dep.spec.template.spec
        $c = $podSpec.containers[0]

        $uid = ((kubectl -n $Namespace exec "deploy/$DeployName" -- id -u 2>$null) -join "").Trim()
        $nonRootCfg = ($podSpec.securityContext.runAsNonRoot -eq $true) -or ($c.securityContext.runAsNonRoot -eq $true)
        Add-Check $DbLabel "CIS-K8S-5.2.6" "CIS Kubernetes v1.8.0" "High" "Container" "Run container as non-root user" ($nonRootCfg -and ($uid -ne "0")) "runAsNonRoot=$nonRootCfg, uid=$uid"

        $noPrivEsc = ($c.securityContext.allowPrivilegeEscalation -eq $false)
        Add-Check $DbLabel "CIS-K8S-5.2.5" "CIS Kubernetes v1.8.0" "High" "Container" "Disallow privilege escalation" $noPrivEsc "allowPrivilegeEscalation=$($c.securityContext.allowPrivilegeEscalation)"

        $dropList = @()
        if ($null -ne $c.securityContext.capabilities.drop) { $dropList = @($c.securityContext.capabilities.drop) }
        $dropsAll = ($dropList -contains "ALL")
        Add-Check $DbLabel "CIS-K8S-5.2.8" "CIS Kubernetes v1.8.0" "High" "Container" "Drop ALL Linux capabilities" $dropsAll ("drop=" + ($dropList -join ","))

        $plainCount = 0
        if ($null -ne $c.env) {
            foreach ($e in $c.env) {
                if (($e.name -match "PASSWORD$") -and ($null -ne $e.value) -and ($e.value -ne "")) {
                    $plainCount++
                }
            }
        }
        Add-Check $DbLabel "CIS-K8S-5.4.1" "CIS Kubernetes v1.8.0" "High" "Secrets" "No plaintext passwords in Deployment spec" ($plainCount -eq 0) "plaintextPwdVars=$plainCount"

        $hasLimits = ($null -ne $c.resources.limits.cpu) -and ($null -ne $c.resources.limits.memory)
        Add-Check $DbLabel "CIS-DOCKER-5.10" "CIS Docker v1.6.0" "Medium" "Resources" "CPU and memory limits enforced" $hasLimits "cpu=$($c.resources.limits.cpu), mem=$($c.resources.limits.memory)"

        Add-Check $DbLabel "CIS-K8S-5.3.2" "CIS Kubernetes v1.8.0" "High" "Network" "Namespace NetworkPolicy restricts DB ingress" ($netPolCount -gt 0) "policies=$netPolCount"
    }

    function Invoke-PgQuery($Sql) {
        $out = $Sql | kubectl -n $Namespace exec -i deploy/postgres -- env "PGPASSWORD=$PgAdminPass" psql -h 127.0.0.1 -U $PgAdminUser -d benchdb -tA 2>$null
        return (($out) -join "").Trim()
    }

    function Invoke-MysqlQuery($Sql) {
        $out = $Sql | kubectl -n $Namespace exec -i deploy/mysql -- env "MYSQL_PWD=$MysqlRootPass" mysql -h localhost -uroot -N -s 2>$null
        return (($out) -join "").Trim()
    }

    Write-Host "`nRunning CIS Compliance Audit on namespace: $Namespace ..." -ForegroundColor Cyan

    # 1. PostgreSQL Checks (6 Container + 6 DBMS)
    Invoke-ContainerChecks "PostgreSQL" "postgres"

    $pgSuper = Invoke-PgQuery "SELECT usesuper FROM pg_user WHERE usename='$AppUser';"
    Add-Check "PostgreSQL" "CIS-PG-5.1" "CIS PostgreSQL 16 v1.0.0" "High" "Auth/Privs" "Runtime app user is not a superuser" ($pgSuper -eq "f") "usesuper=$pgSuper"

    $pgEnc = Invoke-PgQuery "SHOW password_encryption;"
    $pgTrust = Invoke-PgQuery "SELECT COUNT(*) FROM pg_hba_file_rules WHERE auth_method = 'trust';"
    $authStrong = ($pgEnc -eq "scram-sha-256") -and ($pgTrust -eq "0")
    Add-Check "PostgreSQL" "CIS-PG-5.2" "CIS PostgreSQL 16 v1.0.0" "High" "Auth/Privs" "SCRAM-SHA-256 enforced with zero local trust rules" $authStrong "enc=$pgEnc, local_trust_rules=$pgTrust"

    $pgSsl = Invoke-PgQuery "SHOW ssl;"
    Add-Check "PostgreSQL" "CIS-PG-6.7" "CIS PostgreSQL 16 v1.0.0" "High" "TLS" "TLS encryption enabled on server" ($pgSsl -eq "on") "ssl=$pgSsl"

    $pgLogConn = Invoke-PgQuery "SHOW log_connections;"
    Add-Check "PostgreSQL" "CIS-PG-3.1.20" "CIS PostgreSQL 16 v1.0.0" "Medium" "Logging" "Connection logging enabled" ($pgLogConn -eq "on") "log_connections=$pgLogConn"

    $pgLogDisc = Invoke-PgQuery "SHOW log_disconnections;"
    Add-Check "PostgreSQL" "CIS-PG-3.1.21" "CIS PostgreSQL 16 v1.0.0" "Medium" "Logging" "Disconnection logging enabled" ($pgLogDisc -eq "on") "log_disconnections=$pgLogDisc"

    $pgLogStmt = Invoke-PgQuery "SHOW log_statement;"
    $pgIdle = Invoke-PgQuery "SHOW idle_in_transaction_session_timeout;"
    $stmtOk = (@("ddl", "mod", "all") -contains $pgLogStmt) -and ($pgIdle -ne "0")
    Add-Check "PostgreSQL" "CIS-PG-3.1.22" "CIS PostgreSQL 16 v1.0.0" "Medium" "Logging/Limits" "DDL audit logging and idle session timeout active" $stmtOk "log_statement=$pgLogStmt, idle_timeout=$pgIdle"

    # 2. MySQL Checks (6 Container + 6 DBMS)
    Invoke-ContainerChecks "MySQL" "mysql"

    $myTls = Invoke-MysqlQuery "SELECT @@require_secure_transport;"
    Add-Check "MySQL" "CIS-MY-7.1" "CIS MySQL 8.0/8.4 v1.1.0" "High" "TLS" "Require secure transport (TLS) enabled" ($myTls -eq "1") "require_secure_transport=$myTls"

    $myInfile = Invoke-MysqlQuery "SELECT @@local_infile;"
    Add-Check "MySQL" "CIS-MY-4.4" "CIS MySQL 8.0/8.4 v1.1.0" "High" "FilePrivs" "Disable local_infile capability" ($myInfile -eq "0") "local_infile=$myInfile"

    $mySecFile = Invoke-MysqlQuery "SELECT IFNULL(@@secure_file_priv, 'DISABLED');"
    $secFileDisabled = ($mySecFile -in @("NULL", "DISABLED"))
    Add-Check "MySQL" "CIS-MY-4.5" "CIS MySQL 8.0/8.4 v1.1.0" "High" "FilePrivs" "Disable arbitrary file export (secure_file_priv=NULL)" $secFileDisabled "secure_file_priv=$mySecFile"

    $mySlowLog = Invoke-MysqlQuery "SELECT @@slow_query_log;"
    Add-Check "MySQL" "CIS-MY-6.2" "CIS MySQL 8.0/8.4 v1.1.0" "Medium" "Logging" "Slow/administrative query logging enabled" ($mySlowLog -eq "1") "slow_query_log=$mySlowLog"

    $myWaitRaw = Invoke-MysqlQuery "SELECT @@wait_timeout;"
    $myWait = if ($myWaitRaw -match "^\d+$") { [int]$myWaitRaw } else { 99999 }
    Add-Check "MySQL" "CIS-MY-5.4" "CIS MySQL 8.0/8.4 v1.1.0" "Medium" "Limits" "Session wait_timeout bounded (<= 600s)" (($myWait -gt 0) -and ($myWait -le 600)) "wait_timeout=$myWait"

    $myMode = Invoke-MysqlQuery "SELECT @@sql_mode;"
    Add-Check "MySQL" "CIS-MY-5.7" "CIS MySQL 8.0/8.4 v1.1.0" "Medium" "SQLMode" "STRICT_ALL_TABLES enforced in sql_mode" ($myMode -match "STRICT_ALL_TABLES") "sql_mode=$myMode"

    New-Item -ItemType Directory -Force -Path "results" | Out-Null
    $outCsv  = "results/cis_audit_$Namespace.csv"
    $outJson = "results/cis_audit_$Namespace.json"
    $results | Export-Csv -Path $outCsv -NoTypeInformation -Encoding Ascii
    $results | ConvertTo-Json -Depth 4 | Set-Content -Path $outJson -Encoding Ascii
    $results | Format-Table DBMS, CheckID, Severity, Status, Observed -AutoSize

    foreach ($db in @("PostgreSQL", "MySQL")) {
        $sub = @($results | Where-Object { $_.DBMS -eq $db })
        $passed = @($sub | Where-Object { $_.Status -eq "PASS" }).Count
        $highFail = @($sub | Where-Object { $_.Severity -eq "High" -and $_.Status -ne "PASS" }).Count
        $pct = [math]::Round(($passed / $sub.Count) * 100, 1)
        Write-Host ("{0} Compliance Score: {1}/{2} ({3}%) | High-Severity Failures: {4}" -f $db, $passed, $sub.Count, $pct, $highFail) -ForegroundColor Yellow
    }
    Write-Host "Saved audit reports to $outCsv and $outJson`n" -ForegroundColor Green

    $totalHighFails = @($results | Where-Object { $_.Severity -eq "High" -and $_.Status -ne "PASS" }).Count
    if ($FailOnHigh -and ($totalHighFails -gt 0)) {
        Write-Error "CIS Audit failed: $totalHighFails High-Severity deviation(s) detected in namespace '$Namespace'."
        exit 1
    }
}
