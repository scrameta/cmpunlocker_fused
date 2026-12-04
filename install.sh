#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mapfile -t SUPPORTED_VERSIONS < <(grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' "${SCRIPT_DIR}/driver/VERSION")
SUPPORTED_VERSIONS_CSV="$(IFS=', '; echo "${SUPPORTED_VERSIONS[*]}")"
LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/install_$(date +%Y%m%d_%H%M%S).log"

PROFILE_OVERRIDE=""
CONFIGURE_IOMMU=1
CONFIGURE_GEN2_SERVICE=1
CONFIGURE_PASSTHROUGH=1
CONFIGURE_SWIFF_SERVICE=-1
OPT_CMP_AUTO=0
OPT_UNLOCK_VRAM=-1
OPT_UNLOCK_SM=-1
OPT_PCIE_GEN=-1
OPT_CMP_P2P=1
OPT_CMP_HWMON=1
OPT_FORCE_P2P=0
OPT_P8_LOW_POWER=-1
OPT_P8_VBIOS=-1
OPT_HBM_GOVERNOR=-1
OPT_P8_MIN_MHZ=""
OPT_HBM_IDLE_MS=""
OPT_HBM_MIN_CYCLES=""
OPT_HBM_IDLE_NDIV=""
OPT_HBM_IDLE_PLDIV=""
OPT_HBM_IDLE_REFRESH=""
OPT_HBM_STOP_FB=-1
OPT_HBM_LOADED_MODE=""
OPT_HBM_VRAM_THRESHOLD_MIB=""
OPT_HBM_BDF=""
OPT_HBM_EXCLUDE_BDF=""
for arg in "$@"; do
    case "${arg}" in
        --profile=8gb|--profile=8GB) PROFILE_OVERRIDE="8gb" ;;
        --profile=10gb|--profile=10GB) PROFILE_OVERRIDE="10gb" ;;
        --auto) OPT_CMP_AUTO=1 ;;
        --unlock-vram) OPT_UNLOCK_VRAM=1 ;;
        --unlock-sm) OPT_UNLOCK_SM=1 ;;
        --pcie-gen=2|--pcie-gen=3|--pcie-gen=4) OPT_PCIE_GEN="${arg#--pcie-gen=}" ;;
        --no-p2p) OPT_CMP_P2P=0 ;;
        --no-hwmon) OPT_CMP_HWMON=0 ;;
        --force-p2p) OPT_FORCE_P2P=1 ;;
        --p8-low-power) OPT_P8_LOW_POWER=1 ;;
        --no-p8-low-power) OPT_P8_LOW_POWER=0 ;;
        --p8-vbios) OPT_P8_VBIOS=1 ;;
        --no-hbm-governor) OPT_HBM_GOVERNOR=0 ;;
        --p8-min-mhz=*)
            OPT_P8_MIN_MHZ="${arg#--p8-min-mhz=}"
            if [[ ! "${OPT_P8_MIN_MHZ}" =~ ^[0-9]+$ ]] || (( OPT_P8_MIN_MHZ < 1 || OPT_P8_MIN_MHZ > 16383 )); then
                echo "Invalid --p8-min-mhz value: ${OPT_P8_MIN_MHZ} (expected 1..16383)" >&2
                exit 1
            fi
            ;;
        --hbm-idle-ms=*)
            OPT_HBM_IDLE_MS="${arg#--hbm-idle-ms=}"
            if [[ ! "${OPT_HBM_IDLE_MS}" =~ ^[0-9]+$ ]] || (( OPT_HBM_IDLE_MS < 100 )); then
                echo "Invalid --hbm-idle-ms value: ${OPT_HBM_IDLE_MS} (expected >= 100)" >&2
                exit 1
            fi
            ;;
        --hbm-min-cycles=*)
            OPT_HBM_MIN_CYCLES="${arg#--hbm-min-cycles=}"
            if [[ ! "${OPT_HBM_MIN_CYCLES}" =~ ^[0-9]+$ ]] || (( OPT_HBM_MIN_CYCLES < 1 )); then
                echo "Invalid --hbm-min-cycles value: ${OPT_HBM_MIN_CYCLES} (expected >= 1)" >&2
                exit 1
            fi
            ;;
        --hbm-idle-ndiv=*)
            OPT_HBM_IDLE_NDIV="${arg#--hbm-idle-ndiv=}"
            if [[ ! "${OPT_HBM_IDLE_NDIV}" =~ ^-?[0-9]+$ ]] ||
               (( OPT_HBM_IDLE_NDIV < -1 || (OPT_HBM_IDLE_NDIV > 0 && OPT_HBM_IDLE_NDIV < 20) || OPT_HBM_IDLE_NDIV > 255 )); then
                echo "Invalid --hbm-idle-ndiv value: ${OPT_HBM_IDLE_NDIV} (expected -1, 0, or 20..255)" >&2
                exit 1
            fi
            ;;
        --hbm-idle-pldiv=*)
            OPT_HBM_IDLE_PLDIV="${arg#--hbm-idle-pldiv=}"
            if [[ ! "${OPT_HBM_IDLE_PLDIV}" =~ ^[0-9]+$ ]] || (( OPT_HBM_IDLE_PLDIV < 1 || OPT_HBM_IDLE_PLDIV > 8 )); then
                echo "Invalid --hbm-idle-pldiv value: ${OPT_HBM_IDLE_PLDIV} (expected 1..8)" >&2
                exit 1
            fi
            ;;
        --hbm-idle-refresh=*)
            OPT_HBM_IDLE_REFRESH="${arg#--hbm-idle-refresh=}"
            if [[ ! "${OPT_HBM_IDLE_REFRESH}" =~ ^[0-9]+$ ]] || (( OPT_HBM_IDLE_REFRESH > 512 )); then
                echo "Invalid --hbm-idle-refresh value: ${OPT_HBM_IDLE_REFRESH} (expected 0..512)" >&2
                exit 1
            fi
            ;;
        --hbm-no-stop-fb) OPT_HBM_STOP_FB=0 ;;
        --hbm-loaded-mode=*)
            OPT_HBM_LOADED_MODE="${arg#--hbm-loaded-mode=}"
            if [[ ! "${OPT_HBM_LOADED_MODE}" =~ ^[0-2]$ ]]; then
                echo "Invalid --hbm-loaded-mode value: ${OPT_HBM_LOADED_MODE} (expected 0, 1, or 2)" >&2
                exit 1
            fi
            ;;
        --hbm-vram-threshold-mib=*)
            OPT_HBM_VRAM_THRESHOLD_MIB="${arg#--hbm-vram-threshold-mib=}"
            if [[ ! "${OPT_HBM_VRAM_THRESHOLD_MIB}" =~ ^[0-9]+$ ]]; then
                echo "Invalid --hbm-vram-threshold-mib value: ${OPT_HBM_VRAM_THRESHOLD_MIB} (expected >= 0)" >&2
                exit 1
            fi
            ;;
        --hbm-bdf=*)
            OPT_HBM_BDF="${arg#--hbm-bdf=}"
            if [[ ! "${OPT_HBM_BDF}" =~ ^[0-9a-fA-F:.,]+$ ]]; then
                echo "Invalid --hbm-bdf value: ${OPT_HBM_BDF} (expected comma-separated PCI BDFs)" >&2
                exit 1
            fi
            ;;
        --hbm-exclude-bdf=*)
            OPT_HBM_EXCLUDE_BDF="${arg#--hbm-exclude-bdf=}"
            if [[ ! "${OPT_HBM_EXCLUDE_BDF}" =~ ^[0-9a-fA-F:.,]+$ ]]; then
                echo "Invalid --hbm-exclude-bdf value: ${OPT_HBM_EXCLUDE_BDF} (expected comma-separated PCI BDFs)" >&2
                exit 1
            fi
            ;;
        --swiff-service) CONFIGURE_SWIFF_SERVICE=1 ;;
        --no-swiff-service) CONFIGURE_SWIFF_SERVICE=0 ;;
        --no-iommu) CONFIGURE_IOMMU=0 ;;
        --no-gen2-service) CONFIGURE_GEN2_SERVICE=0 ;;
        --no-passthrough) CONFIGURE_PASSTHROUGH=0 ;;
        -h|--help)
            cat <<'EOF'
