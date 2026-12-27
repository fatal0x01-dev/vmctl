#!/bin/bash

set -e

BASE_VM_DIR="${VMCTL_VM_DIR:-/mnt/storage02/VM}"
ISO_DIR="${VMCTL_ISO_DIR:-/mnt/storage02/ISO}"
FW_DIR="/usr/share/OVMF"

# Script defaults; override per VM with --ovmf-code / --ovmf-vars
DEFAULT_OVMF_CODE="$FW_DIR/OVMF_CODE_4M.fd"
DEFAULT_OVMF_VARS="$FW_DIR/OVMF_VARS_4M.fd"

# Windows needs Secure Boot firmware; first readable path wins (Arch, then Debian)
WIN_OVMF_CODE_CANDIDATES=(
    /usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd
    /usr/share/OVMF/OVMF_CODE_4M.secboot.fd
)
WIN_OVMF_VARS_CANDIDATES=(
    /usr/share/edk2/x64/OVMF_VARS.4m.fd
    /usr/share/OVMF/OVMF_VARS_4M.fd
)
VIRTIO_URL="https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"

# --------------------------------------------------
# Defaults (used when vm.conf lacks a key, so old
# configs keep working)
# --------------------------------------------------

set_defaults() {
    OS_TYPE="linux"             # linux | windows
    DISK_BUS="virtio"           # virtio | sata (sata is Windows only)
    RAM="4G"
    CPU="2"
    DISK=""
    ISO=""
    ADDITIONAL_ISO=""

    MACHINE=""                 # empty = no -machine arg (QEMU default), e.g. q35 | pc | q35,accel=kvm
    OVMF_CODE="$DEFAULT_OVMF_CODE"   # UEFI firmware (read-only)
    OVMF_VARS="$DEFAULT_OVMF_VARS"   # UEFI vars TEMPLATE (copied per VM on first boot)

    NET="user"                 # user | bridge | tap | none
    BRIDGE="br0"               # for NET=bridge
    TAP="tap0"                 # for NET=tap
    NIC="virtio-net-pci"       # virtio-net-pci | e1000 | e1000e | rtl8139 | vmxnet3 ...
    MAC=""                     # empty = QEMU picks one
    HOSTFWD=""                 # user-mode only, raw QEMU syntax, e.g. tcp::2222-:22,tcp::8080-:80
    PORTS=""                   # user-mode only, managed by --port: proto:[addr]:hostport:guestport,...

    GPU="virtio-vga-gl"        # virtio-vga-gl | virtio-vga | qxl-vga | VGA | none
    DISPLAY_TYPE="gtk-gl"      # gtk-gl | gtk | sdl | vnc | spice | none
    VNC_DISPLAY="0"            # for DISPLAY_TYPE=vnc (port 5900+N)
    SPICE_PORT="5900"          # for DISPLAY_TYPE=spice
    SPICE_ADDR="127.0.0.1"     # SPICE bind address (no auth, keep on localhost)
    SPICE_AGENT="on"           # on | off  -> spice-vdagent channel (clipboard)
    SPICE_PASS=""              # SPICE password; empty = no auth (disable-ticketing)

    # tag:hostpath:security_model  (multiple separated by ';')
    SHARES="hostshare:/mnt/storage01/shared:none;hosttools:/mnt/storage01/tools:passthrough"
}

# --------------------------------------------------
# Helpers
# --------------------------------------------------

normalize_ram() {
    local input="${1,,}"

    if [[ "$input" =~ ^[0-9]+$ ]]; then
        echo "${input}G"
    elif [[ "$input" =~ ^[0-9]+[gm]$ ]]; then
        echo "${input^^}"
    else
        echo "[-] Invalid RAM value: $1" >&2
        exit 1
    fi
}

require_fzf() {
    command -v fzf >/dev/null 2>&1 || {
        echo "[-] fzf is required"
        echo "    sudo apt install fzf"
        exit 1
    }
}

vm_exists() {
    [[ -d "$BASE_VM_DIR/$1" ]]
}

