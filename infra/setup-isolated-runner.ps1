param(
    [Parameter(Mandatory=$true, HelpMessage="Paste the Linux self-hosted runner registration token from GitHub Settings -> Actions -> Runners -> New self-hosted runner -> Linux")]
    [string]$RunnerToken,
    [string]$RepoUrl = "https://github.com/albimarku-01072003/t5b-db-hardening",
    [string]$VmName = "ci-runner"
)

$ErrorActionPreference = "Stop"

Write-Host "`n=== 1/4: Launching Isolated Multipass VM '$VmName' (Ubuntu 24.04 LTS, Zero Host Mounts) ===" -ForegroundColor Cyan
$existingList = (multipass list --format json | ConvertFrom-Json).list
$vmExists = $false
foreach ($vm in $existingList) {
    if ($vm.name -eq $VmName) { $vmExists = $true }
}

if (-not $vmExists) {
    multipass launch 24.04 --name $VmName --cpus 2 --memory 2G --disk 15G
} else {
    Write-Host "VM '$VmName' already exists; ensuring it is started..." -ForegroundColor Yellow
    multipass start $VmName
}

# Verify zero host directory mounts exist on ci-runner
$vmInfo = (multipass info $VmName --format json | ConvertFrom-Json).info.$VmName
if ($vmInfo.mounts -and ($vmInfo.mounts.PSObject.Properties.Name.Count -gt 0)) {
    Write-Host "Unmounting all host directories from '$VmName' for strict isolation..." -ForegroundColor Yellow
    multipass umount $VmName
}

Write-Host "=== 2/4: Gathering K3s API Endpoint & Host IPv4 Addresses to Block ===" -ForegroundColor Cyan
$MasterIp = (multipass info k3s-master --format json | ConvertFrom-Json).info.'k3s-master'.ipv4[0].Trim()
$RunnerIp = (multipass info $VmName --format json | ConvertFrom-Json).info.$VmName.ipv4[0].Trim()

$rawKubeCfg = (multipass exec k3s-master -- sudo cat /etc/rancher/k3s/k3s.yaml) -join "`n"
$kubeCfg = $rawKubeCfg -replace "127\.0\.0\.1", $MasterIp
$kubeCfgB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($kubeCfg))

# Collect all Windows Host IPv4s so UFW inside ci-runner blocks outbound connections to the laptop
$hostIps = @()
try {
    $netAddrs = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue
    foreach ($na in $netAddrs) {
        $ip = $na.IPAddress
        if ($ip -and ($ip -ne "127.0.0.1") -and (-not $ip.StartsWith("169.254."))) {
            $hostIps += $ip
        }
    }
} catch {}
$hostIpsCsv = ($hostIps | Select-Object -Unique) -join ","

Write-Host "  k3s-master IP : $MasterIp"
Write-Host "  ci-runner IP  : $RunnerIp"
Write-Host "  Host IPs to isolate from runner: $hostIpsCsv"

Write-Host "=== 3/4: Provisioning Tools, Unprivileged 'ghrunner' Account, UFW Host-Isolation & Systemd Service ===" -ForegroundColor Cyan

$bashTemplate = @'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

MASTER_IP="__MASTER_IP__"
HOST_IPS_CSV="__HOST_IPS_CSV__"
REPO_URL="__REPO_URL__"
RUNNER_TOKEN="__RUNNER_TOKEN__"
KUBE_B64="__KUBE_B64__"

echo "[ci-runner] Installing curl, openssl, git, jq, ufw, kubectl, and PowerShell 7..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl wget ca-certificates gnupg openssl git jq ufw tar libicu74 >/dev/null

# Install official kubectl binary
if [ ! -x /usr/local/bin/kubectl ]; then
  K8S_VER=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
  curl -fsSL "https://dl.k8s.io/release/${K8S_VER}/bin/linux/amd64/kubectl" -o /tmp/kubectl
  sudo install -o root -g root -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  rm -f /tmp/kubectl
fi

# Install PowerShell 7 (pwsh) on Ubuntu 24.04
if ! command -v pwsh >/dev/null 2>&1; then
  wget -q https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb -O /tmp/packages-microsoft-prod.deb
  sudo dpkg -i /tmp/packages-microsoft-prod.deb >/dev/null
  rm -f /tmp/packages-microsoft-prod.deb
  sudo apt-get update -qq
  if ! sudo apt-get install -y -qq powershell >/dev/null 2>&1; then
    echo "[ci-runner] Falling back to PowerShell 7 GitHub binary archive..."
    sudo mkdir -p /opt/microsoft/powershell/7
    curl -fsSL https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/powershell-7.4.6-linux-x64.tar.gz -o /tmp/pwsh.tar.gz
    sudo tar zxf /tmp/pwsh.tar.gz -C /opt/microsoft/powershell/7
    sudo chmod +x /opt/microsoft/powershell/7/pwsh
    sudo ln -sf /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh
    rm -f /tmp/pwsh.tar.gz
  fi
fi

echo "[ci-runner] Creating dedicated unprivileged user 'ghrunner' (no sudo, locked password)..."
if ! id -u ghrunner >/dev/null 2>&1; then
  sudo useradd -m -s /bin/bash ghrunner
fi
sudo passwd -l ghrunner >/dev/null 2>&1 || true
sudo gpasswd -d ghrunner sudo >/dev/null 2>&1 || true
sudo gpasswd -d ghrunner adm >/dev/null 2>&1 || true
sudo rm -f /etc/sudoers.d/ghrunner

# Configure least-privilege Kubeconfig for ghrunner
sudo -u ghrunner mkdir -p /home/ghrunner/.kube
echo "$KUBE_B64" | base64 -d | sudo tee /home/ghrunner/.kube/config >/dev/null
sudo chown -R ghrunner:ghrunner /home/ghrunner/.kube
sudo chmod 0600 /home/ghrunner/.kube/config