Usage: sudo ./install.sh [--profile=8gb|10gb] [--auto] [--unlock-vram]
                        [--unlock-sm] [--pcie-gen=2|3|4] [--no-p2p]
                        [--no-hwmon] [--force-p2p] [--p8-low-power]
                        [--no-p8-low-power] [--p8-vbios] [--no-hbm-governor]
                        [--p8-min-mhz=N] [--hbm-idle-ms=N] [--hbm-min-cycles=N]
                        [--hbm-idle-ndiv=N] [--hbm-idle-pldiv=N]
                        [--hbm-idle-refresh=N] [--hbm-no-stop-fb]
                        [--hbm-loaded-mode=0|1|2] [--hbm-vram-threshold-mib=N]
                        [--hbm-bdf=LIST] [--hbm-exclude-bdf=LIST]
                        [--swiff-service] [--no-swiff-service] [--no-iommu]
                        [--no-gen2-service] [--no-passthrough]

  --profile=8gb   Force 8GB metadata label (geometry is still chosen per PCI ID)
  --profile=10gb  Force 10GB metadata label (geometry is still chosen per PCI ID)
  --auto          Set cmp_auto=1 in modprobe config (auto-enable VRAM/SM/PCIe
                  unlocks allowed by each card's fuses/floorplan/slot, plus
                  Zagitta P8 low-power mode)
  --unlock-vram   Set cmp_unlock_vram=1 (enable 80/96GB on glitched 8GB cards,
                  48GB on lucky 12-FBP 10GB cards; plain cards stay 64GB/40GB)
  --unlock-sm     Set cmp_unlock_sm=1 (enable defect-preserving SW-IFF SM unlock
                  on RIR-unlocked DSOV=0 cards)
  --pcie-gen=N    Set cmp_max_pcie_gen=N (2, 3, or 4; per-card fuse & slot gated)
  --no-p2p        Set cmp_p2p=0 (disable native PCIe mailbox P2P unlock)
  --no-hwmon      Set cmp_hwmon=0 (disable Linux hwmon temperature sensors)
  --force-p2p     Append ForceP2P=0x11 to NVreg_RegistryDwords to bypass the
                  driver chipset allowlist on platforms reporting CNS (only use
                  when all GPUs are P2P-unlocked; verify data integrity!)
  --p8-low-power  Set cmp_p8_low_power=1 (enable Zagitta P8 VBIOS idle clocks +
                  activity-based HBM idle clock governor; ~40W -> ~23W idle)
  --no-p8-low-power
                  Set cmp_p8_low_power=0 (disable P8 VBIOS & HBM governor, e.g.
                  when using --auto)
  --p8-vbios      Set cmp_p8_vbios=1 (enable P8 VBIOS idle core clocks only)
  --no-hbm-governor
                  Set cmp_hbm_governor=0 (disable HBM stop_machine() governor
                  while keeping P8 VBIOS idle core clocks)
  --p8-min-mhz=N  Set cmp_p8_min_mhz=N (P8 idle core clock floor in MHz, default 135)
  --hbm-idle-ms=N Set cmp_hbm_idle_ms=N (quiet delay in ms before HBM drops to
                  idle profile; default 5000, min 100)
  --hbm-min-cycles=N
                  Set cmp_hbm_min_cycles=N (min non-FB-only PMU counter cycles
                  per 20ms poll to wake HBM; default 8192, 1=strict any non-zero)
  --hbm-idle-ndiv=N
                  Set cmp_hbm_idle_ndiv=N (idle HBM PLL NDIV: default 20=540MHz,
                  40 w/ pldiv=2 for 1080MHz in-spec VCO->540MHz, 28=756MHz,
                  30=810MHz, -1=keep busy clock/refresh-only, 0=pause idle)
  --hbm-idle-pldiv=N
                  Set cmp_hbm_idle_pldiv=N (idle HBM PLL PLDIV 1..8, default 1)
  --hbm-idle-refresh=N
                  Set cmp_hbm_idle_refresh=N (idle FBPA_REFRESH 0..512, default 48;
                  0=keep factory busy_refresh untouched; smaller=more frequent)
  --hbm-no-stop-fb
                  Set cmp_hbm_stop_fb=0 (skip FB_STOP around HBM transitions)
  --hbm-loaded-mode=N
                  Set cmp_hbm_loaded_mode=N (idle behavior while user VRAM is
                  loaded: 2=busy/hands-off default, 1=refresh-only/no PLL write,
                  0=full clock scaling; empty VRAM/P8 always allows full idle)
  --hbm-vram-threshold-mib=N
                  Set cmp_hbm_vram_threshold_mib=N (host PMA VRAM threshold in
                  MiB above which cmp_hbm_loaded_mode applies; default 16)
  --hbm-bdf=LIST  Set cmp_hbm_bdf=LIST (comma-separated PCI BDF allowlist for
                  HBM governor only)
  --hbm-exclude-bdf=LIST
                  Set cmp_hbm_exclude_bdf=LIST (comma-separated PCI BDF blocklist
                  to disable HBM governor on specific GPUs, e.g. 0000:03:00.0)
  --swiff-service Install cmp-swiff.service for automatic cold-boot SW-IFF rebind
  --no-swiff-service
                  Do not install cmp-swiff.service
  --no-iommu      Do not touch the kernel command line (leave IOMMU settings alone)
  --no-gen2-service
                  Do not install the early-boot PCIe Gen2 retrain service
  --no-passthrough
                  Do not set the cards up for VM passthrough. By default the
                  unlock is made to survive being handed to vfio-pci, so a VM
                  sees an unlocked card with only a stock NVIDIA driver in it

