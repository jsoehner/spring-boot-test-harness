#!/usr/bin/env bash
# Prepare the Firecracker binary, guest kernel, and ext4 rootfs image for the Firecracker microVM
# Usage: ./prepare_rootfs.sh [--jar PATH] [--port PORT] [--force]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FC_CACHE_DIR="${FC_CACHE_DIR:-${SCRIPT_DIR}/.firecracker}"
mkdir -p "${FC_CACHE_DIR}"

FIRECRACKER_BIN="${FIRECRACKER_BIN:-${FC_CACHE_DIR}/firecracker}"
KERNEL_PATH="${KERNEL_PATH:-${FC_CACHE_DIR}/kernel.img}"
ROOTFS_PATH="${ROOTFS_PATH:-${FC_CACHE_DIR}/rootfs.img}"
JAR_PATH="${JAR_PATH:-${SCRIPT_DIR}/target_app/target/target-app-0.0.1-SNAPSHOT.jar}"
APP_PORT="${APP_PORT:-8080}"
EXTRACT_PATH="${EXTRACT_PATH:-/tmp/fc_rootfs_extracted_$$}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --jar)
            JAR_PATH="$2"
            shift 2
            ;;
        --port)
            APP_PORT="$2"
            shift 2
            ;;
        --rootfs)
            ROOTFS_PATH="$2"
            shift 2
            ;;
        --kernel)
            KERNEL_PATH="$2"
            shift 2
            ;;
        --fc-bin)
            FIRECRACKER_BIN="$2"
            shift 2
            ;;
        --force)
            FORCE_REBUILD=true
            shift
            ;;
        *)
            shift
            ;;
    esac
done

echo "=== Firecracker MicroVM Provisioning & RootFS Preparation ==="
if [ "$(uname -s)" != "Linux" ]; then
    echo "Error: Firecracker microVM provisioning requires a Linux host." >&2
    exit 1
fi

ARCH="$(uname -m)"
FC_VERSION="${FC_VERSION:-v1.10.1}"

# 1. Ensure Firecracker binary is available
if ! command -v "${FIRECRACKER_BIN}" >/dev/null 2>&1 && [ ! -x "${FIRECRACKER_BIN}" ]; then
    if command -v firecracker >/dev/null 2>&1; then
        FIRECRACKER_BIN="$(command -v firecracker)"
    else
        echo "[*] Downloading Firecracker ${FC_VERSION} (${ARCH}) to ${FIRECRACKER_BIN}..."
        mkdir -p "$(dirname "${FIRECRACKER_BIN}")"
        curl -fsSL "https://github.com/firecracker-microvm/firecracker/releases/download/${FC_VERSION}/firecracker-${FC_VERSION}-${ARCH}.tgz" \
            | tar -xz -C "$(dirname "${FIRECRACKER_BIN}")" --strip-components=1 "release-${FC_VERSION}-${ARCH}/firecracker-${FC_VERSION}-${ARCH}"
        mv "$(dirname "${FIRECRACKER_BIN}")/firecracker-${FC_VERSION}-${ARCH}" "${FIRECRACKER_BIN}"
        chmod +x "${FIRECRACKER_BIN}"
    fi
fi
echo "[+] Firecracker binary: ${FIRECRACKER_BIN} ($("${FIRECRACKER_BIN}" --version | head -n 1))"

# 2. Ensure Guest Kernel (vmlinux) is available
if [ ! -f "${KERNEL_PATH}" ]; then
    echo "[*] Downloading Firecracker guest kernel (vmlinux 5.10 for ${ARCH}) to ${KERNEL_PATH}..."
    mkdir -p "$(dirname "${KERNEL_PATH}")"
    LATEST_KERNEL_KEY="$(curl -fsSL "http://spec.ccfc.min.s3.amazonaws.com/?prefix=firecracker-ci/v1.10/${ARCH}/vmlinux-5.10&list-type=2" \
        | grep -oE "firecracker-ci/v1\.10/${ARCH}/vmlinux-5\.10\.[0-9]{1,3}" | sort -V | tail -n 1 || true)"
    if [ -z "${LATEST_KERNEL_KEY}" ]; then
        LATEST_KERNEL_KEY="firecracker-ci/v1.10/${ARCH}/vmlinux-5.10.223"
    fi
    curl -fsSL -o "${KERNEL_PATH}" "https://s3.amazonaws.com/spec.ccfc.min/${LATEST_KERNEL_KEY}"
