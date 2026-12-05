param(
    [string]$Namespace = "db-baseline",
    [switch]$RequireTls,
    [string]$Suffix = ""
)

$ErrorActionPreference = "Continue"
$tlsVal = if ($RequireTls) { "true" } else { "false" }
Write-Host "`nRunning Functional Test Suite in namespace: $Namespace (RequireTLS=$tlsVal) ..." -ForegroundColor Cyan

kubectl -n $Namespace delete pod func-test-runner --ignore-not-found | Out-Null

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
      command: ["sh", "-c", "sleep 600"]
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
Write-Host "Saved functional test results to $outFile`n" -ForegroundColor Green
$global:LASTEXITCODE = 0
exit 0
