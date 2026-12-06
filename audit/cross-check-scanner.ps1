$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path "results" | Out-Null

Write-Host "`nRunning Independent IaC Security Scanner (Trivy Config) on manifests/hardened/ ..." -ForegroundColor Cyan
if (Get-Command trivy -ErrorAction SilentlyContinue) {
    trivy config --severity HIGH,CRITICAL --format json -o results/trivy_hardened_crosscheck.json manifests/hardened/
    trivy config --severity HIGH,CRITICAL manifests/hardened/
} else {
    Write-Host "Local trivy binary not found; running containerized aquasec/trivy:0.58.1..." -ForegroundColor Yellow
    $absManifests = (Resolve-Path "manifests/hardened").Path
    $absResults   = (Resolve-Path "results").Path
    docker run --rm -v "${absManifests}:/manifests:ro" -v "${absResults}:/results" aquasec/trivy:0.58.1 `
      config --severity HIGH,CRITICAL --format json -o /results/trivy_hardened_crosscheck.json /manifests
}
Write-Host "Saved independent scanner cross-check to results/trivy_hardened_crosscheck.json" -ForegroundColor Green
