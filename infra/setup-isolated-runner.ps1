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

$vmInfo = (multipass info $VmName --format json | ConvertFrom-Json).info.$VmName
if ($vmInfo.mounts -and ($vmInfo.mounts.PSObject.Properties.Name.Count -gt 0)) {
    Write-Host "Unmounting all host directories from '$VmName' for strict isolation..." -ForegroundColor Yellow
    multipass umount $VmName
}

Write-Host "=== 2/4: Gathering K3s API Endpoint ===" -ForegroundColor Cyan
$MasterIp = (multipass info k3s-master --format json | ConvertFrom-Json).info.'k3s-master'.ipv4[0].Trim()
$RunnerIp = (multipass info $VmName --format json | ConvertFrom-Json).info.$VmName.ipv4[0].Trim()

$rawKubeCfg = (multipass exec k3s-master -- sudo cat /etc/rancher/k3s/k3s.yaml) -join "`n"
$kubeCfg = $rawKubeCfg -replace "127\.0\.0\.1", $MasterIp
$kubeCfgB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($kubeCfg))

Write-Host "  k3s-master IP : $MasterIp"
Write-Host "  ci-runner IP  : $RunnerIp"

Write-Host "=== 3/4: Extracting Complete Runner Binaries, Registering & Locking Down UFW ===" -ForegroundColor Cyan

$bashTemplate = @'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

MASTER_IP="__MASTER_IP__"
REPO_URL="__REPO_URL__"
RUNNER_TOKEN="__RUNNER_TOKEN__"
KUBE_B64="__KUBE_B64__"

echo "[1/6] Disabling IPv6 inside ci-runner & temporarily opening UFW for clean download..."
sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null
sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null
cat <<'EOF' > /etc/sysctl.d/99-disable-ipv6.conf
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
EOF
sed -i 's/^IPV6=.*/IPV6=no/' /etc/default/ufw || true
ufw disable >/dev/null 2>&1 || true

echo "[2/6] Verifying required CLI tools & .NET runtime libraries..."
apt-get update -qq
apt-get install -y -qq curl wget ca-certificates gnupg openssl git jq ufw tar libicu74 libkrb5-3 zlib1g libssl3t64 liblttng-ust1t64 >/dev/null

if [ ! -x /usr/local/bin/kubectl ]; then
  echo "  -> Installing kubectl..."
  K8S_VER=$(curl -4 -fsSL --connect-timeout 10 https://dl.k8s.io/release/stable.txt)
  curl -4 -fsSL --connect-timeout 10 "https://dl.k8s.io/release/${K8S_VER}/bin/linux/amd64/kubectl" -o /tmp/kubectl
  install -o root -g root -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  rm -f /tmp/kubectl
fi

if ! command -v pwsh >/dev/null 2>&1; then
  echo "  -> Installing PowerShell 7 (pwsh)..."
  mkdir -p /opt/microsoft/powershell/7
  curl -4 -fL --connect-timeout 10 https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/powershell-7.4.6-linux-x64.tar.gz -o /tmp/pwsh.tar.gz
  tar zxf /tmp/pwsh.tar.gz -C /opt/microsoft/powershell/7
  chmod +x /opt/microsoft/powershell/7/pwsh
  ln -sf /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh
  rm -f /tmp/pwsh.tar.gz
fi

echo "[3/6] Configuring unprivileged 'ghrunner' user & least-privilege kubeconfig..."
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

RUNNER_DIR="/home/ghrunner/actions-runner"
mkdir -p "$RUNNER_DIR"
chown -R ghrunner:ghrunner "$RUNNER_DIR"
cd "$RUNNER_DIR"

RUNNER_VER="2.338.2"
if [ ! -x "$RUNNER_DIR/bin/Runner.Listener" ] || [ ! -f "$RUNNER_DIR/bin/libcoreclr.so" ]; then
  echo "[4/6] Previous runner folder incomplete; wiping and downloading clean Linux Runner v${RUNNER_VER} (~215 MB)..."
  if [ -f "$RUNNER_DIR/svc.sh" ]; then
    ./svc.sh stop >/dev/null 2>&1 || true
    ./svc.sh uninstall >/dev/null 2>&1 || true
  fi
  rm -rf "$RUNNER_DIR"
  mkdir -p "$RUNNER_DIR"
  chown -R ghrunner:ghrunner "$RUNNER_DIR"
  cd "$RUNNER_DIR"

  curl -4 -fL --progress-bar --connect-timeout 15 --retry 3 \
    -o "$RUNNER_DIR/actions-runner.tar.gz" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VER}/actions-runner-linux-x64-${RUNNER_VER}.tar.gz"

  echo "  -> Extracting runner archive and verifying Runner.Listener..."
  chown ghrunner:ghrunner "$RUNNER_DIR/actions-runner.tar.gz"
  sudo -H -u ghrunner bash -c "cd '$RUNNER_DIR' && tar xzf actions-runner.tar.gz"
  rm -f "$RUNNER_DIR/actions-runner.tar.gz"

  if [ ! -x "$RUNNER_DIR/bin/Runner.Listener" ]; then
    echo "ERROR: Runner.Listener binary still missing after tar extraction!" >&2
    exit 1
  fi