Default (no feature flags) is conservative: 64GB/40GB VRAM, 74 SMs (or burned FF
SMs), PCIe Gen2, native PCIe mailbox P2P (cmp_p2p=1), and Linux hwmon sensors
(cmp_hwmon=1).

Without --profile, each unlockable GPU is classified by PCI device ID:
  10de:20c2 → 8gb / 64GB (or 80/96GB with --unlock-vram / --auto)
  10de:2082 → 10gb / 40GB (or 48GB on 12-FBP cards with --unlock-vram / --auto)

Multi-GPU and mixed 8GB+10GB systems are supported in one install.
EOF
            exit 0
            ;;
        *)
            echo "Unknown argument: ${arg}" >&2
            echo "Try: sudo ./install.sh --help" >&2
            exit 1
            ;;
    esac
done

exec > >(tee -a "${LOG_FILE}") 2>&1

source "${SCRIPT_DIR}/common/lib.sh"

banner
step_init 7

step "Verifying root privileges"
[[ "${EUID}" -eq 0 ]] || die "Run as root: sudo ./install.sh"
ok "Running as root"

step "Detecting CMP 170HX GPU(s)"
mapfile -t PCI_LINES < <(lspci -nn 2>/dev/null | grep -iE '10de:20b0|10de:20c2|10de:2082' || true)
[[ ${#PCI_LINES[@]} -gt 0 ]] || die "No CMP 170HX GPU found (10de:20b0 / 10de:20c2 / 10de:2082)"

SMI_MEM_CACHE=""
if command -v nvidia-smi &>/dev/null; then
    SMI_MEM_CACHE="$(nvidia-smi --query-gpu=pci.bus_id,memory.total --format=csv,noheader,nounits 2>/dev/null || true)"
fi

GPU_BDFS=()
GPU_DEVIDS=()
GPU_PROFILES=()
GPU_EXPECTED=()
GPU_CURRENT=()
COUNT_8GB=0
COUNT_10GB=0
COUNT_UNSUPPORTED=0

for PCI_LINE in "${PCI_LINES[@]}"; do
    PCI="$(echo "${PCI_LINE}" | awk '{print $1}')"
    PCI_FULL="$(normalize_bus_id "${PCI}")"
    DEVID="$(echo "${PCI_LINE}" | grep -oE '10de:[0-9a-fA-F]{4}' | head -1 | cut -d: -f2 | tr '[:upper:]' '[:lower:]')"
    PROF="$(profile_from_devid "${DEVID}")"
    CUR_MEM="$(smi_memory_for_bus "${PCI_FULL}" || true)"
    [[ -n "${CUR_MEM}" ]] || CUR_MEM="?"

    if [[ "${PROF}" == "unsupported" ]]; then
        COUNT_UNSUPPORTED=$((COUNT_UNSUPPORTED + 1))
        warn "GPU ${PCI_FULL} (10de:${DEVID}) — unlock path not gated for this ID; skipping"
        continue
    fi

    EXP="$(expected_mib_for_profile "${PROF}")"
    GPU_BDFS+=("${PCI_FULL}")
    GPU_DEVIDS+=("${DEVID}")
    GPU_PROFILES+=("${PROF}")
    GPU_EXPECTED+=("${EXP}")
    GPU_CURRENT+=("${CUR_MEM}")

    if [[ "${PROF}" == "8gb" ]]; then
        COUNT_8GB=$((COUNT_8GB + 1))
    else
        COUNT_10GB=$((COUNT_10GB + 1))
    fi

    if [[ "${CUR_MEM}" != "?" ]]; then
        ok "GPU ${PCI_FULL} (10de:${DEVID}) → ${PROF} (current ${CUR_MEM} MiB, expect ~${EXP} MiB unlocked)"
    else
        ok "GPU ${PCI_FULL} (10de:${DEVID}) → ${PROF} (expect ~${EXP} MiB unlocked)"
    fi
done

[[ ${#GPU_BDFS[@]} -gt 0 ]] || die "No unlockable CMP 170HX GPUs found (need 10de:20c2 and/or 10de:2082)"
if (( COUNT_UNSUPPORTED > 0 )); then
    info "Inventory: ${#GPU_BDFS[@]} unlockable (${COUNT_8GB}× 8gb, ${COUNT_10GB}× 10gb), ${COUNT_UNSUPPORTED} unsupported"
else
    info "Inventory: ${#GPU_BDFS[@]} unlockable (${COUNT_8GB}× 8gb, ${COUNT_10GB}× 10gb)"
fi

step "Selecting card memory profile"
CARD_PROFILE=""
if (( COUNT_8GB > 0 && COUNT_10GB > 0 )); then
    CARD_PROFILE="mixed"
    ok "Mixed variants detected → profile mixed (runtime geometry by PCI ID)"
    if [[ -n "${PROFILE_OVERRIDE}" ]]; then
        warn "--profile=${PROFILE_OVERRIDE} ignored for mixed inventory; card_profile stays mixed (each card unlocks by PCI ID)"
    fi
elif (( COUNT_8GB > 0 )); then
    CARD_PROFILE="8gb"
elif (( COUNT_10GB > 0 )); then
    CARD_PROFILE="10gb"
else
    die "Internal error: no unlockable profiles counted"
fi

if [[ -n "${PROFILE_OVERRIDE}" && "${CARD_PROFILE}" != "mixed" ]]; then
    if [[ "${PROFILE_OVERRIDE}" != "${CARD_PROFILE}" ]]; then
        warn "Inventory is ${CARD_PROFILE} but --profile=${PROFILE_OVERRIDE} was forced (metadata only; geometry follows PCI ID)"
    else
        ok "Profile forced via --profile=${CARD_PROFILE}"
    fi
    CARD_PROFILE="${PROFILE_OVERRIDE}"
fi

case "${CARD_PROFILE}" in
    8gb)
        info "Unlock geometry: 64GB per card (CFG1=0x02779000 LMR=0x0000020B)"
        ;;
    10gb)
        info "Unlock geometry: 40GB per card (CFG1=0x02669000 LMR=0x0000028A)"
        ;;
    mixed)
        info "Unlock geometry: 64GB for 20c2 / 40GB for 2082"
        ;;
    *)
        die "Internal error: bad profile ${CARD_PROFILE}"
        ;;
esac

GPU_INVENTORY_LINES=()
for i in "${!GPU_BDFS[@]}"; do
    GPU_INVENTORY_LINES+=("${GPU_BDFS[$i]} ${GPU_DEVIDS[$i]} ${GPU_PROFILES[$i]} ${GPU_EXPECTED[$i]}")
done
export CMPUNLOCKER_CARD_PROFILE="${CARD_PROFILE}"
CMPUNLOCKER_GPU_INVENTORY="$(printf '%s\n' "${GPU_INVENTORY_LINES[@]}")"
export CMPUNLOCKER_GPU_INVENTORY

step "Verifying nvidia-open (${SUPPORTED_VERSIONS_CSV})"
[[ ${#SUPPORTED_VERSIONS[@]} -gt 0 ]] || die "No supported versions listed in driver/VERSION"
if [[ -d /sys/firmware/efi ]] && command -v mokutil &>/dev/null; then
    if mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'; then
        die "Secure Boot is enabled. Disable it before installing unsigned patched modules."
    fi
fi

version_supported() {
    local v="$1"
    local s
    for s in "${SUPPORTED_VERSIONS[@]}"; do
        [[ "${v}" == "${s}" ]] && return 0
    done
    return 1
}

detected=""
if [[ -r /proc/driver/nvidia/version ]]; then
    detected="$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' /proc/driver/nvidia/version | head -1 || true)"
fi
if [[ -z "${detected}" ]] && command -v nvidia-smi &>/dev/null; then
    smi_version="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | tr -d '[:space:]' || true)"
    [[ "${smi_version}" =~ ^[0-9]+(\.[0-9]+)+$ ]] && detected="${smi_version}"
fi
if [[ -z "${detected}" ]]; then
    for cand in "${SUPPORTED_VERSIONS[@]}"; do
        if [[ -d "/lib/firmware/nvidia/${cand}" ]]; then
            detected="${cand}"
            break
        fi
    done
    if [[ -z "${detected}" ]]; then
        fw="$(ls -d /lib/firmware/nvidia/*/ 2>/dev/null | sed 's|.*/nvidia/||;s|/||' | sort -rV | head -1 || true)"
        detected="${fw}"
    fi
fi

[[ -n "${detected}" ]] || die "Could not detect an installed NVIDIA driver. Install nvidia-open ${SUPPORTED_VERSIONS_CSV} first."
version_supported "${detected}" || die "Installed driver is ${detected}, but cmpunlocker requires one of: ${SUPPORTED_VERSIONS_CSV}."
ok "NVIDIA driver ${detected} is supported"

[[ -d "/lib/modules/$(uname -r)/build" ]] || die "Kernel headers missing for $(uname -r). Install linux-headers-$(uname -r) or kernel-devel."
ok "Kernel headers present for $(uname -r)"

info "Removing conflicting NVIDIA DKMS modules (not all systems have any)"
for ver in "${SUPPORTED_VERSIONS[@]}"; do
    dkms remove nvidia/"${ver}" --all 2>/dev/null || true
done
depmod -a "$(uname -r)"
ok "DKMS conflicting modules resolution complete"

step "Building and installing patched modules"
chmod +x "${SCRIPT_DIR}/driver/build.sh"
CMPUNLOCKER_DRIVER_VERSION="${detected}" \
CMPUNLOCKER_CARD_PROFILE="${CARD_PROFILE}" \
CMPUNLOCKER_GPU_INVENTORY="${CMPUNLOCKER_GPU_INVENTORY}" \
CMPUNLOCKER_SKIP_INITRAMFS=1 \
CMPUNLOCKER_SKIP_RELOAD=1 \
    "${SCRIPT_DIR}/driver/build.sh"
ok "Patched modules installed (profile ${CARD_PROFILE})"

info "Configuring PCIe and CMP 170HX module options"
RM_PCIE_SPEED="0x1"
if (( OPT_PCIE_GEN == 4 )) || (( OPT_CMP_AUTO == 1 && OPT_PCIE_GEN < 0 )); then
    RM_PCIE_SPEED="0x15"
elif (( OPT_PCIE_GEN == 3 )); then
    RM_PCIE_SPEED="0x5"
fi

RM_REG_DWORDS="RmForceEnableGen2=1;RMPcieLinkSpeed=${RM_PCIE_SPEED}"
if (( OPT_FORCE_P2P == 1 )); then
    RM_REG_DWORDS+=";ForceP2P=0x11"
fi

CMP_MOD_OPTS=""
(( OPT_CMP_AUTO == 1 )) && CMP_MOD_OPTS+=" cmp_auto=1"
(( OPT_UNLOCK_VRAM >= 0 )) && CMP_MOD_OPTS+=" cmp_unlock_vram=${OPT_UNLOCK_VRAM}"
(( OPT_UNLOCK_SM >= 0 )) && CMP_MOD_OPTS+=" cmp_unlock_sm=${OPT_UNLOCK_SM}"
(( OPT_PCIE_GEN >= 0 )) && CMP_MOD_OPTS+=" cmp_max_pcie_gen=${OPT_PCIE_GEN}"
(( OPT_CMP_P2P == 0 )) && CMP_MOD_OPTS+=" cmp_p2p=0"
(( OPT_CMP_HWMON == 0 )) && CMP_MOD_OPTS+=" cmp_hwmon=0"
(( OPT_P8_LOW_POWER >= 0 )) && CMP_MOD_OPTS+=" cmp_p8_low_power=${OPT_P8_LOW_POWER}"
(( OPT_P8_VBIOS >= 0 )) && CMP_MOD_OPTS+=" cmp_p8_vbios=${OPT_P8_VBIOS}"
(( OPT_HBM_GOVERNOR >= 0 )) && CMP_MOD_OPTS+=" cmp_hbm_governor=${OPT_HBM_GOVERNOR}"
[[ -n "${OPT_P8_MIN_MHZ}" ]] && CMP_MOD_OPTS+=" cmp_p8_min_mhz=${OPT_P8_MIN_MHZ}"
[[ -n "${OPT_HBM_IDLE_MS}" ]] && CMP_MOD_OPTS+=" cmp_hbm_idle_ms=${OPT_HBM_IDLE_MS}"
[[ -n "${OPT_HBM_MIN_CYCLES}" ]] && CMP_MOD_OPTS+=" cmp_hbm_min_cycles=${OPT_HBM_MIN_CYCLES}"
[[ -n "${OPT_HBM_IDLE_NDIV}" ]] && CMP_MOD_OPTS+=" cmp_hbm_idle_ndiv=${OPT_HBM_IDLE_NDIV}"
[[ -n "${OPT_HBM_IDLE_PLDIV}" ]] && CMP_MOD_OPTS+=" cmp_hbm_idle_pldiv=${OPT_HBM_IDLE_PLDIV}"
[[ -n "${OPT_HBM_IDLE_REFRESH}" ]] && CMP_MOD_OPTS+=" cmp_hbm_idle_refresh=${OPT_HBM_IDLE_REFRESH}"
(( OPT_HBM_STOP_FB == 0 )) && CMP_MOD_OPTS+=" cmp_hbm_stop_fb=0"
[[ -n "${OPT_HBM_LOADED_MODE}" ]] && CMP_MOD_OPTS+=" cmp_hbm_loaded_mode=${OPT_HBM_LOADED_MODE}"
[[ -n "${OPT_HBM_VRAM_THRESHOLD_MIB}" ]] && CMP_MOD_OPTS+=" cmp_hbm_vram_threshold_mib=${OPT_HBM_VRAM_THRESHOLD_MIB}"
[[ -n "${OPT_HBM_BDF}" ]] && CMP_MOD_OPTS+=" cmp_hbm_bdf=\"${OPT_HBM_BDF}\""
[[ -n "${OPT_HBM_EXCLUDE_BDF}" ]] && CMP_MOD_OPTS+=" cmp_hbm_exclude_bdf=\"${OPT_HBM_EXCLUDE_BDF}\""

cat > /etc/modprobe.d/cmp-pcie-gen2.conf <<EOF
# CMP 170HX driver options (generated by cmpunlocker install.sh)
# Conservative defaults (no cmp_* flags): 64GB/40GB VRAM, 74 SMs, PCIe Gen2, native PCIe P2P, hwmon sensors.
# To auto-enable everything allowed by each card's fuses & defect floorplan:
#   cmp_auto=1  (with RMPcieLinkSpeed=0x15; includes Zagitta P8 low-power mode)
# On motherboards where 'nvidia-smi topo -p2p r' reports CNS (chipset not supported),
# append ';ForceP2P=0x11' inside NVreg_RegistryDwords (or pass --force-p2p to install.sh).
# Fine-grained per-feature module options:
#   cmp_unlock_vram=0|1      (80/96GB on glitched 8GB cards; 48GB on 12-FBP 10GB cards)
#   cmp_unlock_sm=0|1|2      (1=SW-IFF+FLR full non-defective SMs on DSOV=0; 2=late TPC fallback)
#   cmp_max_pcie_gen=2|3|4   (per-card fuse + host root-port gated)
#   cmp_pcie_retrain=0|1     (1=automatic single-shot retrain on init)
#   cmp_bar1_gb=0|64|128     (0=auto: 64GB for <=64GB VRAM, 128GB for >64GB VRAM)
#   cmp_p2p=0|1              (1=native PCIe mailbox P2P unlock default; 0=disabled)
#   cmp_hwmon=0|1            (1=Linux hwmon sensors temp1=max,temp2=core,temp3=hbm default; 0=disabled)
#   cmp_p8_low_power=-1|0|1  (-1=follow cmp_auto; 0=off; 1=P8 VBIOS + HBM governor, ~40W -> ~23W idle)
#   cmp_p8_vbios=-1|0|1      (P8 VBIOS override only; -1=follow cmp_p8_low_power)
#   cmp_hbm_governor=-1|0|1  (HBM idle clock governor only; -1=follow cmp_p8_low_power, 0=disable stop_machine)
#   cmp_p8_min_mhz=135       (P8 idle clock floor in MHz for GPC/XBAR/SYS/NVD/HOST)
#   cmp_hbm_idle_ms=5000     (quiet delay in ms before HBM drops to idle; min 100)
#   cmp_hbm_min_cycles=8192  (min non-FB-only PMU cycles per 20ms poll to wake HBM; 1=strict)
#   cmp_hbm_idle_ndiv=20     (idle PLL NDIV: 20=540MHz, 40 w/ pldiv=2=540MHz@1080VCO, 28=756MHz, 30=810MHz, -1=keep clock, 0=pause)
#   cmp_hbm_idle_pldiv=1     (idle PLL PLDIV 1..8; 2 with idle_ndiv=40 for in-spec 1080 MHz VCO -> 540 MHz)
#   cmp_hbm_idle_refresh=48  (idle FBPA_REFRESH 0..512; 0=keep factory busy_refresh; smaller=more frequent)
#   cmp_hbm_stop_fb=1        (1=assert FB_STOP around HBM transitions default; 0=PLL/refresh writes only)
#   cmp_hbm_loaded_mode=2    (idle policy when VRAM loaded: 2=busy/hands-off default, 1=refresh-only, 0=full)
#   cmp_hbm_vram_threshold_mib=16 (PMA VRAM usage threshold in MiB for cmp_hbm_loaded_mode)
#   cmp_hbm_bdf=""           (optional comma-separated BDF allowlist for HBM governor only)
#   cmp_hbm_exclude_bdf=""   (optional comma-separated BDF blocklist to exclude GPUs from HBM governor)
#   cmp_bdf=0000:01:00.0     (optional comma-separated BDF filter for advanced options)
options nvidia NVreg_RegistryDwords="${RM_REG_DWORDS}"${CMP_MOD_OPTS}
EOF
ok "Wrote /etc/modprobe.d/cmp-pcie-gen2.conf"

reload_nvidia_modules "/lib/modules/$(uname -r)/updates/cmpunlocker"

step "Setting up VM passthrough"
PASSTHROUGH_STATUS="skipped"
if (( CONFIGURE_PASSTHROUGH == 1 )); then
    chmod +x "${SCRIPT_DIR}/tools/passthrough-setup.sh"
    if CMPUNLOCKER_KVER="$(uname -r)" "${SCRIPT_DIR}/tools/passthrough-setup.sh"; then
        PASSTHROUGH_STATUS="armed"
    else
        PASSTHROUGH_STATUS="failed"
        warn "passthrough setup failed; the unlock still works on this host"
    fi
else
    warn "--no-passthrough given; cards are not prepared for VM passthrough"
fi

# Rebuild initramfs after all kernel modules and /etc/modprobe.d/*.conf files
# (cmp-pcie-gen2.conf, cmpunlocker-vfio.conf) are in place so early-loaded
# nvidia modules pick up the configured cmp_* options on the very next boot.
rebuild_initramfs "$(uname -r)" || true

if (( CONFIGURE_SWIFF_SERVICE < 0 )); then
    if (( OPT_CMP_AUTO == 1 || OPT_UNLOCK_SM >= 1 )); then
        CONFIGURE_SWIFF_SERVICE=1
    else
        CONFIGURE_SWIFF_SERVICE=0
    fi
fi

if (( CONFIGURE_SWIFF_SERVICE == 1 )); then
    chmod +x "${SCRIPT_DIR}/tools/swiff-unlock.sh"
    "${SCRIPT_DIR}/tools/swiff-unlock.sh" install-service
    ok "Cold-boot SW-IFF rebind service armed (cmp-swiff.service)"
else
    info "SW-IFF rebind service not enabled (use --auto, --unlock-sm, or --swiff-service to enable)"
fi

for legacy_unit in cmpretrain.service cmp-gen2-retrain.service; do
    systemctl disable --now "${legacy_unit}" 2>/dev/null || true
    systemctl reset-failed "${legacy_unit}" 2>/dev/null || true
done
rm -f /etc/systemd/system/cmpretrain.service \
      /etc/systemd/system/cmp-gen2-retrain.service \
      /usr/local/sbin/retrain.sh \
      /usr/local/sbin/cmp-gen2-retrain.sh
systemctl daemon-reload
ok "Removed legacy PCIe retrain helpers"

if (( CONFIGURE_GEN2_SERVICE == 1 )); then
    chmod +x "${SCRIPT_DIR}/tools/hammer.sh" \
             "${SCRIPT_DIR}/tools/service.sh"
    "${SCRIPT_DIR}/tools/service.sh" install
    ok "Early-boot Gen2 retrain service armed (not started in this session)"
else
    warn "--no-gen2-service given; early-boot PCIe retraining is not installed"
fi

info "Configuring IOMMU (passthrough)"
IOMMU_STATUS="skipped"
IOMMU_PARAMS=""

iommu_params_for_cpu() {
    local vendor=""
    vendor="$(awk -F': ' '/^vendor_id/{print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
    case "${vendor}" in
        GenuineIntel) echo "intel_iommu=on iommu=pt" ;;
        AuthenticAMD) echo "amd_iommu=on iommu=pt" ;;
        *) echo "" ;;
    esac
}

cmdline_merge() {
    local current="$1"
    local token out=()
    for token in ${current}; do
        case "${token}" in
            intel_iommu=*|amd_iommu=*|iommu=*) continue ;;
            *) out+=("${token}") ;;
        esac
    done
    for token in ${IOMMU_PARAMS}; do
        out+=("${token}")
    done
    echo "${out[*]}"
}

