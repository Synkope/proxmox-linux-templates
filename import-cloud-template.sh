#!/bin/bash
# Purpose: Download images and create Proxmox VM templates with cloud-init configuration
#
# The script converges on the desired state: it is safe to run repeatedly.
#   - Template missing            -> create it
#   - Template up to date         -> do nothing (no download, no rebuild)
#   - Template out of date        -> build a staging VM, then swap it in
# "Out of date" means the fingerprint stored in the template's tags differs from
# the fingerprint computed from the upstream image checksum, the config file and
# the settings below.

set -eo pipefail

STORAGE=${STORAGE:-"local-zfs"}
# PVE's cloud-init user: the automation account (passwordless sudo from the
# distro's default-user settings), logging in only with its own key.
CI_USER=${CI_USER:-ansible}
SSH_KEY=${SSH_KEY:-"${HOME}/.ssh/ansible_ed25519.pub"}
SNIPPETS_DIR=${SNIPPETS_DIR:-"/var/lib/vz/snippets"}
# Personal account every clone also gets on first boot (passwordless sudo,
# your own key), for logging in by hand. PERSONAL_USER= (empty) leaves it out.
PERSONAL_USER=${PERSONAL_USER-${USER}}
PERSONAL_SSH_KEY=${PERSONAL_SSH_KEY:-"${HOME}/.ssh/id_ed25519.pub"}
# update (default): rebuild only when out of date; skip: never touch an existing
# VMID; force: always rebuild
DELETION_MODE=${DELETION_MODE:-"update"}
REFRESH=${REFRESH:-"false"}

# VM memory: the maximum, and the balloon floor Proxmox may shrink a clone to
# when the host is short of RAM (see README, "Memory Ballooning"). 0 disables
# ballooning, so the VM always has all of its memory.
VM_MEMORY_MB=8192
BALLOON_MB=${BALLOON_MB:-2048}

# Bump when the VM hardware/settings applied in build_vm change, so existing
# templates are recognised as out of date and rebuilt.
SPEC_VERSION=2

IMAGE_PREEXISTED=false
EXPECTED_HASH=""
FINGERPRINT=""
CREATED_VMIDS=()
KEEP_VMID=""

cleanup() {
    local exit_code=$?
    [[ $exit_code -eq 0 ]] && return
    echo "Error occurred, cleaning up..."
    if [[ "$IMAGE_PREEXISTED" == "false" && -n "$IMAGE_NAME" ]]; then
        rm -f "$IMAGE_NAME"
    fi
    local id
    for id in "${CREATED_VMIDS[@]}"; do
        if [[ "$id" == "$KEEP_VMID" ]]; then
            echo "Keeping staging VM $id: the previous template was already removed."
            echo "Recover with: sudo qm clone $id $VMID --full --name $VM_NAME"
            continue
        fi
        sudo qm destroy "$id" --destroy-unreferenced-disks 2>/dev/null || true
        sudo rm -f "${SNIPPETS_DIR}/${id}.yaml"
    done
}

parse_args() {
    while [[ "$#" -gt 0 ]]; do
        case $1 in
            -c)
                if [[ -z "$2" ]]; then
                    echo "Error: Missing config file parameter."
                    exit 1
                elif [[ -f "$2" ]]; then
                    # shellcheck source=/dev/null
                    source "$2"
                    shift
                else
                    echo "Error: Invalid or missing config file."
                    exit 1
                fi
                ;;
            --force)    DELETION_MODE="force" ;;
            --skip)     DELETION_MODE="skip" ;;
            --update)   DELETION_MODE="update" ;;
            --refresh)  REFRESH="true" ;;
            *)
                echo "Usage: $0 [-c config_file] [--update|--skip|--force] [--refresh]"
                echo "Config file must define: OS_NAME, OS_VERSION, IMAGE_NAME, DOWNLOAD_URL, VMID, IMAGE_SIZE, CLOUD_INIT_CONFIG, CHECKSUM_URL"
                echo "  --update:  Rebuild only if the template is out of date (default)"
                echo "  --skip:    Leave any existing VM/template untouched"
                echo "  --force:   Always delete and rebuild the template"
                echo "  --refresh: Re-download image even if cached"
                exit 1
                ;;
        esac
        shift
    done
}