random_mac() {
    # QEMU's OUI (52:54:00) + 3 random bytes
    printf '52:54:00:%02x:%02x:%02x\n' \
        $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256))
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# Normalise a --port spec into the canonical stored form
#   proto:addr:hostport:guestport   (addr may be empty = all host interfaces)
# Accepted input:
#   8080                  -> tcp::8080:8080
#   2222:22               -> tcp::2222:22
#   udp:5353:53           -> udp::5353:53
#   127.0.0.1:2222:22     -> tcp:127.0.0.1:2222:22
#   tcp:127.0.0.1:2222:22 -> tcp:127.0.0.1:2222:22
normalize_port() {
    local in="${1,,}" proto="tcp" addr="" host guest
    local -a f
    IFS=':' read -ra f <<< "$in"

    if [[ "${f[0]}" == "tcp" || "${f[0]}" == "udp" ]]; then
        proto="${f[0]}"
        f=("${f[@]:1}")
    fi

    case ${#f[@]} in
        1) host="${f[0]}"; guest="${f[0]}" ;;
        2) host="${f[0]}"; guest="${f[1]}" ;;
        3) addr="${f[0]}"; host="${f[1]}"; guest="${f[2]}" ;;
        *) echo "[-] Invalid --port '$1' ([tcp|udp:][addr:]hostport[:guestport])" >&2; exit 1 ;;
    esac

    if ! valid_port "$host" || ! valid_port "$guest"; then
        echo "[-] Invalid port number in --port '$1' (1-65535)" >&2
        exit 1
    fi
    # QEMU's hostfwd hostaddr is IPv4 only
    if [[ -n "$addr" && ! "$addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        echo "[-] Invalid bind address in --port '$1' (IPv4 only)" >&2
        exit 1
    fi

    echo "$proto:$addr:$((10#$host)):$((10#$guest))"
}

# Remove PORTS entries matching "hostport" or "proto:hostport"
remove_ports() {
    local m="${1,,}" out="" e p a h g
    local -a list
    IFS=',' read -ra list <<< "$PORTS"
    for e in "${list[@]}"; do
        [[ -z "$e" ]] && continue
        IFS=':' read -r p a h g <<< "$e"
        if [[ "$m" == *:* ]]; then
            [[ "$p:$h" == "$m" ]] && continue
        else
            [[ "$h" == "$m" ]] && continue
        fi
        out="${out:+$out,}$e"
    done
    PORTS="$out"
}

# Add a forward; an existing rule for the same proto + host port is replaced
add_port() {
    local spec p a h g
    spec=$(normalize_port "$1")
    IFS=':' read -r p a h g <<< "$spec"
    remove_ports "$p:$h"
    PORTS="${PORTS:+$PORTS,}$spec"
}

# PORTS -> ",hostfwd=proto:addr:host-:guest,..." for -netdev user
ports_to_hostfwd() {
    local e p a h g out=""
    local -a list
    IFS=',' read -ra list <<< "$PORTS"
    for e in "${list[@]}"; do
        [[ -z "$e" ]] && continue
        IFS=':' read -r p a h g <<< "$e"
        out+=",hostfwd=$p:$a:$h-:$g"
    done
    echo "$out"
}

# Fail early on host ports that are already bound (QEMU's own error is vague)
check_ports() {
    local e p a h g busy=0
    local -a list
    IFS=',' read -ra list <<< "$PORTS"
    for e in "${list[@]}"; do
        [[ -z "$e" ]] && continue
        IFS=':' read -r p a h g <<< "$e"
        if (( h < 1024 )) && [[ $EUID -ne 0 ]]; then
            echo "[!] Host port $h is privileged; QEMU may fail to bind it as non-root"
        fi
        if command -v ss >/dev/null 2>&1; then
            local flag="-Htln"; [[ "$p" == "udp" ]] && flag="-Huln"
            if [[ -n "$(ss $flag "sport = :$h" 2>/dev/null)" ]]; then
                echo "[-] Host $p port $h is already in use"
                busy=1
            fi
        fi
    done
    [[ $busy -eq 0 ]] || exit 1
}

# --------------------------------------------------
# OS profiles
# --------------------------------------------------

# Replace the OS dependent settings. Call before vm.conf or CLI options are
# applied, so that explicit values win.
apply_os_profile() {
    local defaults_shares
    defaults_shares=$(set_defaults; printf '%s' "$SHARES")

    OS_TYPE="$1"
    case "$1" in
        windows)
            # In-box Windows drivers only, so the installer works unaided
            DISK_BUS="sata"; NIC="e1000e"; GPU="VGA"; DISPLAY_TYPE="sdl"
            MACHINE="q35"; SHARES=""   # no in-box 9p driver
            OVMF_CODE=""; OVMF_VARS="" # empty = auto-detect Secure Boot files
            ;;
        linux)
            DISK_BUS="virtio"; NIC="virtio-net-pci"; GPU="virtio-vga-gl"
            DISPLAY_TYPE="gtk-gl"; MACHINE=""; SHARES="$defaults_shares"
            OVMF_CODE="$DEFAULT_OVMF_CODE"; OVMF_VARS="$DEFAULT_OVMF_VARS"
            ;;
        *) echo "[-] Invalid --os '$1' (linux|windows)" >&2; exit 1 ;;
    esac
}

# Apply the profile for a --os found anywhere in the arguments, if it changes
apply_os_from_args() {
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "--os" ]]; then
            [[ "${2:-}" == "$OS_TYPE" ]] || apply_os_profile "${2:-}"
        fi
        shift
    done
}

# defaults -> OS profile -> vm.conf, so a minimal Windows vm.conf is enough
load_conf() {
    local conf="$1" os
    set_defaults
    os=$(source "$conf"; printf '%s' "$OS_TYPE")
    [[ "$os" == "linux" ]] || apply_os_profile "$os"
    source "$conf"
}

# --------------------------------------------------
# Windows support
# --------------------------------------------------

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "[-] Missing command: $cmd" >&2; exit 1; }
    done
}

first_readable() {
    local f
    for f in "$@"; do
        [[ -r "$f" ]] && { echo "$f"; return 0; }
    done
    return 1
}

fetch_virtio_iso() {
    local dest="$ISO_DIR/virtio-win.iso"
    if [[ ! -f "$dest" ]]; then
        require_cmd curl
        echo "[*] Downloading VirtIO driver ISO"
        curl --fail --location --retry 3 --proto '=https' --output "$dest.part" "$VIRTIO_URL"
        mv "$dest.part" "$dest"
    fi
    ADDITIONAL_ISO="$dest"
}

