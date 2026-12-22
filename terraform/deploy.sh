#!/bin/bash
# Installs OkuriPetti on the VM that Terraform created, or updates it. Run it in the Terraform shell:
#   ./deploy.sh
# It copies .env, devices.yaml and the deploy key from this folder and runs setup.sh on the VM.
# Run it again after a change in .env or devices.yaml, or after a push. A restart loses the queue.
set -euo pipefail
cd "$(dirname "$0")"

for file in .env devices.yaml credentials/vm_ssh_key credentials/git_deploy_key; do
  [ -f "$file" ] || { echo "Missing $file, see README.md." >&2; exit 1; }
done

ip=$(terraform output -raw public_ip)
repo_url=$(terraform output -raw repo_ssh_url)
ssh=(ssh -i credentials/vm_ssh_key -o UserKnownHostsFile=credentials/known_hosts
  -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ubuntu@$ip")

echo "Waiting for SSH on $ip ..."
for try in $(seq 30); do
  "${ssh[@]}" true 2>/dev/null && break
  [ "$try" -eq 30 ] && { echo "No SSH after 5 minutes." >&2; exit 1; }
  sleep 10
done
# A new VM finishes its own first boot first.
"${ssh[@]}" 'cloud-init status --wait >/dev/null || true'

# The Tailscale key is not saved anywhere. Once the VM is logged in, it is not needed again.
setup_dir=/root/okuripetti-setup
if "${ssh[@]}" 'sudo docker compose -f ~/OkuriPetti/compose.yml exec -T tailscale tailscale status' >/dev/null 2>&1; then
  ts_key=
  echo "Tailscale is logged in already."
else
  read -rsp "Tailscale auth key (see README.md): " ts_key
  echo
  [ -n "$ts_key" ] || { echo "The VM is not in Tailscale yet, so the key is needed." >&2; exit 1; }
fi

# Files for setup.sh, in a folder that only this user can read
stage=$(mktemp -d) # goes away with the container
cp setup.sh "$stage/setup.sh"
cp .env "$stage/env"
cp devices.yaml "$stage/devices.yaml"
cp credentials/git_deploy_key "$stage/deploy_key"
[ -z "$ts_key" ] || (umask 077 && printf '%s' "$ts_key" > "$stage/ts_auth_key")

echo "Copying the files ..."
tar -C "$stage" -cf - . | "${ssh[@]}" \
  "sudo install -d -m 700 $setup_dir && sudo rm -f $setup_dir/ts_auth_key && sudo tar -xf - --no-same-owner -C $setup_dir && sudo chmod 600 $setup_dir/*"

echo "Running setup.sh on the VM ..."
"${ssh[@]}" "sudo bash $setup_dir/setup.sh $repo_url"
