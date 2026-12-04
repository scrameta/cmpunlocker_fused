import shutil
import subprocess

import repo

PATCH_PATH = repo.ROOT / "driver" / "patches" / "hwmon-temp.patch"


def _extract_new_file_from_patch(patch_text, rel_path):
    """Extract a newly added file (--- /dev/null -> +++ b/<rel_path>) from a unified diff."""
    marker = "+++ b/" + rel_path + "\n"
    idx = patch_text.find(marker)
    assert idx != -1, f"{rel_path} not found in {PATCH_PATH.name}"
    lines = patch_text[idx + len(marker):].splitlines()
    out = []
    in_hunk = False
    for line in lines:
        if line.startswith("diff --git ") or line.startswith("--- "):
            break
        if line.startswith("@@ "):
            in_hunk = True
            continue
        if in_hunk:
            if line.startswith("+"):
                out.append(line[1:])
            elif line.startswith("\\"):
                continue
            else:
                break
    assert out, f"no added lines extracted for {rel_path}"
    return "\n".join(out) + "\n"


def test_hwmon_patch_defaults_and_invariants():
    text = PATCH_PATH.read_text()
    # Enabled by default for all NVIDIA GPUs
    assert "+int cmp_hwmon = 1;" in text
    assert "+module_param(cmp_hwmon, int, 0444);" in text
    # Standard hwmon registration guarded by CONFIG_HWMON and compatible with Linux <6.7 and >=6.7
    assert "+#if IS_REACHABLE(CONFIG_HWMON)" in text
    assert "+static const struct hwmon_channel_info *cmp_hwmon_info[] = {" in text
    assert "hwmon_device_register_with_info(&entry->pdev->dev," in text
    # Deterministic PCI BDF ordering after parallel probes finish
    assert "+static void cmp_hwmon_insert_sorted_locked(" in text
    assert "+void cmp_hwmon_register_pending(void)" in text
    assert "+    cmp_hwmon_register_pending();" in text
    # P8 / RTD3 / suspend safety: never wake GCOFF or PM-transitioning GPU, lazy RUSD + auto idle-off
    assert "PDB_PROP_GPU_GCOFF_STATE_ENTERED" in text
    assert "PDB_PROP_GPU_IN_PM_CODEPATH" in text
    assert "FULL_GPU_SANITY_CHECK(pGpu)" in text
    assert "API_GPU_IN_RESET_SANITY_CHECK(pGpu)" in text
    assert "pKernelGsp->bFatalError" in text
    assert "_cmpGpuSafeForHwmon(pGpu)" in text
    assert "NV00DE_RUSD_POLL_THERMAL" in text
    assert "gpuRusdEnableHwmonThermalPoll" in text
    assert "gpuRusdDisableHwmonThermalPoll" in text
    assert "CMP_HWMON_IDLE_OFF_MS" in text
    # Reads both HBM and MEMORY RUSD slots plus GPU core + thermal execute V2 fallback
    assert "RUSD_TEMPERATURE_TYPE_GPU" in text
    assert "RUSD_TEMPERATURE_TYPE_HBM" in text
    assert "RUSD_TEMPERATURE_TYPE_MEMORY" in text
    assert "NV2080_CTRL_CMD_THERMAL_SYSTEM_EXECUTE_V2_PHYSICAL" in text


