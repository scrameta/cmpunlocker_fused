#!/bin/bash
set -euo pipefail

say() { printf '%s\n' "$*"; }
section() { printf '\n==== %s ====\n' "$*"; }

section "CMP ECC dmesg logs"
ecc_logs="$(dmesg 2>/dev/null | grep -E 'SEC2_DEBUG: CMP ECC' || true)"
if [[ -n "${ecc_logs}" ]]; then
    printf '%s\n' "${ecc_logs}" | tail -n 30
else
    say "No 'SEC2_DEBUG: CMP ECC' lines in dmesg (need root, older build, or logs rotated)"
fi

section "Hardware BAR0 ECC state (read-only)"
if ! command -v python3 >/dev/null 2>&1; then
    say "python3 not found; skipping direct BAR0 inspection"
else
    mapfile -t BDFS < <(
        for id in 20c2 2082; do
            lspci -D -d "10de:${id}" 2>/dev/null | awk '{print $1}'
        done
    )
    if [[ ${#BDFS[@]} -eq 0 ]]; then
        say "No CMP 170HX GPUs found (10de:20c2 / 10de:2082)"
    else
        python3 - "${BDFS[@]}" <<'PY'
import mmap
import os
import struct
import sys

ECC0 = [
    (0, "SM_LRF",     12),
    (1, "SM_L1_DATA", 13),
    (2, "SM_L1_TAG",  14),
    (3, "LTC",        15),
    (4, "DRAM",       16),
    (5, "SM_CBU",     17),
]
ECC1 = [
    (0,  "SM_L0_ICACHE",        18, True),
    (2,  "SM_L1_ICACHE",        19, True),
    (4,  "SM_L1_MISS_LAT_FIFO", 23, True),
    (6,  "SM_PIXRF",            24, False),
    (8,  "LTC_L2_DCACHE_TAG",   25, False),
    (10, "FECS_FALCON",         26, True),
    (12, "GPCCS_FALCON",        27, True),
    (14, "PMU_FALCON",          None, True),
    (16, "GCC_L1_5_CACHE",      29, True),
    (18, "HUBMMU",              30, True),
    (20, "GPCMMU",              31, True),
]
ECC2 = [
    (0, "LTC_CBC"),
    (2, "SM_URF"),
]

def is_poison(v):
    return v == 0xFFFFFFFF or (v & 0xFFFF0000) == 0xBADF0000

def probe(bdf):
    res0 = f"/sys/bus/pci/devices/{bdf}/resource0"
    print(f"-- {bdf} --")
    try:
        fd = os.open(res0, os.O_RDONLY | os.O_SYNC)
    except OSError as e:
        print(f"  cannot open {res0} read-only: {e} (run as root; check iomem=relaxed if lockdown enabled)")
        return
    try:
        size = min(os.stat(res0).st_size, 16 << 20)
        if size < 0x9B0000:
            print(f"  BAR0 too small (0x{size:x})")
            return
        mm = mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ)
        try:
            def rd(off):
                return struct.unpack_from("<I", mm, off)[0]

            boot0 = rd(0x0)
            if boot0 == 0 or is_poison(boot0):
                print(f"  PMC_BOOT_0=0x{boot0:08x} (GPU asleep or unreadable)")
                return

            fuse_ecc = rd(0x820228)
            plm_ecc  = rd(0x823800)
            ovr0     = rd(0x82380C)
            ovr1     = rd(0x823810)
            ro0      = rd(0x823814)
            ro2      = rd(0x823828)
            ovr2     = rd(0x82382C)
            fbpa_bc  = rd(0x9A0470)
            ltcg0    = rd(0x17E318)
            ltcg1    = rd(0x17E21C)

            print(f"  FUSE_ECC_EN      0x820228 = 0x{fuse_ecc:08x} ({'OTP=1' if (fuse_ecc & 1) else 'OTP=0 (runtime override)'})")
            print(f"  FEAT_OVR_ECC_PLM 0x823800 = 0x{plm_ecc:08x}")
            print(f"  FEAT_OVR_ECC     0x82380c = 0x{ovr0:08x} (want 0x00999999)")
            print(f"  FEAT_OVR_ECC_1   0x823810 = 0x{ovr1:08x} (want 0x003ffebf)")
            print(f"  FEAT_OVR_ECC_2   0x82382c = 0x{ovr2:08x} (want 0x0000000f)")
            print(f"  FEATURE_READOUT  0x823814 = 0x{ro0:08x}")
            print(f"  FEATURE_READOUT2 0x823828 = 0x{ro2:08x}")

            sram_ovr_ok = 0
            sram_ro_ok = 0
            sram_ro_total = 0
            sram_missing = []
            for idx, name, robit in ECC0:
                if idx == 4:
                    continue
                val = (ovr0 >> (4 * idx)) & 0x7
                ovr = (ovr0 >> (4 * idx + 3)) & 1
                lit = (ro0 >> robit) & 1
                sram_ro_total += 1
                if ovr and val:
                    sram_ovr_ok += 1
                if lit:
                    sram_ro_ok += 1
                else:
                    sram_missing.append(name)
            for db, name, robit, present in ECC1:
                if not present:
                    continue
                val = (ovr1 >> db) & 1
                ovr = (ovr1 >> (db + 1)) & 1
                if ovr and val:
                    sram_ovr_ok += 1
                if robit is not None:
                    sram_ro_total += 1
                    if (ro0 >> robit) & 1:
                        sram_ro_ok += 1
                    else:
                        sram_missing.append(name)
            for db, name in ECC2:
                val = (ovr2 >> db) & 1
                ovr = (ovr2 >> (db + 1)) & 1
                if ovr and val:
                    sram_ovr_ok += 1

            dram_val = (ovr0 >> 16) & 0x7
            dram_ovr = (ovr0 >> 19) & 1
            dram_ro  = (ro0 >> 16) & 1

            live = 0
            armed = 0
            bad_pts = []
            for pt in range(24):
                base = 0x900000 + pt * 0x4000
                cfg1 = rd(base + 0x204)
                if cfg1 == 0 or is_poison(cfg1):
                    continue
                live += 1
                c470 = rd(base + 0x470)
                c1004 = rd(base + 0x1004)
                c33c = rd(base + 0x33C)
                c084 = rd(base + 0x084)
                if ((c470 & 0x41) == 0x41 and
                    (c1004 & 0x200) == 0x200 and
                    (c33c & 0x3) == 0x3 and
                    (c084 & 0x1) == 0x1):
                    armed += 1
                else:
                    bad_pts.append((pt, c470, c1004, c33c, c084))

            print(f"  SRAM ECC: overrides={sram_ovr_ok}/16 present | readout={sram_ro_ok}/{sram_ro_total} lit"
                  + (f" (missing: {', '.join(sram_missing)})" if sram_missing else ""))
            print(f"  DRAM ECC: ovr={dram_ovr} val={dram_val} robit16={dram_ro} | "
                  f"FBPA_ECC_CTRL=0x{fbpa_bc:08x} | live_fbpa_armed={armed}/{live} | "
                  f"LTCG 0x17e318={ltcg0 & 1} 0x17e21c={ltcg1 & 1}")
            for pt, c470, c1004, c33c, c084 in bad_pts[:4]:
                print(f"    ! fbpa{pt:02d} incomplete: +470=0x{c470:x} +1004=0x{c1004:x} +33c=0x{c33c:x} +84=0x{c084:x}")
        finally:
            mm.close()
    finally:
        os.close(fd)

for bdf in sys.argv[1:]:
    probe(bdf)
PY
    fi
fi

section "nvidia-smi ECC status & volatile counters"
if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi -q -d ECC 2>&1 || true
else
    say "nvidia-smi not found"
fi

section "Recent ECC / memory Xids in dmesg"
xid_logs="$(dmesg 2>/dev/null | grep -iE 'NVRM: Xid.*: (48|63|64|92|94|95)\b|\b(DBE|SBE|ECC)\b' || true)"
if [[ -n "${xid_logs}" ]]; then
    printf '%s\n' "${xid_logs}" | tail -n 20
else
    say "No ECC-related Xids (48/63/64/92/94/95) in dmesg"
fi

section "Notes"
say "1. This script is strictly read-only (zero BAR0 writes)."
say "2. Stock CMP 170HX VBIOS has no A100 ECC InfoROM, so aggregate (persistent) counters"
say "   are unavailable; volatile counters and ECC Xids (48/63/64/94/95) come from GSP-RM."
say "3. To verify HBM die-side MR4 mode (ECC vs DM) over I1500, use eccprobe.py from hbmmon."
