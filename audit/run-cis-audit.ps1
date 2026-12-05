param(
    [string]$Namespace = "db-baseline",
    [string]$PgAdminUser = "benchuser",
    [string]$PgAdminPass = "SynthLabPass_2026!",
    [string]$AppUser = "benchuser",
    [string]$MysqlRootPass = "SynthRootPass_2026!"
)

$ErrorActionPreference = "Continue"
$results = @()

function Add-Check($Dbms, $Id, $Category, $Description, [bool]$Passed, $Actual) {
    $script:results += [PSCustomObject]@{
        Namespace   = $Namespace
        DBMS        = $Dbms
        CheckID     = $Id
        Category    = $Category
        Description = $Description
        Status      = if ($Passed) { "PASS" } else { "FAIL" }
        Observed    = "$Actual".Trim()
    }
}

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
    Add-Check $DbLabel "CIS-K8S-5.2.6" "Container" "Run container as non-root user" ($nonRootCfg -and ($uid -ne "0")) "runAsNonRoot=$nonRootCfg, uid=$uid"

    $noPrivEsc = ($c.securityContext.allowPrivilegeEscalation -eq $false)
    Add-Check $DbLabel "CIS-K8S-5.2.5" "Container" "Disallow privilege escalation" $noPrivEsc "allowPrivilegeEscalation=$($c.securityContext.allowPrivilegeEscalation)"

    $dropList = @()
    if ($null -ne $c.securityContext.capabilities.drop) { $dropList = @($c.securityContext.capabilities.drop) }
    $dropsAll = ($dropList -contains "ALL")
    Add-Check $DbLabel "CIS-K8S-5.2.8" "Container" "Drop ALL Linux capabilities" $dropsAll ("drop=" + ($dropList -join ","))

    $plainCount = 0
    if ($null -ne $c.env) {
        foreach ($e in $c.env) {
            if (($e.name -match "PASSWORD$") -and ($null -ne $e.value) -and ($e.value -ne "")) {
                $plainCount++
            }
        }
    }
    Add-Check $DbLabel "CIS-K8S-5.4.1" "Secrets" "No plaintext passwords in Deployment spec" ($plainCount -eq 0) "plaintextPwdVars=$plainCount"

    $hasLimits = ($null -ne $c.resources.limits.cpu) -and ($null -ne $c.resources.limits.memory)
    Add-Check $DbLabel "CIS-DOCKER-5.10" "Resources" "CPU and memory limits enforced" $hasLimits "cpu=$($c.resources.limits.cpu), mem=$($c.resources.limits.memory)"

    Add-Check $DbLabel "CIS-K8S-5.3.2" "Network" "Namespace NetworkPolicy restricts DB ingress" ($netPolCount -gt 0) "policies=$netPolCount"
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
Add-Check "PostgreSQL" "CIS-PG-5.1" "Auth/Privs" "Runtime app user is not a superuser" ($pgSuper -eq "f") "usesuper=$pgSuper"

$pgEnc = Invoke-PgQuery "SHOW password_encryption;"
$pgTrust = Invoke-PgQuery "SELECT COUNT(*) FROM pg_hba_file_rules WHERE auth_method = 'trust';"
$authStrong = ($pgEnc -eq "scram-sha-256") -and ($pgTrust -eq "0")
Add-Check "PostgreSQL" "CIS-PG-5.2" "Auth/Privs" "SCRAM-SHA-256 enforced with zero trust rules in pg_hba.conf" $authStrong "enc=$pgEnc, trust_rules=$pgTrust"

$pgSsl = Invoke-PgQuery "SHOW ssl;"
Add-Check "PostgreSQL" "CIS-PG-6.7" "TLS" "TLS encryption enabled on server" ($pgSsl -eq "on") "ssl=$pgSsl"

$pgLogConn = Invoke-PgQuery "SHOW log_connections;"
Add-Check "PostgreSQL" "CIS-PG-3.1.20" "Logging" "Connection logging enabled" ($pgLogConn -eq "on") "log_connections=$pgLogConn"

$pgLogDisc = Invoke-PgQuery "SHOW log_disconnections;"
Add-Check "PostgreSQL" "CIS-PG-3.1.21" "Logging" "Disconnection logging enabled" ($pgLogDisc -eq "on") "log_disconnections=$pgLogDisc"

$pgLogStmt = Invoke-PgQuery "SHOW log_statement;"
$pgIdle = Invoke-PgQuery "SHOW idle_in_transaction_session_timeout;"
$stmtOk = (@("ddl", "mod", "all") -contains $pgLogStmt) -and ($pgIdle -ne "0")
Add-Check "PostgreSQL" "CIS-PG-3.1.22" "Logging/Limits" "DDL audit logging and idle session timeout active" $stmtOk "log_statement=$pgLogStmt, idle_timeout=$pgIdle"

# 2. MySQL Checks (6 Container + 6 DBMS)
Invoke-ContainerChecks "MySQL" "mysql"

$myTls = Invoke-MysqlQuery "SELECT @@require_secure_transport;"
Add-Check "MySQL" "CIS-MY-7.1" "TLS" "Require secure transport (TLS) enabled" ($myTls -eq "1") "require_secure_transport=$myTls"

$myInfile = Invoke-MysqlQuery "SELECT @@local_infile;"
Add-Check "MySQL" "CIS-MY-4.4" "FilePrivs" "Disable local_infile capability" ($myInfile -eq "0") "local_infile=$myInfile"

$mySecFile = Invoke-MysqlQuery "SELECT IFNULL(@@secure_file_priv, 'DISABLED');"
$secFileDisabled = ($mySecFile -in @("NULL", "DISABLED"))
Add-Check "MySQL" "CIS-MY-4.5" "FilePrivs" "Disable arbitrary file export (secure_file_priv=NULL)" $secFileDisabled "secure_file_priv=$mySecFile"

$mySlowLog = Invoke-MysqlQuery "SELECT @@slow_query_log;"
Add-Check "MySQL" "CIS-MY-6.2" "Logging" "Slow/administrative query logging enabled" ($mySlowLog -eq "1") "slow_query_log=$mySlowLog"

$myWaitRaw = Invoke-MysqlQuery "SELECT @@wait_timeout;"
$myWait = if ($myWaitRaw -match "^\d+$") { [int]$myWaitRaw } else { 99999 }
Add-Check "MySQL" "CIS-MY-5.4" "Limits" "Session wait_timeout bounded (<= 600s)" (($myWait -gt 0) -and ($myWait -le 600)) "wait_timeout=$myWait"

$myMode = Invoke-MysqlQuery "SELECT @@sql_mode;"
Add-Check "MySQL" "CIS-MY-5.7" "SQLMode" "STRICT_ALL_TABLES enforced in sql_mode" ($myMode -match "STRICT_ALL_TABLES") "sql_mode=$myMode"

$outCsv = "results/cis_audit_$Namespace.csv"
$results | Export-Csv -Path $outCsv -NoTypeInformation -Encoding Ascii
$results | Format-Table DBMS, CheckID, Category, Status, Observed -AutoSize

foreach ($db in @("PostgreSQL", "MySQL")) {
    $sub = @($results | Where-Object { $_.DBMS -eq $db })
    $passed = @($sub | Where-Object { $_.Status -eq "PASS" }).Count
    $pct = [math]::Round(($passed / $sub.Count) * 100, 1)
    Write-Host ("{0} Compliance Score: {1}/{2} ({3}%)" -f $db, $passed, $sub.Count, $pct) -ForegroundColor Yellow
}
Write-Host "Saved audit report to $outCsv`n" -ForegroundColor Green
