#!/bin/bash
#
# arch_install.sh — Semi-automated Arch Linux + Hyprland installer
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

    echo "Updating Arch Linux keyring..."
    pacman -Sy --noconfirm archlinux-keyring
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
    mkdir -p /mnt/boot
    mount "$EFI_PART" /mnt/boot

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
# Main execution
# ---------------------------------------------------------------------------
check_root
check_internet
setup_system
select_disk
partition_disk
review_and_format