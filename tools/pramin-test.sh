#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC_C="${SCRIPT_DIR}/pramin-test.c"
BIN="${CMP_PRAMIN_BIN:-/tmp/cmp-pramin-test}"

if [[ -r "${PROJECT_DIR}/common/lib.sh" ]]; then
    # shellcheck source=../common/lib.sh
    source "${PROJECT_DIR}/common/lib.sh"
else
    info() { echo "[INFO] $*"; }
    ok()   { echo "[ OK ] $*"; }
    warn() { echo "[WARN] $*"; }
    err()  { echo "[FAIL] $*" >&2; }
    die()  { err "$*"; exit 1; }
    normalize_bus_id() { echo "$1"; }
fi

usage() {
    cat <<EOF
Usage: sudo $0 <command> [options...]

Driverless volatile 80 GiB PRAMIN test harness for 10 GB CMP 170HX (10de:2082).
Zero OTP / zero fuse writes; FLR or a cold power cycle reverts completely.

Commands:
  stage [--bdf BDF] [--decode]
      Load patched nvidia.ko with cmp_test_80gb=1 (stage-only, aborts before
      GSP-RM), unload nvidia (NO FLR), and audit the live 80 GiB register state.
      Pass --decode to also write LTC decode 0x0017e2a0=0x10000300 via SEC2 HS.

  suite [--bdf BDF] [--delay SEC] [--size-gib N]
      Run the complete driverless PRAMIN verification ladder on the unbound GPU:
        1. Register & temperature audit
        2. Sparse 80 GiB walk (1 MiB/GiB = 80 MiB > L2) for alias/fold detection
        3. Dense multi-seed + complement (3 passes, 4 KiB stride across full range)
        4. 100% byte-dense (--stride 8) windows at 0 GiB, 40 GiB boundary, and top
        5. Delayed readback DRAM retention pass (default --delay 60 s)

  reset [--bdf BDF]
      Issue bare-metal FLR on the unbound GPU to revert all volatile registers
      back to stock, then audit.

  audit | probe | sparse | dense | refresh | set-decode [args...]
      Pass through directly to pramin-test (auto-detects 10de:2082 BDF if
      --bdf is omitted).
EOF
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "Run as root"
}

build_bin() {
    [[ -f "${SRC_C}" ]] || die "Missing ${SRC_C}"
    if [[ ! -x "${BIN}" || "${SRC_C}" -nt "${BIN}" ]]; then
        command -v gcc >/dev/null 2>&1 || die "gcc is required to compile ${SRC_C}"
        info "Compiling ${SRC_C} -> ${BIN}..."
        gcc -O2 -Wall -Wextra -Werror "${SRC_C}" -o "${BIN}"
    fi
}