# Validate the host and prepare per-VM Secure Boot state
prepare_windows() {
    require_cmd qemu-system-x86_64 swtpm virt-fw-vars flock

    [[ "$MACHINE" == q35 || "$MACHINE" == q35,* ]] || {
        echo "[-] Windows VMs need --machine q35" >&2; exit 1; }

    case "$DISPLAY_TYPE" in
        gtk-gl|gtk|sdl)
            [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] || {
                echo "[-] No graphical session (run without sudo, or use --display vnc)" >&2; exit 1; }
            local ui="${DISPLAY_TYPE%-gl}"
            qemu-system-x86_64 -display help | grep -qx "$ui" || {
                echo "[-] QEMU has no '$ui' display module (Arch: pacman -S qemu-ui-$ui)" >&2; exit 1; }
            ;;
    esac

    # One instance per VM. The descriptor is inherited by QEMU across exec,
    # so the lock lasts as long as the VM runs.
    exec 9>"$VM_DIR/.lock"
    flock -n 9 || { echo "[-] VM '$NAME' is already running" >&2; exit 1; }

    [[ -n "$OVMF_CODE" ]] || OVMF_CODE=$(first_readable "${WIN_OVMF_CODE_CANDIDATES[@]}") || {
        echo "[-] No Secure Boot OVMF_CODE found (use --ovmf-code)" >&2; exit 1; }
    [[ -r "$OVMF_CODE" ]] || { echo "[-] OVMF_CODE not found: $OVMF_CODE" >&2; exit 1; }

    VARS_FILE="$VM_DIR/OVMF_VARS.secboot.fd"
    if [[ ! -f "$VARS_FILE" ]]; then
        [[ -n "$OVMF_VARS" ]] || OVMF_VARS=$(first_readable "${WIN_OVMF_VARS_CANDIDATES[@]}") || {
            echo "[-] No OVMF_VARS template found (use --ovmf-vars)" >&2; exit 1; }
        echo "[*] Enrolling Microsoft Secure Boot keys"
        virt-fw-vars --input "$OVMF_VARS" --output "$VARS_FILE.tmp" \
            --secure-boot --enroll-microsoft
        mv "$VARS_FILE.tmp" "$VARS_FILE"
    fi

    [[ -s "$VM_DIR/uuid" ]] || cat /proc/sys/kernel/random/uuid > "$VM_DIR/uuid"
}

# Appends Windows firmware, TPM and storage devices to the caller's ARGS
windows_args() {
    ARGS=(
        -name "$NAME"
        -enable-kvm
        -machine "$MACHINE,smm=on"
        -cpu host
        -smp "$CPU,sockets=1,cores=$CPU,threads=1"   # client Windows limits sockets
        -m "$RAM"
        -uuid "$(<"$VM_DIR/uuid")"
        -global driver=cfi.pflash01,property=secure,value=on
        -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE"
        -drive "if=pflash,format=raw,unit=1,file=$VARS_FILE"
        -chardev "socket,id=chrtpm,path=$VM_DIR/tpm/swtpm.sock"
        -tpmdev emulator,id=tpm0,chardev=chrtpm
        -device tpm-crb,tpmdev=tpm0
        -device ich9-ahci,id=sata
        -drive "if=none,id=osdisk,file=$DISK_PATH,format=qcow2,discard=unmap"
        -boot menu=on
        -device qemu-xhci
        -device usb-tablet
        -rtc base=localtime,clock=host
    )

    if [[ "$DISK_BUS" == "sata" ]]; then
        ARGS+=(-device ide-hd,drive=osdisk,bus=sata.0,bootindex=1)
    else
        ARGS+=(-device virtio-blk-pci,drive=osdisk,bootindex=1)
    fi

    # bootindex: an empty disk falls through to the installer
    if [[ -n "$ISO" && -f "$ISO_DIR/$ISO" ]]; then
        ARGS+=(
            -drive "if=none,id=cd0,media=cdrom,readonly=on,file=$ISO_DIR/$ISO"
            -device ide-cd,drive=cd0,bus=sata.1,bootindex=2
        )
    fi
    if [[ -n "$ADDITIONAL_ISO" ]]; then
        [[ -f "$ADDITIONAL_ISO" ]] || { echo "[-] Additional ISO not found: $ADDITIONAL_ISO" >&2; exit 1; }
        ARGS+=(
            -drive "if=none,id=cd1,media=cdrom,readonly=on,file=$ADDITIONAL_ISO"
            -device ide-cd,drive=cd1,bus=sata.2
        )
    fi
}

# Start as the last step before exec. swtpm exits when QEMU disconnects.
start_tpm() {
    local dir="$VM_DIR/tpm" old i
    mkdir -p -m 700 "$dir"

    # We hold the VM lock, so a surviving swtpm is left over from a failed start
    if [[ -s "$dir/swtpm.pid" ]]; then
        old=$(<"$dir/swtpm.pid")
        if [[ "$old" =~ ^[0-9]+$ && "$(cat "/proc/$old/comm" 2>/dev/null)" == "swtpm" ]]; then
            kill "$old" 2>/dev/null || true
            sleep 0.5
        fi
    fi
    rm -f "$dir/swtpm.sock" "$dir/swtpm.pid"

    # QEMU must connect to the --ctrl socket. 9>&- keeps the lock out of swtpm.
    swtpm socket --tpm2 --tpmstate "dir=$dir" \
        --ctrl "type=unixio,path=$dir/swtpm.sock" \
        --pid "file=$dir/swtpm.pid" --terminate --daemon 9>&-

    for ((i = 0; i < 50; i++)); do
        [[ -S "$dir/swtpm.sock" ]] && return 0
        sleep 0.1
    done
    echo "[-] swtpm did not create its socket" >&2
    exit 1
}

SHARES_OVERRIDDEN=0
NO_ADDITIONAL_ISO=0
SHIFT_N=0

