#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KVER="$(uname -r)"
INSTALL_MOD_DIR="/lib/modules/${KVER}/updates/cmpunlocker"
INVENTORY_FILE="${INSTALL_MOD_DIR}/gpu_inventory"

source "${SCRIPT_DIR}/common/lib.sh"

is_unlocked_memory() {
    local profile="$1"
    local mem_mib="$2"
    [[ "${mem_mib}" =~ ^[0-9]+$ ]] || return 1
    case "${profile}" in
        8gb)
            (( mem_mib >= 60000 )) && return 0
            ;;
        10gb)
            (( mem_mib >= 35000 && mem_mib < 60000 )) && return 0
            ;;
    esac
    return 1
}

is_stock_memory() {
    local profile="$1"
    local mem_mib="$2"
    [[ "${mem_mib}" =~ ^[0-9]+$ ]] || return 1
    case "${profile}" in
        8gb)
            (( mem_mib >= 7680 && mem_mib <= 8704 )) && return 0
            ;;
        10gb)
            (( mem_mib >= 9728 && mem_mib <= 10752 )) && return 0
            ;;
    esac
    return 1
}

banner
step_init 3

step "Locating GPU inventory"
command -v nvidia-smi &>/dev/null || die "nvidia-smi not found"
SMI_MEM_CACHE="$(nvidia-smi --query-gpu=pci.bus_id,memory.total --format=csv,noheader,nounits 2>/dev/null || true)"
[[ -n "${SMI_MEM_CACHE}" ]] || die "nvidia-smi returned no GPU memory data"

GPU_BDFS=()
GPU_DEVIDS=()
GPU_PROFILES=()
GPU_EXPECTED=()

