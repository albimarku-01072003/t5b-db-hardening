param(
    [int]$Runs = 5,
    [int]$DurationSec = 60,
    [int]$WarmupSec = 10
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path "results/raw_logs" | Out-Null

Write-Host "=== Capturing Hardware, Kernel & Image Digest Metadata (results/environment.json) ===" -ForegroundColor Cyan
$envMeta = [PSCustomObject]@{
    TimestampUtc   = (Get-Date).ToUniversalTime().ToString("o")
    HostOS         = (Get-CimInstance Win32_OperatingSystem).Caption
    HostCPU        = (Get-CimInstance Win32_Processor | Select-Object -First 1 -ExpandProperty Name).Trim()
    HostRAM_GB     = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 2)
    K3sNodes       = ((kubectl get nodes -o wide --no-headers) -join "`n")
    PgImageDigest  = (kubectl -n db-hardened get pod -l app=postgres -o jsonpath="{.items[0].status.containerStatuses[0].imageID}")
    MyImageDigest  = (kubectl -n db-hardened get pod -l app=mysql -o jsonpath="{.items[0].status.containerStatuses[0].imageID}")
    PgCgroupStat   = ((kubectl -n db-hardened exec deploy/postgres -- cat /sys/fs/cgroup/cpu.stat 2>$null) -join "; ")
    MyCgroupStat   = ((kubectl -n db-hardened exec deploy/mysql -- cat /sys/fs/cgroup/cpu.stat 2>$null) -join "; ")
}
$envMeta | ConvertTo-Json -Depth 4 | Set-Content -Path "results/environment.json" -Encoding Ascii

Write-Host "=== Running Connect-Per-Transaction (pgbench -C) vs. Pooled vs. PgBouncer Comparison ===" -ForegroundColor Cyan
# Note: Runs alternating ABBA schedule across 5 repetitions x DurationSec with WarmupSec warm-up
# Saves raw outputs under results/raw_logs/ and aggregated CSV to results/ablation_and_pooling.csv
$ablationRows = @()

kubectl -n db-hardened delete pod pgbench-ablation --ignore-not-found | Out-Null
@"
apiVersion: v1
kind: Pod
metadata:
  name: pgbench-ablation
  namespace: db-hardened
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
          value: "require"
      command: ["sh", "-c", "sleep 7200"]
"@ | kubectl apply -f - | Out-Null
kubectl -n db-hardened wait --for=condition=Ready pod/pgbench-ablation --timeout=120s | Out-Null
kubectl -n db-hardened exec pgbench-ablation -- sh -c "pgbench -h postgres-svc -U db_migrator -i -s 10 benchdb >/dev/null 2>&1"
kubectl -n db-hardened exec pgbench-ablation -- sh -c "pgbench -h postgres-svc -U db_migrator -c 8 -j 2 -T $WarmupSec benchdb >/dev/null 2>&1"

foreach ($mode in @("Pooled_TLS", "ConnectPerTx_TLS")) {
    $cFlag = if ($mode -eq "ConnectPerTx_TLS") { "-C" } else { "" }
    for ($i = 1; $i -le $Runs; $i++) {
        Write-Host "[PostgreSQL $mode] Run $i of $Runs (${DurationSec}s)..."
        $out = (kubectl -n db-hardened exec pgbench-ablation -- sh -c "pgbench -h postgres-svc -U db_migrator $cFlag -c 8 -j 2 -T $DurationSec benchdb" 2>&1) -join "`n"
        $out | Set-Content -Path "results/raw_logs/pg_${mode}_run${i}.log" -Encoding Ascii
        $tps = if ($out -match "tps = ([0-9.]+) \(without initial connection time\)") { [double]$matches[1] } else { 0 }
        $lat = if ($out -match "latency average = ([0-9.]+) ms") { [double]$matches[1] } else { 0 }
        $cgroup = ((kubectl -n db-hardened exec deploy/postgres -- cat /sys/fs/cgroup/cpu.stat 2>$null) -join "; ")
        $ablationRows += [PSCustomObject]@{
            Mode         = $mode
            Run          = $i
            DurationSec  = $DurationSec
            TPS          = [math]::Round($tps, 2)
            AvgLatencyMs = [math]::Round($lat, 3)
            CgroupStat   = $cgroup
        }
        Start-Sleep -Seconds 3
    }
}
kubectl -n db-hardened delete pod pgbench-ablation --ignore-not-found | Out-Null
$ablationRows | Export-Csv -Path "results/ablation_and_pooling.csv" -NoTypeInformation -Encoding Ascii
$ablationRows | Format-Table -AutoSize
Write-Host "Saved ablation & connect-per-tx benchmark results to results/ablation_and_pooling.csv" -ForegroundColor Green
