#!/bin/bash
# ============================================================
#  winvm.sh — Full Windows KVM Setup Script
#  - Install semua dependencies & driver
#  - Download ISO Windows Server 2022 / custom ISO
#  - Setup VirtIO driver otomatis
#  - Pilih viewer: noVNC / Guacamole / SSH Tunnel
#  - Opsi hapus VM
# ============================================================

set -e

# ── Colors ──────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ── Config ──────────────────────────────────────────────────
WINVM_DIR="/opt/winvm"
IMAGES_DIR="/var/lib/libvirt/images"
NOVNC_DIR="/opt/novnc"
VM_NAME="winvm"
VNC_PORT=5901
NOVNC_WEB_PORT=6080
GUAC_PORT=8080

# ── Helpers ─────────────────────────────────────────────────
info()    { echo -e "${GREEN}[INFO]${NC}  $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; }
section() { echo -e "\n${CYAN}${BOLD}══ $1 ══${NC}"; }
die()     { error "$1"; exit 1; }

check_root() {
    [[ $EUID -ne 0 ]] && die "Jalankan sebagai root!"
}

get_server_ip() {
    curl -s --max-time 5 ifconfig.me 2>/dev/null || \
    curl -s --max-time 5 icanhazip.com 2>/dev/null || \
    hostname -I | awk '{print $1}'
}

get_host_bridge_ip() {
    # IP yang bisa diakses container Docker ke host
    ip route show default 2>/dev/null | awk '/default/ {print $3}' | head -1 || echo "172.17.0.1"
}

print_banner() {
    clear
    echo -e "${CYAN}${BOLD}"
    echo "  ╔═══════════════════════════════════════════════╗"
    echo "  ║        Windows KVM Full Setup Script          ║"
    echo "  ║   VirtIO Drivers + noVNC / Guacamole / SSH   ║"
    echo "  ╚═══════════════════════════════════════════════╝"
    echo -e "${NC}"
}

# ── 1. Install Dependencies ──────────────────────────────────
install_deps() {
    section "Install Dependencies"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq \
        qemu-system-x86 qemu-utils \
        libvirt-daemon-system libvirt-clients \
        bridge-utils virtinst \
        python3-pip wget curl git \
        docker.io net-tools

    pip3 install websockify -q 2>/dev/null || pip install websockify -q

    systemctl enable --now libvirtd 2>/dev/null || true
    systemctl enable --now docker   2>/dev/null || true

    virsh net-start default    2>/dev/null || true
    virsh net-autostart default 2>/dev/null || true

    usermod -aG kvm,libvirt root 2>/dev/null || true
    info "Dependencies OK."
}

# ── 2. Pilih & Download ISO ──────────────────────────────────
select_iso() {
    section "Pilih ISO Windows"
    echo -e "${BOLD}Pilih sumber ISO:${NC}"
    echo -e "  ${CYAN}1${NC}) Download Windows Server 2022 Evaluation (official Microsoft, ~4.7GB)"
    echo -e "  ${CYAN}2${NC}) Gunakan ISO yang sudah ada di VPS"
    printf "\nPilihan [1-2]: "
    read -r iso_choice

    mkdir -p "$WINVM_DIR"

    case "$iso_choice" in
        1)
            ISO_PATH="$WINVM_DIR/winserver2022.iso"
            if [[ -f "$ISO_PATH" ]]; then
                warn "ISO sudah ada di $ISO_PATH, skip download."
            else
                info "Downloading Windows Server 2022 Evaluation..."
                wget --show-progress -O "$ISO_PATH" \
                    "https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US"
                info "Download selesai: $ISO_PATH"
            fi
            ;;
        2)
            printf "Masukkan path lengkap ISO: "
            read -r ISO_PATH
            [[ -f "$ISO_PATH" ]] || die "File tidak ditemukan: $ISO_PATH"
            info "Menggunakan: $ISO_PATH"
            ;;
        *)
            die "Pilihan tidak valid"
            ;;
    esac
}

# ── 3. Download VirtIO Driver ────────────────────────────────
download_virtio() {
    section "Download VirtIO Driver"
    VIRTIO_ISO="$WINVM_DIR/virtio-win.iso"
    if [[ -f "$VIRTIO_ISO" ]]; then
        warn "virtio-win.iso sudah ada, skip download."
    else
        info "Downloading VirtIO driver ISO..."
        wget --show-progress -O "$VIRTIO_ISO" \
            "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
        info "VirtIO ISO siap: $VIRTIO_ISO"
    fi
}

