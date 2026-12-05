param(
    [string]$Namespace = "db-baseline",
    [int]$Runs = 5,
    [int]$DurationSec = 20,
    [switch]$RequireTls,
    [ValidateSet("All", "PostgreSQL", "MySQL")]
    [string]$OnlyDbms = "All"
)

$pgSslMode = if ($RequireTls) { "require" } else { "disable" }
$mySslFlag = if ($RequireTls) { "on" } else { "off" }
$myCliSsl  = if ($RequireTls) { "REQUIRED" } else { "DISABLED" }
$rows = @()
$outCsv = "results/perf_$Namespace.csv"

if (($OnlyDbms -ne "All") -and (Test-Path $outCsv)) {
    $existing = Import-Csv -Path $outCsv
    foreach ($r in $existing) {
        if ($r.DBMS -ne $OnlyDbms) {
            $rows += [PSCustomObject]@{
                Namespace    = $r.Namespace
                DBMS         = $r.DBMS
                Tool         = $r.Tool
                Run          = [int]$r.Run
                TLS          = [bool]::Parse($r.TLS)
                TPS          = [double]$r.TPS
                AvgLatencyMs = [double]$r.AvgLatencyMs
                P95OrConnMs  = [double]$r.P95OrConnMs
            }
        }
    }
}

Write-Host "`nStarting Performance Benchmarks in '$Namespace' (Target=$OnlyDbms, $Runs runs x ${DurationSec}s)..." -ForegroundColor Cyan

if ($OnlyDbms -in @("All", "PostgreSQL")) {
    kubectl -n $Namespace delete pod pgbench-client --ignore-not-found | Out-Null
    @"
apiVersion: v1
kind: Pod
metadata:
  name: pgbench-client
  namespace: $Namespace
  labels:
    role: benchmark-client
spec:
  nodeSelector:
    kubernetes.io/hostname: k3s-master
  restartPolicy: Never
  containers:
    - name: pgbench
      image: postgres:16.4
      env:
        - name: PGPASSWORD
          value: "SynthLabPass_2026!"
        - name: PGSSLMODE
          value: "$pgSslMode"
      command: ["sh", "-c", "sleep 3600"]
"@ | kubectl apply -f - | Out-Null

    kubectl -n $Namespace wait --for=condition=Ready pod/pgbench-client --timeout=120s | Out-Null
    Write-Host "[PostgreSQL] Initializing pgbench scale=10 dataset..." -ForegroundColor Yellow
    kubectl -n $Namespace exec pgbench-client -- sh -c "pgbench -h postgres-svc -U benchuser -i -s 10 benchdb >/dev/null 2>&1"

    for ($i = 1; $i -le $Runs; $i++) {
        Write-Host "[PostgreSQL] Run $i of $Runs ..."
        $out = (kubectl -n $Namespace exec pgbench-client -- pgbench -h postgres-svc -U benchuser -c 8 -j 2 -T $DurationSec benchdb 2>&1) -join "`n"
        $tps = if ($out -match "tps = ([0-9.]+) \(without initial connection time\)") { [double]$matches[1] } else { 0 }
        $lat = if ($out -match "latency average = ([0-9.]+) ms") { [double]$matches[1] } else { 0 }
        $connMs = if ($out -match "initial connection time = ([0-9.]+) ms") { [double]$matches[1] } else { 0 }

        $rows += [PSCustomObject]@{
            Namespace    = $Namespace
            DBMS         = "PostgreSQL"
            Tool         = "pgbench"
            Run          = $i
            TLS          = $RequireTls.IsPresent
            TPS          = [math]::Round($tps, 2)
            AvgLatencyMs = [math]::Round($lat, 3)
            P95OrConnMs  = [math]::Round($connMs, 3)
        }
        Start-Sleep -Seconds 3
    }
    kubectl -n $Namespace delete pod pgbench-client --ignore-not-found | Out-Null
}