# Parses ONE option out of "$@" and sets SHIFT_N to the number of
# args consumed (0 = not a known option). Shared by create/set/boot.
parse_common_opt() {
    SHIFT_N=0

    case "$1" in
        --os)       SHIFT_N=2 ;;   # already applied by apply_os_from_args
        --disk-bus) DISK_BUS="$2";              SHIFT_N=2 ;;
        --ram)      RAM=$(normalize_ram "$2");  SHIFT_N=2 ;;
        --cpu)      CPU="$2";                   SHIFT_N=2 ;;
        --iso)      ISO="$2";                   SHIFT_N=2 ;;
        --no-iso)   ISO="";                     SHIFT_N=1 ;;
        --additional-iso)    ADDITIONAL_ISO="$2"; SHIFT_N=2 ;;
        --no-additional-iso) ADDITIONAL_ISO=""; NO_ADDITIONAL_ISO=1; SHIFT_N=1 ;;
        --machine)  MACHINE="$2";               SHIFT_N=2 ;;
        --no-machine) MACHINE="";               SHIFT_N=1 ;;
        --ovmf-code) OVMF_CODE="$2";            SHIFT_N=2 ;;
        --ovmf-vars) OVMF_VARS="$2";            SHIFT_N=2 ;;
        --net)      NET="$2";                   SHIFT_N=2 ;;
        --bridge)   BRIDGE="$2";                SHIFT_N=2 ;;
        --tap)      TAP="$2";                   SHIFT_N=2 ;;
        --nic)      NIC="$2";                   SHIFT_N=2 ;;
        --mac)      MAC="$2";                   SHIFT_N=2 ;;
        --hostfwd)  HOSTFWD="$2";               SHIFT_N=2 ;;
        --port)
            [[ -n "${2+x}" ]] || { echo "[-] Missing value for $1"; exit 1; }
            add_port "$2";                      SHIFT_N=2 ;;
        --port-del)
            [[ -n "${2+x}" ]] || { echo "[-] Missing value for $1"; exit 1; }
            remove_ports "$2";                  SHIFT_N=2 ;;
        --no-port)  PORTS="";                   SHIFT_N=1 ;;
        --gpu)      GPU="$2";                   SHIFT_N=2 ;;
        --display)  DISPLAY_TYPE="$2";          SHIFT_N=2 ;;
        --vnc)      VNC_DISPLAY="$2";           SHIFT_N=2 ;;
        --spice-port) SPICE_PORT="$2";          SHIFT_N=2 ;;
        --spice-addr) SPICE_ADDR="$2";          SHIFT_N=2 ;;
        --spice-agent) SPICE_AGENT="$2";        SHIFT_N=2 ;;
        --spice-pass) SPICE_PASS="$2";          SHIFT_N=2 ;;
        --no-share)
            SHARES=""; SHARES_OVERRIDDEN=1;     SHIFT_N=1 ;;
        --share)
            # first --share replaces the defaults, later ones append
            if [[ $SHARES_OVERRIDDEN -eq 0 ]]; then
                SHARES="$2"; SHARES_OVERRIDDEN=1
            else
                SHARES="${SHARES:+$SHARES;}$2"
            fi
            SHIFT_N=2 ;;
    esac

    if [[ $SHIFT_N -eq 2 && -z "${2+x}" ]]; then
        echo "[-] Missing value for $1"
        exit 1
    fi
}

validate_config() {
    case "$OS_TYPE:$DISK_BUS" in
        linux:virtio|windows:virtio|windows:sata) ;;
        *) echo "[-] Invalid OS/disk bus '$OS_TYPE/$DISK_BUS' (sata is Windows only)"; exit 1 ;;
    esac
    [[ "$OS_TYPE" != "windows" || "$CPU" =~ ^[1-9][0-9]*$ ]] || {
        echo "[-] Windows VMs need a numeric --cpu"; exit 1; }
    case "$NET" in
        user|bridge|tap|none) ;;
        *) echo "[-] Invalid --net '$NET' (user|bridge|tap|none)"; exit 1 ;;
    esac
    case "$DISPLAY_TYPE" in
        gtk-gl|gtk|sdl|vnc|spice|none) ;;
        *) echo "[-] Invalid --display '$DISPLAY_TYPE' (gtk-gl|gtk|sdl|vnc|spice|none)"; exit 1 ;;
    esac
    case "$SPICE_AGENT" in
        on|off) ;;
        *) echo "[-] Invalid --spice-agent '$SPICE_AGENT' (on|off)"; exit 1 ;;
    esac
}

write_conf() {
    local conf="$1"
    {
        echo "OS_TYPE=$(printf %q "$OS_TYPE")"
        echo "DISK_BUS=$(printf %q "$DISK_BUS")"
        echo "RAM=$(printf %q "$RAM")"
        echo "CPU=$(printf %q "$CPU")"
        echo "DISK=$(printf %q "$DISK")"
        echo "ISO=$(printf %q "$ISO")"
        echo "ADDITIONAL_ISO=$(printf %q "$ADDITIONAL_ISO")"
        echo "MACHINE=$(printf %q "$MACHINE")"
        echo "OVMF_CODE=$(printf %q "$OVMF_CODE")"
        echo "OVMF_VARS=$(printf %q "$OVMF_VARS")"
        echo "# NET selects the active backend; only its matching setting is used."
        echo "NET=$(printf %q "$NET")  # active backend"
        if [[ "$NET" == "bridge" ]]; then
            echo "BRIDGE=$(printf %q "$BRIDGE")  # active"
        else
            echo "BRIDGE=$(printf %q "$BRIDGE")  # inactive unless NET=bridge"
        fi
        if [[ "$NET" == "tap" ]]; then
            echo "TAP=$(printf %q "$TAP")  # active"
        else
            echo "TAP=$(printf %q "$TAP")  # inactive unless NET=tap"
        fi
        echo "NIC=$(printf %q "$NIC")"
        echo "MAC=$(printf %q "$MAC")"
        if [[ "$NET" == "user" ]]; then
            echo "HOSTFWD=$(printf %q "$HOSTFWD")  # active"
        else
            echo "HOSTFWD=$(printf %q "$HOSTFWD")  # inactive unless NET=user"
        fi
        echo "# PORTS: proto:[bindaddr]:hostport:guestport, comma separated (manage with --port / --port-del)"
        # PORTS is validated to [a-z0-9.:,] so plain single quotes are safe
        # and keep the line hand-editable (printf %q would escape the commas)
        if [[ "$NET" == "user" ]]; then
            echo "PORTS='$PORTS'  # active"
        else
            echo "PORTS='$PORTS'  # inactive unless NET=user"
        fi
        echo "GPU=$(printf %q "$GPU")"
        echo "DISPLAY_TYPE=$(printf %q "$DISPLAY_TYPE")"
        echo "VNC_DISPLAY=$(printf %q "$VNC_DISPLAY")"
        echo "SPICE_PORT=$(printf %q "$SPICE_PORT")"
        echo "SPICE_ADDR=$(printf %q "$SPICE_ADDR")"
        echo "SPICE_AGENT=$(printf %q "$SPICE_AGENT")"
        echo "SPICE_PASS=$(printf %q "$SPICE_PASS")"
        echo "SHARES=$(printf %q "$SHARES")"
    } > "$conf"
}