fi
echo "[+] Guest kernel image: ${KERNEL_PATH}"

# 3. Ensure Target JAR exists
if [ ! -f "${JAR_PATH}" ]; then
    echo "[*] Target JAR not found at ${JAR_PATH}. Attempting to build..."
    "${SCRIPT_DIR}/build_app.sh"
fi

if [ ! -f "${JAR_PATH}" ]; then
    echo "Error: Target JAR file does not exist at ${JAR_PATH}." >&2
    exit 1
fi

# 4. Check if existing RootFS is already up-to-date for this host + JAR + port
HOST_FINGERPRINT="$(hostname)-$(cat /etc/machine-id 2>/dev/null || uname -r)"
JAR_HASH="$(sha256sum "${JAR_PATH}" | awk '{print $1}')"
DESIRED_META="host=${HOST_FINGERPRINT}|jar=${JAR_HASH}|port=${APP_PORT}"
META_FILE="${FC_CACHE_DIR}/.rootfs_meta"

if [ "${FORCE_REBUILD}" != "true" ] && [ -f "${ROOTFS_PATH}" ] && [ -f "${META_FILE}" ]; then
    CURRENT_META="$(cat "${META_FILE}" 2>/dev/null || true)"
    if [ "${CURRENT_META}" = "${DESIRED_META}" ]; then
        echo "[+] RootFS image (${ROOTFS_PATH}) is already up-to-date for current host and JAR."
        echo "${HOST_FINGERPRINT}" > "${FC_CACHE_DIR}/.host_id"
        exit 0
    fi
fi

# 5. Build ext4 RootFS with Host JRE & Target JAR
if ! command -v mke2fs >/dev/null 2>&1; then
    echo "Error: 'mke2fs' (e2fsprogs) is required to build the ext4 Firecracker rootfs image." >&2
    exit 1
fi

if ! command -v java >/dev/null 2>&1; then
    echo "Error: Java runtime not found on host to populate Firecracker rootfs." >&2
    exit 1
fi

JAVA_BIN_REAL="$(readlink -f "$(command -v java)")"
JAVA_HOME_DIR="$(dirname "$(dirname "${JAVA_BIN_REAL}")")"

echo "[*] Assembling minimal Linux RootFS with JRE (${JAVA_HOME_DIR}) and JAR (${JAR_PATH})..."
rm -rf "${EXTRACT_PATH}"
mkdir -p "${EXTRACT_PATH}"/{usr/bin,usr/sbin,usr/lib,usr/lib64,proc,sys,dev,tmp,var/tmp,etc,root,app,opt/jre/bin}
ln -s usr/bin "${EXTRACT_PATH}/bin"
ln -s usr/sbin "${EXTRACT_PATH}/sbin"
ln -s usr/lib "${EXTRACT_PATH}/lib"
ln -s usr/lib64 "${EXTRACT_PATH}/lib64"

cat << 'EOF' > "${EXTRACT_PATH}/etc/passwd"
root:x:0:0:root:/root:/bin/sh
nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
EOF
cat << 'EOF' > "${EXTRACT_PATH}/etc/group"
root:x:0:
nobody:x:65534:
EOF
cat << 'EOF' > "${EXTRACT_PATH}/etc/hosts"
127.0.0.1   localhost
172.16.0.2  firecracker-vm
EOF
cat << 'EOF' > "${EXTRACT_PATH}/etc/nsswitch.conf"
hosts: files dns
passwd: files
group: files
EOF