detect_10gb_bdf() {
    local -a gpus=()
    mapfile -t gpus < <(lspci -D -d "10de:2082" 2>/dev/null | awk '{print $1}')
    if [[ ${#gpus[@]} -eq 0 ]]; then
        die "No 10 GB CMP 170HX (10de:2082) found. Pass --bdf <0000:bb:dd.f> explicitly."
    fi
    if [[ ${#gpus[@]} -gt 1 ]]; then
        die "Multiple 10 GB GPUs found (${gpus[*]}). Pass --bdf <0000:bb:dd.f> explicitly."
    fi
    normalize_bus_id "${gpus[0]}"
}

has_bdf_arg() {
    local a
    for a in "$@"; do
        if [[ "${a}" == "--bdf" || "${a}" == "--mock-file" ]]; then
            return 0
        fi
    done
    return 1
}

pin_pci_power_on() {
    local bdf="$1"
    local dev_path
    dev_path="$(readlink -f "/sys/bus/pci/devices/${bdf}" 2>/dev/null || echo "/sys/bus/pci/devices/${bdf}")"
    local cur="${dev_path}"
    local depth=0
    while [[ -n "${cur}" && "${cur}" == */pci* && "${depth}" -lt 6 ]]; do
        if [[ -w "${cur}/d3cold_allowed" ]]; then
            echo 0 > "${cur}/d3cold_allowed" 2>/dev/null || true
        fi
        if [[ -w "${cur}/power/control" ]]; then
            echo on > "${cur}/power/control" 2>/dev/null || true
        fi
        cur="${cur%/*}"
        depth=$((depth + 1))
    done
}

unload_nvidia() {
    systemctl stop nvidia-persistenced 2>/dev/null || true
    systemctl stop nvidia-fabricmanager 2>/dev/null || true
    if grep -q '^nvidia' /proc/modules; then
        local mod
        for mod in nvidia_drm nvidia_uvm nvidia_modeset nvidia; do
            modprobe -r "${mod}" 2>/dev/null || rmmod "${mod}" 2>/dev/null || true
        done
        sleep 0.5
    fi
    if grep -q '^nvidia ' /proc/modules; then
        die "Could not unload nvidia kernel module (is a display server or CUDA process holding /dev/nvidia*?)"
    fi
}

resolve_patched_nvidia_ko() {
    local kver cand
    kver="$(uname -r)"
    cand="/lib/modules/${kver}/updates/cmpunlocker/nvidia.ko"
    if [[ -f "${cand}" ]]; then
        echo "${cand}"
        return 0
    fi
    modinfo -n nvidia 2>/dev/null || true
}

load_nvidia_with_params() {
    local nv_ko="$1"
    shift
    if modprobe nvidia "$@" 2>/dev/null; then
        return 0
    fi
    info "modprobe nvidia blocked (e.g. blacklisted); loading ${nv_ko} directly via insmod..."
    local deps dep
    deps="$(modinfo -F depends "${nv_ko}" 2>/dev/null || true)"
    if [[ -n "${deps}" ]]; then
        IFS=',' read -ra dep_arr <<< "${deps}"
        for dep in "${dep_arr[@]}"; do
            [[ -n "${dep}" ]] || continue
            modprobe "${dep}" 2>/dev/null || true
        done
    fi
    insmod "${nv_ko}" "$@"
}

cmd_stage() {
    require_root
    build_bin

    local bdf=""
    local decode=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bdf)
                [[ $# -ge 2 ]] || die "--bdf requires an argument"
                bdf="$(normalize_bus_id "$2")"
                shift 2
                ;;
            --decode)
                decode=1
                shift
                ;;
            *)
                die "Unknown option for stage: $1"
                ;;
        esac
    done

    [[ -n "${bdf}" ]] || bdf="$(detect_10gb_bdf)"
    [[ -d "/sys/bus/pci/devices/${bdf}" ]] || die "PCI device ${bdf} not found"

    local nv_ko
    nv_ko="$(resolve_patched_nvidia_ko)"
    [[ -n "${nv_ko}" && -f "${nv_ko}" ]] || die "Could not locate installed nvidia.ko"

    info "Checking patched ${nv_ko} supports cmp_test_80gb..."
    if ! modinfo -p "${nv_ko}" 2>/dev/null | grep -q '^cmp_test_80gb:'; then
        die "${nv_ko} does not have cmp_test_80gb. Rebuild/install cmpunlocker_fused first: sudo ./install.sh --profile=10gb"
    fi

    info "Pinning PCI runtime PM to D0 (power/control=on, d3cold_allowed=0) on ${bdf}..."
    pin_pci_power_on "${bdf}"

    info "Unloading any loaded NVIDIA modules..."
    unload_nvidia

    info "Staging volatile 80 GiB geometry on ${bdf} (cmp_test_80gb=1 cmp_test_80gb_decode=${decode})..."
    load_nvidia_with_params "${nv_ko}" \
        cmp_auto=0 \
        cmp_unlock_sm=0 \
        cmp_unlock_vram=0 \
        cmp_test_80gb=1 \
        cmp_test_80gb_decode="${decode}" \
        cmp_bdf="${bdf}" \
        cmp_p2p=0 \
        cmp_pcie_retrain=0 \
        cmp_p8_low_power=0

    # Open device once to trigger _kgspBootGspRm -> SEC2 80GB staging -> intentional abort before GSP-RM.
    info "Triggering SEC2 Booter staging (an intentional GSP abort message is expected)..."
    if command -v nvidia-smi >/dev/null 2>&1; then
        nvidia-smi -L >/dev/null 2>&1 || true
    elif [[ -e /dev/nvidia0 ]]; then
        # Fallback: open /dev/nvidia0 briefly to trigger rm_init_adapter
        if exec 3</dev/nvidia0 2>/dev/null; then
            exec 3<&-
        fi
    fi
    sleep 0.5

    echo ""
    info "Recent SEC2_DEBUG / 80GB-TEST kernel log lines:"
    dmesg | grep -E '80GB-TEST|POST-WRITE|SEC2_DEBUG: PLMs' | tail -n 25 || true
    echo ""

    # Pin power/control=on BEFORE unloading nvidia so Linux PCI runtime PM does not
    # drop the unbound GPU into D3hot/D3cold during or immediately after rmmod.
    pin_pci_power_on "${bdf}"

    info "Unloading nvidia modules WITHOUT FLR..."
    unload_nvidia
    pin_pci_power_on "${bdf}"

    ok "GPU ${bdf} is now unbound (driverless). Auditing live hardware registers:"
    "${BIN}" audit --bdf "${bdf}"
}

cmd_suite() {
    require_root
    build_bin

    local bdf=""
    local delay=60
    local size_gib=80
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bdf)
                [[ $# -ge 2 ]] || die "--bdf requires an argument"
                bdf="$(normalize_bus_id "$2")"
                shift 2
                ;;
            --delay)
                [[ $# -ge 2 ]] || die "--delay requires an argument"
                delay="$2"
                shift 2
                ;;
            --size-gib)
                [[ $# -ge 2 ]] || die "--size-gib requires an argument"
                size_gib="$2"
                shift 2
                ;;
            *)
                die "Unknown option for suite: $1"
                ;;
        esac
    done

    [[ -n "${bdf}" ]] || bdf="$(detect_10gb_bdf)"
    pin_pci_power_on "${bdf}"

    echo "================================================================"
    echo " 1/5  DRIVERLESS REGISTER AUDIT & PRAMIN PROBE (${bdf})"
    echo "================================================================"
    "${BIN}" audit --bdf "${bdf}"
    echo ""
    "${BIN}" probe --bdf "${bdf}"

    echo ""
    echo "================================================================"
    echo " 2/5  SPARSE ${size_gib} GiB ALIAS / FOLD WALK (1 MiB/GiB > 40 MiB L2)"
    echo "================================================================"
    "${BIN}" sparse --bdf "${bdf}" --size-gib "${size_gib}" --chunk-kib 1024

    echo ""
    echo "================================================================"
    echo " 3/5  DENSE MULTI-SEED + COMPLEMENT (3 passes, 4 KiB stride, ${size_gib} GiB)"
    echo "================================================================"
    "${BIN}" dense --bdf "${bdf}" --size-gib "${size_gib}" --stride 4096 --multi-seed

    echo ""
    echo "================================================================"
    echo " 4/5  100% BYTE-DENSE (--stride 8) BOUNDARY WINDOWS"
    echo "================================================================"
    info "Window A: 0 .. 32 MiB"
    "${BIN}" dense --bdf "${bdf}" --start-mib 0 --end-mib 32 --stride 8 --multi-seed
    if (( size_gib > 40 )); then
        info "Window B: 40944 .. 40976 MiB (straddling exact 40 GiB boundary)"
        "${BIN}" dense --bdf "${bdf}" --start-mib 40944 --end-mib 40976 --stride 8 --multi-seed
    fi
    local top_end=$(( size_gib * 1024 ))
    local top_start=$(( top_end - 32 ))
    info "Window C: ${top_start} .. ${top_end} MiB (very top of ${size_gib} GiB)"
    "${BIN}" dense --bdf "${bdf}" --start-mib "${top_start}" --end-mib "${top_end}" --stride 8 --multi-seed

    echo ""
    echo "================================================================"
    echo " 5/5  DELAYED READBACK DRAM RETENTION (${delay} s sleep across ${size_gib} GiB)"
    echo "================================================================"
    "${BIN}" dense --bdf "${bdf}" --size-gib "${size_gib}" --stride 65536 --delay "${delay}"

    echo ""
    ok "Full driverless PRAMIN suite completed on ${bdf}!"
}

cmd_reset() {
    require_root
    build_bin

    local bdf=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bdf)
                [[ $# -ge 2 ]] || die "--bdf requires an argument"
                bdf="$(normalize_bus_id "$2")"
                shift 2
                ;;
            *)
                die "Unknown option for reset: $1"
                ;;
        esac
    done

    [[ -n "${bdf}" ]] || bdf="$(detect_10gb_bdf)"
    [[ -d "/sys/bus/pci/devices/${bdf}" ]] || die "PCI device ${bdf} not found"
    if [[ -L "/sys/bus/pci/devices/${bdf}/driver" ]]; then
        die "${bdf} is still bound to a driver; unload/unbind first"
    fi

    pin_pci_power_on "${bdf}"
    info "Issuing bare-metal FLR on ${bdf} to revert volatile registers to stock..."
    if [[ -w "/sys/bus/pci/devices/${bdf}/reset_method" ]]; then
        echo flr > "/sys/bus/pci/devices/${bdf}/reset_method"
    fi
    echo 1 > "/sys/bus/pci/devices/${bdf}/reset"
    sleep 0.3
    pin_pci_power_on "${bdf}"
    ok "FLR complete. Post-reset audit:"
    "${BIN}" audit --bdf "${bdf}"
}

case "${1:-}" in
    stage)
        shift
        cmd_stage "$@"
        ;;
    suite)
        shift
        cmd_suite "$@"
        ;;
    reset)
        shift
        cmd_reset "$@"
        ;;
    audit|probe|sparse|dense|refresh|set-decode)
        cmd="$1"
        shift
        if ! has_bdf_arg "$@"; then
            require_root
            build_bin
            bdf="$(detect_10gb_bdf)"
            exec "${BIN}" "${cmd}" --bdf "${bdf}" "$@"
        else
            build_bin
            exec "${BIN}" "${cmd}" "$@"
        fi
        ;;
    -h|--help|"")
        usage
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac
