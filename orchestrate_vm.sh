#!/usr/bin/env bash
# orchestrate_vm.sh - Manage Application & Sandbox Lifecycle and Test Execution
# Supports multiple platforms (macOS, Linux, WSL), isolation modes, KVM setup,
# interactive prompting on new Linux systems, and external target applications.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

FC_CACHE_DIR="${FC_CACHE_DIR:-${SCRIPT_DIR}/.firecracker}"
mkdir -p "${FC_CACHE_DIR}"

# Defaults
MODE="${MODE:-auto}"
APP_PORT="${APP_PORT:-8080}"
VM_NAME="harness-target-app"

if [ -z "${FIRECRACKER_BIN:-}" ]; then
    if command -v firecracker >/dev/null 2>&1; then
        FIRECRACKER_BIN="$(command -v firecracker)"
    else
        FIRECRACKER_BIN="${FC_CACHE_DIR}/firecracker"
    fi
fi

if [ -z "${KERNEL_PATH:-}" ]; then
    if [ -f "/usr/local/bin/kernel.img" ]; then
        KERNEL_PATH="/usr/local/bin/kernel.img"
    else
        KERNEL_PATH="${FC_CACHE_DIR}/kernel.img"
    fi
fi

if [ -z "${ROOTFS_PATH:-}" ]; then
    if [ -f "/usr/local/bin/rootfs.img" ]; then
        ROOTFS_PATH="/usr/local/bin/rootfs.img"
    else
        ROOTFS_PATH="${FC_CACHE_DIR}/rootfs.img"
    fi
fi

SOCK_PATH="${SOCK_PATH:-/tmp/firecracker_${APP_PORT}.sock}"
BRIDGE_SOCK="${BRIDGE_SOCK:-/tmp/fc_bridge_${APP_PORT}.sock}"
CONFIG_PATH="${SCRIPT_DIR}/config.json"
APP_JAR="${APP_JAR:-${SCRIPT_DIR}/target_app/target/target-app-0.0.1-SNAPSHOT.jar}"
HEALTH_PATH="${HEALTH_PATH:-/actuator/health}"
CUSTOM_TESTS="${CUSTOM_TESTS:-}"
SKIP_BUILD=false
KEEP_RUNNING=false
NON_INTERACTIVE="${NON_INTERACTIVE:-false}"
FORCE_PROMPT="${FORCE_PROMPT:-false}"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"
}

usage() {
    cat <<EOF
Usage: ./orchestrate_vm.sh [OPTIONS]

Options:
  --mode [auto|direct|firecracker|mock]
                      Execution mode:
                        - direct: Run Spring Boot application directly on host (macOS / Linux / Windows)
                        - firecracker: Run in Firecracker microVM (requires Linux with /dev/kvm)
                        - mock: Run Python lightweight mock server
                        - auto: Auto-detect based on host capabilities & prompt on new Linux systems (default)
  --jar PATH          Path to target application JAR (defaults to internal target_app)
  --health-path PATH  HTTP path for application readiness check (default: /actuator/health)
  --custom-tests PATH Path to external pytest directory or test script from target repo
  --port PORT         Application port (default: 8080)
  --skip-build        Skip building the target JAR if already compiled
  --keep              Keep application running after tests finish
  --non-interactive   Do not prompt interactively on new/unconfigured Linux hosts
  --prompt            Force interactive execution mode / KVM prompt on Linux
  -h, --help          Show this help message
EOF
    exit 0
}

# Parse CLI arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)
            MODE="$2"
            shift 2
            ;;
        --jar)
            APP_JAR="$2"
            shift 2
            ;;
        --health-path)
            HEALTH_PATH="$2"
            shift 2
            ;;
        --custom-tests)
            CUSTOM_TESTS="$2"
            shift 2
            ;;
        --port)
            APP_PORT="$2"
            SOCK_PATH="/tmp/firecracker_${APP_PORT}.sock"
            BRIDGE_SOCK="/tmp/fc_bridge_${APP_PORT}.sock"
            shift 2
            ;;
        --skip-build)
            SKIP_BUILD=true
            shift
            ;;
        --keep)
            KEEP_RUNNING=true
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=true
            shift
            ;;
        --prompt)
            FORCE_PROMPT=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            ;;
    esac
done