# ── 4. Konfigurasi VM ────────────────────────────────────────
configure_vm() {
    section "Konfigurasi VM"

    printf "RAM (GB) [default: 4]: "
    read -r ram_gb
    ram_gb=${ram_gb:-4}
    RAM_MB=$((ram_gb * 1024))

    printf "vCPU [default: 2]: "
    read -r vcpus
    VCPUS=${vcpus:-2}

    printf "Disk size (GB) [default: 60]: "
    read -r disk_gb
    DISK_GB=${disk_gb:-60}

    info "Konfigurasi: RAM=${RAM_MB}MB | vCPU=${VCPUS} | Disk=${DISK_GB}GB"
}

# ── 5. Buat VM ───────────────────────────────────────────────
create_vm() {
    section "Membuat VM"

    DISK_PATH="$IMAGES_DIR/${VM_NAME}.qcow2"

    # Hapus VM lama jika ada (tanpa --remove-all-storage)
    if virsh dominfo "$VM_NAME" &>/dev/null; then
        warn "VM '$VM_NAME' sudah ada, menghapus..."
        virsh destroy "$VM_NAME" 2>/dev/null || true
        virsh undefine "$VM_NAME" 2>/dev/null || true
    fi

    # Hapus disk lama jika ada
    [[ -f "$DISK_PATH" ]] && rm -f "$DISK_PATH"

    info "Membuat disk image ${DISK_GB}GB..."
    qemu-img create -f qcow2 "$DISK_PATH" "${DISK_GB}G"

    info "Membuat VM (dengan VirtIO + driver ISO)..."
    virt-install \
        --name "$VM_NAME" \
        --ram "$RAM_MB" \
        --vcpus "$VCPUS" \
        --cpu host \
        --os-variant win10 \
        --disk path="$DISK_PATH",format=qcow2,bus=virtio \
        --cdrom "$ISO_PATH" \
        --disk "$VIRTIO_ISO",device=cdrom,bus=sata \
        --network network=default,model=virtio \
        --graphics vnc,listen=127.0.0.1,port=${VNC_PORT} \
        --video vga \
        --boot cdrom,hd \
        --noautoconsole

    sleep 2
    ACTUAL_VNC=$(virsh vncdisplay "$VM_NAME" 2>/dev/null || echo ":1")
    VNC_PORT=$((5900 + ${ACTUAL_VNC#:}))
    info "VM berjalan. VNC port: $VNC_PORT"

    echo ""
    echo -e "${YELLOW}${BOLD}PENTING — Cara install dengan disk VirtIO:${NC}"
    echo -e "  1. Di installer Windows, klik ${BOLD}'Load driver'${NC}"
    echo -e "  2. Browse ke CD Drive (virtio-win) → ${CYAN}amd64\\w10${NC}"
    echo -e "  3. Install ${BOLD}Red Hat VirtIO SCSI controller${NC}"
    echo -e "  4. Disk 60GB akan muncul → lanjut install"
    echo ""
    echo -e "${YELLOW}PENTING — Cara install driver network:${NC}"
    echo -e "  1. Setelah Windows terinstall, buka ${BOLD}Device Manager${NC}"
    echo -e "  2. Cari device dengan tanda ${BOLD}'!'${NC} (Ethernet Controller)"
    echo -e "  3. Update driver → Browse → CD virtio-win → ${CYAN}NetKVM\\w10\\amd64${NC}"
    echo ""
    echo -e "${YELLOW}PENTING — Sebelum restart saat installer minta restart:${NC}"
    echo -e "  Jalankan command ini dulu dari VPS:"
    echo -e "  ${CYAN}virsh change-media $VM_NAME sda --eject --force${NC}"
    echo ""
}

# ── 6. Setup noVNC ───────────────────────────────────────────
setup_novnc() {
    section "Setup noVNC"

    pkill -f websockify 2>/dev/null || true
    rm -rf "$NOVNC_DIR"

    info "Download noVNC v1.4.0..."
    wget -q --show-progress -O /tmp/novnc.tar.gz \
        "https://github.com/novnc/noVNC/archive/refs/tags/v1.4.0.tar.gz"
    tar -xzf /tmp/novnc.tar.gz -C /opt/
    mv /opt/noVNC-1.4.0 "$NOVNC_DIR"
    rm -f /tmp/novnc.tar.gz

    info "Menjalankan websockify di port ${NOVNC_WEB_PORT}..."
    websockify --web "$NOVNC_DIR" --daemon \
        --log-file /var/log/novnc.log \
        "0.0.0.0:${NOVNC_WEB_PORT}" "127.0.0.1:${VNC_PORT}"

    # Systemd service
    cat > /etc/systemd/system/novnc.service << EOF
[Unit]
Description=noVNC WebSocket Proxy
After=network.target libvirtd.service

[Service]
ExecStartPre=/bin/sleep 8
ExecStart=$(which websockify) --web ${NOVNC_DIR} 0.0.0.0:${NOVNC_WEB_PORT} 127.0.0.1:${VNC_PORT}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable novnc

    SERVER_IP=$(get_server_ip)
    info "noVNC siap!"
    echo -e "  URL: ${CYAN}http://${SERVER_IP}:${NOVNC_WEB_PORT}/vnc_lite.html${NC}"
}

# ── 7. Setup Guacamole ───────────────────────────────────────
setup_guacamole() {
    section "Setup Guacamole"

    command -v docker &>/dev/null || die "Docker tidak terinstall."

    docker rm -f guacamole guacd guac-db 2>/dev/null || true
    docker network rm guacnet 2>/dev/null || true

    info "Membuat Docker network..."
    docker network create guacnet

    info "Menjalankan MySQL..."
    docker run -d --name guac-db \
        --network guacnet \
        --restart unless-stopped \
        -e MYSQL_ROOT_PASSWORD=guac_root_secret \
        -e MYSQL_DATABASE=guacamole_db \
        -e MYSQL_USER=guacamole \
        -e MYSQL_PASSWORD=guacamole_pass \
        mysql:8.0

    info "Menunggu MySQL siap (20 detik)..."
    sleep 20

    info "Init database schema..."
    docker run --rm guacamole/guacamole \
        /opt/guacamole/bin/initdb.sh --mysql > /tmp/initdb.sql
    docker exec -i guac-db \
        mysql -u guacamole -pguacamole_pass guacamole_db < /tmp/initdb.sql
    rm -f /tmp/initdb.sql

    info "Menjalankan guacd..."
    docker run -d --name guacd \
        --network guacnet \
        --restart unless-stopped \
        guacamole/guacd

    info "Menjalankan Guacamole web..."
    docker run -d --name guacamole \
        --network guacnet \
        --restart unless-stopped \
        -p "${GUAC_PORT}:8080" \
        -e GUACD_HOSTNAME=guacd \
        -e MYSQL_HOSTNAME=guac-db \
        -e MYSQL_DATABASE=guacamole_db \
        -e MYSQL_USER=guacamole \
        -e MYSQL_PASSWORD=guacamole_pass \
        guacamole/guacamole

    SERVER_IP=$(get_server_ip)
    HOST_IP=$(get_host_bridge_ip)

    info "Guacamole siap!"
    echo -e "  URL:      ${CYAN}http://${SERVER_IP}:${GUAC_PORT}/guacamole${NC}"
    echo -e "  User:     ${CYAN}guacadmin${NC}"
    echo -e "  Password: ${CYAN}guacadmin${NC}"
    echo ""
    echo -e "${YELLOW}Setup koneksi VNC di Guacamole:${NC}"
    echo -e "  Settings → Connections → New Connection"
    echo -e "  Protocol:  ${CYAN}VNC${NC}"
    echo -e "  Hostname:  ${CYAN}${HOST_IP}${NC}"
    echo -e "  Port:      ${CYAN}${VNC_PORT}${NC}"
}

# ── 8. SSH Tunnel Info ───────────────────────────────────────
setup_ssh_tunnel() {
    section "SSH Tunnel"
    SERVER_IP=$(get_server_ip)
    SSH_PORT=$(ss -tlnp | grep -oP '(?<=:)\d+(?=.*sshd)' | head -1 || echo "22")

    info "SSH Tunnel info:"
    echo ""
    echo -e "${YELLOW}Jalankan di PC/laptop kamu:${NC}"
    echo -e "  ${CYAN}ssh -L 5901:127.0.0.1:${VNC_PORT} root@${SERVER_IP} -p ${SSH_PORT} -N${NC}"
    echo ""
    echo -e "Lalu buka VNC client ke: ${CYAN}localhost:5901${NC}"
    echo ""
    echo -e "${YELLOW}VNC Client:${NC}"
    echo -e "  Windows: TigerVNC, RealVNC Viewer"
    echo -e "  Linux:   ${CYAN}apt install tigervnc-viewer${NC}"
    echo -e "  macOS:   RealVNC Viewer / built-in Screen Sharing"
}

# ── 9. Pilih Viewer ──────────────────────────────────────────
select_viewer() {
    section "Pilih Metode Akses Remote"
    echo -e "${BOLD}Pilih viewer:${NC}"
    echo -e "  ${CYAN}1${NC}) noVNC        — akses via browser (ringan)"
    echo -e "  ${CYAN}2${NC}) Guacamole    — akses via browser (fitur lengkap)"
    echo -e "  ${CYAN}3${NC}) SSH Tunnel   — paling stabil, pakai VNC client"
    echo -e "  ${CYAN}4${NC}) Semua        — noVNC + Guacamole"
    printf "\nPilihan [1-4]: "
    read -r viewer_choice

    case "$viewer_choice" in
        1) setup_novnc ;;
        2) setup_guacamole ;;
        3) setup_ssh_tunnel ;;
        4) setup_novnc; setup_guacamole ;;
        *) die "Pilihan tidak valid" ;;
    esac
}