if [[ -r "${INVENTORY_FILE}" ]] && [[ -s "${INVENTORY_FILE}" ]]; then
    info "Using inventory: ${INVENTORY_FILE}"
    while read -r bdf devid profile expected || [[ -n "${bdf:-}" ]]; do
        [[ -n "${bdf:-}" ]] || continue
        [[ "${bdf}" =~ ^# ]] && continue
        GPU_BDFS+=("$(normalize_bus_id "${bdf}")")
        GPU_DEVIDS+=("${devid}")
        GPU_PROFILES+=("${profile}")
        GPU_EXPECTED+=("${expected}")
    done < "${INVENTORY_FILE}"
else
    info "No installed gpu_inventory; enumerating via lspci"
    mapfile -t PCI_LINES < <(lspci -nn 2>/dev/null | grep -iE '10de:20c2|10de:2082' || true)
    [[ ${#PCI_LINES[@]} -gt 0 ]] || die "No unlockable CMP 170HX GPU found (10de:20c2 / 10de:2082)"
    for PCI_LINE in "${PCI_LINES[@]}"; do
        PCI="$(echo "${PCI_LINE}" | awk '{print $1}')"
        PCI_FULL="$(normalize_bus_id "${PCI}")"
        DEVID="$(echo "${PCI_LINE}" | grep -oE '10de:[0-9a-fA-F]{4}' | head -1 | cut -d: -f2 | tr '[:upper:]' '[:lower:]')"
        PROF="$(profile_from_devid "${DEVID}")"
        [[ "${PROF}" != "unsupported" ]] || continue
        EXP="$(expected_mib_for_profile "${PROF}")"
        GPU_BDFS+=("${PCI_FULL}")
        GPU_DEVIDS+=("${DEVID}")
        GPU_PROFILES+=("${PROF}")
        GPU_EXPECTED+=("${EXP}")
    done
fi

[[ ${#GPU_BDFS[@]} -gt 0 ]] || die "No unlockable GPUs to verify"

step "Checking memory unlock status"
failures=0
printf "\n%-16s %-8s %-8s %-12s %-12s %s\n" "BDF" "PCI ID" "Variant" "Expect" "Actual" "Status"
for i in "${!GPU_BDFS[@]}"; do
    bdf="${GPU_BDFS[$i]}"
    devid="${GPU_DEVIDS[$i]}"
    profile="${GPU_PROFILES[$i]}"
    expected="${GPU_EXPECTED[$i]}"
    actual="$(smi_memory_for_bus "${bdf}" || true)"
    [[ -n "${actual}" ]] || actual="?"

    status="FAIL"
    if is_unlocked_memory "${profile}" "${actual}"; then
        status="OK"
        if [[ "${profile}" == "8gb" ]] && (( actual >= 78000 )); then
            ok "${bdf}: ${actual} MiB (unlocked ${profile} extended 80/96GB)"
        elif [[ "${profile}" == "10gb" ]] && (( actual >= 46000 )); then
            ok "${bdf}: ${actual} MiB (unlocked ${profile} extended 48GB)"
        else
            ok "${bdf}: ${actual} MiB (unlocked ${profile})"
        fi
    elif is_stock_memory "${profile}" "${actual}"; then
        status="STOCK"
        err "${bdf}: still stock ${actual} MiB (expect ~${expected})"
        failures=$((failures + 1))
    elif [[ "${actual}" == "?" ]]; then
        status="MISSING"
        err "${bdf}: not found in nvidia-smi"
        failures=$((failures + 1))
    else
        status="UNEXPECTED"
        err "${bdf}: unexpected ${actual} MiB (expect ~${expected} for ${profile})"
        failures=$((failures + 1))
    fi

    printf "%-16s %-8s %-8s ~%-11s %-12s %s\n" "${bdf}" "${devid}" "${profile}" "${expected}" "${actual}" "${status}"
done

step "Checking unlock logs and installed profile"
if [[ -r /sys/module/nvidia/parameters/cmp_auto ]]; then
    info "Active nvidia cmp_* options: cmp_auto=$(cat /sys/module/nvidia/parameters/cmp_auto 2>/dev/null) cmp_unlock_vram=$(cat /sys/module/nvidia/parameters/cmp_unlock_vram 2>/dev/null) cmp_unlock_sm=$(cat /sys/module/nvidia/parameters/cmp_unlock_sm 2>/dev/null) cmp_max_pcie_gen=$(cat /sys/module/nvidia/parameters/cmp_max_pcie_gen 2>/dev/null) cmp_bar1_gb=$(cat /sys/module/nvidia/parameters/cmp_bar1_gb 2>/dev/null) cmp_p2p=$(cat /sys/module/nvidia/parameters/cmp_p2p 2>/dev/null || echo '?') cmp_hwmon=$(cat /sys/module/nvidia/parameters/cmp_hwmon 2>/dev/null || echo '?') cmp_p8_low_power=$(cat /sys/module/nvidia/parameters/cmp_p8_low_power 2>/dev/null || echo '?') cmp_p8_vbios=$(cat /sys/module/nvidia/parameters/cmp_p8_vbios 2>/dev/null || echo '?') cmp_hbm_governor=$(cat /sys/module/nvidia/parameters/cmp_hbm_governor 2>/dev/null || echo '?') cmp_p8_min_mhz=$(cat /sys/module/nvidia/parameters/cmp_p8_min_mhz 2>/dev/null || echo '?') cmp_hbm_idle_ms=$(cat /sys/module/nvidia/parameters/cmp_hbm_idle_ms 2>/dev/null || echo '?') cmp_hbm_min_cycles=$(cat /sys/module/nvidia/parameters/cmp_hbm_min_cycles 2>/dev/null || echo '?') cmp_hbm_idle_ndiv=$(cat /sys/module/nvidia/parameters/cmp_hbm_idle_ndiv 2>/dev/null || echo '?') cmp_hbm_idle_pldiv=$(cat /sys/module/nvidia/parameters/cmp_hbm_idle_pldiv 2>/dev/null || echo '?') cmp_hbm_idle_refresh=$(cat /sys/module/nvidia/parameters/cmp_hbm_idle_refresh 2>/dev/null || echo '?') cmp_hbm_stop_fb=$(cat /sys/module/nvidia/parameters/cmp_hbm_stop_fb 2>/dev/null || echo '?') cmp_hbm_loaded_mode=$(cat /sys/module/nvidia/parameters/cmp_hbm_loaded_mode 2>/dev/null || echo '?') cmp_hbm_vram_threshold_mib=$(cat /sys/module/nvidia/parameters/cmp_hbm_vram_threshold_mib 2>/dev/null || echo '?')"
    p_auto="$(cat /sys/module/nvidia/parameters/cmp_auto 2>/dev/null || echo 0)"
    p8_lp="$(cat /sys/module/nvidia/parameters/cmp_p8_low_power 2>/dev/null || echo -1)"
    p8_vb="$(cat /sys/module/nvidia/parameters/cmp_p8_vbios 2>/dev/null || echo -1)"
    hbm_gov="$(cat /sys/module/nvidia/parameters/cmp_hbm_governor 2>/dev/null || echo -1)"
    eff_lp=0
    if [[ "${p8_lp}" == "1" ]] || [[ "${p8_lp}" == "-1" && "${p_auto}" == "1" ]]; then
        eff_lp=1
    fi
    if [[ "${p8_vb}" == "1" || "${hbm_gov}" == "1" ]] || [[ "${eff_lp}" == "1" && ( "${p8_vb}" != "0" || "${hbm_gov}" != "0" ) ]]; then
        pwr_info="$(nvidia-smi --query-gpu=pci.bus_id,pstate,power.draw,clocks.gr,clocks.mem --format=csv,noheader 2>/dev/null || true)"
        if [[ -n "${pwr_info}" ]]; then
            info "P8 / HBM low-power live telemetry (BDF, pstate, power, gr_clk, mem_clk):"
            printf '%s\n' "${pwr_info}" | sed 's/^/  /'
        fi
    fi
fi
for bdf in "${GPU_BDFS[@]}"; do
    for hdir in /sys/bus/pci/devices/"${bdf}"/hwmon/hwmon*; do
        [[ -d "${hdir}" ]] || continue
        hname="$(cat "${hdir}/name" 2>/dev/null || echo '?')"
        t1="$(cat "${hdir}/temp1_input" 2>/dev/null || echo 'N/A')"
        t2="$(cat "${hdir}/temp2_input" 2>/dev/null || echo 'N/A')"
        t3="$(cat "${hdir}/temp3_input" 2>/dev/null || echo 'N/A')"
        info "hwmon ${bdf} ($(basename "${hdir}"), name=${hname}): max=${t1} core=${t2} hbm=${t3} mC"
    done
done
sec2_logs="$(dmesg 2>/dev/null | grep -E 'SEC2_DEBUG|CMP (SW-IFF|fuse|PCIe|BAR1|P2P|P8|HBM|hwmon)' || true)"
if [[ -n "${sec2_logs}" ]]; then
    ok "dmesg contains CMP unlock logs"
    info "Sample:"
    printf '%s\n' "${sec2_logs}" | tail -n 12 | sed 's/^/  /'
else
    warn "No SEC2_DEBUG lines in dmesg (logs may have rotated; unlock can still be OK if memory is unlocked)"
fi

if (( ${#GPU_BDFS[@]} >= 2 )); then
    p2p_r="$(nvidia-smi topo -p2p r 2>/dev/null || true)"
    if [[ -n "${p2p_r}" ]]; then
        info "PCIe P2P read topology (nvidia-smi topo -p2p r):"
        printf '%s\n' "${p2p_r}" | sed 's/^/  /'
        if printf '%s\n' "${p2p_r}" | grep -qw 'CNS'; then
            info "CNS (Chipset Not Supported): GPU-side P2P is unlocked, but the chipset is not in NVIDIA's allowlist."
            info "To override on a verified peer-routing platform, append ForceP2P=0x11 to NVreg_RegistryDwords (or run install.sh --force-p2p)."
        fi
    fi
fi

echo ""
if [[ -r "${INSTALL_MOD_DIR}/card_profile" ]]; then
    info "Installed profile: $(cat "${INSTALL_MOD_DIR}/card_profile") / geometry: $(cat "${INSTALL_MOD_DIR}/unlock_geometry" 2>/dev/null || echo '?')"
fi

if (( failures > 0 )); then
    echo ""
    die "${failures} GPU(s) failed unlock verification. Cold reboot if modules were just installed."
fi

echo ""
ok "All ${#GPU_BDFS[@]} unlockable GPU(s) report unlocked memory"

if [[ -x "${SCRIPT_DIR}/tools/service.sh" ]]; then
    echo ""
    info "Checking negotiated PCIe generation"
    if ! "${SCRIPT_DIR}/tools/service.sh" verify; then
        warn "Memory unlock is healthy, but PCIe Gen2 is not active"
        exit 1
    fi
fi
exit 0
