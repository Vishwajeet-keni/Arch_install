#!/bin/bash
#
# arch_install.sh — Semi-automated Arch Linux + Hyprland installer
#
# PREREQUISITE: You must already be connected to the internet before running
# this script (e.g. via `iwctl` on the live ISO to join Wi-Fi, or ethernet).
# That's also how you'd pull this script itself onto the live environment in
# the first place, so Wi-Fi setup is intentionally NOT handled here.
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Phase 1: Pre-installation & Partitioning
# ---------------------------------------------------------------------------

# Ensure script is run as root
check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "Error: This script must be run as root (use sudo)."
        exit 1
    fi
}

# Function to check internet connection
check_internet() {
    echo "Checking internet connection..."
    if ! ping -c 1 archlinux.org >/dev/null 2>&1; then
        echo "Error: No internet connection detected."
        echo "Please connect using iwctl or nmtui and re-run this script."
        exit 1
    fi
    echo "Internet connection verified."
}

# Function to initialize keyring and system clock
setup_system() {
    echo "Updating system clock..."
    timedatectl set-ntp true

    echo "Synchronizing package databases..."
    pacman -Sy

    echo "Updating Arch Linux keyring..."
    pacman -S --noconfirm archlinux-keyring
}

# Function to list and select disks
select_disk() {
    echo -e "\nAvailable storage devices:"
    lsblk -p -o NAME,SIZE,TYPE,MODEL | awk '$3=="disk" || NR==1'

    echo ""
    read -r -p "Enter the disk you want to partition (e.g., /dev/nvme0n1 or /dev/sda): " TARGET_DISK

    if [ ! -b "$TARGET_DISK" ]; then
        echo "Error: $TARGET_DISK is not a valid block device."
        exit 1
    fi

    # NVMe / eMMC devices need a 'p' before the partition number (nvme0n1p1),
    # plain sd*/vd* devices don't (sda1). Detect this once so later prompts
    # can show the correct example instead of guessing.
    if [[ "$TARGET_DISK" =~ (nvme|mmcblk) ]]; then
        PART_SUFFIX="p"
    else
        PART_SUFFIX=""
    fi

    echo "Selected disk: $TARGET_DISK"
}

# Validate that a partition variable is a real block device and belongs
# to the disk the user selected. Exits on failure so a typo can't silently
# point mkfs at the wrong device later.
validate_partition() {
    local label="$1"
    local part="$2"

    if [ -z "$part" ]; then
        return 0   # allowed to be empty (e.g. optional swap)
    fi

    if [ ! -b "$part" ]; then
        echo "Error: $label partition '$part' is not a valid block device."
        exit 1
    fi

    if [[ "$part" != "$TARGET_DISK"* ]]; then
        echo "Error: $label partition '$part' does not belong to selected disk '$TARGET_DISK'."
        exit 1
    fi
}

# Function to launch cfdisk and assign partitions
partition_disk() {
    echo -e "\nLaunching cfdisk on $TARGET_DISK..."
    echo "Create your layout (e.g., EFI System partition, Root partition, Swap if desired) and Write changes."
    read -r -p "Press [ENTER] to open cfdisk..."

    cfdisk "$TARGET_DISK"

    echo -e "\nUpdated partition table:"
    lsblk -p -o NAME,SIZE,TYPE,FSTYPE "$TARGET_DISK"

    echo ""
    read -r -p "Enter your EFI partition (e.g., ${TARGET_DISK}${PART_SUFFIX}1): " EFI_PART
    read -r -p "Enter your ROOT partition (e.g., ${TARGET_DISK}${PART_SUFFIX}2): " ROOT_PART
    read -r -p "Enter SWAP partition (optional, press ENTER to skip): " SWAP_PART

    validate_partition "EFI" "$EFI_PART"
    validate_partition "ROOT" "$ROOT_PART"
    validate_partition "SWAP" "$SWAP_PART"

    echo -e "\nConfirmed partitions:"
    echo "  EFI  : $EFI_PART"
    echo "  ROOT : $ROOT_PART"
    [ -n "$SWAP_PART" ] && echo "  SWAP : $SWAP_PART"

    echo ""
    echo "WARNING: The next phase will FORMAT these partitions. All data on them will be erased."
    read -r -p "Type 'yes' to continue: " CONFIRM
    if [ "$CONFIRM" != "yes" ]; then
        echo "Aborted by user."
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Phase 2: Formatting & Mounting
# ---------------------------------------------------------------------------

# Actually formats the partitions according to $ROOT_FS.
format_partitions() {
    echo "Formatting EFI partition ($EFI_PART) as FAT32..."
    mkfs.fat -F 32 "$EFI_PART"

    case "$ROOT_FS" in
        ext4)
            echo "Formatting ROOT partition ($ROOT_PART) as ext4..."
            mkfs.ext4 -F "$ROOT_PART"
            ;;
        btrfs)
            if ! command -v mkfs.btrfs >/dev/null 2>&1; then
                echo "mkfs.btrfs not found, installing btrfs-progs..."
                pacman -Sy --noconfirm btrfs-progs
            fi
            echo "Formatting ROOT partition ($ROOT_PART) as btrfs..."
            mkfs.btrfs -f "$ROOT_PART"
            ;;
    esac

    if [ -n "$SWAP_PART" ]; then
        echo "Setting up swap on $SWAP_PART..."
        mkswap "$SWAP_PART"
    fi
}

