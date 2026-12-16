#!/bin/bash
# Runs once on the new VM, as root, started by cloud-init. When something fails, it can be run again:
#   sudo bash /root/okuripetti-setup/setup.sh REPO_SSH_URL
set -euo pipefail

repo_url=$1
setup_dir=$(dirname "$(readlink -f "$0")")
app=/home/ubuntu/OkuriPetti
export DEBIAN_FRONTEND=noninteractive

# Docker, from https://docs.docker.com/engine/install/ubuntu/
apt-get update
apt-get install -y ca-certificates curl git
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --retry 5 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
cat > /etc/apt/sources.list.d/docker.sources <<END
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
END
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
usermod -aG docker ubuntu

# The code. The host key is the one on https://api.github.com/meta
install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
install -m 600 -o ubuntu -g ubuntu "$setup_dir/deploy_key" /home/ubuntu/.ssh/id_ed25519
echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > /home/ubuntu/.ssh/known_hosts
chown ubuntu:ubuntu /home/ubuntu/.ssh/known_hosts
[ -d "$app/.git" ] || sudo -u ubuntu -H git clone "$repo_url" "$app"

# Only the first time, so that a second run keeps later changes
[ -f "$app/.env" ] || install -m 600 -o ubuntu -g ubuntu "$setup_dir/env" "$app/.env"
[ -f "$app/devices.yaml" ] || install -m 644 -o ubuntu -g ubuntu "$setup_dir/devices.yaml" "$app/devices.yaml"

cd "$app"
docker compose up -d --build

# Log in to Tailscale. The login stays in the volume ts-state, the key is not needed again.
if [ -f "$setup_dir/ts_auth_key" ]; then
  for _ in $(seq 30); do
    docker compose exec -T tailscale test -S /var/run/tailscale/tailscaled.sock && break
    sleep 2
  done
  docker compose exec -T tailscale tailscale up --hostname=okuripetti --timeout=60s \
    --auth-key="$(cat "$setup_dir/ts_auth_key")"
  rm "$setup_dir/ts_auth_key"
fi

echo "OkuriPetti setup finished"
