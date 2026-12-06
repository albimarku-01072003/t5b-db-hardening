$ErrorActionPreference = "Stop"
Write-Host "=== Generating Least-Privilege Namespaced Kubeconfig for ci-runner ===" -ForegroundColor Cyan

kubectl apply -f manifests/default/00-namespace.yaml | Out-Null
kubectl apply -f manifests/hardened/00-namespace.yaml | Out-Null
kubectl apply -f ci/ci-runner-rbac.yaml

$MasterIp = (multipass info k3s-master --format json | ConvertFrom-Json).info.'k3s-master'.ipv4[0].Trim()
$caB64 = (kubectl -n db-hardened get secret -o jsonpath="{.items[0].data['ca\.crt']}" 2>$null)
if (-not $caB64) {
    $rawKube = (multipass exec k3s-master -- sudo cat /etc/rancher/k3s/k3s.yaml) -join "`n"
    if ($rawKube -match "certificate-authority-data:\s*([A-Za-z0-9+/=]+)") { $caB64 = $matches[1] }
}
$saToken = (kubectl -n db-hardened create token ci-runner-sa --duration=8760h).Trim()

$scopedKube = @"
apiVersion: v1
kind: Config
clusters:
- name: k3s-t5b
  cluster:
    server: https://${MasterIp}:6443
    certificate-authority-data: ${caB64}
contexts:
- name: ci-runner-ctx
  context:
    cluster: k3s-t5b
    namespace: db-hardened
    user: ci-runner-sa
current-context: ci-runner-ctx
users:
- name: ci-runner-sa
  user:
    token: ${saToken}
"@

$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($scopedKube -replace "`r", "")))
multipass exec ci-runner -- sudo bash -c "mkdir -p /home/ghrunner/.kube && echo $b64 | base64 -d > /home/ghrunner/.kube/config && chown -R ghrunner:ghrunner /home/ghrunner/.kube && chmod 0600 /home/ghrunner/.kube/config"
Write-Host "Installed least-privilege ServiceAccount kubeconfig (db-baseline & db-hardened scope only) on ci-runner." -ForegroundColor Green
