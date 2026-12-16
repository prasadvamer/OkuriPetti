#!/bin/bash
# Runs "terraform apply" again and again until Oracle has a free ARM machine.
# Stops on success, on any other error, and on Ctrl+C. Run it in the Terraform shell:
#   ./retry-apply.sh        waits about 5 minutes between two tries
#   ./retry-apply.sh 600    waits about 600 seconds
set -uo pipefail

wait_seconds=${1:-300}
if ! [[ $wait_seconds =~ ^[1-9][0-9]*$ ]]; then
  echo "Usage: $0 [seconds between two tries]" >&2
  exit 2
fi

# No capacity, or too many requests
try_again='Out of (host )?capacity|TooManyRequests|429-'

cd "$(dirname "$0")" || exit 1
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
    echo "=== Done, $(date '+%F %T %Z')"
    exit 0
  fi
  if ! grep -qE "$try_again" "$output"; then
    echo "=== Stopped: this error is not about capacity, see above." >&2
    exit "$status"
  fi

  # Up to 20% longer, so that the tries are not at fixed times.
  pause=$((wait_seconds + RANDOM % (wait_seconds / 5 + 1)))
  echo "=== No capacity. Next try in $pause seconds, Ctrl+C stops."
  sleep "$pause"
done