cp -L "${JAVA_HOME_DIR}/bin/java" "${EXTRACT_PATH}/opt/jre/bin/java"
cp -rL "${JAVA_HOME_DIR}/lib" "${EXTRACT_PATH}/opt/jre/lib"
if [ -e "${JAVA_HOME_DIR}/conf" ]; then
    cp -rL "${JAVA_HOME_DIR}/conf" "${EXTRACT_PATH}/opt/jre/conf"
fi
rm -f "${EXTRACT_PATH}/opt/jre/lib/ct.sym" "${EXTRACT_PATH}/opt/jre/lib/src.zip"

if [ -d /etc/crypto-policies ]; then
    cp -rL /etc/crypto-policies "${EXTRACT_PATH}/etc/crypto-policies"
fi

for cmd in sh bash mount ip mkdir cat sleep ls uname; do
    bin_path="$(command -v "$cmd" 2>/dev/null || true)"
    if [ -n "$bin_path" ] && [ -f "$bin_path" ]; then
        cp -L "$bin_path" "${EXTRACT_PATH}/usr/bin/$cmd"
    fi
done

LIBS=$(ldd "${EXTRACT_PATH}"/usr/bin/* "${EXTRACT_PATH}/opt/jre/bin/java" "${EXTRACT_PATH}"/opt/jre/lib/*.so "${EXTRACT_PATH}"/opt/jre/lib/server/*.so 2>/dev/null \
    | grep -oE '/[^ ]+' | sort -u)
for lib in $LIBS \
    /lib64/libnss_files.so.2 /lib64/libnss_dns.so.2 /lib64/libresolv.so.2 /lib64/libpthread.so.0 /lib64/libdl.so.2 /lib64/librt.so.1 \
    /lib/x86_64-linux-gnu/libnss_files.so.2 /lib/x86_64-linux-gnu/libnss_dns.so.2 /lib/x86_64-linux-gnu/libresolv.so.2; do
    if [ -e "$lib" ]; then
        mkdir -p "${EXTRACT_PATH}$(dirname "$lib")"
        cp -L "$lib" "${EXTRACT_PATH}${lib}"
    fi
done

cp "${JAR_PATH}" "${EXTRACT_PATH}/app/target-app.jar"

cat << EOF > "${EXTRACT_PATH}/usr/sbin/fc-init"
#!/bin/sh
export PATH=/opt/jre/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/root
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /tmp
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true

ip link set lo up 2>/dev/null || true
ip addr add 172.16.0.2/24 dev eth0 2>/dev/null || true
ip link set eth0 up 2>/dev/null || true
ip route add default via 172.16.0.1 2>/dev/null || true

echo "[fc-init] Booted Firecracker Guest Kernel: \$(uname -s -r -m 2>/dev/null || echo Linux)"
echo "[fc-init] Launching Spring Boot JAR in Firecracker microVM on port ${APP_PORT}..."
exec /opt/jre/bin/java -XX:+UseSerialGC -Xms128m -Xmx512m -Djava.security.egd=file:/dev/./urandom -jar /app/target-app.jar --server.address=0.0.0.0 --server.port=${APP_PORT}
EOF
chmod +x "${EXTRACT_PATH}/usr/sbin/fc-init"

echo "[*] Packing ext4 rootfs image at ${ROOTFS_PATH}..."
mkdir -p "$(dirname "${ROOTFS_PATH}")"
rm -f "${ROOTFS_PATH}"
mke2fs -q -F -t ext4 -d "${EXTRACT_PATH}" "${ROOTFS_PATH}" 450M
rm -rf "${EXTRACT_PATH}"

echo "${DESIRED_META}" > "${META_FILE}"
echo "${HOST_FINGERPRINT}" > "${FC_CACHE_DIR}/.host_id"
echo "[+] Firecracker RootFS preparation complete: ${ROOTFS_PATH}"
