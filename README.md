# proxmox-linux-templates

Download cloud images for multiple Linux distributions and create Proxmox templates
with optimized `cloud-init` configurations.

Supports Debian, Ubuntu, Fedora, and AlmaLinux with optional Docker pre-installation.

## Prerequisites

- `sudo` access
- Two SSH public keys in the running user's home directory: `~/.ssh/ansible_ed25519.pub` (automation) and `~/.ssh/id_ed25519.pub` (you)

## Preparation

- Configure snippets [storage](https://pve.proxmox.com/pve-docs/pve-admin-guide.html#_common_storage_properties) in Proxmox
- Ensure both public keys exist: `~/.ssh/ansible_ed25519.pub` (automation, `SSH_KEY`) and `~/.ssh/id_ed25519.pub` (you, `PERSONAL_SSH_KEY`)
- Review the VMID assignments in the table below
- **Optional**: Configure storage, user, and SSH key settings (see Configuration section below)

> **Note**: The script is idempotent. Re-running it only rebuilds a template when something changed (see [Idempotent Updates](#idempotent-updates)). `--force` always rebuilds, and `--skip` never touches an existing VMID.

## Included Configurations

- **Debian**: `debian-12` (oldstable), `debian-13` (stable)
- **Ubuntu**: `ubuntu-24.04` (previous LTS), `ubuntu-26.04` (current LTS)
- **Fedora**: `fedora-43` (previous), `fedora-44` (current)
- **AlmaLinux**: `almalinux-9`, `almalinux-10` (latest)
- **Docker variants**: Available for Debian and Ubuntu distributions

## VMID Assignments

| Distribution | Basic | Docker |
|--------------|-------|--------|
| **Debian 12** | 5100 | 5150 |
| **Debian 13** | 5200 | 5250 |
| **Ubuntu 24.04 LTS** | 5300 | 5350 |
| **Ubuntu 26.04 LTS** | 5400 | 5450 |
| **Fedora 43** | 5900 | - |
| **Fedora 44** | 5950 | - |
| **AlmaLinux 9** | 5600 | - |
| **AlmaLinux 10** | 5700 | - |

## Usage

### Direct Script Usage

```bash
# Basic usage (creates the template, or rebuilds it only if out of date)
./import-cloud-template.sh -c config-file.conf

# Never touch an existing VMID, even if it is out of date
./import-cloud-template.sh -c config-file.conf --skip

# Always rebuild, even if the template is up to date
./import-cloud-template.sh -c config-file.conf --force

# Re-download image even if already cached
./import-cloud-template.sh -c config-file.conf --refresh
```

### Makefile Targets (Recommended)

```bash
# Debian
make debian-12 debian-12-docker debian-13 debian-13-docker

# Ubuntu
make ubuntu-24.04 ubuntu-24.04-docker ubuntu-26.04 ubuntu-26.04-docker

# Enterprise/Rolling Release
make fedora-43 fedora-44 almalinux-9 almalinux-10

# Build all templates
make all
```

## Configuration

The script supports several configurable options that can be set via environment variables:

### Storage Configuration
- **STORAGE** - Proxmox storage name for VM disks and cloud-init
- **Default**: `local-zfs`

### Accounts
Every clone gets two accounts, both with passwordless sudo:

- **CI_USER** / **SSH_KEY** - the automation account, PVE's own cloud-init
  user. **Defaults**: `ansible`, `~/.ssh/ansible_ed25519.pub`
- **PERSONAL_USER** / **PERSONAL_SSH_KEY** - your own login, never used for
  automation. **Defaults**: current user (`$USER`), `~/.ssh/id_ed25519.pub`.
  Empty (`PERSONAL_USER=`) leaves it out. On the Docker templates this
  account is in the `docker` group (automation uses sudo).

PVE's generated user-data sets `users: [default]` (the CI_USER), which would
override a `users:` entry in the vendor snippet, so the script creates the
personal account with commands at the start of the snippet's `runcmd`
(useradd, `/etc/sudoers.d`, SELinux labels where `restorecon` exists).
Changing either account or key changes the fingerprint, so the next run
### Memory Ballooning
Templates are created with 8192 MB of memory and a balloon floor, so clones
can be overallocated: when the host passes about 80% memory use, Proxmox may
shrink a ballooned VM down to the floor and give the memory back later.

- **BALLOON_MB** - the floor in MB. **Default**: `2048`. `0` disables
  ballooning, so the VM always has all 8192 MB.

Use `0` for anything whose working set is close to its maximum (GitLab,
databases, JVM services, Kubernetes nodes). A squeezed VM evicts its page
cache and thrashes instead of failing cleanly. Set it per config file
(`BALLOON_MB=0` in the `.conf`) or per run (`BALLOON_MB=0 make debian-13`).
Clones keep the template's setting, so a VM that must never balloon should
also set it itself (`floating = 0` in Terraform, `balloon: 0` in
`community.proxmox.proxmox_kvm`). Changing `BALLOON_MB` changes the
fingerprint, so the next run rebuilds the affected templates; VMs cloned
earlier keep what they got.

rebuilds every template; VMs cloned earlier keep what they got.

### Setting Configuration Options

```bash
# Method 1: Environment variables
export STORAGE="local-lvm"
export PERSONAL_USER="admin"
export PERSONAL_SSH_KEY="/path/to/custom/key.pub"
make debian-13

# Method 2: Inline with command
STORAGE="nvme-pool" ./import-cloud-template.sh -c ubuntu-24.04-cloud.conf

# Method 3: In shell session
export STORAGE="ceph-storage"
export PERSONAL_USER="devops"
./import-cloud-template.sh -c fedora-43-cloud.conf
```

## Test

```bash
make test        # shellcheck + render and check every vendor snippet (no PVE needed; needs yq)
```

## Idempotent Updates

Every run first fetches the upstream checksum and computes a **fingerprint** from:
the upstream image checksum, the cloud-init config, `IMAGE_SIZE`, `STORAGE`, `CI_USER`,
the SSH public key contents, and `SPEC_VERSION` in the script. The fingerprint is stored
on the template as a tag (`fp-<16 hex>`, visible in the Proxmox UI and `qm config`).

| Situation | Result |
|-----------|--------|
| No VM with that VMID | Create the template |
| Fingerprint matches | Nothing to do; no image download or hashing |
| Fingerprint differs | Rebuild (new upstream image, edited conf, new SSH key, ...) |

Rebuilds are **build-then-swap**: a replacement is built under a scratch VMID, and the
old template is destroyed only after that succeeds. The result is then cloned into the
real VMID. If something fails after the old template is removed, the staging VM is kept
and the error message shows the `qm clone` command to finish the job.

This makes it safe to run on a schedule, for example weekly from cron or a systemd timer:

```bash
0 4 * * 1  cd /opt/proxmox-linux-templates && make all
```

Bump `SPEC_VERSION` in `import-cloud-template.sh` whenever you change the VM hardware
settings in `build_vm`, so existing templates are recognised as out of date.

> Rebuilding destroys the old template, which fails if linked clones still reference it.
> Use full clones of templates you intend to refresh, or remove the clones first.

### Command Line Options

- `--update` - Rebuild only if the template is out of date (default)
- `--skip` - Leave any existing VM/template untouched
- `--force` - Always delete and rebuild the template
- `--refresh` - Re-download the cloud image even if a local copy is cached

### Environment Variables

```bash
export DELETION_MODE="update"  # Default - converge on the desired state
export DELETION_MODE="skip"    # Never touch an existing VMID
export DELETION_MODE="force"   # Always rebuild
export SNIPPETS_DIR="/var/lib/vz/snippets"  # Where cloud-init snippets are written
```

## Versioning Policy

Each distro family keeps **current stable + one previous LTS/stable**. Interim/non-LTS releases are removed when they reach EOL. When adding a new conf file, check the distro's EOL calendar and remove any release that has fallen out of the support window.

| Family | Policy |
|--------|--------|
| Debian | current stable + previous stable |
| Ubuntu | current LTS + previous LTS (interim releases excluded) |
| Fedora | current + previous release (~13 month lifecycle each) |
| AlmaLinux | all active RHEL-aligned major versions |

## Adding a New Distribution Version

1. Create `<distro>-<version>-cloud.conf` (copy an existing conf as a template)
2. Set `VMID`, `OS_NAME`, `OS_VERSION`, `OS_CODENAME`, `IMAGE_NAME`, `IMAGE_SIZE`, `DOWNLOAD_URL`, `CHECKSUM_URL`, and `CLOUD_INIT_CONFIG`
3. Add the target name to `DISTROS` in `Makefile`
4. Remove any conf files for versions that have passed EOL
5. Update this README (VMID table and Included Configurations)
