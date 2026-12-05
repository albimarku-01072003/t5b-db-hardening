param(
    [Parameter(Mandatory=$true, HelpMessage="Paste the Linux self-hosted runner registration token from GitHub Settings -> Actions -> Runners -> New self-hosted runner -> Linux")]
    [string]$RunnerToken,
    [string]$RepoUrl = "https://github.com/albimarku-01072003/t5b-db-hardening",
    [string]$VmName = "ci-runner"
)

$ErrorActionPreference = "Stop"

if ($RunnerToken -match "YOUR_LINUX_TOKEN") {
    throw "Please replace <YOUR_LINUX_TOKEN> with your actual GitHub Linux Runner registration token."
}

Write-Host "`n=== 1/4: Checking Isolated Multipass VM '$VmName' (Ubuntu 24.04 LTS, Zero Host Mounts) ===" -ForegroundColor Cyan
$existingList = (multipass list --format json | ConvertFrom-Json).list
$vmObj = $null
foreach ($vm in $existingList) {
    if ($vm.name -eq $VmName) { $vmObj = $vm }
}

if ($null -eq $vmObj) {
    multipass launch 24.04 --name $VmName --cpus 2 --memory 2G --disk 15G
} elseif ($vmObj.state -ne "Running") {
    Write-Host "Starting stopped VM '$VmName'..." -ForegroundColor Yellow
    multipass start $VmName
} else {
    Write-Host "VM '$VmName' is already Running." -ForegroundColor Green
}

# Enforce zero host directory mounts on ci-runner
$vmInfo = (multipass info $VmName --format json | ConvertFrom-Json).info.$VmName
if ($vmInfo.mounts -and ($vmInfo.mounts.PSObject.Properties.Name.Count -gt 0)) {
    Write-Host "Unmounting all host directories from '$VmName' for strict isolation..." -ForegroundColor Yellow
    multipass umount $VmName
}

Write-Host "=== 2/4: Gathering K3s API Endpoint & Host IPv4 Addresses to Isolate ===" -ForegroundColor Cyan
$MasterIp = (multipass info k3s-master --format json | ConvertFrom-Json).info.'k3s-master'.ipv4[0].Trim()
$RunnerIp = (multipass info $VmName --format json | ConvertFrom-Json).info.$VmName.ipv4[0].Trim()

$rawKubeCfg = (multipass exec k3s-master -- sudo cat /etc/rancher/k3s/k3s.yaml) -join "`n"
$kubeCfg = $rawKubeCfg -replace "127\.0\.0\.1", $MasterIp
$kubeCfgB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($kubeCfg))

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
Write-Host "  Blocked Host IPs: $hostIpsCsv"

Write-Host "=== 3/4: Provisioning Tools, Unprivileged 'ghrunner' Account, UFW Host-Isolation & Systemd Service ===" -ForegroundColor Cyan

$bashTemplate = @'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

MASTER_IP="__MASTER_IP__"
HOST_IPS_CSV="__HOST_IPS_CSV__"
REPO_URL="__REPO_URL__"
RUNNER_TOKEN="__RUNNER_TOKEN__"
KUBE_B64="__KUBE_B64__"

echo "[ci-runner] Ensuring curl, openssl, git, jq, ufw, kubectl, and PowerShell 7 are installed..."
apt-get update -qq
apt-get install -y -qq curl wget ca-certificates gnupg openssl git jq ufw tar libicu74 libkrb5-3 zlib1g >/dev/null

if [ ! -x /usr/local/bin/kubectl ]; then
  K8S_VER=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
  curl -fsSL "https://dl.k8s.io/release/${K8S_VER}/bin/linux/amd64/kubectl" -o /tmp/kubectl
  install -o root -g root -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  rm -f /tmp/kubectl
fi

if ! command -v pwsh >/dev/null 2>&1; then
  wget -q https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb -O /tmp/packages-microsoft-prod.deb
  dpkg -i /tmp/packages-microsoft-prod.deb >/dev/null
  rm -f /tmp/packages-microsoft-prod.deb
  apt-get update -qq
  if ! apt-get install -y -qq powershell >/dev/null 2>&1; then
    mkdir -p /opt/microsoft/powershell/7
    curl -fsSL https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/powershell-7.4.6-linux-x64.tar.gz -o /tmp/pwsh.tar.gz
    tar zxf /tmp/pwsh.tar.gz -C /opt/microsoft/powershell/7
    chmod +x /opt/microsoft/powershell/7/pwsh
    ln -sf /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh
    rm -f /tmp/pwsh.tar.gz
  fi
fi

echo "[ci-runner] Configuring dedicated unprivileged user 'ghrunner' (no sudo, locked password)..."
if ! id -u ghrunner >/dev/null 2>&1; then
  useradd -m -s /bin/bash ghrunner
fi
passwd -l ghrunner >/dev/null 2>&1 || true
gpasswd -d ghrunner sudo >/dev/null 2>&1 || true
gpasswd -d ghrunner adm >/dev/null 2>&1 || true
rm -f /etc/sudoers.d/ghrunner

mkdir -p /home/ghrunner/.kube
echo "$KUBE_B64" | base64 -d > /home/ghrunner/.kube/config
chown -R ghrunner:ghrunner /home/ghrunner/.kube
chmod 0600 /home/ghrunner/.kube/config

echo "[ci-runner] Applying UFW firewall rules blocking runner access to host PC & sibling VMs..."
HOST_GW=$(ip route | awk '/default/ {print $3; exit}')
VM_CIDR=$(ip route | awk '/proto kernel/ {print $1; exit}')

ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null