if ($OnlyDbms -in @("All", "MySQL")) {
    kubectl -n $Namespace delete pod sysbench-client --ignore-not-found | Out-Null
    $tlsMount = if ($RequireTls) {
@"
      volumeMounts:
        - name: tls-certs
          mountPath: /tls-src
          readOnly: true
  volumes:
    - name: tls-certs
      secret:
        secretName: db-tls-certs
"@
    } else { "" }

    @"
apiVersion: v1
kind: Pod
metadata:
  name: sysbench-client
  namespace: $Namespace
  labels:
    role: benchmark-client
spec:
  nodeSelector:
    kubernetes.io/hostname: k3s-master
  restartPolicy: Never
  containers:
    - name: sysbench
      image: ubuntu:24.04
      command: ["sh", "-c", "sleep 3600"]
$tlsMount
"@ | kubectl apply -f - | Out-Null

    kubectl -n $Namespace wait --for=condition=Ready pod/sysbench-client --timeout=120s | Out-Null
    Write-Host "[MySQL] Installing sysbench in client pod and preparing OLTP dataset (4 tables x 25,000 rows)..." -ForegroundColor Yellow
    kubectl -n $Namespace exec sysbench-client -- sh -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sysbench mysql-client >/dev/null 2>&1"

    $workDirCmd = "mkdir -p /tmp/sbwork && cd /tmp/sbwork"
    if ($RequireTls) {
        kubectl -n $Namespace exec sysbench-client -- sh -c "mkdir -p /tmp/sbwork && cp /tls-src/cacert.pem /tls-src/client-cert.pem /tls-src/client-key.pem /tmp/sbwork/ && chmod 0600 /tmp/sbwork/client-key.pem && chmod 0644 /tmp/sbwork/cacert.pem /tmp/sbwork/client-cert.pem"
    }
    $cipherCheck = ("SHOW SESSION STATUS LIKE 'Ssl_cipher';" | kubectl -n $Namespace exec -i sysbench-client -- env "MYSQL_PWD=SynthLabPass_2026!" mysql -h mysql-svc -ubenchuser "--ssl-mode=$myCliSsl" -N -s 2>$null) -join " "
    Write-Host "[MySQL] Verified session transport: $cipherCheck" -ForegroundColor Gray

    $sbBase = "sysbench oltp_read_write --db-driver=mysql --mysql-host=mysql-svc --mysql-port=3306 --mysql-user=benchuser --mysql-password='SynthLabPass_2026!' --mysql-db=benchdb --mysql-ssl=$mySslFlag --tables=4 --table-size=25000"
    kubectl -n $Namespace exec sysbench-client -- sh -c "$workDirCmd && $sbBase cleanup >/dev/null 2>&1 || true"
    kubectl -n $Namespace exec sysbench-client -- sh -c "$workDirCmd && $sbBase prepare >/dev/null 2>&1"

    for ($i = 1; $i -le $Runs; $i++) {
        Write-Host "[MySQL] Run $i of $Runs ..."
        $out = (kubectl -n $Namespace exec sysbench-client -- sh -c "$workDirCmd && $sbBase --threads=8 --time=$DurationSec run" 2>&1) -join "`n"
        $tps = if ($out -match "transactions:\s+\d+\s+\(([0-9.]+)\s+per sec\.\)") { [double]$matches[1] } else { 0 }
        $lat = if ($out -match "avg:\s+([0-9.]+)") { [double]$matches[1] } else { 0 }
        $p95 = if ($out -match "95th percentile:\s+([0-9.]+)") { [double]$matches[1] } else { 0 }

        $rows += [PSCustomObject]@{
            Namespace    = $Namespace
            DBMS         = "MySQL"
            Tool         = "sysbench"
            Run          = $i
            TLS          = $RequireTls.IsPresent
            TPS          = [math]::Round($tps, 2)
            AvgLatencyMs = [math]::Round($lat, 3)
            P95OrConnMs  = [math]::Round($p95, 3)
        }
        Start-Sleep -Seconds 3
    }
    kubectl -n $Namespace delete pod sysbench-client --ignore-not-found | Out-Null
}

$rows | Export-Csv -Path $outCsv -NoTypeInformation -Encoding Ascii
$rows | Format-Table -AutoSize

foreach ($db in @("PostgreSQL", "MySQL")) {
    $sub = @($rows | Where-Object { $_.DBMS -eq $db })
    if ($sub.Count -gt 0) {
        $avgTps = ($sub | Measure-Object -Property TPS -Average).Average
        $avgLat = ($sub | Measure-Object -Property AvgLatencyMs -Average).Average
        Write-Host ("{0} Mean over {1} runs -> TPS: {2:N2} | Avg Latency: {3:N3} ms" -f $db, $sub.Count, $avgTps, $avgLat) -ForegroundColor Yellow
    }
}
Write-Host "Saved raw benchmark data to $outCsv`n" -ForegroundColor Green