validate_config() {
    local required_vars=("OS_NAME" "OS_VERSION" "IMAGE_NAME" "IMAGE_SIZE" "DOWNLOAD_URL" "VMID" "CLOUD_INIT_CONFIG" "CHECKSUM_URL")
    for var in "${required_vars[@]}"; do
        if [[ -z "${!var}" ]]; then
            echo "Error: $var must be set in config file"
            exit 1
        fi
    done
    if [[ ! -f "$SSH_KEY" ]]; then
        echo "Error: SSH key not found: $SSH_KEY"
        exit 1
    fi
    if [[ -n "$PERSONAL_USER" ]]; then
        if [[ ! "$PERSONAL_USER" =~ ^[a-z_][a-z0-9_-]*$ || "$PERSONAL_USER" == "$CI_USER" ]]; then
            echo "Error: PERSONAL_USER must be a valid name other than CI_USER ($CI_USER): $PERSONAL_USER"
            exit 1
        fi
        if [[ ! -f "$PERSONAL_SSH_KEY" ]]; then
            echo "Error: personal SSH key not found: $PERSONAL_SSH_KEY (or set PERSONAL_USER= to skip it)"
            exit 1
        fi
    fi
    if [[ ! "$BALLOON_MB" =~ ^[0-9]+$ ]] || (( BALLOON_MB > VM_MEMORY_MB )); then
        echo "Error: BALLOON_MB must be a whole number from 0 (no ballooning) to $VM_MEMORY_MB, got: $BALLOON_MB"
        exit 1
    fi
    case "$DELETION_MODE" in
        update|skip|force) ;;
        *)
            echo "Invalid DELETION_MODE: $DELETION_MODE. Use 'update', 'skip' or 'force'."
            exit 1
            ;;
    esac
    VM_NAME="${OS_NAME}-${OS_VERSION}-template"
}

fetch_expected_hash() {
    local checksum_file
    checksum_file=$(mktemp)
    wget -q "$CHECKSUM_URL" -O "$checksum_file" || {
        echo "Error: Failed to download checksum file from $CHECKSUM_URL (HTTP error or URL not found)" >&2
        rm -f "$checksum_file"
        exit 1
    }
    local expected
    if grep -qF "($IMAGE_NAME)" "$checksum_file"; then
        expected=$(grep -F "($IMAGE_NAME)" "$checksum_file" | awk '{print $NF}')
    else
        expected=$(grep -F "$IMAGE_NAME" "$checksum_file" | awk '{print $1}')
    fi
    rm -f "$checksum_file"
    if [[ -z "$expected" ]]; then
        echo "Error: Could not find entry for '$IMAGE_NAME' in $CHECKSUM_URL" >&2
        exit 1
    fi
    echo "$expected"
}

compute_hash() {
    if [[ "$CHECKSUM_URL" == *SHA512* || "$CHECKSUM_URL" == *sha512* ]]; then
        sha512sum "$IMAGE_NAME" | awk '{print $1}'
    else
        sha256sum "$IMAGE_NAME" | awk '{print $1}'
    fi
}

# Everything that, if changed, should cause the template to be rebuilt.
compute_fingerprint() {
    printf '%s\n' \
        "$SPEC_VERSION" "$EXPECTED_HASH" "$IMAGE_SIZE" "$STORAGE" \
        "$VM_MEMORY_MB" "$BALLOON_MB" \
        "$CI_USER" "$(render_vendor_data)" "$(cat "$SSH_KEY")" \
        | sha256sum | cut -c1-16
}

