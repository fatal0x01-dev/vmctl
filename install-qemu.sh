```bash
#!/usr/bin/env bash
set -Eeuo pipefail

echo "[*] Installing QEMU video and display components..."

sudo pacman -Syu --needed \
    qemu-desktop \
    qemu-ui-gtk \
    qemu-ui-sdl \
    qemu-ui-opengl \
    qemu-ui-spice-app \
    qemu-hw-display-virtio-gpu \
    qemu-hw-display-virtio-vga \
    qemu-hw-display-virtio-vga-gl \
    qemu-hw-display-virtio-gpu-gl \
    qemu-hw-display-virtio-gpu-pci \
    qemu-hw-display-virtio-gpu-pci-gl \
    qemu-hw-display-ramfb \
    virglrenderer \
    spice \
    spice-gtk \
    gtk3 \
    mesa \
    mesa-utils \
    libepoxy \
    libglvnd \
    libdrm \
    dmidecode \
    edk2-ovmf

echo
echo "[*] Checking QEMU display backends..."
qemu-system-x86_64 -display help

echo
echo "[*] Checking available video devices..."
qemu-system-x86_64 -device help | grep -Ei 'virtio.*(gpu|vga)|ramfb|vga' || true

echo
echo "[+] QEMU video stack installation complete."
```