# ── 10. Hapus VM ─────────────────────────────────────────────
delete_vm() {
    section "Hapus VM"
    echo -e "${BOLD}Pilih apa yang ingin dihapus:${NC}"
    echo -e "  ${CYAN}1${NC}) Hanya VM (disk dihapus, ISO tetap)"
    echo -e "  ${CYAN}2${NC}) VM + noVNC"
    echo -e "  ${CYAN}3${NC}) VM + Guacamole"
    echo -e "  ${CYAN}4${NC}) Semua (VM + noVNC + Guacamole, ISO tetap)"
    printf "\nPilihan [1-4]: "
    read -r del_choice

    # Hapus VM
    if virsh dominfo "$VM_NAME" &>/dev/null; then
        virsh destroy "$VM_NAME" 2>/dev/null || true
        virsh undefine "$VM_NAME" 2>/dev/null || true
        rm -f "$IMAGES_DIR/${VM_NAME}.qcow2"
        info "VM '$VM_NAME' dihapus."
    else
        warn "VM '$VM_NAME' tidak ditemukan."
    fi

    case "$del_choice" in
        1) ;;
        2|4)
            pkill -f websockify 2>/dev/null || true
            systemctl stop novnc 2>/dev/null || true
            systemctl disable novnc 2>/dev/null || true
            rm -f /etc/systemd/system/novnc.service
            systemctl daemon-reload
            rm -rf "$NOVNC_DIR"
            info "noVNC dihapus."
            ;;&
        3|4)
            docker rm -f guacamole guacd guac-db 2>/dev/null || true
            docker network rm guacnet 2>/dev/null || true
            info "Guacamole dihapus."
            ;;
    esac

    info "Selesai."
}

