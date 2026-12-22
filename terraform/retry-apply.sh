#!/bin/bash
# Runs "terraform apply" again and again until Oracle has a free ARM machine, then sends a Telegram
# message. Stops on success, on any other error, and on Ctrl+C. Run it in the Terraform shell:
#   ./retry-apply.sh        waits about 5 minutes between two tries
#   ./retry-apply.sh 600    waits about 600 seconds
set -uo pipefail

wait_seconds=${1:-300}
if ! [[ $wait_seconds =~ ^[1-9][0-9]*$ ]]; then
  echo "Usage: $0 [seconds between two tries]" >&2
  exit 2
fi

# No capacity, too many requests, or a network error of the laptop
try_again='Out of (host )?capacity|TooManyRequests|429-|server misbehaving|no such host|i/o timeout|connection reset|connection refused|network is unreachable|TLS handshake timeout'

cd "$(dirname "$0")" || exit 1

# With the bot and to the users in .env. A failed message does not stop the script.
notify() {
  local token users user
  token=$(sed -n 's/^BOT_TOKEN=//p' .env 2>/dev/null | tr -d '"'"'"' \r')
  users=$(sed -n 's/^ALLOWED_USER_IDS=//p' .env 2>/dev/null | tr -d '"'"'"' \r')
  if [ -z "$token" ] || [ -z "$users" ]; then
    echo "=== No Telegram message: BOT_TOKEN or ALLOWED_USER_IDS is empty in .env." >&2
    return
  fi
  for user in ${users//,/ }; do
    curl -fsS -o /dev/null --max-time 20 --retry 3 "https://api.telegram.org/bot$token/sendMessage" \
      --data-urlencode "chat_id=$user" --data-urlencode "text=$1" ||
      echo "=== The Telegram message to $user failed." >&2
  done
}

output=$(mktemp) # goes away with the container
# During an apply, Terraform gets the Ctrl+C too and ends cleanly before this runs.
trap 'echo; echo "Stopped."; exit 130' INT TERM

attempt=0
while true; do
  attempt=$((attempt + 1))
  echo "=== Try $attempt, $(date '+%F %T %Z')"

  # tee -i ignores Ctrl+C, so that Terraform can still print while it ends.
  terraform apply -auto-approve -input=false 2>&1 | tee -i "$output"
  status=${PIPESTATUS[0]}

  if [ "$status" -eq 0 ]; then
    ip=$(terraform output -raw public_ip 2>/dev/null)
    echo "=== Done after $attempt tries, $(date '+%F %T %Z')"
    notify "OkuriPetti: the Oracle VM is there, after $attempt tries. IP address: ${ip:-unknown}. Next: ./deploy.sh in the Terraform shell."
    exit 0
  fi
  if ! grep -qE "$try_again" "$output"; then
    echo "=== Stopped: this error is not about capacity or the network, see above." >&2
    notify "OkuriPetti: retry-apply.sh stopped after $attempt tries, with an error that is not about capacity. See the Terraform shell."
    exit "$status"
  fi

  # Up to 20% longer, so that the tries are not at fixed times.
  pause=$((wait_seconds + RANDOM % (wait_seconds / 5 + 1)))
  echo "=== Not this time. Next try in $pause seconds, Ctrl+C stops."
  sleep "$pause"
done