# --------------------------------------------------
# vm init
# --------------------------------------------------

init_vm() {

    local NAME="$1"
    local SIZE="$2"

    if [[ -z "$NAME" || -z "$SIZE" ]]; then
        echo "Usage:"
        echo "  vm init <name> <size>"
        echo
        echo "Example:"
        echo "  vm init ubuntu-server 40G"
        exit 1
    fi

    VM_DIR="$BASE_VM_DIR/$NAME"

    if vm_exists "$NAME"; then
        echo "[-] VM already exists"
        exit 1
    fi

    mkdir -p "$VM_DIR"

    echo "[*] Creating base disk..."

    qemu-img create \
        -f qcow2 \
        "$VM_DIR/$NAME.img" \
        "$SIZE"

    echo "[+] VM initialized"
}

# --------------------------------------------------
# vm create
# --------------------------------------------------

create_vm() {

    local NAME=""

    set_defaults
    apply_os_from_args "$@"
    RAM=""; CPU=""; ISO=""
    NO_ADDITIONAL_ISO=0

    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "--name" ]]; then
            NAME="$2"
            shift 2
            continue
        fi

        parse_common_opt "$@"
        if [[ $SHIFT_N -eq 0 ]]; then
            echo "Unknown argument: $1"
            exit 1
        fi
        shift "$SHIFT_N"
    done

    [[ -z "$NAME" ]] && { echo "Missing --name"; exit 1; }
    [[ -z "$RAM" ]]  && { echo "Missing --ram"; exit 1; }
    [[ -z "$CPU" ]]  && { echo "Missing --cpu"; exit 1; }
    [[ -z "$ISO" ]]  && { echo "Missing --iso"; exit 1; }

    validate_config

    VM_DIR="$BASE_VM_DIR/$NAME"
    BASE_DISK="$VM_DIR/$NAME.img"
    OVERLAY="$VM_DIR/$NAME.qcow2"
    ISO_PATH="$ISO_DIR/$ISO"

    [[ ! -f "$BASE_DISK" ]] && {
        echo "[-] Base disk not found:"
        echo "    $BASE_DISK"
        exit 1
    }

    [[ ! -f "$ISO_PATH" ]] && {
        echo "[-] ISO not found:"
        echo "    $ISO_PATH"
        exit 1
    }

    if [[ ! -f "$OVERLAY" ]]; then
        echo "[*] Creating overlay..."
        qemu-img create \
            -f qcow2 \
            -b "$BASE_DISK" \
            -F qcow2 \
            "$OVERLAY"
    fi

    # Stable MAC per VM (important for bridge/DHCP reservations)
    [[ -z "$MAC" ]] && MAC=$(random_mac)

    if [[ "$OS_TYPE" == "windows" && -z "$ADDITIONAL_ISO" && $NO_ADDITIONAL_ISO -eq 0 ]]; then
        fetch_virtio_iso
    fi

    DISK="$NAME.qcow2"
    write_conf "$VM_DIR/vm.conf"

    echo "[+] VM configured"
}

# --------------------------------------------------
# vm set  (persistently change settings)
# --------------------------------------------------

