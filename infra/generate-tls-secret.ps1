$ErrorActionPreference = "Stop"

$hasLocalOpenSsl = $null -ne (Get-Command openssl -ErrorAction SilentlyContinue)
$onLinux = ($PSVersionTable.Platform -eq "Unix")

if ($onLinux -or $hasLocalOpenSsl) {
    $localBash = @'
set -euo pipefail
WORKDIR=$(mktemp -d)
cd "$WORKDIR"

cat > ca-ext.cnf <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = T5B-Lab-CA
O = MSc-Cybersecurity-Lab
[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

openssl req -new -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout ca-key.pem -out cacert.pem -config ca-ext.cnf >/dev/null 2>&1

openssl req -new -nodes -newkey rsa:2048 \
  -keyout server-key.pem -out server-req.pem \
  -subj "/CN=db-server/O=MSc-Cybersecurity-Lab" >/dev/null 2>&1

cat > server-ext.cnf <<'EOF'
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:postgres-svc,DNS:mysql-svc,DNS:localhost,IP:127.0.0.1
EOF

openssl x509 -req -in server-req.pem -days 365 \
  -CA cacert.pem -CAkey ca-key.pem -CAcreateserial \
  -out server-cert.pem -extfile server-ext.cnf >/dev/null 2>&1

openssl req -new -nodes -newkey rsa:2048 \
  -keyout client-key.pem -out client-req.pem \
  -subj "/CN=benchuser/O=MSc-Cybersecurity-Lab" >/dev/null 2>&1

cat > client-ext.cnf <<'EOF'
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = clientAuth
EOF

openssl x509 -req -in client-req.pem -days 365 \
  -CA cacert.pem -CAkey ca-key.pem -CAcreateserial \
  -out client-cert.pem -extfile client-ext.cnf >/dev/null 2>&1

chmod 0644 cacert.pem server-cert.pem client-cert.pem server-key.pem client-key.pem

kubectl create namespace db-hardened --dry-run=client -o yaml | kubectl apply -f -
kubectl -n db-hardened delete secret db-tls-certs db-credentials --ignore-not-found

kubectl -n db-hardened create secret generic db-tls-certs \
  --from-file=cacert.pem="$WORKDIR/cacert.pem" \
  --from-file=server-cert.pem="$WORKDIR/server-cert.pem" \
  --from-file=server-key.pem="$WORKDIR/server-key.pem" \
  --from-file=client-cert.pem="$WORKDIR/client-cert.pem" \
  --from-file=client-key.pem="$WORKDIR/client-key.pem"

kubectl -n db-hardened create secret generic db-credentials \
  --from-literal=pg-admin-user=pgadmin \
  --from-literal=pg-admin-password=SynthPgAdmin_2026! \
  --from-literal=app-user=benchuser \
  --from-literal=app-password=SynthLabPass_2026! \
  --from-literal=mysql-root-password=SynthRootPass_2026!

rm -rf "$WORKDIR"
'@
    $cleanLocal = $localBash -replace "`r", ""
    $cleanLocal | bash
    Write-Host "Provisioned db-tls-certs and db-credentials Secrets via local OpenSSL + kubectl." -ForegroundColor Green
} else {
    # Fallback when run manually from Windows without local OpenSSL
    $vmBash = @'
set -euo pipefail
WORKDIR=/tmp/t5b-tls
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cd "$WORKDIR"

cat > ca-ext.cnf <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = T5B-Lab-CA
O = MSc-Cybersecurity-Lab
[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

openssl req -new -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout ca-key.pem -out cacert.pem -config ca-ext.cnf >/dev/null 2>&1

openssl req -new -nodes -newkey rsa:2048 \
  -keyout server-key.pem -out server-req.pem \
  -subj "/CN=db-server/O=MSc-Cybersecurity-Lab" >/dev/null 2>&1

cat > server-ext.cnf <<'EOF'
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:postgres-svc,DNS:mysql-svc,DNS:localhost,IP:127.0.0.1
EOF

openssl x509 -req -in server-req.pem -days 365 \
  -CA cacert.pem -CAkey ca-key.pem -CAcreateserial \
  -out server-cert.pem -extfile server-ext.cnf >/dev/null 2>&1

openssl req -new -nodes -newkey rsa:2048 \
  -keyout client-key.pem -out client-req.pem \
  -subj "/CN=benchuser/O=MSc-Cybersecurity-Lab" >/dev/null 2>&1

cat > client-ext.cnf <<'EOF'
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = clientAuth
EOF

openssl x509 -req -in client-req.pem -days 365 \
  -CA cacert.pem -CAkey ca-key.pem -CAcreateserial \
  -out client-cert.pem -extfile client-ext.cnf >/dev/null 2>&1

chmod 0644 cacert.pem server-cert.pem client-cert.pem server-key.pem client-key.pem

sudo kubectl create namespace db-hardened --dry-run=client -o yaml | sudo kubectl apply -f -
sudo kubectl -n db-hardened delete secret db-tls-certs db-credentials --ignore-not-found

sudo kubectl -n db-hardened create secret generic db-tls-certs \
  --from-file=cacert.pem="$WORKDIR/cacert.pem" \
  --from-file=server-cert.pem="$WORKDIR/server-cert.pem" \
  --from-file=server-key.pem="$WORKDIR/server-key.pem" \
  --from-file=client-cert.pem="$WORKDIR/client-cert.pem" \
  --from-file=client-key.pem="$WORKDIR/client-key.pem"

sudo kubectl -n db-hardened create secret generic db-credentials \
  --from-literal=pg-admin-user=pgadmin \
  --from-literal=pg-admin-password=SynthPgAdmin_2026! \
  --from-literal=app-user=benchuser \
  --from-literal=app-password=SynthLabPass_2026! \
  --from-literal=mysql-root-password=SynthRootPass_2026!

rm -rf "$WORKDIR"
'@
    $cleanScript = $vmBash -replace "`r", ""
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cleanScript))
    multipass exec k3s-master -- bash -c "echo $b64 | base64 -d | bash"
    Write-Host "Provisioned db-tls-certs and db-credentials Secrets via k3s-master." -ForegroundColor Green
}