configure_iommu_grub() {
    local grub_file="/etc/default/grub"
    local key="GRUB_CMDLINE_LINUX_DEFAULT"
    local current merged

    grep -q "^${key}=" "${grub_file}" || key="GRUB_CMDLINE_LINUX"
    if grep -q "^${key}=" "${grub_file}"; then
        current="$(sed -n "s/^${key}=\"\(.*\)\"$/\1/p" "${grub_file}" | head -1)"
    else
        current=""
    fi
    merged="$(cmdline_merge "${current}")"

    if [[ "${current}" == "${merged}" ]]; then
        ok "GRUB already has ${IOMMU_PARAMS} (${key})"
        IOMMU_STATUS="already-set"
        return 0
    fi

    cp -a "${grub_file}" "${grub_file}.cmpunlocker.bak"
    if grep -q "^${key}=" "${grub_file}"; then
        local escaped="${merged//\//\\/}"
        sed -i "s/^${key}=.*/${key}=\"${escaped}\"/" "${grub_file}"
    else
        printf '%s="%s"\n' "${key}" "${merged}" >> "${grub_file}"
    fi
    ok "Set ${key}=\"${merged}\" (backup: ${grub_file}.cmpunlocker.bak)"

    if command -v update-grub &>/dev/null; then
        update-grub
    elif command -v grub2-mkconfig &>/dev/null; then
        local cfg="/boot/grub2/grub.cfg"
        local efi_cfg
        efi_cfg="$(ls /boot/efi/EFI/*/grub.cfg 2>/dev/null | head -1 || true)"
        [[ -n "${efi_cfg}" ]] && cfg="${efi_cfg}"
        grub2-mkconfig -o "${cfg}"
    elif command -v grub-mkconfig &>/dev/null; then
        grub-mkconfig -o /boot/grub/grub.cfg
    else
        warn "No grub config generator found — regenerate grub.cfg manually"
        IOMMU_STATUS="needs-grub-regen"
        return 0
    fi
    ok "Regenerated GRUB config"
    IOMMU_STATUS="configured"
}

