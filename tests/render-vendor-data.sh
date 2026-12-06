#!/usr/bin/env bash
# Renders every config's vendor snippet with a dummy key and checks it: valid
# YAML, every runcmd entry a plain string (cloud-init rejects anything else), the personal account created first in runcmd, the config's own
# commands kept after it in order. Needs mikefarah yq.
set -euo pipefail
cd "$(dirname "$0")/.."
key=$(mktemp); trap 'rm -f "$key"' EXIT
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyOnly test@example" > "$key"
fail=0
for conf in *-cloud.conf; do
    # Each config in a fresh bash, as the Makefile runs the script per config.
    out=$(bash -c 'source ./import-cloud-template.sh; PERSONAL_USER=someone; source "$1"; PERSONAL_SSH_KEY="$2" render_vendor_data' _ "$conf" "$key")
    orig=$(bash -c 'source ./import-cloud-template.sh; PERSONAL_USER=someone; source "$1"; printf "%s\n" "$CLOUD_INIT_CONFIG"' _ "$conf" | yq -o=json '.runcmd')
    got=$(printf '%s\n' "$out" | yq -o=json '.runcmd') || { echo "FAIL $conf: invalid YAML"; fail=1; continue; }
    first=$(printf '%s\n' "$got" | yq -r '.[0]')
    rest=$(printf '%s\n' "$got" | yq -o=json '.[8:]')
    if [[ "$(printf '%s\n' "$got" | yq '[.[] | type == "!!str"] | all')" != "true" ]]; then
        echo "FAIL $conf: a runcmd entry is not a plain command (YAML read it as a mapping or list)"; fail=1
    elif [[ "$first" != *"useradd --create-home --shell /bin/bash someone"* ]]; then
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