# ── 11. Summary ──────────────────────────────────────────────
print_summary() {
    section "Summary"
    SERVER_IP=$(get_server_ip)

    echo -e "${BOLD}VM Info:${NC}"
    echo -e "  Nama:  $VM_NAME"
    echo -e "  RAM:   ${RAM_MB}MB"
    echo -e "  vCPU:  $VCPUS"
    echo -e "  Disk:  ${DISK_GB}GB"
    echo -e "  VNC:   127.0.0.1:$VNC_PORT"
    echo ""
    echo -e "${BOLD}Virsh commands:${NC}"
    echo -e "  Start:     ${CYAN}virsh start $VM_NAME${NC}"
    echo -e "  Stop:      ${CYAN}virsh shutdown $VM_NAME${NC}"
    echo -e "  Force off: ${CYAN}virsh destroy $VM_NAME${NC}"
    echo -e "  Status:    ${CYAN}virsh dominfo $VM_NAME${NC}"
    echo -e "  VNC port:  ${CYAN}virsh vncdisplay $VM_NAME${NC}"
    echo ""
    echo -e "${BOLD}Eject ISO (sebelum restart installer):${NC}"
    echo -e "  ${CYAN}virsh change-media $VM_NAME sda --eject --force${NC}"
    echo ""
    echo -e "${BOLD}RDP setelah Windows terinstall:${NC}"
    echo -e "  Aktifkan Remote Desktop di Windows"
    echo -e "  Connect ke: ${CYAN}${SERVER_IP}:13389${NC}"
    echo ""
}

# ── MAIN ─────────────────────────────────────────────────────
print_banner
check_root

echo -e "${BOLD}Pilih aksi:${NC}"
echo -e "  ${CYAN}1${NC}) Setup penuh (install deps + download ISO + buat VM + viewer)"
echo -e "  ${CYAN}2${NC}) Setup viewer saja (untuk VM yang sudah jalan)"
echo -e "  ${CYAN}3${NC}) Hapus VM"
printf "\nPilihan [1-3]: "
read -r main_choice

case "$main_choice" in
    1)
        install_deps
        select_iso
        download_virtio
        configure_vm
        create_vm
        select_viewer
        print_summary
        ;;
    2)
        # Deteksi VM & VNC port
        EXISTING=$(virsh list --name 2>/dev/null | head -1)
        if [[ -n "$EXISTING" ]]; then
            VM_NAME="$EXISTING"
            ACTUAL_VNC=$(virsh vncdisplay "$VM_NAME" 2>/dev/null || echo ":1")
            VNC_PORT=$((5900 + ${ACTUAL_VNC#:}))
            info "VM ditemukan: $VM_NAME (VNC port: $VNC_PORT)"
        else
            warn "Tidak ada VM yang berjalan."
            printf "Masukkan VNC port [default: 5901]: "
            read -r vp
            VNC_PORT=${vp:-5901}
        fi
        select_viewer
        ;;
    3)
        delete_vm
        ;;
    *)
        die "Pilihan tidak valid"
        ;;
esac

info "${GREEN}${BOLD}Done!${NC}"