# The vendor snippet: the config's CLOUD_INIT_CONFIG with the personal account
# created first in its runcmd (before any reboot). PVE's generated user-data
# sets `users: [default]` (the CI_USER), which overrides a `users:` key here,
# so this second account is made by commands. They run once, on the clone's
# first boot, on every distro: useradd, sudoers.d, and SELinux labels where
# restorecon exists.
render_vendor_data() {
    if [[ -z "$PERSONAL_USER" ]]; then
        printf '%s\n' "$CLOUD_INIT_CONFIG"
        return
    fi
    local u=$PERSONAL_USER key
    key=$(head -n1 "$PERSONAL_SSH_KEY")
    printf '%s\n' "$CLOUD_INIT_CONFIG" | awk -v u="$u" -v key="$key" '
        { print }
        /^runcmd:[[:space:]]*$/ && !done {
            print "    - id -u " u " >/dev/null 2>&1 || useradd --create-home --shell /bin/bash " u
            print "    - install -d -m 0700 /home/" u "/.ssh"
            print "    - echo \"" key "\" > /home/" u "/.ssh/authorized_keys"
            print "    - chmod 0600 /home/" u "/.ssh/authorized_keys"
            print "    - chown -R " u ":$(id -gn " u ") /home/" u "/.ssh"   # no \": \" here: YAML would read a mapping
            print "    - echo \"" u " ALL=(ALL) NOPASSWD:ALL\" > /etc/sudoers.d/90-" u
            print "    - chmod 0440 /etc/sudoers.d/90-" u
            print "    - \"command -v restorecon >/dev/null && restorecon -R /home/" u "/.ssh || true\""
            done = 1
        }
        END { if (!done) { print "render_vendor_data: no runcmd: line in CLOUD_INIT_CONFIG" > "/dev/stderr"; exit 1 } }'
}