# Allow Multipass daemon on host to manage this VM over inbound SSH (22/tcp)
ufw allow in from "$HOST_GW" to any port 22 proto tcp >/dev/null

# Allow ONLY DNS (53), DHCP (67), and K3s API (6443/tcp on k3s-master) inside local networks
ufw allow out to "$HOST_GW" port 53 proto udp >/dev/null
ufw allow out to "$HOST_GW" port 53 proto tcp >/dev/null
ufw allow out to any port 67 proto udp >/dev/null
ufw allow out to "$MASTER_IP" port 6443 proto tcp >/dev/null

# Deny ALL other outbound traffic to host gateway & Multipass VM subnet (blocks SMB/RDP/SSH)
ufw deny out to "$HOST_GW" >/dev/null
ufw deny out to "$VM_CIDR" >/dev/null

# Deny outbound traffic to all other IPv4 interfaces of the personal laptop
IFS=',' read -ra ADDR_ARR <<< "$HOST_IPS_CSV"
for hip in "${ADDR_ARR[@]}"; do
  if [ -n "$hip" ] && [ "$hip" != "$HOST_GW" ]; then
    ufw allow out to "$hip" port 53 >/dev/null
    ufw deny out to "$hip" >/dev/null
  fi
done

ufw --force enable >/dev/null

echo "[ci-runner] Downloading and registering GitHub Actions Linux Runner under 'ghrunner'..."
RUNNER_DIR="/home/ghrunner/actions-runner"
mkdir -p "$RUNNER_DIR"
chown -R ghrunner:ghrunner "$RUNNER_DIR"
cd "$RUNNER_DIR"

LATEST_TAG=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r '.tag_name // empty' || true)
RUNNER_VER="${LATEST_TAG#v}"
if [ -z "$RUNNER_VER" ]; then RUNNER_VER="2.338.2"; fi

if [ ! -f "$RUNNER_DIR/config.sh" ]; then
  curl -fsSL -o "$RUNNER_DIR/actions-runner.tar.gz" "https://github.com/actions/runner/releases/download/v${RUNNER_VER}/actions-runner-linux-x64-${RUNNER_VER}.tar.gz"
  chown ghrunner:ghrunner "$RUNNER_DIR/actions-runner.tar.gz"
  sudo -H -u ghrunner bash -c "cd '$RUNNER_DIR' && tar xzf actions-runner.tar.gz"
  rm -f "$RUNNER_DIR/actions-runner.tar.gz"
fi

./bin/installdependencies.sh >/dev/null 2>&1 || true

if [ -f "$RUNNER_DIR/.runner" ]; then
  ./svc.sh stop >/dev/null 2>&1 || true
  ./svc.sh uninstall >/dev/null 2>&1 || true
  rm -f "$RUNNER_DIR/.runner" "$RUNNER_DIR/.credentials" "$RUNNER_DIR/.credentials_rsaparams"
fi

sudo -H -u ghrunner bash -c "cd '$RUNNER_DIR' && ./config.sh --url '$REPO_URL' --token '$RUNNER_TOKEN' --name 'k3s-ci-runner' --labels 'isolated-vm' --work '_work' --unattended --replace"

./svc.sh install ghrunner >/dev/null

SVC_NAME=$(basename "$(ls /etc/systemd/system/actions.runner.*.service | head -n 1)")
mkdir -p "/etc/systemd/system/${SVC_NAME}.d"
cat <<'EOF' > "/etc/systemd/system/${SVC_NAME}.d/hardening.conf"
[Service]
NoNewPrivileges=true
PrivateTmp=true
EOF

systemctl daemon-reload
./svc.sh start >/dev/null

echo ""
echo "=== Verification Inside Isolated Runner VM ==="
echo "1. Runner User & Groups : $(sudo -H -u ghrunner id)"
echo "2. Host Mounts Present  : $(mount | grep -E 'multipass|sshfs|9p' || echo 'NONE (100% Isolated)')"
echo "3. K3s API Reachability :"
sudo -H -u ghrunner kubectl get nodes
echo "4. Host SMB Port 445 Test (Expected BLOCKED):"
if sudo -H -u ghrunner timeout 2 bash -c "</dev/tcp/${HOST_GW}/445" 2>/dev/null; then
  echo "WARNING: Host port 445 reachable!"
else
  echo "PASS: Outbound connection to Host (${HOST_GW}:445) BLOCKED by UFW!"
fi
echo "5. Sibling VM SSH Port 22 Test (Expected BLOCKED):"
if sudo -H -u ghrunner timeout 2 bash -c "</dev/tcp/${MASTER_IP}/22" 2>/dev/null; then
  echo "WARNING: Sibling VM SSH reachable!"
else
  echo "PASS: Outbound SSH to k3s-master (${MASTER_IP}:22) BLOCKED by UFW!"
fi
echo "6. Systemd Runner Service Status: $(systemctl is-active "$SVC_NAME")"
'@

$populated = $bashTemplate.Replace("__MASTER_IP__", $MasterIp).Replace("__HOST_IPS_CSV__", $hostIpsCsv).Replace("__REPO_URL__", $RepoUrl).Replace("__RUNNER_TOKEN__", $RunnerToken).Replace("__KUBE_B64__", $kubeCfgB64)
$cleanBash = $populated -replace "`r", ""
$scriptB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cleanBash))

multipass exec $VmName -- sudo bash -c "echo $scriptB64 | base64 -d | bash"

Write-Host "`n=== 4/4: Isolated CI Runner VM '$VmName' Is Registered, Hardened & Running! ===" -ForegroundColor Green
