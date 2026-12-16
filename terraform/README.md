# Host OkuriPetti on Oracle Cloud Always Free

Terraform creates one free ARM VM with its network, and the VM sets itself up: Docker, the code, `.env`, `devices.yaml`, the Tailscale login and the three containers of `compose.yml`. Everything is in this folder, `terraform/`. Terraform itself runs in a container, so only Docker is needed on the laptop.

Oracle facts checked on 17 December 2026 against [Always Free Resources](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm).

| | Always Free | Used here |
| --- | --- | --- |
| Ampere A1 (ARM) | 2 OCPUs and 12 GB RAM in total. Older guides say 4 and 24. | 1 OCPU, 6 GB |
| Disk, boot volumes included | 200 GB in total | 100 GB |
| Outbound traffic | 10 TB a month | Each delivery to a device counts |

## 1. Prepare once

All commands here run on the laptop, in this folder. Keys are kept in `credentials/`, which Git ignores:

```bash
mkdir -p credentials
```

### 1.1 Oracle account

Sign up at [signup.cloud.oracle.com](https://signup.cloud.oracle.com). Choose the **home region** carefully: it cannot be changed, and Always Free VMs can only be created there.

### 1.2 Oracle API key

In the [console](https://cloud.oracle.com), open your profile, then **Tokens and Keys → Add API key** https://cloud.oracle.com/identity/domains/my-profile/auth-tokens . Download the private key and save it as `credentials/oci_api_key.pem`. The console then shows `user`, `fingerprint`, `tenancy` and `region`, which go into `terraform.tfvars` in step 1.6.

### 1.3 SSH key

For logging in to the VM:

```bash
ssh-keygen -t ed25519 -N "" -f credentials/vm_ssh_key
```

### 1.4 Deploy key

The repository is private and the VM has to read it:

```bash
ssh-keygen -t ed25519 -N "" -f credentials/git_deploy_key
```

Show the public key:

```bash
cat credentials/git_deploy_key.pub
```

Add that line on GitHub under **Repo Settings → Deploy keys → Add deploy key** of the repository, without write access.

### 1.5 Tailscale auth key

On the [Keys page](https://login.tailscale.com/admin/settings/keys), generate an auth key with the **same account as the devices that receive files**. Leave Reusable, Ephemeral and Tags off: Taildrop only works between devices of one user and not with tagged devices. The key works once, and goes into `terraform.tfvars` in the next step.

### 1.6 Settings

```bash
cp terraform.tfvars.example terraform.tfvars
```

Fill in `terraform.tfvars`:

| Name | Value |
| --- | --- |
| `tenancy_ocid` | `tenancy` from step 1.2 |
| `user_ocid` | `user` from step 1.2 |
| `fingerprint` | `fingerprint` from step 1.2 |
| `region` | `region` from step 1.2, must be the home region |
| `tailscale_auth_key` | The key from step 1.5 |

The sizes and other defaults are in `variables.tf`.

The VM gets its own `.env` and `devices.yaml` from this folder. Those in the project folder are for development, and the deploy does not use them.

```bash
cp ../.env.example .env
```

```bash
cp ../devices.example.yaml devices.yaml
```

Fill in both with the production values, as described in [the README of the project](../README.md#setup). Git ignores both. Create a separate bot for production with [@BotFather](https://t.me/BotFather): one bot token cannot serve two programs.

### 1.7 Terraform

Open a shell in its container. It sees only this folder:

```bash
docker compose run --rm --build terraform
```

In that shell, once:

```bash
terraform init
```

`exit` leaves the shell and removes the container. The state stays in this folder. All `terraform` commands below belong in this shell, all others on the laptop or the VM.

## 2. Deploy

Push your latest commits first, because the VM gets the code from GitHub. If production has the same bot token as the laptop, also stop the bot on the laptop with `docker compose -f ../compose.yml down`.

In the Terraform shell (`docker compose run --rm terraform` opens it again):

```bash
terraform apply
```

Terraform shows what it will create and asks before it does. The VM then needs some minutes to set itself up.

### Out of host capacity

This error means that the region has no free ARM machines at the moment. The network is already there, only the VM is missing. This script, in the Terraform shell, tries again until there is one:

```bash
./retry-apply.sh
```

- It waits about 5 minutes between two tries. For another time, give the seconds: `./retry-apply.sh 600`.
- It stops when the VM is there, on any other error, and on Ctrl+C.
- It does not ask before it changes something, so run `terraform apply` by hand once first and read what it will do.
- It can take hours or days. The laptop must stay awake and the shell open.

In a region with several availability domains, also try `availability_domain_number = 2` in `terraform.tfvars`.

## 3. Check

`apply` prints the SSH command, to run on the laptop in this folder. Show it again with:

```bash
terraform output ssh
```

On the VM, follow the setup until it says `OkuriPetti setup finished`:

```bash
sudo tail -n +1 -f /var/log/cloud-init-output.log
```

If it stopped with an error, fix the cause and run it again:

```bash
sudo bash /root/okuripetti-setup/setup.sh git@github.com:prasadvamer/OkuriPetti.git
```

Then, on the [Machines page](https://login.tailscale.com/admin/machines), open the menu of the new machine and choose **Disable key expiry**. Otherwise the login ends, after 180 days by default. If the laptop's old `okuripetti` is still in the list, the new one is called `okuripetti-1`, which does no harm.

Send `/devices` to the bot, then a small file, and deliver it. The log of the bot, in `~/OkuriPetti` on the VM:

```bash
docker compose logs -f bot
```

When deliveries are slow, check the path to the device. `via DERP` means that the traffic goes through a Tailscale relay, which is slower than a direct connection:

```bash
docker compose exec tailscale tailscale ping DEVICE_NAME
```

## Firewall

Only SSH (TCP 22) is open from outside. The bot asks Telegram for updates itself, and `compose.yml` publishes no ports. To allow only your own address, set `ssh_source_cidr` in `terraform.tfvars`. Do not use `ufw` on the VM: Oracle warns that it can stop the VM from booting.

## Secrets

`credentials/`, `.env`, `terraform.tfvars` and the state file `terraform.tfstate` contain secrets in plain text. The state also has the content of `.env` and the deploy key. Git ignores all of them, so keep your own copy: without the state, Terraform does not know the VM any more, and without `vm_ssh_key` you cannot log in to it.

## Update

The code, after a push from the laptop. On the VM:

```bash
cd ~/OkuriPetti && git pull && docker compose up -d --build
```

Terraform uses `.env` and `devices.yaml` only for a new VM. Later changes in the files of this folder are copied from the laptop, with the address from `terraform output public_ip`:

```bash
scp -i credentials/vm_ssh_key .env devices.yaml ubuntu@VM_IP:OkuriPetti/
```

A change in `devices.yaml` works at once. After a change in `.env`, run `docker compose up -d` on the VM.

The images of Telegram and Tailscale, now and then:

```bash
docker compose pull --ignore-buildable && docker compose build --pull && docker compose up -d && docker image prune -f
```

A restart loses the queue, so update when `/status` shows nothing running.

## When Oracle takes the VM back

Oracle may reclaim an Always Free VM that is idle. It is idle when, over 7 days, **all three** are below 20%: CPU (95th percentile), network, and memory. The three containers used about 130 MB together when idle, and 20% of 6 GB is about 1.2 GB, so this VM will often count as idle. A smaller `memory_gb` lowers the risk but is no guarantee.

To set everything up again, put a new Tailscale auth key in `terraform.tfvars` and run `apply`. If the VM is still there but broken, replace it, which deletes the kept files:

```bash
terraform apply -replace=oci_core_instance.vm
```

## Remove

```bash
terraform destroy
```

This deletes the VM with its disk and the network.
