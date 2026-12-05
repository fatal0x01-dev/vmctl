# vmctl

A lightweight QEMU/KVM virtual machine manager for lab environments.

`vmctl` is a single Bash script that gives you a simple command-line workflow for creating, configuring, cloning and booting QEMU virtual machines built on qcow2 backing images and overlays.

It is not a hypervisor. QEMU/KVM does the virtualization; `vmctl` is a thin wrapper that standardizes how VMs are created, configured and launched.

## Features

* Base image + qcow2 overlay workflow
* Per-VM configuration (`vm.conf`), editable from the CLI with `vm set`
* UEFI boot via OVMF, with a separate NVRAM store per VM
* Optional Secure Boot firmware and custom machine type (e.g. `q35`)
* User-mode (NAT), bridged and TAP networking
* Port forwarding for user-mode networking
* Display options: GTK (with or without OpenGL), SDL, VNC, SPICE or headless
* SPICE agent channel for clipboard sharing and dynamic resolution
* Shared host directories via VirtIO 9P
* Optional second CD-ROM (e.g. VirtIO driver ISO)
* VM cloning with a fresh MAC address
* Interactive VM picker with `fzf`
* Temporary per-boot overrides for any setting

## Requirements

* QEMU with KVM support
* `qemu-img`
* OVMF (UEFI firmware)
* `fzf` (optional, needed only for the interactive picker)
* `iproute2` (optional, `ss` is used to detect host port conflicts)

**Debian / Ubuntu / Kali**

```bash
sudo apt install qemu-system-x86 qemu-utils ovmf fzf
```

**Arch Linux**

```bash
sudo pacman -S qemu-desktop edk2-ovmf fzf
```

> [!NOTE]
> The default firmware paths point to the Debian layout (`/usr/share/OVMF/OVMF_CODE_4M.fd`).
> On Arch, either edit `DEFAULT_OVMF_CODE` / `DEFAULT_OVMF_VARS` at the top of the script, or pass
> `--ovmf-code /usr/share/edk2/x64/OVMF_CODE.4m.fd --ovmf-vars /usr/share/edk2/x64/OVMF_VARS.4m.fd`.

## Installation

```bash
git clone <repo-url>
cd vmctl
sudo install -m 755 vm.sh /usr/local/bin/vm
```

Then adjust the paths at the top of the script to match your host:

```bash
BASE_VM_DIR="/mnt/storage02/VM"   # where VM directories live
ISO_DIR="/mnt/ISO"                # where install ISOs are looked up
FW_DIR="/usr/share/OVMF"          # OVMF firmware directory
```

## Quick Start

```bash
# 1. Create a 40G base disk
vm init ubuntu-server 40G

# 2. Create the overlay and config (ISO is looked up in $ISO_DIR)
vm create --name ubuntu-server --ram 8 --cpu 4 --iso ubuntu-24.04.iso

# 3. Boot it
vm boot ubuntu-server
```

Once the OS is installed, detach the ISO:

```bash
vm set ubuntu-server --no-iso
```

## VM Layout

Each VM lives in its own directory under `BASE_VM_DIR`:

```text
ubuntu-server/
├── ubuntu-server.img       # base (backing) disk
├── ubuntu-server.qcow2     # overlay, the disk the VM actually writes to
├── OVMF_VARS.fd            # per-VM UEFI NVRAM, created on first boot
└── vm.conf                 # VM configuration
```

## Commands

| Command | Description |
|---|---|
| `vm init NAME SIZE` | Create the base disk |
| `vm create --name NAME --ram N --cpu N --iso FILE [options]` | Create the overlay and `vm.conf` |
| `vm set NAME [options]` | Permanently change a VM's settings |
| `vm show NAME` | Print a VM's configuration |
| `vm list` | List configured VMs |
| `vm boot [NAME] [options]` | Boot a VM (opens the `fzf` picker if no name is given) |
| `vm clone SRC DST` | Clone a VM |
| `vm delete NAME` | Delete a VM |

Options passed to `vm boot` apply **to that boot only** and are not saved. Use `vm set` to make a change permanent.

> [!WARNING]
> `vm delete` removes the VM directory, including its disks, without asking for confirmation.

## Options

These options are accepted by `create`, `set` and `boot`.

**Hardware**

| Option | Description |
|---|---|
| `--ram 8` | Memory, in GB by default (`8`, `8G` or `4096M`) |
| `--cpu 4` | Number of vCPUs |
| `--machine q35` / `--no-machine` | QEMU machine type (default: none passed, QEMU decides) |
| `--ovmf-code PATH` | UEFI firmware image (read-only) |
| `--ovmf-vars PATH` | UEFI vars template, copied into the VM directory on first boot |

**Media**

| Option | Description |
|---|---|
| `--iso FILE` / `--no-iso` | Install ISO, relative to `ISO_DIR` |
| `--additional-iso PATH` / `--no-additional-iso` | Second CD-ROM, absolute path |

**Networking**