if ! [[ "${HEALTH_PATH}" =~ ^/ ]]; then
    HEALTH_PATH="/${HEALTH_PATH}"
fi

OS_NAME="$(uname -s)"
CURRENT_HOST_ID="$(hostname)-$(cat /etc/machine-id 2>/dev/null || uname -r)"
SAVED_HOST_ID="$(cat "${FC_CACHE_DIR}/.host_id" 2>/dev/null || true)"
KVM_STATUS="unavailable"

enable_kvm_support() {
    log "Attempting to enable Linux KVM kernel modules and /dev/kvm access..."
    if ! [ -e /dev/kvm ]; then
        sudo modprobe kvm || true
        if grep -q "vmx" /proc/cpuinfo 2>/dev/null; then
            sudo modprobe kvm_intel || true
        elif grep -q "svm" /proc/cpuinfo 2>/dev/null; then
            sudo modprobe kvm_amd || true
        fi
    fi
    if [ -e /dev/kvm ] && { ! [ -r /dev/kvm ] || ! [ -w /dev/kvm ]; }; then
        sudo usermod -aG kvm "${USER:-$(id -un)}" 2>/dev/null || true
        sudo chmod 666 /dev/kvm 2>/dev/null || true
    fi
}

check_and_prompt_linux_host() {
    local kvm_exists=false
    local kvm_accessible=false
    local cpu_virt=false
    local fc_ready=false
    local is_new_linux_host=false

    if [ -e /dev/kvm ]; then
        kvm_exists=true
        if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
            kvm_accessible=true
            KVM_STATUS="accessible"
        else
            KVM_STATUS="permission_denied"
        fi
    else
        KVM_STATUS="missing_device"
    fi

    if grep -qE "vmx|svm" /proc/cpuinfo 2>/dev/null; then
        cpu_virt=true
    fi

    if { command -v "${FIRECRACKER_BIN}" >/dev/null 2>&1 || [ -x "${FIRECRACKER_BIN}" ]; } \
        && [ -f "${KERNEL_PATH}" ] && [ -f "${ROOTFS_PATH}" ]; then
        fc_ready=true
    fi

    if [ "${CURRENT_HOST_ID}" != "${SAVED_HOST_ID}" ]; then
        is_new_linux_host=true
    fi

    # Prompt user if running on another/new Linux system, if KVM/Firecracker is unconfigured, or if --prompt was passed
    if [ "${is_new_linux_host}" = true ] || [ "${kvm_accessible}" = false ] || [ "${fc_ready}" = false ] || [ "${FORCE_PROMPT}" = true ]; then
        echo ""
        echo "========================================================================"
        echo "  LINUX HOST & KVM VIRTUALIZATION DIAGNOSTIC"
        echo "========================================================================"
        echo "  Current Linux Host : ${CURRENT_HOST_ID} ($(uname -srm))"
        if [ -n "${SAVED_HOST_ID}" ] && [ "${is_new_linux_host}" = true ]; then
            echo "  Previous Host ID   : ${SAVED_HOST_ID} (New Linux system detected!)"
        elif [ -z "${SAVED_HOST_ID}" ]; then
            echo "  Host Registration  : Unregistered Linux system"
        fi
        echo "  CPU Virtualization : $([ "${cpu_virt}" = true ] && echo "Supported (VT-x / AMD-V)" || echo "Not detected in /proc/cpuinfo")"
        echo "  /dev/kvm Status    : ${KVM_STATUS}"
        echo "  Firecracker Assets : $([ "${fc_ready}" = true ] && echo "Provisioned" || echo "Not yet provisioned for this host")"
        echo "========================================================================"

        if [ -t 0 ] && [ "${NON_INTERACTIVE}" != "true" ] && [ "${HARNESS_PROMPTED:-0}" != "1" ]; then
            export HARNESS_PROMPTED=1
            if [ "${kvm_accessible}" = true ]; then
                echo "  This Linux system supports KVM hardware virtualization."
                echo "    [1] Run in Firecracker microVM mode (auto-provisions Firecracker & RootFS) [Recommended]"
                echo "    [2] Run in Direct Host JVM mode (no VM isolation)"
                read -r -p "  Select execution mode for this Linux system [1/2] (default: 1): " user_choice || user_choice="1"
                case "${user_choice:-1}" in
                    2|d|D|direct)
                        MODE="direct"
                        echo "${CURRENT_HOST_ID}" > "${FC_CACHE_DIR}/.host_id"
                        ;;
                    *)
                        MODE="firecracker"
                        echo "${CURRENT_HOST_ID}" > "${FC_CACHE_DIR}/.host_id"
                        ;;
                esac
            else
                echo "  WARNING: Firecracker requires read/write access to /dev/kvm."
                echo "    To support KVM on this Linux system:"
                echo "      1) Enable VT-x / AMD-V in BIOS/UEFI (or nestedVirtualization=true in WSL2)"
                echo "      2) Load KVM kernel module: sudo modprobe kvm_intel (or kvm_amd)"
                echo "      3) Grant /dev/kvm permissions: sudo usermod -aG kvm \$USER && sudo chmod 666 /dev/kvm"
                echo ""
                echo "    [1] Attempt to enable KVM access now via sudo and run Firecracker"
                echo "    [2] Fall back to Direct Host JVM mode (default)"
                read -r -p "  Select option [1/2] (default: 2): " kvm_choice || kvm_choice="2"
                if [ "${kvm_choice}" = "1" ] || [ "${kvm_choice}" = "y" ] || [ "${kvm_choice}" = "Y" ]; then
                    enable_kvm_support
                    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
                        KVM_STATUS="accessible"
                        MODE="firecracker"
                        echo "${CURRENT_HOST_ID}" > "${FC_CACHE_DIR}/.host_id"
                    else
                        log "Notice: /dev/kvm is still not accessible. Falling back to Direct Execution Mode."
                        MODE="direct"
                    fi
                else
                    MODE="direct"
                fi
            fi
        else
            # Non-interactive fallback
            if [ "${kvm_accessible}" = true ]; then
                log "Linux with accessible /dev/kvm detected. Selecting Firecracker microVM mode."
                MODE="firecracker"
            else
                log "Linux detected without accessible /dev/kvm (${KVM_STATUS}). Falling back to Direct Execution Mode."
                MODE="direct"
            fi
        fi
    else
        MODE="firecracker"
    fi
}

