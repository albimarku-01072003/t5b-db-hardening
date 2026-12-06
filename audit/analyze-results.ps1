$ErrorActionPreference = "Stop"

function Get-Stats([double[]]$vals) {
    $n = $vals.Count
    $mean = ($vals | Measure-Object -Average).Average
    $sumSq = 0.0
    foreach ($v in $vals) { $sumSq += [math]::Pow(($v - $mean), 2) }
    $var = if ($n -gt 1) { $sumSq / ($n - 1) } else { 0.0 }
    $sd = [math]::Sqrt($var)
    $sorted = $vals | Sort-Object
    $mid = [int][math]::Floor($n / 2)
    $median = if ($n % 2 -eq 1) { $sorted[$mid] } else { ($sorted[$mid - 1] + $sorted[$mid]) / 2.0 }
    return @{ Mean = $mean; SD = $sd; Var = $var; Median = $median }
}

$baseAudit = Import-Csv "results/cis_audit_db-baseline.csv"
$hardAudit = Import-Csv "results/cis_audit_db-hardened.csv"
$basePerf  = Import-Csv "results/perf_db-baseline.csv"
$hardPerf  = Import-Csv "results/perf_db-hardened.csv"

$summary = @()
foreach ($db in @("PostgreSQL", "MySQL")) {
    $bPass = @($baseAudit | Where-Object { $_.DBMS -eq $db -and $_.Status -eq "PASS" }).Count
    $bTot  = @($baseAudit | Where-Object { $_.DBMS -eq $db }).Count
    $hPass = @($hardAudit | Where-Object { $_.DBMS -eq $db -and $_.Status -eq "PASS" }).Count
    $hTot  = @($hardAudit | Where-Object { $_.DBMS -eq $db }).Count

    $bTps = Get-Stats ([double[]]@($basePerf | Where-Object { $_.DBMS -eq $db } | ForEach-Object { [double]$_.TPS }))
    $hTps = Get-Stats ([double[]]@($hardPerf | Where-Object { $_.DBMS -eq $db } | ForEach-Object { [double]$_.TPS }))
    $bLat = Get-Stats ([double[]]@($basePerf | Where-Object { $_.DBMS -eq $db } | ForEach-Object { [double]$_.AvgLatencyMs }))
    $hLat = Get-Stats ([double[]]@($hardPerf | Where-Object { $_.DBMS -eq $db } | ForEach-Object { [double]$_.AvgLatencyMs }))
    $bAux = Get-Stats ([double[]]@($basePerf | Where-Object { $_.DBMS -eq $db } | ForEach-Object { [double]$_.P95OrConnMs }))
    $hAux = Get-Stats ([double[]]@($hardPerf | Where-Object { $_.DBMS -eq $db } | ForEach-Object { [double]$_.P95OrConnMs }))

    $tpsDelta = (($hTps.Mean - $bTps.Mean) / $bTps.Mean) * 100.0
    $latDelta = (($hLat.Mean - $bLat.Mean) / $bLat.Mean) * 100.0
    $auxDelta = (($hAux.Mean - $bAux.Mean) / $bAux.Mean) * 100.0

    $summary += [PSCustomObject]@{
        DBMS              = $db
        BaselineCIS       = ("{0}/{1} ({2:N1}%)" -f $bPass, $bTot, (($bPass/$bTot)*100))
        HardenedCIS       = ("{0}/{1} ({2:N1}%)" -f $hPass, $hTot, (($hPass/$hTot)*100))
        BaseTPS_MeanSD    = ("{0:N2} +/- {1:N2} (s2={2:N1})" -f $bTps.Mean, $bTps.SD, $bTps.Var)
        HardTPS_MeanSD    = ("{0:N2} +/- {1:N2} (s2={2:N1})" -f $hTps.Mean, $hTps.SD, $hTps.Var)
        TPS_ChangePct     = ("{0:+0.00;-0.00;0.00}%" -f $tpsDelta)
        BaseLatMs_MeanSD  = ("{0:N3} +/- {1:N3} (s2={2:N3})" -f $bLat.Mean, $bLat.SD, $bLat.Var)
        HardLatMs_MeanSD  = ("{0:N3} +/- {1:N3} (s2={2:N3})" -f $hLat.Mean, $hLat.SD, $hLat.Var)
        Lat_ChangePct     = ("{0:+0.00;-0.00;0.00}%" -f $latDelta)
        AuxMetric         = if ($db -eq "PostgreSQL") { "InitConnMs" } else { "P95LatMs" }
        BaseAux_MeanSD    = ("{0:N3} +/- {1:N3} (s2={2:N3})" -f $bAux.Mean, $bAux.SD, $bAux.Var)
        HardAux_MeanSD    = ("{0:N3} +/- {1:N3} (s2={2:N3})" -f $hAux.Mean, $hAux.SD, $hAux.Var)
        Aux_ChangePct     = ("{0:+0.00;-0.00;0.00}%" -f $auxDelta)
    }
}

$summary | Export-Csv -Path "results/summary_metrics.csv" -NoTypeInformation -Encoding Ascii

# Generate SHA-256 manifest of all CSV/JSON artifacts in results/
$hashLines = @()
Get-ChildItem -Path "results" -File | Where-Object { $_.Name -ne "SHA256SUMS.txt" } | Sort-Object Name | ForEach-Object {
    $h = (Get-FileHash -Path $_.FullName -Algorithm SHA256).Hash.ToLower()
    $hashLines += "$h  results/$($_.Name)"
}
$hashLines | Set-Content -Path "results/SHA256SUMS.txt" -Encoding Ascii

Write-Host "`n=== T5-B Empirical Summary (Baseline vs. CIS-Hardened) ===" -ForegroundColor Cyan
$summary | Format-Table DBMS, BaselineCIS, HardenedCIS, BaseTPS_MeanSD, HardTPS_MeanSD, TPS_ChangePct, AuxMetric, Aux_ChangePct -AutoSize
Write-Host "Saved aggregated summary to results/summary_metrics.csv and checksums to results/SHA256SUMS.txt`n" -ForegroundColor Green
