#!/bin/bash
# Runs on the VM as root, started by deploy.sh, which copies the files next to it.
# Installs OkuriPetti the first time, and updates the code and the settings after that.
set -euo pipefail

repo_url=$1
setup_dir=$(dirname "$(readlink -f "$0")")
app=/home/ubuntu/OkuriPetti
export DEBIAN_FRONTEND=noninteractive
# A new VM updates itself at first. Wait for that instead of failing on the lock.
apt_wait=(-o DPkg::Lock::Timeout=900)

# Docker, from https://docs.docker.com/engine/install/ubuntu/
apt-get "${apt_wait[@]}" update
apt-get "${apt_wait[@]}" install -y ca-certificates curl git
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
apt-get "${apt_wait[@]}" update
apt-get "${apt_wait[@]}" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
usermod -aG docker ubuntu

# The code. The host key is the one on https://api.github.com/meta
install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
install -m 600 -o ubuntu -g ubuntu "$setup_dir/deploy_key" /home/ubuntu/.ssh/id_ed25519
echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > /home/ubuntu/.ssh/known_hosts
chown ubuntu:ubuntu /home/ubuntu/.ssh/known_hosts
if [ -d "$app/.git" ]; then
  sudo -u ubuntu -H git -C "$app" pull --ff-only
else
  sudo -u ubuntu -H git clone "$repo_url" "$app"
fi

install -m 600 -o ubuntu -g ubuntu "$setup_dir/env" "$app/.env"
install -m 644 -o ubuntu -g ubuntu "$setup_dir/devices.yaml" "$app/devices.yaml"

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
