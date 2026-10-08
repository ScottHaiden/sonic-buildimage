#!/bin/bash

set -e

if ! grep -q 'root=/dev/ram0' /proc/cmdline; then
    exit 0
fi

echo "Boot from ramdisk"

if ! mountpoint -q /var/lib/docker; then
    echo "Mounting tmpfs on /var/lib/docker"

    # Create a temporary mount point to access the original data
    mkdir -p /tmp/docker-orig
    mount --bind /var/lib/docker /tmp/docker-orig
    mount --make-private /tmp/docker-orig

    # Mount the new tmpfs for Docker (requires CONFIG_TMPFS_XATTR=y in kernel)
    echo "docker-ramdisk: Mounting tmpfs on /var/lib/docker with user_xattr"
    mount -t tmpfs -o size=4G tmpfs /var/lib/docker

    # Restore data if any existed
    # Optimize UKI: if we have a compressed dockerfs, unpack it.
    # Otherwise, fall back to copying from existing directory (LEGACY)
    if [ -f "/usr/share/docker/dockerfs.tar.gz" ]; then
        echo "docker-ramdisk: Unpacking dockerfs.tar.gz to /var/lib/docker..."
        tar -xzf /usr/share/docker/dockerfs.tar.gz -C /var/lib/docker/
    elif [ "$(ls -A /tmp/docker-orig)" ]; then
        echo "Restoring existing docker data..."
        cp -a /tmp/docker-orig/. /var/lib/docker/
        # Clean up stale overlayfs work directories to prevent "upperdir is in-use" errors
        find /var/lib/docker/overlay2 -maxdepth 2 -name "work" -type d -exec rm -rf {} + 2>/dev/null || true
    fi

    # Cleanup
    umount /tmp/docker-orig || true
    rmdir /tmp/docker-orig || true
fi
