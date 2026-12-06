#!/usr/bin/env bash
# Renders every config's vendor snippet with a dummy key and checks it: valid
# YAML, the Ansible account created first in runcmd, the config's own
# commands kept after it in order. Needs mikefarah yq.
set -euo pipefail
cd "$(dirname "$0")/.."
key=$(mktemp); trap 'rm -f "$key"' EXIT
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyOnly test@example" > "$key"
fail=0
for conf in *-cloud.conf; do
    # Each config in a fresh bash, as the Makefile runs the script per config.
    out=$(bash -c 'source ./import-cloud-template.sh; source "$1"; ANSIBLE_USER=ansible ANSIBLE_SSH_KEY="$2" render_vendor_data' _ "$conf" "$key")
    orig=$(bash -c 'source "$1"; printf "%s\n" "$CLOUD_INIT_CONFIG"' _ "$conf" | yq -o=json '.runcmd')
    got=$(printf '%s\n' "$out" | yq -o=json '.runcmd') || { echo "FAIL $conf: invalid YAML"; fail=1; continue; }
    first=$(printf '%s\n' "$got" | yq -r '.[0]')
    rest=$(printf '%s\n' "$got" | yq -o=json '.[8:]')
    if [[ "$first" != *"useradd --create-home --shell /bin/bash ansible"* ]]; then
        echo "FAIL $conf: runcmd does not start with the account"; fail=1
    elif [[ "$(yq -o=json -I0 <<<"$rest")" != "$(yq -o=json -I0 <<<"$orig")" ]]; then
        echo "FAIL $conf: the config's own runcmd changed"; fail=1
    elif [[ "$(head -n1 <<<"$out")" != "#cloud-config" ]]; then
        echo "FAIL $conf: first line is not #cloud-config"; fail=1
    else
        echo "ok   $conf"
    fi
done
exit "$fail"