# Mounts everything to /mnt. For btrfs, creates @ and @home subvolumes
# (the standard Arch layout) so a later snapshot/rollback setup is possible
# without having to redo partitioning.
mount_partitions() {
    if [ "$ROOT_FS" = "btrfs" ]; then
        echo "Creating btrfs subvolumes..."
        mount "$ROOT_PART" /mnt
        btrfs subvolume create /mnt/@
        btrfs subvolume create /mnt/@home
        umount /mnt

        echo "Mounting btrfs subvolumes..."
        mount -o compress=zstd,subvol=@ "$ROOT_PART" /mnt
        mkdir -p /mnt/home
        mount -o compress=zstd,subvol=@home "$ROOT_PART" /mnt/home
    else
        echo "Mounting root partition..."
        mount "$ROOT_PART" /mnt
    fi

    echo "Mounting EFI partition..."
    mkdir -p /mnt/efi
    mount "$EFI_PART" /mnt/efi

    if [ -n "$SWAP_PART" ]; then
        echo "Enabling swap..."
        swapon "$SWAP_PART"
    fi

    echo -e "\nMount summary:"
    lsblk -p -o NAME,SIZE,FSTYPE,MOUNTPOINT "$TARGET_DISK"
}

# Picks a default filesystem for ROOT (ext4), shows you the plan, and gives
# you one line to override it (e.g. switch to btrfs) before anything
# irreversible happens.
review_and_format() {
    ROOT_FS="ext4"   # default — change here if you want it hardcoded instead

    echo -e "\n--- Partition & Filesystem Review ---"
    echo "  EFI  : $EFI_PART -> FAT32"
    echo "  ROOT : $ROOT_PART -> $ROOT_FS (default)"
    [ -n "$SWAP_PART" ] && echo "  SWAP : $SWAP_PART -> linux-swap"
    echo "--------------------------------------"

    read -r -p "Press ENTER to keep '$ROOT_FS' for ROOT, or type 'btrfs' to switch: " FS_CHOICE
    if [ "$FS_CHOICE" = "btrfs" ]; then
        ROOT_FS="btrfs"
    fi

    echo -e "\nFinal plan: ROOT will be formatted as $ROOT_FS."
    read -r -p "Type 'yes' to format and mount now: " CONFIRM
    if [ "$CONFIRM" != "yes" ]; then
        echo "Aborted by user."
        exit 1
    fi

    format_partitions
    mount_partitions
}

# ---------------------------------------------------------------------------
# Phase 3: Hardware & Driver Detection
# ---------------------------------------------------------------------------

