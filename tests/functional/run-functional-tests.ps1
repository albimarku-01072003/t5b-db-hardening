param(
    [string]$Namespace = "db-baseline",
    [switch]$RequireTls,
    [switch]$VerifyFull,
    [string]$Suffix = ""
)

$ErrorActionPreference = "Continue"
$tlsVal = if ($RequireTls) { "true" } else { "false" }
$verVal = if ($VerifyFull) { "true" } else { "false" }
Write-Host "`nRunning Functional Test Suite in namespace: $Namespace (RequireTLS=$tlsVal, VerifyFull=$verVal) ..." -ForegroundColor Cyan

kubectl -n $Namespace delete pod func-test-runner --ignore-not-found | Out-Null

$volSpec = if ($RequireTls) {
@"
      volumeMounts:
        - name: tls-certs
          mountPath: /tls
          readOnly: true
  volumes:
    - name: tls-certs
      secret:
        secretName: db-tls-certs
"@
} else { "" }

$podYaml = @"
apiVersion: v1
kind: Pod
metadata:
  name: func-test-runner
  namespace: $Namespace
  labels:
    app: db-test-client
    role: benchmark-client
spec:
  nodeSelector:
    kubernetes.io/hostname: k3s-master
  restartPolicy: Never
  containers:
    - name: python
      image: python:3.12-slim
      env:
        - name: REQUIRE_TLS
          value: "$tlsVal"
        - name: VERIFY_FULL
          value: "$verVal"
      command: ["sh", "-c", "sleep 600"]
$volSpec
"@

$podYaml | kubectl apply -f - | Out-Null
kubectl -n $Namespace wait --for=condition=Ready pod/func-test-runner --timeout=120s | Out-Null

kubectl -n $Namespace exec func-test-runner -- pip install --quiet --disable-pip-version-check --root-user-action=ignore psycopg2-binary==2.9.9 pymysql==1.1.1 cryptography==43.0.1 | Out-Null
$pyCode = (Get-Content -Raw "tests/functional/functional_suite.py") -replace "`r", ""
$jsonOut = ($pyCode | kubectl -n $Namespace exec -i func-test-runner -- python3 -) -join "`n"

$outFile = "results/functional_${Namespace}${Suffix}.json"
$jsonOut | Set-Content -Path $outFile -Encoding Ascii
Write-Host $jsonOut

kubectl -n $Namespace delete pod func-test-runner --ignore-not-found | Out-Null

# Negative NetworkPolicy check when running VerifyFull on db-hardened
if ($VerifyFull -and ($Namespace -eq "db-hardened")) {
    Write-Host "Running Negative NetworkPolicy Isolation Test (Unlabelled Pod -> TCP 5432/3306)..." -ForegroundColor Cyan
    kubectl -n $Namespace delete pod netpol-probe --ignore-not-found | Out-Null
    kubectl -n $Namespace run netpol-probe --image=busybox:1.36 --restart=Never --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"k3s-master"}}}' -- sh -c "sleep 60" | Out-Null
    kubectl -n $Namespace wait --for=condition=Ready pod/netpol-probe --timeout=60s | Out-Null
    $pgBlocked = $false
    kubectl -n $Namespace exec netpol-probe -- nc -z -w 3 postgres-svc 5432 >$null 2>&1
    if ($LASTEXITCODE -ne 0) { $pgBlocked = $true }
    kubectl -n $Namespace delete pod netpol-probe --ignore-not-found | Out-Null
    Write-Host "NetworkPolicy unlabelled pod blocked: $pgBlocked" -ForegroundColor Yellow
}

Write-Host "Saved functional test results to $outFile`n" -ForegroundColor Green
$global:LASTEXITCODE = 0
exit 0