set_vm() {

    local NAME="$1"
    shift || true

    [[ -z "$NAME" ]] && {
        echo "Usage:"
        echo "  vm set NAME [--net user|bridge|tap|none] [--bridge br0] [--nic e1000]"
        echo "              [--gpu ...] [--display ...] [--ram 8] [--cpu 4] ..."
        exit 1
    }

    local CONF="$BASE_VM_DIR/$NAME/vm.conf"
    [[ ! -f "$CONF" ]] && { echo "[-] Missing vm.conf"; exit 1; }

    load_conf "$CONF"
    apply_os_from_args "$@"

    while [[ $# -gt 0 ]]; do
        parse_common_opt "$@"
        if [[ $SHIFT_N -eq 0 ]]; then
            echo "Unknown argument: $1"
            exit 1
        fi
        shift "$SHIFT_N"
    done

    validate_config
    [[ -z "$MAC" ]] && MAC=$(random_mac)
    write_conf "$CONF"

    echo "[+] Updated $NAME"
}

# --------------------------------------------------
# vm show
# --------------------------------------------------

show_vm() {
    local CONF="$BASE_VM_DIR/$1/vm.conf"
    [[ ! -f "$CONF" ]] && { echo "[-] Missing vm.conf"; exit 1; }
    echo
    echo "[$1]"
    cat "$CONF"
    echo
}

# --------------------------------------------------
# vm list
# --------------------------------------------------

list_vms() {

    echo
    echo "Available VMs"
    echo "============="

    for d in "$BASE_VM_DIR"/*; do
        [[ -d "$d" ]] || continue

        VM_NAME=$(basename "$d")

        if [[ -f "$d/vm.conf" ]]; then
            echo "  $VM_NAME"
        fi
    done

    echo
}

# --------------------------------------------------
# vm boot
# --------------------------------------------------

boot_vm() {

    local NAME=""

    if [[ $# -gt 0 && "$1" != --* ]]; then
        NAME="$1"
        shift
    fi

    if [[ -z "$NAME" ]]; then

        require_fzf

        NAME=$(
            find "$BASE_VM_DIR" \
                -mindepth 1 \
                -maxdepth 1 \
                -type d \
            | xargs -n1 basename \
            | sort \
            | fzf \
                --height=40% \
                --border \
                --prompt="Boot VM > "
        )
    fi

    [[ -z "$NAME" ]] && exit 0

    VM_DIR="$BASE_VM_DIR/$NAME"
    CONF="$VM_DIR/vm.conf"

    [[ ! -f "$CONF" ]] && {
        echo "[-] Missing vm.conf"
        exit 1
    }

    load_conf "$CONF"
    apply_os_from_args "$@"

    # Temporary overrides (not saved)
    while [[ $# -gt 0 ]]; do
        parse_common_opt "$@"
        if [[ $SHIFT_N -eq 0 ]]; then
            echo "[!] Ignoring unknown argument: $1"
            shift
        else
            shift "$SHIFT_N"
        fi
    done

    validate_config

    DISK_PATH="$VM_DIR/$DISK"

    [[ ! -f "$DISK_PATH" ]] && {
        echo "[-] Disk not found:"
        echo "    $DISK_PATH"
        exit 1
    }

    local ARGS=() VARS_FILE

    if [[ "$OS_TYPE" == "windows" ]]; then
        prepare_windows
        windows_args
    else
        # Fall back to script defaults if the config left these empty
        [[ -z "$OVMF_CODE" ]] && OVMF_CODE="$DEFAULT_OVMF_CODE"
        [[ -z "$OVMF_VARS" ]] && OVMF_VARS="$DEFAULT_OVMF_VARS"

        [[ -f "$OVMF_CODE" ]] || {
            echo "[-] OVMF_CODE not found:"
            echo "    $OVMF_CODE"
            exit 1
        }

        # Per-VM UEFI variable store (so VMs don't share/overwrite NVRAM)
        VARS_FILE="$VM_DIR/OVMF_VARS.fd"
        if [[ ! -f "$VARS_FILE" ]]; then
            [[ -f "$OVMF_VARS" ]] || {
                echo "[-] OVMF_VARS template not found:"
                echo "    $OVMF_VARS"
                exit 1
            }
            cp "$OVMF_VARS" "$VARS_FILE"
        fi

        ARGS=(
            -enable-kvm
            -m "$RAM"
            -smp "$CPU"
            -cpu host
            ${MACHINE:+-machine "$MACHINE"}
            -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
            -drive "if=pflash,format=raw,file=$VARS_FILE"
            -drive "file=$DISK_PATH,if=virtio,format=qcow2"
        )

        # ISO
        if [[ -n "$ISO" && -f "$ISO_DIR/$ISO" ]]; then
            ARGS+=(-cdrom "$ISO_DIR/$ISO")
        fi

        # Optional second CD-ROM image; use the configured path as-is.
        if [[ -n "$ADDITIONAL_ISO" ]]; then
            [[ -f "$ADDITIONAL_ISO" ]] || {
                echo "[-] Additional ISO not found:"
                echo "    $ADDITIONAL_ISO"
                exit 1
            }
            ARGS+=(-drive "file=$ADDITIONAL_ISO,media=cdrom,index=1")
        fi
    fi

    # Network
    local NIC_DEV="$NIC,netdev=n1"
    [[ -n "$MAC" ]] && NIC_DEV+=",mac=$MAC"

    case "$NET" in
        user)
            local NETDEV="user,id=n1"
            [[ -n "$HOSTFWD" ]] && NETDEV+=",hostfwd=${HOSTFWD//,/,hostfwd=}"
            if [[ -n "$PORTS" ]]; then
                check_ports
                NETDEV+="$(ports_to_hostfwd)"
            fi
            ARGS+=(-netdev "$NETDEV" -device "$NIC_DEV")
            ;;
        bridge)
            # needs qemu-bridge-helper + "allow $BRIDGE" in /etc/qemu/bridge.conf
            ARGS+=(-netdev "bridge,id=n1,br=$BRIDGE" -device "$NIC_DEV")
            ;;
        tap)
            ARGS+=(-netdev "tap,id=n1,ifname=$TAP,script=no,downscript=no" -device "$NIC_DEV")
            ;;
        none)
            ARGS+=(-nic none)
            ;;
    esac

    if [[ "$NET" != "user" && ( -n "$PORTS" || -n "$HOSTFWD" ) ]]; then
        echo "[!] Port forwards ignored: they only apply with --net user"
    fi

    # Display + GPU
    local GPU_DEV="$GPU"
    if [[ "$DISPLAY_TYPE" != "gtk-gl" && "$GPU_DEV" == *-gl ]]; then
        # GL GPU needs a GL display; fall back to the non-GL variant
        GPU_DEV="${GPU_DEV%-gl}"
        echo "[!] Display '$DISPLAY_TYPE' has no GL, using GPU '$GPU_DEV'"
    fi

    [[ "$GPU_DEV" != "none" ]] && ARGS+=(-device "$GPU_DEV")

    case "$DISPLAY_TYPE" in
        gtk-gl) ARGS+=(-display "gtk,gl=on,zoom-to-fit=on") ;;
        gtk)    ARGS+=(-display "gtk,zoom-to-fit=on") ;;
        sdl)    ARGS+=(-display sdl) ;;
        vnc)    ARGS+=(-display none -vnc ":$VNC_DISPLAY") ;;
        spice)
            # Headless SPICE server; reach it over an SSH tunnel with a client
            # like remote-viewer (virt-viewer package).
            local SPICE_OPTS="port=$SPICE_PORT,addr=$SPICE_ADDR"
            if [[ -n "$SPICE_PASS" ]]; then
                # password-secret (not the deprecated inline password=). Note:
                # data= is still visible in the host process list via ps.
                ARGS+=(-object "secret,id=spicesec0,data=$SPICE_PASS,format=raw")
                SPICE_OPTS+=",password-secret=spicesec0"
            else
                # No password: disable-ticketing lets clients connect freely,
                # so keep SPICE_ADDR on 127.0.0.1.
                SPICE_OPTS+=",disable-ticketing=on"
                if [[ "$SPICE_ADDR" != "127.0.0.1" && "$SPICE_ADDR" != "localhost" ]]; then
                    echo "[!] SPICE bound to $SPICE_ADDR with no password - exposed to the network"
                fi
            fi
            ARGS+=(-display none -spice "$SPICE_OPTS")
            # SPICE_AGENT=on adds the virtio-serial + spicevmc channel that
            # carries spice-vdagent (clipboard, dynamic resolution). Guest needs:
            #   apt install spice-vdagent && systemctl enable --now spice-vdagentd
            if [[ "$SPICE_AGENT" == "on" ]]; then
                ARGS+=(
                    -device virtio-serial-pci
                    -chardev spicevmc,id=spicechannel0,name=vdagent
                    -device virtserialport,chardev=spicechannel0,name=com.redhat.spice.0
                )
            fi
            ;;
        none)   ARGS+=(-display none) ;;
    esac

    # Shared folders (9p)
    if [[ -n "$SHARES" ]]; then
        local i=0 entry tag path sec
        IFS=';' read -ra SHARE_LIST <<< "$SHARES"
        for entry in "${SHARE_LIST[@]}"; do
            [[ -z "$entry" ]] && continue
            IFS=':' read -r tag path sec <<< "$entry"
            sec="${sec:-none}"
            if [[ ! -d "$path" ]]; then
                echo "[!] Share path missing, skipping: $path"
                continue
            fi
            ARGS+=(
                -fsdev "local,id=fsdev$i,path=$path,security_model=$sec"
                -device "virtio-9p-pci,fsdev=fsdev$i,mount_tag=$tag"
            )
            i=$((i + 1))
        done
    fi

    echo
    echo "[*] Booting VM"
    echo "    Name    : $NAME"
    echo "    OS      : $OS_TYPE (disk: $DISK_BUS)"
    echo "    RAM     : $RAM"
    echo "    CPU     : $CPU"
    echo "    Machine : ${MACHINE:-<qemu default>}"
    echo "    OVMF    : $OVMF_CODE"
    echo "    Network : $NET ($NIC${MAC:+, $MAC})"
    if [[ "$NET" == "user" && ( -n "$PORTS" || -n "$HOSTFWD" ) ]]; then
        local e p a h g
        local -a plist
        IFS=',' read -ra plist <<< "$PORTS"
        for e in "${plist[@]}"; do
            [[ -z "$e" ]] && continue
            IFS=':' read -r p a h g <<< "$e"
            echo "    Forward : $p ${a:-0.0.0.0}:$h -> guest:$g"
        done
        [[ -n "$HOSTFWD" ]] && echo "    Forward : (raw) $HOSTFWD"
    fi
    echo "    Display : $DISPLAY_TYPE / $GPU_DEV"
    if [[ "$DISPLAY_TYPE" == "spice" ]]; then
        local SPICE_AUTH="none"; [[ -n "$SPICE_PASS" ]] && SPICE_AUTH="password"
        echo "    SPICE   : $SPICE_ADDR:$SPICE_PORT  (agent: $SPICE_AGENT, auth: $SPICE_AUTH)"
    fi
    echo

    [[ "$OS_TYPE" != "windows" ]] || start_tpm

    exec qemu-system-x86_64 "${ARGS[@]}"
}

# --------------------------------------------------
# vm clone
# --------------------------------------------------

clone_vm() {

    local SRC="$1"
    local DST="$2"

    [[ -z "$SRC" || -z "$DST" ]] && {
        echo "Usage:"
        echo "  vm clone SRC DST"
        exit 1
    }

    SRC_DIR="$BASE_VM_DIR/$SRC"
    DST_DIR="$BASE_VM_DIR/$DST"

    [[ ! -d "$SRC_DIR" ]] && {
        echo "[-] Source VM not found"
        exit 1
    }

    vm_exists "$DST" && { echo "[-] Destination already exists"; exit 1; }

    cp -a "$SRC_DIR" "$DST_DIR"

    mv "$DST_DIR/$SRC.img" "$DST_DIR/$DST.img" 2>/dev/null || true
    mv "$DST_DIR/$SRC.qcow2" "$DST_DIR/$DST.qcow2" 2>/dev/null || true

    # Overlay still points at the source's base image; repoint it
    if [[ -f "$DST_DIR/$DST.qcow2" ]]; then
        qemu-img rebase -u -b "$DST_DIR/$DST.img" -F qcow2 "$DST_DIR/$DST.qcow2"
    fi

    sed -i "s/$SRC\.qcow2/$DST.qcow2/g" "$DST_DIR/vm.conf"

    # New machine UUID and no stale runtime files; TPM contents are kept
    rm -f "$DST_DIR/uuid" "$DST_DIR/.lock" "$DST_DIR/tpm/swtpm.sock" "$DST_DIR/tpm/swtpm.pid"

    # Give the clone its own MAC so bridged clones don't collide
    if grep -q '^MAC=' "$DST_DIR/vm.conf"; then
        sed -i "s/^MAC=.*/MAC=$(random_mac)/" "$DST_DIR/vm.conf"
    fi

    if grep -q '^PORTS=' "$DST_DIR/vm.conf" && ! grep -q "^PORTS=''" "$DST_DIR/vm.conf"; then
        echo "[!] Clone inherited port forwards from $SRC; running both at once will clash."
        echo "    Change them with: vm set $DST --no-port --port HOST:GUEST"
    fi

    echo "[+] Cloned $SRC -> $DST"
}

# --------------------------------------------------
# vm delete
# --------------------------------------------------

delete_vm() {

    local NAME="$1"

    [[ -z "$NAME" ]] && {
        echo "Usage:"
        echo "  vm delete NAME"
        exit 1
    }

    VM_DIR="$BASE_VM_DIR/$NAME"

    [[ ! -d "$VM_DIR" ]] && {
        echo "[-] VM not found"
        exit 1
    }

    rm -rf "$VM_DIR"

    echo "[+] Deleted $NAME"
}

# --------------------------------------------------
# Router
# --------------------------------------------------

case "$1" in

    init)   shift; init_vm "$@" ;;
    create) shift; create_vm "$@" ;;
    set)    shift; set_vm "$@" ;;
    show)   shift; show_vm "$@" ;;
    list)   list_vms ;;
    boot)   shift; boot_vm "$@" ;;
    clone)  shift; clone_vm "$@" ;;
    delete) shift; delete_vm "$@" ;;

    *)
        cat <<EOF

