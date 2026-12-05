$ErrorActionPreference = "Stop"

Write-Host "`n=== 1/5: Ensuring All 4 Multipass VMs Are Running ===" -ForegroundColor Cyan
$vms = @("k3s-master", "k3s-worker1", "k3s-worker2", "ci-runner")
$list = (multipass list --format json | ConvertFrom-Json).list
foreach ($name in $vms) {
    $vm = $list | Where-Object { $_.name -eq $name }
    if ($null -eq $vm) {
        throw "VM '$name' was not found in Multipass."
    }
    if ($vm.state -ne "Running") {
        Write-Host "  -> Starting $name ..." -ForegroundColor Yellow
        multipass start $name
    }
}

Write-Host "=== 2/5: Detecting Current Hyper-V / Multipass VM IPv4 Addresses ===" -ForegroundColor Cyan
$MasterIp  = (multipass info k3s-master  --format json | ConvertFrom-Json).info.'k3s-master'.ipv4[0].Trim()
$Worker1Ip = (multipass info k3s-worker1 --format json | ConvertFrom-Json).info.'k3s-worker1'.ipv4[0].Trim()
$Worker2Ip = (multipass info k3s-worker2 --format json | ConvertFrom-Json).info.'k3s-worker2'.ipv4[0].Trim()
$RunnerIp  = (multipass info ci-runner   --format json | ConvertFrom-Json).info.'ci-runner'.ipv4[0].Trim()

Write-Host "  k3s-master  : $MasterIp"
Write-Host "  k3s-worker1 : $Worker1Ip"
Write-Host "  k3s-worker2 : $Worker2Ip"
Write-Host "  ci-runner   : $RunnerIp"

Write-Host "=== 3/5: Syncing K3s Control Plane Certs & Worker Agent Endpoints ===" -ForegroundColor Cyan
# Restart k3s on master if needed so K3s dynamiclistener adds the current MasterIp to its API TLS cert
multipass exec k3s-master -- sudo systemctl restart k3s
Start-Sleep -Seconds 5

foreach ($w in @("k3s-worker1", "k3s-worker2")) {
    $updateWorker = @"
set -euo pipefail
ENV_FILE=/etc/systemd/system/k3s-agent.service.env
if ! sudo grep -q "K3S_URL=https://${MasterIp}:6443" "`$ENV_FILE"; then
  echo "  -> Updating K3S_URL on $w to https://${MasterIp}:6443 ..."
  sudo sed -i "s|^K3S_URL=.*|K3S_URL=https://${MasterIp}:6443|" "`$ENV_FILE"
  sudo systemctl daemon-reload
  sudo systemctl restart k3s-agent
else
  sudo systemctl start k3s-agent || true
fi
"@
    $b64w = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($updateWorker -replace "`r", "")))
    multipass exec $w -- bash -c "echo $b64w | base64 -d | bash"
}

Write-Host "=== 4/5: Updating Windows Kubeconfig & ci-runner UFW + Kubeconfig ===" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path "$HOME\.kube" | Out-Null
$rawKube = (multipass exec k3s-master -- sudo cat /etc/rancher/k3s/k3s.yaml) -join "`n"
$updatedKube = $rawKube -replace "127\.0\.0\.1", $MasterIp
$updatedKube | Set-Content -Path "$HOME\.kube\config" -Encoding Ascii
$kubeB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($updatedKube))

$syncRunner = @'
set -euo pipefail
MASTER_IP="__MASTER_IP__"
KUBE_B64="__KUBE_B64__"

mkdir -p /home/ghrunner/.kube
echo "$KUBE_B64" | base64 -d > /home/ghrunner/.kube/config
chown -R ghrunner:ghrunner /home/ghrunner/.kube
chmod 0600 /home/ghrunner/.kube/config

ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null

# Allow inbound SSH on eth0 so Multipass never locks out if Hyper-V Default Switch changes subnet on reboot
ufw allow in to any port 22 proto tcp >/dev/null

# Allow DNS, DHCP, and current K3s Master API IP
ufw allow out 53 >/dev/null
ufw allow out to any port 67:68 proto udp >/dev/null
ufw allow out to "$MASTER_IP" port 6443 proto tcp >/dev/null

# Block all outbound traffic to private/host networks (protects host PC & campus LAN)
ufw reject out to 10.0.0.0/8 >/dev/null
ufw reject out to 172.16.0.0/12 >/dev/null
ufw reject out to 192.168.0.0/16 >/dev/null
ufw reject out to 169.254.0.0/16 >/dev/null
ufw --force enable >/dev/null

SVC_NAME=$(basename "$(ls /etc/systemd/system/actions.runner.*.service 2>/dev/null | head -n 1 || true)")
if [ -n "$SVC_NAME" ]; then
  systemctl restart "$SVC_NAME"
  echo "  -> Restarted GitHub Runner service ($SVC_NAME): $(systemctl is-active "$SVC_NAME")"
fi
'@

$runnerPopulated = $syncRunner.Replace("__MASTER_IP__", $MasterIp).Replace("__KUBE_B64__", $kubeB64) -replace "`r", ""
$b64r = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($runnerPopulated))
multipass exec ci-runner -- sudo bash -c "echo $b64r | base64 -d | bash"

Write-Host "=== 5/5: Verifying Cluster Nodes & Database Pods Ready for Demo ===" -ForegroundColor Cyan
for ($attempt = 1; $attempt -le 12; $attempt++) {
    $nodesOut = (kubectl get nodes --no-headers 2>$null) -join "`n"
    if ($nodesOut -and ($nodesOut -notmatch "NotReady")) { break }
    Start-Sleep -Seconds 3
}
kubectl get nodes -o wide
kubectl -n db-hardened rollout status deployment/postgres --timeout=120s
kubectl -n db-hardened rollout status deployment/mysql --timeout=120s
kubectl -n db-hardened get pods -o wide

Write-Host "`n=== PRE-DEMO SYNC COMPLETE: ALL NODES, UFW RULES & DATABASES READY ===" -ForegroundColor Green

kubectl -n db-baseline scale deploy postgres mysql --replicas=1
kubectl -n db-baseline rollout status deployment/postgres --timeout=120s
kubectl -n db-baseline rollout status deployment/mysql --timeout=120s
kubectl -n db-baseline get pods -o wide