# Determine execution mode if auto
if [ "${MODE}" = "auto" ]; then
    if [ "${OS_NAME}" = "Darwin" ]; then
        log "macOS detected: Firecracker microVMs require Linux KVM. Selecting Direct Execution Mode."
        MODE="direct"
    elif [ "${OS_NAME}" = "Linux" ]; then
        check_and_prompt_linux_host
    else
        log "Non-Linux OS detected (${OS_NAME}). Selecting Direct Execution Mode."
        MODE="direct"
    fi
elif [ "${MODE}" = "firecracker" ] && [ "${OS_NAME}" = "Linux" ]; then
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        KVM_STATUS="accessible"
    else
        check_and_prompt_linux_host
    fi
fi

export HARNESS_EXECUTION_MODE="${MODE}"
export HARNESS_KVM_STATUS="${KVM_STATUS}"
export HARNESS_HOST_ID="${CURRENT_HOST_ID}"

log "Active execution mode: ${MODE}"
log "Target application port: ${APP_PORT}"
log "Target health path: ${HEALTH_PATH}"
log "Target application JAR: ${APP_JAR}"

# Process cleanup handler
APP_PID=""
cleanup() {
    if [ "${KEEP_RUNNING}" = true ]; then
        log "Keep-running flag set. Process left running with PID: ${APP_PID}"
        return
    fi

    if [ -n "${APP_PID}" ]; then
        log "Cleaning up process (PID: ${APP_PID})..."
        kill -15 "${APP_PID}" 2>/dev/null || true
        wait "${APP_PID}" 2>/dev/null || true
        log "Process stopped."
    fi

    for pid_file in .app_pid .vm_pid .host_bridge_pid .ns_bridge_pid; do
        if [ -f "${pid_file}" ]; then
            pid_val="$(cat "${pid_file}" 2>/dev/null || true)"
            if [ -n "${pid_val}" ]; then
                kill -15 "${pid_val}" 2>/dev/null || true
                wait "${pid_val}" 2>/dev/null || true
            fi
            rm -f "${pid_file}" 2>/dev/null || true
        fi
    done

    rm -f "${SOCK_PATH}" "${BRIDGE_SOCK}" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Step 1: Health Check Function
wait_for_health() {
    local target_url="http://localhost:${APP_PORT}${HEALTH_PATH}"
    local max_retries=60
    local count=0

    log "Waiting for application to respond at ${target_url}..."
    while ! curl -s -f "${target_url}" >/dev/null 2>&1; do
        if [ ${count} -ge ${max_retries} ]; then
            log "Error: Application failed to respond at ${target_url} within ${max_retries}s."
            if [ -f ".app.log" ]; then
                log "--- Last 25 lines of application log ---"
                tail -n 25 .app.log
                log "----------------------------------------"
            fi
            return 1
        fi
        sleep 1
        count=$((count + 1))
    done
    log "SUCCESS: Application is UP and responding!"
    return 0
}

# Step 2: Run Harness Tests
run_tests() {
    log "Executing test harness suite..."
    HARNESS_EXECUTION_MODE="${MODE}" \
    HARNESS_KVM_STATUS="${KVM_STATUS}" \
    HARNESS_HOST_ID="${CURRENT_HOST_ID}" \
    HARNESS_PROMPTED="${HARNESS_PROMPTED:-1}" \
    HEALTH_PATH="${HEALTH_PATH}" \
    CUSTOM_TESTS="${CUSTOM_TESTS}" \
    "${SCRIPT_DIR}/run_harness.sh" "http://localhost:${APP_PORT}"
    log "SUCCESS: All harness steps completed successfully!"
}

# Helper to start TCP <-> UNIX socket relays (uses socat if available, else Python)
start_host_tcp_to_unix_bridge() {
    local tcp_port="$1"
    local unix_sock="$2"
    if command -v socat >/dev/null 2>&1; then
        socat "TCP-LISTEN:${tcp_port},fork,reuseaddr" "UNIX-CONNECT:${unix_sock}" >/dev/null 2>&1 </dev/null &
        echo $! > .host_bridge_pid
    else
        python3 - "${tcp_port}" "${unix_sock}" >/dev/null 2>&1 </dev/null &
        echo $! > .host_bridge_pid
    fi << 'PYEOF'
import socket, sys, threading
port, unix_path = int(sys.argv[1]), sys.argv[2]
def pipe(src, dst):
    try:
        while data := src.recv(65536):
            dst.sendall(data)
    except Exception:
        pass
    finally:
        try: src.close()
        except Exception: pass
        try: dst.close()
        except Exception: pass
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(128)
while True:
    client, _ = srv.accept()
    try:
        upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        upstream.connect(unix_path)
        threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
        threading.Thread(target=pipe, args=(upstream, client), daemon=True).start()
    except Exception:
        client.close()
PYEOF
}

# Step 3: Execution Modes
case "${MODE}" in
    direct)
        log "Starting application in Direct Host Mode..."
        if ! command -v java >/dev/null 2>&1; then
            echo "Error: Java Runtime Environment is required for direct mode." >&2
            exit 1
        fi

        if [ ! -f "${APP_JAR}" ]; then
            if [ "${SKIP_BUILD}" = true ]; then
                echo "Error: Target JAR not found at ${APP_JAR} and --skip-build was specified." >&2
                exit 1
            fi
            log "Application JAR not found at ${APP_JAR}. Triggering build..."
            "${SCRIPT_DIR}/build_app.sh"
        fi

        java -jar "${APP_JAR}" --server.port="${APP_PORT}" > .app.log 2>&1 </dev/null &
        APP_PID=$!
        echo "${APP_PID}" > .app_pid
        log "Application started with PID: ${APP_PID} (logging to .app.log)"

        wait_for_health
        run_tests
        ;;

    mock)
        log "Starting lightweight Python mock server..."
        if command -v python3 >/dev/null 2>&1; then
            PYTHON_CMD="python3"
        elif [ -x "${SCRIPT_DIR}/.venv/bin/python" ]; then
            PYTHON_CMD="${SCRIPT_DIR}/.venv/bin/python"
        else
            PYTHON_CMD="python"
        fi

        ${PYTHON_CMD} "${SCRIPT_DIR}/mock_server.py" "${APP_PORT}" > .app.log 2>&1 </dev/null &
        APP_PID=$!
        echo "${APP_PID}" > .app_pid
        log "Mock server started with PID: ${APP_PID}"

        wait_for_health
        run_tests
        ;;

    firecracker)
        log "Starting application in Firecracker microVM mode..."
        if [ ! -e /dev/kvm ]; then
            echo "Error: /dev/kvm does not exist. Firecracker requires Linux KVM hardware virtualization." >&2
            exit 1
        fi
        if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
            echo "Error: Current user lacks read/write permissions for /dev/kvm." >&2
            echo "Run: sudo usermod -aG kvm \$USER && sudo chmod 666 /dev/kvm" >&2
            exit 1
        fi

        if [ ! -f "${APP_JAR}" ]; then
            if [ "${SKIP_BUILD}" = true ]; then
                echo "Error: Target JAR not found at ${APP_JAR} and --skip-build was specified." >&2
                exit 1
            fi
            log "Application JAR not found at ${APP_JAR}. Triggering build..."
            "${SCRIPT_DIR}/build_app.sh"
        fi

        # Ensure Firecracker binary, guest kernel, and RootFS with target JAR are provisioned
        "${SCRIPT_DIR}/prepare_rootfs.sh" \
            --jar "${APP_JAR}" \
            --port "${APP_PORT}" \
            --rootfs "${ROOTFS_PATH}" \
            --kernel "${KERNEL_PATH}" \
            --fc-bin "${FIRECRACKER_BIN}"

        # Generate valid Firecracker config.json dynamically
        log "Generating Firecracker microVM configuration (${CONFIG_PATH})..."
        cat <<EOF > "${CONFIG_PATH}"
{
  "boot-source": {
    "kernel_image_path": "${KERNEL_PATH}",
    "boot_args": "console=ttyS0 reboot=k panic=1 pci=off init=/usr/sbin/fc-init"
  },
  "drives": [
    {
      "drive_id": "rootfs",
      "path_on_host": "${ROOTFS_PATH}",
      "is_root_device": true,
      "is_read_only": false
    }
  ],
  "machine-config": {
    "vcpu_count": 2,
    "mem_size_mib": 1024
  },
  "network-interfaces": [
    {
      "iface_id": "eth0",
      "guest_mac": "AA:FC:00:00:00:01",
      "host_dev_name": "fc-tap0"
    }
  ]
}
EOF

        rm -f "${SOCK_PATH}" "${BRIDGE_SOCK}" .app.log

        # Start host TCP -> UNIX bridge for localhost:${APP_PORT}
        start_host_tcp_to_unix_bridge "${APP_PORT}" "${BRIDGE_SOCK}"

        # Launch Firecracker inside an unprivileged user+network namespace with TAP device fc-tap0
        unshare -Urn bash -c "
            ip link set lo up
            ip tuntap add dev fc-tap0 mode tap
            ip addr add 172.16.0.1/24 dev fc-tap0
            ip link set fc-tap0 up
            if command -v socat >/dev/null 2>&1; then
                socat 'UNIX-LISTEN:${BRIDGE_SOCK},fork,unlink-early' 'TCP:172.16.0.2:${APP_PORT}' >/dev/null 2>&1 </dev/null &
                echo \$! > .ns_bridge_pid
            else
                python3 -c '