vm - Mini Hypervisor CLI

Commands:

  vm init NAME SIZE                Create base disk
  vm create --name N --ram 4 --cpu 4 --iso x.iso [options]
                                   Create overlay + vm.conf
  vm set NAME [options]            Permanently change settings
  vm show NAME                     Print a VM's config
  vm boot [NAME] [options]         Boot (fzf picker if no name); options are
                                   temporary overrides
  vm list | vm clone SRC DST | vm delete NAME

Options (create / set / boot):

  --os linux|windows   (default linux). windows = Secure Boot, TPM 2.0, q35,
                       SATA disk, e1000e, VGA, SDL, no 9p shares. Changing the
                       OS resets these; other options on the same line win.
  --disk-bus sata|virtio  (Windows; use virtio once its driver is installed)
  --ram 8              --cpu 6
  --machine q35        --no-machine   (QEMU -machine; default: none passed)
  --ovmf-code /path/OVMF_CODE.fd      (default: script's OVMF_CODE_4M.fd)
  --ovmf-vars /path/OVMF_VARS.fd      (template copied to the VM on first boot;
                                       default: script's OVMF_VARS_4M.fd)
  --iso file.iso       --no-iso
  --additional-iso /path/to/tools.iso  --no-additional-iso
  --net user|bridge|tap|none
  --bridge br0         (with --net bridge)
  --tap tap0           (with --net tap)
  --nic virtio-net-pci|e1000|e1000e|rtl8139|vmxnet3
  --mac 52:54:00:..
  --port [tcp|udp:][bindaddr:]HOSTPORT[:GUESTPORT]   (user net, repeatable)
                       e.g. --port 2222:22  --port udp:5353:53
                            --port 127.0.0.1:8080:80   (localhost only)
                       same proto + host port replaces the existing rule
  --port-del HOSTPORT|proto:HOSTPORT   --no-port   (remove one / remove all)
  --hostfwd tcp::2222-:22,tcp::8080-:80   (raw QEMU hostfwd, user net)
  --gpu virtio-vga-gl|virtio-vga|qxl-vga|VGA|none
  --display gtk-gl|gtk|sdl|vnc|spice|none   --vnc 0   (VNC display number)
  --spice-port 5900    --spice-addr 127.0.0.1   (with --display spice)
  --spice-agent on|off (spice-vdagent channel: clipboard + dynamic resolution)
  --spice-pass PASS    (SPICE password; empty = no auth / disable-ticketing)
  --share tag:/host/path[:security]      (repeatable; first one replaces defaults)
  --no-share

Examples:

  vm set win11 --net bridge --bridge br0 --nic e1000e
  vm set kali --port 2222:22 --port 127.0.0.1:8080:80
  vm set kali --port-del 8080
  vm boot win11 --net user --port 3389
  vm boot ubuntu --display vnc --vnc 1 --gpu virtio-vga
  vm boot ubuntu --display spice --spice-port 5900 --gpu qxl-vga
  vm set win11 --machine q35 --ovmf-code /usr/share/OVMF/OVMF_CODE_4M.secboot.fd \\
               --ovmf-vars /usr/share/OVMF/OVMF_VARS_4M.ms.fd
  vm boot dev --share src:/home/me/src:mapped-xattr --share iso:/mnt/ISO:none

EOF
        ;;
esac