def test_hwmon_host_harness(tmp_path):
    assert shutil.which("gcc"), "gcc is required to compile host unit tests"
    header = _extract_new_file_from_patch(
        PATCH_PATH.read_text(),
        "kernel-open/nvidia/nv-cmp-hwmon.h",
    )
    (tmp_path / "nv-cmp-hwmon.h").write_text(header)

    harness = r"""
#define CMP_HWMON_HOST_TEST 1
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "nv-cmp-hwmon.h"

int main(void)
{
    cmp_hwmon_s32 mc = 0;
    long val = 0;

    /* 1. NvTemp FXP24.8 -> millidegrees Celsius conversion & rounding */
    assert(cmp_hwmon_nvtemp_to_mc(45 << 8, &mc) == 0 && mc == 45000);
    assert(cmp_hwmon_nvtemp_to_mc((45 << 8) + 128, &mc) == 0 && mc == 45500); /* 45.5 C */
    assert(cmp_hwmon_nvtemp_to_mc((45 << 8) + 64, &mc) == 0 && mc == 45250);  /* 45.25 C */
    assert(cmp_hwmon_nvtemp_to_mc(0, &mc) == 0 && mc == 0);
    assert(cmp_hwmon_nvtemp_to_mc(-(10 << 8), &mc) == 0 && mc == -10000);
    assert(cmp_hwmon_nvtemp_to_mc(-(10 << 8) - 128, &mc) == 0 && mc == -10500);
    /* Out-of-bounds sentinels rejected */
    assert(cmp_hwmon_nvtemp_to_mc(200 << 8, &mc) == -ENODATA);
    assert(cmp_hwmon_nvtemp_to_mc(-(50 << 8), &mc) == -ENODATA);
    assert(cmp_hwmon_nvtemp_to_mc(45 << 8, NULL) == -EINVAL);

    /* 2. Labels match temp1=max, temp2=core, temp3=hbm */
    assert(strcmp(cmp_hwmon_channel_label(0), "max") == 0);
    assert(strcmp(cmp_hwmon_channel_label(1), "core") == 0);
    assert(strcmp(cmp_hwmon_channel_label(2), "hbm") == 0);
    assert(cmp_hwmon_channel_label(3) == NULL);
    assert(cmp_hwmon_channel_label(-1) == NULL);

    /* 3. Channel selection: HBM hotter than core (typical CMP 170HX case) */
    assert(cmp_hwmon_select_channel(0, 1, 38000, 1, 51000, &val) == 0 && val == 51000);
    assert(cmp_hwmon_select_channel(1, 1, 38000, 1, 51000, &val) == 0 && val == 38000);
    assert(cmp_hwmon_select_channel(2, 1, 38000, 1, 51000, &val) == 0 && val == 51000);

    /* 4. Channel selection: core hotter than HBM */
    assert(cmp_hwmon_select_channel(0, 1, 74500, 1, 69000, &val) == 0 && val == 74500);
    assert(cmp_hwmon_select_channel(1, 1, 74500, 1, 69000, &val) == 0 && val == 74500);
    assert(cmp_hwmon_select_channel(2, 1, 74500, 1, 69000, &val) == 0 && val == 69000);

    /* 5. Channel selection: non-HBM GPU (core only, no HBM sensor) */
    assert(cmp_hwmon_select_channel(0, 1, 42000, 0, 0, &val) == 0 && val == 42000);
    assert(cmp_hwmon_select_channel(1, 1, 42000, 0, 0, &val) == 0 && val == 42000);
    assert(cmp_hwmon_select_channel(2, 1, 42000, 0, 0, &val) == -ENODATA);

    /* 6. Channel selection: HBM only */
    assert(cmp_hwmon_select_channel(0, 0, 0, 1, 55000, &val) == 0 && val == 55000);
    assert(cmp_hwmon_select_channel(1, 0, 0, 1, 55000, &val) == -ENODATA);
    assert(cmp_hwmon_select_channel(2, 0, 0, 1, 55000, &val) == 0 && val == 55000);

    /* 7. Channel selection: GPU sleeping / uninitialized */
    assert(cmp_hwmon_select_channel(0, 0, 0, 0, 0, &val) == -ENODATA);
    assert(cmp_hwmon_select_channel(1, 0, 0, 0, 0, &val) == -ENODATA);
    assert(cmp_hwmon_select_channel(2, 0, 0, 0, 0, &val) == -ENODATA);
    assert(cmp_hwmon_select_channel(3, 1, 40000, 1, 45000, &val) == -EOPNOTSUPP);

    /* 8. Deterministic PCI BDF key ordering */
    {
        cmp_hwmon_u32 k0 = cmp_hwmon_make_bdf_key(0x0000, 0x01, 0x00);
        cmp_hwmon_u32 k1 = cmp_hwmon_make_bdf_key(0x0000, 0x41, 0x00);
        cmp_hwmon_u32 k2 = cmp_hwmon_make_bdf_key(0x0000, 0xc1, 0x00);
        cmp_hwmon_u32 k3 = cmp_hwmon_make_bdf_key(0x0001, 0x01, 0x00);
        assert(k0 < k1 && k1 < k2 && k2 < k3);
    }

    puts("ok");
    return 0;
}
"""
    src = tmp_path / "harness.c"
    exe = tmp_path / "harness"
    src.write_text(harness)
    r = subprocess.run(
        ["gcc", "-Wall", "-Wextra", "-Werror", "-I", str(tmp_path), str(src), "-o", str(exe)],
        capture_output=True,
        text=True,
    )
    assert r.returncode == 0, r.stdout + r.stderr
    r = subprocess.run([str(exe)], capture_output=True, text=True)
    assert r.returncode == 0 and r.stdout.strip() == "ok", r.stdout + r.stderr


def test_install_sh_hwmon_cli_flag():
    r = subprocess.run(
        ["bash", str(repo.ROOT / "install.sh"), "--help"],
        capture_output=True,
        text=True,
    )
    assert r.returncode == 0, r.stderr
    assert "--no-hwmon" in r.stdout
    assert "cmp_hwmon=1" in r.stdout