import os, socket, threading
unix_path = \"${BRIDGE_SOCK}\"
if os.path.exists(unix_path): os.unlink(unix_path)
def pipe(s, d):
    try:
        while data := s.recv(65536): d.sendall(data)
    except Exception: pass
    finally:
        try: s.close()
        except Exception: pass
        try: d.close()
        except Exception: pass
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(unix_path)
srv.listen(128)
while True:
    c, _ = srv.accept()
    try:
        u = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        u.connect((\"172.16.0.2\", ${APP_PORT}))
        threading.Thread(target=pipe, args=(c, u), daemon=True).start()
        threading.Thread(target=pipe, args=(u, c), daemon=True).start()
    except Exception:
        c.close()
' >/dev/null 2>&1 </dev/null &
                echo \$! > .ns_bridge_pid
            fi
            exec '${FIRECRACKER_BIN}' --api-sock '${SOCK_PATH}' --config-file '${CONFIG_PATH}' </dev/null
        " > .app.log 2>&1 </dev/null &
        APP_PID=$!
        echo "${APP_PID}" > .vm_pid
        log "Firecracker microVM started with PID: ${APP_PID} (logging to .app.log)"

        wait_for_health
        run_tests
        ;;

    *)
        echo "Error: Unsupported mode: ${MODE}" >&2
        usage
        ;;
esac