# CPU vendor -> microcode package. Same mapping archinstall's hardware.py
# uses (AuthenticAMD / GenuineIntel from /proc/cpuinfo), just done in bash.
detect_cpu() {
    local vendor
    vendor=$(grep -m1 'vendor_id' /proc/cpuinfo | awk '{print $3}')

    case "$vendor" in
        GenuineIntel) MICROCODE_PKG="intel-ucode" ;;
        AuthenticAMD) MICROCODE_PKG="amd-ucode" ;;
        *)
            echo "Warning: Unrecognized CPU vendor '$vendor' — skipping microcode."
            MICROCODE_PKG=""
            ;;
    esac
}

# GPU detection. Reuses JaKooLit's lspci pattern (lspci -k | grep VGA/3D |
# grep -iq <vendor>) rather than anything heavier — checks each vendor
# independently so hybrid laptops (e.g. Intel+Nvidia) get both package sets.
detect_gpu() {
    GPU_PKGS=()
    local gpu_line
    gpu_line=$(lspci -k | grep -A 2 -E "(VGA|3D)" || true)

    if echo "$gpu_line" | grep -iq nvidia; then
        GPU_PKGS+=("nvidia-dkms" "nvidia-utils" "nvidia-settings")
        DETECTED_GPUS+="nvidia "
    fi
    if echo "$gpu_line" | grep -iq amd; then
        GPU_PKGS+=("mesa" "xf86-video-amdgpu" "vulkan-radeon")
        DETECTED_GPUS+="amd "
    fi
    if echo "$gpu_line" | grep -iq intel; then
        GPU_PKGS+=("mesa" "vulkan-intel" "intel-media-driver")
        DETECTED_GPUS+="intel "
    fi

    if [ -z "$DETECTED_GPUS" ]; then
        echo "Warning: No known GPU vendor detected via lspci."
    fi

    # de-duplicate (e.g. mesa appears for both amd and intel)
    if [ "${#GPU_PKGS[@]}" -gt 0 ]; then
        mapfile -t GPU_PKGS < <(printf "%s\n" "${GPU_PKGS[@]}" | sort -u)
    fi
}

# Auto-detects everything, shows what it found, lets you override the
# microcode package or drop GPU packages before pacstrap installs anything.
review_hardware() {
    DETECTED_GPUS=""
    detect_cpu
    detect_gpu

    echo -e "\n--- Hardware Detection Review ---"
    echo "  CPU microcode : ${MICROCODE_PKG:-none detected}"
    echo "  GPU vendor(s) : ${DETECTED_GPUS:-none detected}"
    echo "  GPU packages  : ${GPU_PKGS[*]:-none}"
    echo "----------------------------------"

    read -r -p "Press ENTER to accept, or type 'skip-gpu' to install no GPU drivers: " HW_CHOICE
    if [ "$HW_CHOICE" = "skip-gpu" ]; then
        GPU_PKGS=()
        echo "GPU driver packages cleared."
    fi
}

# ---------------------------------------------------------------------------
# Phase 3 (cont.): Base System Install & fstab
# ---------------------------------------------------------------------------

# Core packages taken directly from your own install notes (HP 348 G5 run).
# Microcode and GPU packages are appended dynamically from detection above.
pacstrap_and_fstab() {
    local base_pkgs=(
        base base-devel linux linux-headers linux-firmware
        sudo git nvim fastfetch btop make cmake curl wget
        bluez bluez-utils networkmanager cargo gcc mpv pipewire
        efibootmgr grub dosfstools mtools os-prober
    )

    local all_pkgs=("${base_pkgs[@]}")
    [ -n "$MICROCODE_PKG" ] && all_pkgs+=("$MICROCODE_PKG")
    if [ "${#GPU_PKGS[@]}" -gt 0 ]; then
        all_pkgs+=("${GPU_PKGS[@]}")
    fi

    echo -e "\n--- Pacstrap Package Review ---"
    printf '  %s\n' "${all_pkgs[@]}"
    echo "--------------------------------"
    read -r -p "Press ENTER to pacstrap with this list, or Ctrl+C to abort: " _

    echo "Installing base system into /mnt..."
    pacstrap -K /mnt "${all_pkgs[@]}"

    echo "Generating fstab..."
    genfstab -U /mnt >> /mnt/etc/fstab
}

# ---------------------------------------------------------------------------
# Phase 4: System Configuration inside arch-chroot
# ---------------------------------------------------------------------------

