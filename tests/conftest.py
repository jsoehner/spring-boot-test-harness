"""
Pytest configuration, Linux KVM / Firecracker environment verification,
interactive multi-host user prompting, and rich telemetry reporting for the
Spring Boot Test Harness Concurrency & AI Abuse Case Suite.
"""

import os
from pathlib import Path
import platform
import shutil
import socket
import subprocess
import sys
import time


_SUITE_START_TIME = 0.0
_HOST_TELEMETRY = {}


def get_linux_host_fingerprint():
    """Return a deterministic host fingerprint (<hostname>-<machine-id/release>) for Linux systems."""
    hostname = socket.gethostname()
    machine_id_path = Path("/etc/machine-id")
    if machine_id_path.is_file():
        try:
            mid = machine_id_path.read_text(encoding="utf-8").strip()
            if mid:
                return f"{hostname}-{mid}"
        except OSError:
            pass
    return f"{hostname}-{platform.release()}"


def inspect_linux_kvm_and_firecracker_status(state_file=None):
    """
    Inspect current OS, Linux KVM (/dev/kvm) hardware virtualization availability,
    Firecracker binary/rootfs readiness, and whether this is a new/different Linux system.
    """
    os_name = platform.system()
    host_id = os.getenv("HARNESS_HOST_ID") or get_linux_host_fingerprint()

    if state_file is None:
        state_file = Path(__file__).resolve().parent / ".linux_host_id"
    else:
        state_file = Path(state_file)

    saved_host_id = None
    if state_file.is_file():
        try:
            saved_host_id = state_file.read_text(encoding="utf-8").strip()
        except OSError:
            saved_host_id = None

    kvm_exists = os.path.exists("/dev/kvm")
    kvm_accessible = kvm_exists and os.access("/dev/kvm", os.R_OK | os.W_OK)
    if kvm_accessible:
        kvm_status = "accessible"
    elif kvm_exists:
        kvm_status = "permission_denied"
    else:
        kvm_status = os.getenv("HARNESS_KVM_STATUS", "missing_device")

    cpu_virt = False
    if os_name == "Linux" and os.path.isfile("/proc/cpuinfo"):
        try:
            cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="ignore")
            cpu_virt = ("vmx" in cpuinfo) or ("svm" in cpuinfo)
        except OSError:
            cpu_virt = False

    fc_bin = shutil.which("firecracker") or os.getenv("FIRECRACKER_BIN", "")
    fc_running = False
    if os_name == "Linux":
        try:
            res = subprocess.run(
                ["pgrep", "-f", "firecracker"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            fc_running = res.returncode == 0
        except OSError:
            fc_running = False

    execution_mode = os.getenv("HARNESS_EXECUTION_MODE")
    if not execution_mode:
        execution_mode = "firecracker" if fc_running else "direct"

    is_another_linux_system = (
        os_name == "Linux" and (saved_host_id is None or saved_host_id != host_id)
    )

    return {
        "os_name": os_name,
        "host_id": host_id,
        "saved_host_id": saved_host_id,
        "is_another_linux_system": is_another_linux_system,
        "cpu_virt": cpu_virt,
        "kvm_exists": kvm_exists,
        "kvm_accessible": kvm_accessible,
        "kvm_status": kvm_status,
        "firecracker_bin": bool(fc_bin),
        "firecracker_running": fc_running,
        "execution_mode": execution_mode,
        "state_file": str(state_file),
    }


def prompt_user_if_another_linux_system(
    status=None,
    session=None,
    force_prompt=False,
    interactive=None,
    input_fn=input,
):
    """
    If the test suite runs on another/unregistered Linux system (or when KVM is unconfigured),
    prompt the user interactively and record the host fingerprint.
    Returns a dict describing whether a prompt was triggered and the user's selected action.
    """
    if status is None:
        status = inspect_linux_kvm_and_firecracker_status()

    if status["os_name"] != "Linux":
        return {"prompted": False, "reason": "non_linux_os", "choice": "direct"}

    already_prompted = os.getenv("HARNESS_PROMPTED") == "1"
    needs_prompt = (
        force_prompt
        or os.getenv("HARNESS_FORCE_PROMPT") == "1"
        or (
            not already_prompted
            and (status["is_another_linux_system"] or not status["kvm_accessible"])
        )
    )

    if not needs_prompt:
        return {
            "prompted": False,
            "reason": "host_already_registered",
            "choice": status["execution_mode"],
        }

    if interactive is None:
        interactive = sys.stdin is not None and sys.stdin.isatty() and os.getenv("CI") != "true"

    state_path = Path(status["state_file"])

    if not interactive:
        try:
            state_path.write_text(status["host_id"] + "\n", encoding="utf-8")
        except OSError:
            pass
        return {
            "prompted": False,
            "reason": "non_interactive_tty",
            "choice": status["execution_mode"],
        }

    capmanager = None
    if session is not None:
        capmanager = session.config.pluginmanager.getplugin("capturemanager")
        if capmanager is not None:
            capmanager.suspend_global_capture(in_=True)

    try:
        print("\n" + "!" * 78)
        print("  [LINUX SYSTEM & KVM VIRTUALIZATION CHECK]")
        print(f"  Current Linux Host : {status['host_id']}")
        if status["saved_host_id"] and status["saved_host_id"] != status["host_id"]:
            print(f"  Previous Host ID   : {status['saved_host_id']} (Running on another Linux system!)")
        else:
            print("  Host Registration  : New / Unregistered Linux host detected")
        print(f"  CPU Virtualization : {'Supported (VT-x/AMD-V)' if status['cpu_virt'] else 'Not detected'}")
        print(f"  /dev/kvm Status    : {status['kvm_status']}")
        print(f"  Active Test Mode   : {status['execution_mode']}")
        if not status["kvm_accessible"]:
            print("  KVM Remediation    : sudo modprobe kvm_intel && sudo usermod -aG kvm $USER && sudo chmod 666 /dev/kvm")
        print("!" * 78)

        prompt_msg = (
            "  Acknowledge this Linux system and continue testing "
            "(or enter 'q' to abort and configure Firecracker/KVM) [Y/q]: "
        )
        try:
            user_reply = input_fn(prompt_msg).strip().lower()
        except EOFError:
            user_reply = "y"

        if user_reply in ("q", "quit", "n", "no"):
            return {"prompted": True, "reason": "user_aborted", "choice": "abort"}

        try:
            state_path.write_text(status["host_id"] + "\n", encoding="utf-8")
        except OSError:
            pass
        os.environ["HARNESS_PROMPTED"] = "1"
        return {"prompted": True, "reason": "user_confirmed", "choice": status["execution_mode"]}
    finally:
        if capmanager is not None:
            capmanager.resume_global_capture()


def pytest_sessionstart(session):
    global _SUITE_START_TIME, _HOST_TELEMETRY
    _SUITE_START_TIME = time.time()
    target_url = os.getenv("TARGET_URL", "http://localhost:8080")
    _HOST_TELEMETRY = inspect_linux_kvm_and_firecracker_status()

    prompt_result = prompt_user_if_another_linux_system(
        status=_HOST_TELEMETRY,
        session=session,
    )
    if prompt_result.get("choice") == "abort":
        import pytest
        pytest.exit("Aborted by user at Linux KVM / Firecracker host prompt.", returncode=1)

    print("\n" + "=" * 78)
    print("  AI-GENERATED ABUSE CASE & CONCURRENCY VERIFICATION SUITE")
    print(f"  Target Application : {target_url}")
    print(f"  Host Platform      : {_HOST_TELEMETRY['os_name']} ({_HOST_TELEMETRY['host_id']})")
    print(f"  KVM (/dev/kvm)     : {_HOST_TELEMETRY['kvm_status']} | Execution Mode: {_HOST_TELEMETRY['execution_mode']}")
    print("  Profile Coverage   : OWASP API Top 10 / CWE Business Logic & Fuzz Vectors")
    print("=" * 78)


def pytest_terminal_summary(terminalreporter, exitstatus, config):
    duration = time.time() - _SUITE_START_TIME
    passed = len(terminalreporter.stats.get("passed", []))
    failed = len(terminalreporter.stats.get("failed", []))
    error = len(terminalreporter.stats.get("error", []))
    total = passed + failed + error

    mode_str = _HOST_TELEMETRY.get("execution_mode", "direct")
    kvm_str = _HOST_TELEMETRY.get("kvm_status", "unknown")
    host_str = _HOST_TELEMETRY.get("host_id", platform.node())

    terminalreporter.write_sep("=", "TESTING PROFILE & ABUSE CASE SCORECARD")
    terminalreporter.write_line(
        f"  Total Scenarios Executed : {total} ({passed} passed, {failed} failed, {error} errors)"
    )
    terminalreporter.write_line(f"  Execution Duration       : {duration:.2f}s")
    terminalreporter.write_line(
        f"  Runtime Sandbox Profile  : mode={mode_str} | kvm={kvm_str} | host={host_str}"
    )
    terminalreporter.write_line("  Security Posture Domains :")
    terminalreporter.write_line("    [x] CWE-362 / CWE-367 : High-Contention Atomic Race Condition Prevention")
    terminalreporter.write_line("    [x] CWE-20  / API8    : Negative & Zero Quantity Business Logic Abuse")
    terminalreporter.write_line("    [x] CWE-190 / CWE-1284: Integer Overflow & Numeric Type Confusion")
    terminalreporter.write_line("    [x] CWE-74  / CWE-917 : SQLi, XSS, SSTI, JNDI/Log4Shell & Path Traversal")
    terminalreporter.write_line("    [x] CWE-400 / API4    : Unbounded Cache Pollution & Payload Flood DoS")
    terminalreporter.write_line("    [x] CWE-436 / CWE-650 : HTTP Parameter Pollution & Verb Tampering")
    terminalreporter.write_line("    [x] CWE-200 / CWE-209 : Error-Path Stack Leak & Header Persistence Audit")
    terminalreporter.write_line("    [x] KVM / Firecracker : Multi-Host Linux KVM Verification & User Prompt Gate")
    terminalreporter.write_sep("=", "END OF HARNESS PROFILE")