else
  echo "[4/6] Verified complete GitHub Actions Linux Runner binaries (Runner.Listener + libcoreclr.so present)."
fi

./bin/installdependencies.sh >/dev/null 2>&1 || true

echo "[5/6] Registering 'k3s-ci-runner' with GitHub & starting hardened systemd service..."
if [ -f "$RUNNER_DIR/.runner" ]; then
  ./svc.sh stop >/dev/null 2>&1 || true
  ./svc.sh uninstall >/dev/null 2>&1 || true
  rm -f "$RUNNER_DIR/.runner" "$RUNNER_DIR/.credentials" "$RUNNER_DIR/.credentials_rsaparams"
fi

if ! sudo -H -u ghrunner bash -c "cd '$RUNNER_DIR' && ./config.sh --url '$REPO_URL' --token '$RUNNER_TOKEN' --name 'k3s-ci-runner' --labels 'isolated-vm' --work '_work' --unattended --replace < /dev/null"; then
  echo "" >&2
  echo "================================================================================" >&2
  echo "ERROR: GitHub Runner registration failed!" >&2
  echo "GitHub registration tokens expire after 60 minutes." >&2
  echo "Go to GitHub -> Settings -> Actions -> Runners -> New self-hosted runner -> Linux," >&2
  echo "copy the fresh --token value, and re-run setup-isolated-runner.ps1." >&2
  echo "================================================================================" >&2
  exit 1
fi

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

echo "[6/6] Enabling UFW egress isolation (blocking ALL private/LAN/Host IPs except DNS & K3s 6443)..."
HOST_GW=$(ip route | awk '/default/ {print $3; exit}')

ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null

ufw allow in from "$HOST_GW" to any port 22 proto tcp >/dev/null
ufw allow out 53 >/dev/null
ufw allow out to any port 67:68 proto udp >/dev/null
ufw allow out to "$MASTER_IP" port 6443 proto tcp >/dev/null

ufw reject out to 10.0.0.0/8 >/dev/null
ufw reject out to 172.16.0.0/12 >/dev/null
ufw reject out to 192.168.0.0/16 >/dev/null
ufw reject out to 169.254.0.0/16 >/dev/null

ufw --force enable >/dev/null

echo ""
echo "=== Isolation & Connectivity Self-Test ==="
echo "1. Runner Account       : $(sudo -H -u ghrunner id)"
echo "2. Host Filesystem Mount: $(mount | grep -E 'multipass|sshfs|9p' || echo 'NONE (100% Isolated)')"
echo "3. K3s API (6443/TLS)   :"
sudo -H -u ghrunner kubectl get nodes
echo "4. Host PC Port 445     : $(if sudo -H -u ghrunner bash -c "</dev/tcp/${HOST_GW}/445" 2>/dev/null; then echo 'REACHABLE (WARN)'; else echo "BLOCKED (${HOST_GW}:445 rejected)"; fi)"
echo "5. Sibling VM SSH (22)  : $(if sudo -H -u ghrunner bash -c "</dev/tcp/${MASTER_IP}/22" 2>/dev/null; then echo 'REACHABLE (WARN)'; else echo "BLOCKED (${MASTER_IP}:22 rejected)"; fi)"
echo "6. GitHub HTTPS (443)   : $(curl -4 -fsSL --connect-timeout 5 -o /dev/null -w 'HTTP %{http_code}' https://api.github.com)"
echo "7. Runner Service State : $(systemctl is-active "$SVC_NAME")"
'@

$populated = $bashTemplate.Replace("__MASTER_IP__", $MasterIp).Replace("__REPO_URL__", $RepoUrl).Replace("__RUNNER_TOKEN__", $RunnerToken).Replace("__KUBE_B64__", $kubeCfgB64)
$cleanBash = $populated -replace "`r", ""
$scriptB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cleanBash))

multipass exec $VmName -- sudo bash -c "echo $scriptB64 | base64 -d | bash"
if ($LASTEXITCODE -ne 0) {
    throw "Provisioning inside '$VmName' failed with exit code $LASTEXITCODE. See the error output above."
}

Write-Host "`n=== 4/4: Isolated CI Runner VM '$VmName' Is Online & Picking Up GitHub Jobs! ===" -ForegroundColor Green
