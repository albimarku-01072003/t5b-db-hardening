multipass launch 24.04 --name k3s-master  --cpus 2 --memory 2G --disk 15G
multipass launch 24.04 --name k3s-worker1 --cpus 2 --memory 3G --disk 15G
multipass launch 24.04 --name k3s-worker2 --cpus 2 --memory 3G --disk 15G

multipass exec k3s-master -- bash -c "curl -sfL https://get.k3s.io | sh -"
$MASTER_IP = (multipass info k3s-master --format json | ConvertFrom-Json).info.'k3s-master'.ipv4[0]
$TOKEN = (multipass exec k3s-master -- sudo cat /var/lib/rancher/k3s/server/node-token).Trim()

multipass exec k3s-worker1 -- bash -c "curl -sfL https://get.k3s.io | K3S_URL=https://${MASTER_IP}:6443 K3S_TOKEN=${TOKEN} sh -"
multipass exec k3s-worker2 -- bash -c "curl -sfL https://get.k3s.io | K3S_URL=https://${MASTER_IP}:6443 K3S_TOKEN=${TOKEN} sh -"