| Option | Description |
|---|---|
| `--net user\|bridge\|tap\|none` | Network backend (default: `user`) |
| `--bridge br0` | Bridge to join when `--net bridge` |
| `--tap tap0` | TAP interface when `--net tap` |
| `--nic MODEL` | `virtio-net-pci`, `e1000`, `e1000e`, `rtl8139`, `vmxnet3`, ... |
| `--mac ADDR` | MAC address (a stable random one is generated if unset) |
| `--port SPEC` | Add a port forward, repeatable (see [Port Forwarding](#port-forwarding)) |
| `--port-del PORT` / `--no-port` | Remove one forward / remove all |
| `--hostfwd RULES` | Raw QEMU `hostfwd` rules, e.g. `tcp::2222-:22` |

**Display**

| Option | Description |
|---|---|
| `--gpu MODEL` | `virtio-vga-gl`, `virtio-vga`, `qxl-vga`, `VGA`, `none` |
| `--display TYPE` | `gtk-gl`, `gtk`, `sdl`, `vnc`, `spice`, `none` |
| `--vnc N` | VNC display number (port `5900+N`) |
| `--spice-port PORT` / `--spice-addr ADDR` | SPICE listener (default `127.0.0.1:5900`) |
| `--spice-agent on\|off` | Clipboard and dynamic resolution channel |
| `--spice-pass PASS` | SPICE password (empty = no authentication) |

**Shared folders**

| Option | Description |
|---|---|
| `--share tag:/host/path[:security]` | Share a host directory; the first `--share` replaces the defaults, later ones add to them |
| `--no-share` | Disable all shares |

## Networking

The default backend is **user-mode** (NAT). It works without root or host configuration, and the guest can reach the network, but the host and LAN cannot reach the guest except through port forwards.

**Bridged** networking puts the guest directly on your LAN. It uses `qemu-bridge-helper`, so the bridge must exist and be allowed in `/etc/qemu/bridge.conf`:

```bash
echo "allow br0" | sudo tee -a /etc/qemu/bridge.conf
vm set win11 --net bridge --bridge br0 --nic e1000e
```

Each VM gets a fixed MAC at creation time, so DHCP reservations keep working across reboots. Clones get a new one.

### Port Forwarding

With `--net user`, forward host ports into the guest using `--port`:

```text
--port [tcp|udp:][bindaddr:]HOSTPORT[:GUESTPORT]
```

```bash
vm set kali --port 2222:22                 # host 2222 -> guest 22 (TCP, all interfaces)
vm set kali --port 127.0.0.1:8080:80       # bind on host localhost only
vm set kali --port udp:5353:53             # UDP
vm set kali --port 3389                    # same port on both sides
vm set kali --port-del 8080                # remove one rule (or udp:5353)
vm set kali --no-port                      # remove all rules

vm boot kali --port 9000:9000              # this boot only
```

Forwards are stored in `vm.conf`:

```bash
PORTS='tcp::2222:22,tcp:127.0.0.1:8080:80'
```

* Adding a rule for a protocol and host port that already exists replaces it.
* Before booting, `vm` checks that each host port is free and stops with a clear error if one is taken.
* Without a bind address, QEMU listens on **all** host interfaces. Use `127.0.0.1:` for anything you do not want exposed to the network.
* Forwards are ignored with `bridge` or `tap` networking, since the guest then has its own address.

## Display

The default is `gtk-gl` with a `virtio-vga-gl` GPU. If you pick a display without OpenGL support, the GPU automatically falls back to its non-GL variant.

**VNC**

```bash
vm boot ubuntu --display vnc --vnc 1       # listens on port 5901
```

**SPICE** (headless, e.g. on a server)

```bash
vm boot ubuntu --display spice --gpu qxl-vga
ssh -L 5900:127.0.0.1:5900 user@host       # from your workstation
remote-viewer spice://127.0.0.1:5900
```

SPICE binds to `127.0.0.1` without a password by default; reach it over an SSH tunnel. If you bind it to another address, set `--spice-pass`. For clipboard sharing and automatic resizing, install the agent in the guest:

```bash
sudo apt install spice-vdagent
```

## Shared Directories

By default two host directories are shared with every VM over VirtIO 9P:

| Tag | Host path | Security model |
|---|---|---|
| `hostshare` | `/mnt/storage01/shared` | `none` |
| `hosttools` | `/mnt/storage01/tools` | `passthrough` |

Shares whose host path does not exist are skipped with a warning. Mount one inside a Linux guest with:

```bash
sudo mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/shared
```

Override the shares for a VM:

```bash
vm set dev --share src:/home/me/src:mapped-xattr --share iso:/mnt/ISO:none
```

## Configuration File

`vm.conf` is a plain shell file. You can edit it by hand, but `vm set` is safer. Keys missing from older configs fall back to the script defaults, so existing VMs keep working after an upgrade.

```bash
RAM=8G
CPU=4
DISK=windows11.qcow2
ISO=Win11.iso
ADDITIONAL_ISO=/mnt/storage01/ISO/virtio-win.iso
MACHINE=q35
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
OVMF_VARS=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
NET=user  # active backend
NIC=e1000e
MAC=52:54:00:3a:91:c4
PORTS='tcp::3389:3389'  # active
GPU=virtio-vga
DISPLAY_TYPE=spice
SHARES=''
```

Use `vm show NAME` to see the full configuration of a VM.

## Examples

```bash
# Windows 11 with Secure Boot firmware, q35 and VirtIO drivers ISO
vm set win11 --machine q35 \
    --ovmf-code /usr/share/OVMF/OVMF_CODE_4M.secboot.fd \
    --ovmf-vars /usr/share/OVMF/OVMF_VARS_4M.ms.fd \
    --additional-iso /mnt/ISO/virtio-win.iso

# Expose RDP on localhost only
vm set win11 --port 127.0.0.1:3389:3389

# One-off boot with more resources
vm boot win11 --ram 16 --cpu 8

# Throwaway copy of a base VM
vm clone win11-base win11-dev
```

## Intended Use

`vmctl` is designed for lab environments where virtual machines are frequently created, cloned, tested and discarded. Typical uses include:

* Malware analysis labs
* Windows testing environments
* Development sandboxes
* Red team infrastructure
* Training environments
* Disposable research VMs