# linked_clones <vmid>: VMs whose disks sit on the template's base volumes.
# PVE refuses to delete a template while any exist.
linked_clones() {
    sudo grep -l "base-${1}-disk" /etc/pve/nodes/*/qemu-server/*.conf 2>/dev/null \
        | grep -v "/${1}\.conf$" | xargs -r -n1 basename | sed 's/\.conf$//' | tr '\n' ' ' || true
}

vm_exists() {
    sudo qm status "$1" &>/dev/null
}

# Tag of the form fp-<16 hex> (Proxmox tags allow lowercase alphanumerics and -_.+)
template_fingerprint() {
    sudo qm config "$1" 2>/dev/null | grep -o 'fp-[0-9a-f]\{16\}' | head -n1 || true
}

download_image() {
    if [[ -f "$IMAGE_NAME" && "$REFRESH" != "true" ]]; then
        echo "Checking cached image: $IMAGE_NAME"
        if [[ "$EXPECTED_HASH" == "$(compute_hash)" ]]; then
            IMAGE_PREEXISTED=true
            echo "Cached image is up to date: $IMAGE_NAME"
            return
        fi
        echo "Cached image is outdated, re-downloading..."
    fi
    echo "Downloading: $DOWNLOAD_URL"
    wget "$DOWNLOAD_URL" -O "$IMAGE_NAME"
}

verify_checksum() {
    echo "Verifying checksum: $IMAGE_NAME"
    local actual
    actual=$(compute_hash)
    if [[ "$EXPECTED_HASH" != "$actual" ]]; then
        echo "Error: Checksum mismatch for $IMAGE_NAME"
        echo "  Expected: $EXPECTED_HASH"
        echo "  Actual:   $actual"
        exit 1
    fi
    echo "Checksum OK: $IMAGE_NAME"
}

# build_vm <vmid> <name>: create the VM, import the disk and attach cloud-init
build_vm() {
    local id=$1 name=$2 volume

    sudo qm create "$id" --name "$name" \
        --ostype l26 \
        --memory "$VM_MEMORY_MB" --balloon "$BALLOON_MB" \
        --agent 1 \
        --bios ovmf --efidisk0 "$STORAGE":0,pre-enrolled-keys=0 \
        --cpu host --cores 2 \
        --vga serial0 --serial0 socket \
        --net0 virtio,bridge=vmbr0,mtu=1500
    CREATED_VMIDS+=("$id")

    sudo qm importdisk "$id" "$IMAGE_NAME" "$STORAGE"
    # importdisk leaves the new volume as unused0; read its real name rather
    # than assuming it is disk-1
    volume=$(sudo qm config "$id" | awk -F': ' '/^unused0:/{print $2}')
    if [[ -z "$volume" ]]; then
        echo "Error: could not find the imported disk on VM $id"
        exit 1
    fi
    sudo qm set "$id" --scsihw virtio-scsi-pci --virtio0 "$volume",discard=on
    sudo qm resize "$id" virtio0 "$IMAGE_SIZE"
    sudo qm set "$id" --boot order=virtio0
    sudo qm set "$id" --scsi1 "$STORAGE":cloudinit

    configure_cloud_init "$id"
}

# configure_cloud_init <vmid>: safe to call repeatedly on the same VM
configure_cloud_init() {
    local id=$1
    # Snippets must be enabled for the datastore in Proxmox
    # See: https://pve.proxmox.com/pve-docs/pve-admin-guide.html#_common_storage_properties
    render_vendor_data | sudo tee "${SNIPPETS_DIR}/${id}.yaml" >/dev/null
    sudo qm set "$id" --cicustom "vendor=local:snippets/${id}.yaml"
    sudo qm set "$id" --tags "${VM_NAME},${OS_NAME}-${OS_VERSION},cloudinit,fp-${FINGERPRINT}"
    sudo qm set "$id" --ciuser "${CI_USER}"
    sudo qm set "$id" --sshkeys "${SSH_KEY}"
    sudo qm set "$id" --ipconfig0 ip=dhcp
}

# Build under a scratch VMID first so a failed rebuild never costs us the
# existing template; only then replace it.
replace_template() {
    local staging
    staging=$(sudo pvesh get /cluster/nextid | tr -d '"')
    echo "Building replacement under staging VMID $staging"
    build_vm "$staging" "${VM_NAME}-staging"

    # A failed destroy stops the script here; cleanup then removes the
    # staging VM and the old template stays as it was.
    sudo qm destroy "$VMID" --destroy-unreferenced-disks
    echo "Destroyed old template: $VMID"
    KEEP_VMID="$staging"
    sudo qm clone "$staging" "$VMID" --full --name "$VM_NAME"
    CREATED_VMIDS+=("$VMID")
    KEEP_VMID=""

    # The clone inherited the staging snippet path; point it at its own
    configure_cloud_init "$VMID"
    sudo qm destroy "$staging" --destroy-unreferenced-disks
    sudo rm -f "${SNIPPETS_DIR}/${staging}.yaml"
}

convert_to_template() {
    sudo qm template "$VMID"
    echo "Successfully created template $VM_NAME (ID: $VMID, fingerprint: fp-${FINGERPRINT})"
}

main() {
    trap cleanup EXIT
    parse_args "$@"
    validate_config

    # Decide before doing any expensive work
    EXPECTED_HASH=$(fetch_expected_hash)
    FINGERPRINT=$(compute_fingerprint)

    local exists=false
    vm_exists "$VMID" && exists=true

    if [[ "$exists" == "true" ]]; then
        case "$DELETION_MODE" in
            skip)
                echo "VM/template $VMID already exists. Skipping (DELETION_MODE=skip)."
                exit 0
                ;;
            update)
                if [[ "$(template_fingerprint "$VMID")" == "fp-${FINGERPRINT}" ]]; then
                    echo "Template $VMID is up to date (fp-${FINGERPRINT}). Nothing to do."
                    exit 0
                fi
                echo "Template $VMID is out of date, rebuilding."
                ;;
            force)
                echo "Forcing rebuild of $VMID."
                ;;
        esac
    fi

    if [[ "$exists" == "true" ]]; then
        local clones
        clones=$(linked_clones "$VMID")
        if [[ -n "$clones" ]]; then
            echo "Error: template $VMID has linked clones (VM ${clones% }); a rebuild has to delete it."
            echo "Destroy those VMs (or make them full clones), then run again."
            exit 1
        fi
    fi

    download_image
    verify_checksum

    if [[ "$exists" == "true" ]]; then
        replace_template
    else
        build_vm "$VMID" "$VM_NAME"
    fi
    convert_to_template
}

# Sourcing the script (tests) defines the functions without running anything.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