configure_iommu_kernel_cmdline() {
    local file="/etc/kernel/cmdline"
    local current merged
    current="$(tr -d '\n' < "${file}")"
    merged="$(cmdline_merge "${current}")"

    if [[ "${current}" == "${merged}" ]]; then
        ok "${file} already has ${IOMMU_PARAMS}"
        IOMMU_STATUS="already-set"
        return 0
    fi

    cp -a "${file}" "${file}.cmpunlocker.bak"
    printf '%s\n' "${merged}" > "${file}"
    ok "Set ${file} to \"${merged}\" (backup: ${file}.cmpunlocker.bak)"

    if command -v kernel-install &>/dev/null && [[ -d /boot/loader/entries ]]; then
        for kdir in /lib/modules/*/; do
            kver="$(basename "${kdir}")"
            [[ -f "${kdir}/vmlinuz" ]] || continue
            kernel-install add "${kver}" "${kdir}/vmlinuz" 2>/dev/null || true
        done
        ok "Refreshed systemd-boot entries"
        IOMMU_STATUS="configured"
    else
        warn "Update your boot entries so ${file} takes effect"
        IOMMU_STATUS="needs-boot-refresh"
    fi
}

if (( CONFIGURE_IOMMU == 0 )); then
    warn "--no-iommu given; leaving kernel command line untouched"
else
    IOMMU_PARAMS="$(iommu_params_for_cpu)"
    if [[ -z "${IOMMU_PARAMS}" ]]; then
        warn "Unrecognized CPU vendor — cannot pick IOMMU kernel parameters; skipping"
    elif [[ -f /etc/default/grub ]]; then
        info "Target: ${IOMMU_PARAMS} (GRUB)"
        configure_iommu_grub
    elif [[ -f /etc/kernel/cmdline ]]; then
        info "Target: ${IOMMU_PARAMS} (systemd-boot)"
        configure_iommu_kernel_cmdline
    else
        warn "No /etc/default/grub or /etc/kernel/cmdline found"
        warn "Add these to your kernel command line manually: ${IOMMU_PARAMS}"
        IOMMU_STATUS="manual"
    fi

    if grep -qw iommu=pt /proc/cmdline 2>/dev/null && [[ -d /sys/class/iommu ]] && [[ -n "$(ls -A /sys/class/iommu 2>/dev/null)" ]]; then
        ok "IOMMU is already active in passthrough mode on the running kernel"
    elif [[ "${IOMMU_STATUS}" != "skipped" ]]; then
        info "IOMMU passthrough takes effect after the next reboot"
        warn "IOMMU must also be enabled in BIOS/UEFI (VT-d / AMD-Vi / SVM)"
    fi
fi

step "Done"
banner
echo "cmpunlocker install finished!"
echo "Profile: ${CARD_PROFILE}  |  ${#GPU_BDFS[@]} GPU(s): ${COUNT_8GB}× 8gb, ${COUNT_10GB}× 10gb"
echo "Passthrough: ${PASSTHROUGH_STATUS}"
if [[ -n "${IOMMU_PARAMS}" && "${IOMMU_STATUS}" != "skipped" ]]; then
    echo "IOMMU:   ${IOMMU_PARAMS} (${IOMMU_STATUS})"
else
    echo "IOMMU:   not configured"
fi
echo ""
echo "Per-GPU expectations after unlock:"
printf "  %-16s %-8s %-8s %s\n" "BDF" "PCI ID" "Variant" "Expect MiB"
for i in "${!GPU_BDFS[@]}"; do
    printf "  %-16s %-8s %-8s ~%s\n" "${GPU_BDFS[$i]}" "${GPU_DEVIDS[$i]}" "${GPU_PROFILES[$i]}" "${GPU_EXPECTED[$i]}"
done
echo ""
echo "Next:"
echo -e "  1. Cold reboot recommended: ${CYAN}sudo shutdown -h now${NC}  (then power on)"
echo -e "  2. Verify all GPUs: ${CYAN}sudo ./verify.sh${NC}"
echo -e "  3. Verify PCIe Gen2: ${CYAN}nvidia-smi --query-gpu=pcie.link.gen.current,pcie.link.gen.max --format=csv${NC}  (expect 2,2)"
echo -e "  4. Or check manually: ${CYAN}nvidia-smi${NC}"
echo -e "  5. Unlock logs: ${CYAN}sudo dmesg | grep SEC2_DEBUG${NC}"
echo -e "  6. Verify IOMMU after reboot: ${CYAN}cat /proc/cmdline${NC} and ${CYAN}ls /sys/class/iommu${NC}"
if (( CONFIGURE_GEN2_SERVICE == 1 )); then
    echo -e "  7. Verify negotiated Gen2: ${CYAN}sudo ./tools/service.sh verify${NC}"
    echo -e "     Recovery boot option: ${CYAN}systemd.mask=gen2.service${NC}"
fi
echo ""
echo "This script removed the nvidia DKMS kernel modules. You will need to re-run this script after each kernel upgrade"
echo "Log saved to: ${LOG_FILE}"
echo ""