# Uses IP geolocation (live ISO already has curl + internet from check_internet)
# so we don't need to fix up /etc/resolv.conf inside the chroot just for this.
detect_timezone() {
    DETECTED_TZ=$(curl -s --max-time 5 https://ipapi.co/timezone || true)
    if [ -z "$DETECTED_TZ" ]; then
        echo "Could not auto-detect timezone (no response from geolocation service)."
        DETECTED_TZ=""
    fi
}

# Gathers hostname/username/timezone, writes an inner script into the new
# system, and runs it once via arch-chroot — same "generate then execute"
# pattern your dotfiles post-install step already uses.
configure_chroot() {
    read -r -p "Enter hostname for this machine: " HOSTNAME
    read -r -p "Enter username to create: " USERNAME

    detect_timezone
    if [ -n "$DETECTED_TZ" ]; then
        read -r -p "Detected timezone: $DETECTED_TZ — use this? [Y/n]: " TZ_CONFIRM
    else
        TZ_CONFIRM="n"
    fi

    if [[ "$TZ_CONFIRM" =~ ^[Nn] ]]; then
        echo "Browse available zones with: ls /usr/share/zoneinfo/<Region>"
        read -r -p "Enter timezone (e.g. Asia/Kolkata): " TIMEZONE
    else
        TIMEZONE="$DETECTED_TZ"
    fi

    cat > /mnt/root/chroot_setup.sh <<CHROOT_EOF
#!/bin/bash
set -euo pipefail

# Hostname
echo "127.0.1.1 $HOSTNAME" >> /etc/hosts
echo "$HOSTNAME" > /etc/hostname

# Timezone
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc

# Locale
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

# Root password
echo "Set root password:"
passwd

# Sudo user
useradd -m -g users -G wheel,storage,video,audio -s /bin/bash "$USERNAME"
echo "Set password for $USERNAME:"
passwd "$USERNAME"
sed -i -E 's/^# %wheel ALL=\(ALL(:ALL)?\) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# GRUB (matches /mnt/efi mountpoint from Phase 2)
grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB
grub-mkconfig -o /boot/grub/grub.cfg

# Services
systemctl enable bluetooth
systemctl enable NetworkManager
CHROOT_EOF

    chmod +x /mnt/root/chroot_setup.sh
    arch-chroot /mnt /root/chroot_setup.sh
    rm -f /mnt/root/chroot_setup.sh
}

# ---------------------------------------------------------------------------
# Phase 5: Dotfiles Deployment (post-install, handed off to your install.sh)
# ---------------------------------------------------------------------------

DOTFILES_REPO="https://github.com/Vishwajeet-keni/dotfiles.git"

# Runs as the new user (not root) so file ownership in $HOME is correct.
# Copies resolv.conf into the chroot first since cloning needs working DNS
# in there; NetworkManager will take over /etc/resolv.conf on first real boot.
# git config url.insteadOf forces the hypr_bar submodule (declared as
# git@github.com:...) to fetch over HTTPS too — a fresh machine has no SSH
# keys yet, so the plain SSH URL would otherwise hang/fail here.
deploy_dotfiles() {
    echo "Copying resolv.conf into chroot for dotfiles clone..."
    cp /etc/resolv.conf /mnt/etc/resolv.conf

    cat > /mnt/root/dotfiles_setup.sh <<DOTFILES_EOF
#!/bin/bash
set -euo pipefail

runuser -l "$USERNAME" -c '
    git config --global url."https://github.com/".insteadOf "git@github.com:"
    git clone --recurse-submodules "$DOTFILES_REPO" "\$HOME/dotfiles"
    bash "\$HOME/dotfiles/install.sh"
'
DOTFILES_EOF

    chmod +x /mnt/root/dotfiles_setup.sh
    arch-chroot /mnt /root/dotfiles_setup.sh
    rm -f /mnt/root/dotfiles_setup.sh
}

# ---------------------------------------------------------------------------
# Main execution
# ---------------------------------------------------------------------------
check_root
check_internet
setup_system
select_disk
partition_disk
review_and_format
review_hardware
pacstrap_and_fstab
configure_chroot
deploy_dotfiles