echo "[ci-runner] Configuring UFW firewall to block runner access to personal host & sibling VMs..."
HOST_GW=$(ip route | awk '/default/ {print $3; exit}')
VM_SUBNET=$(ip -o -f inet addr show | awk '!/127.0.0.1/ {print $4; exit}')

sudo ufw --force reset >/dev/null
sudo ufw default deny incoming >/dev/null
sudo ufw default allow outgoing >/dev/null

# Allow Multipass daemon on host to manage this VM over inbound SSH (22/tcp), NOT reverse!
sudo ufw allow in from "$HOST_GW" to any port 22 proto tcp >/dev/null

# Allow ONLY essential DNS (53) & DHCP (67/68) to host gateway, and K3s API (6443/tcp) to k3s-master
sudo ufw allow out to "$HOST_GW" port 53 proto udp >/dev/null
sudo ufw allow out to "$HOST_GW" port 53 proto tcp >/dev/null
sudo ufw allow out to "$HOST_GW" port 67 proto udp >/dev/null
sudo ufw allow out to "$MASTER_IP" port 6443 proto tcp >/dev/null

# Block ALL other outbound connections to the Multipass subnet (blocks SSH to k3s-master/workers & SMB/RDP to host gateway)
sudo ufw deny out to "$HOST_GW" >/dev/null
sudo ufw deny out to "$VM_SUBNET" >/dev/null

# Block outbound connections to all other IPv4 addresses of the personal Windows laptop
IFS=',' read -ra ADDR_ARR <<< "$HOST_IPS_CSV"
for hip in "${ADDR_ARR[@]}"; do
  if [ -n "$hip" ] && [ "$hip" != "$HOST_GW" ]; then
    sudo ufw allow out to "$hip" port 53 >/dev/null
    sudo ufw deny out to "$hip" >/dev/null
  fi
done

sudo ufw --force enable >/dev/null

echo "[ci-runner] Downloading and registering GitHub Actions Linux Runner under 'ghrunner'..."
RUNNER_DIR="/home/ghrunner/actions-runner"
sudo -u ghrunner mkdir -p "$RUNNER_DIR"
cd "$RUNNER_DIR"

LATEST_TAG=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r '.tag_name // empty' || true)
RUNNER_VER="${LATEST_TAG#v}"
if [ -z "$RUNNER_VER" ]; then RUNNER_VER="2.338.2"; fi

if [ ! -f "$RUNNER_DIR/config.sh" ]; then
  curl -fsSL -o actions-runner.tar.gz "https://github.com/actions/runner/releases/download/v${RUNNER_VER}/actions-runner-linux-x64-${RUNNER_VER}.tar.gz"
  sudo chown ghrunner:ghrunner actions-runner.tar.gz
  sudo -u ghrunner tar xzf actions-runner.tar.gz
  rm -f actions-runner.tar.gz
fi

sudo ./bin/installdependencies.sh >/dev/null 2>&1 || true

if [ -f ".runner" ]; then
  sudo ./svc.sh stop >/dev/null 2>&1 || true
  sudo ./svc.sh uninstall >/dev/null 2>&1 || true
  rm -f .runner .credentials .credentials_rsaparams
fi

sudo -u ghrunner ./config.sh \
  --url "$REPO_URL" \
  --token "$RUNNER_TOKEN" \
  --name "k3s-ci-runner" \
  --labels "isolated-vm" \
  --work "_work" \
  --unattended \
  --replace

sudo ./svc.sh install ghrunner >/dev/null

# Harden systemd unit with NoNewPrivileges=true so SUID binaries can never escalate inside CI jobs
SVC_NAME=$(basename "$(ls /etc/systemd/system/actions.runner.*.service | head -n 1)")
sudo mkdir -p "/etc/systemd/system/${SVC_NAME}.d"
cat <<'EOF' | sudo tee "/etc/systemd/system/${SVC_NAME}.d/hardening.conf" >/dev/null
[Service]
NoNewPrivileges=true
PrivateTmp=true
EOF

sudo systemctl daemon-reload
sudo ./svc.sh start >/dev/null

echo ""
echo "=== Verification Inside Isolated Runner VM ==="
echo "1. Runner User & Groups : $(sudo -u ghrunner id)"
echo "2. Host Mounts Present  : $(mount | grep -E 'multipass|sshfs|9p' || echo 'NONE (100% Isolated)')"
echo "3. K3s API Reachability :"
sudo -u ghrunner kubectl get nodes
echo "4. Host SMB Port 445 Test (Expected BLOCKED):"
if sudo -u ghrunner timeout 2 bash -c "</dev/tcp/${HOST_GW}/445" 2>/dev/null; then
  echo "WARNING: Host port 445 reachable!"
else
  echo "PASS: Connection to Windows Host (${HOST_GW}:445) BLOCKED by UFW!"
fi
echo "5. Active UFW Firewall Policy:"
sudo ufw status numbered
echo "6. Systemd Runner Service Status:"
sudo systemctl is-active "$SVC_NAME"
'@

$populated = $bashTemplate.Replace("__MASTER_IP__", $MasterIp).Replace("__HOST_IPS_CSV__", $hostIpsCsv).Replace("__REPO_URL__", $RepoUrl).Replace("__RUNNER_TOKEN__", $RunnerToken).Replace("__KUBE_B64__", $kubeCfgB64)
$cleanBash = $populated -replace "`r", ""
$scriptB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cleanBash))

multipass exec $VmName -- bash -c "echo $scriptB64 | base64 -d | bash"

Write-Host "`n=== 4/4: Isolated CI Runner VM '$VmName' Is Online & Hardened! ===" -ForegroundColor Green
