import os
import pathlib
import re
import shutil
import subprocess
import tempfile

import pytest

import repo
import test_patches


def _apply_all_patches(version, dst):
    dst.mkdir(parents=True, exist_ok=True)
    subprocess.run(["tar", "-xzf", str(test_patches.tarball(version)), "-C", str(dst)], check=True)
    src = dst / ("open-gpu-kernel-modules-" + version)
    for name in test_patches.ORDER:
        r = subprocess.run(
            ["patch", "-p1", "-i", str(test_patches.PATCHES / name)],
            cwd=src,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )
        assert r.returncode == 0, "%s failed on %s:\n%s%s" % (name, version, r.stdout, r.stderr)
    return src


def test_experimental_80gb_patch_defaults_and_zero_otp():
    text = (repo.ROOT / "driver" / "patches" / "experimental-10gb-80gb-test.patch").read_text()
    assert "+int cmp_test_80gb = 0;" in text
    assert "+int cmp_test_80gb_decode = 0;" in text
    # Must never touch OTP fuse controller or RIR aperture.
    lower = text.lower()
    for forbidden in ("0x820000", "0x00820000", "0x820060", "0x00820060", "0x820088", "0x00820088"):
        assert forbidden not in lower, "experimental 80GB patch must never touch %s" % forbidden
    # Must be gated on 10GB device ID (0x2082) only.
    assert "SEC2_POSTBL_TIMING_CMP_170HX_10GB_PCI_DEVICE_ID" in text
    assert "0x02779000U" in text
    assert "0x0000000BU" in text
    assert "NV_ERR_NOT_SUPPORTED" in text


def test_experimental_80gb_geometry_and_bar1_harness(tmp_path):
    assert shutil.which("gcc"), "gcc is required to compile host unit tests"
    version = test_patches.VERSIONS[0]
    src = _apply_all_patches(version, tmp_path / "tree")

    gsp_text = (src / "src" / "nvidia" / "src" / "kernel" / "gpu" / "gsp" / "kernel_gsp.c").read_text()
    gs = gsp_text.index("static NvBool\n_kgspCmp170hxRegReadable(")
    ge = gsp_text.index("\nstatic NvBool\n_kgspSec2PostblTimingEnabled(", gs)
    geom_c = gsp_text[gs:ge]

    pci_text = (src / "kernel-open" / "nvidia" / "nv-pci.c").read_text()
    ps = pci_text.index("static u32 nv_cmp_bar1_target_gb(")
    pe = pci_text.index("\nstatic void nv_cmp_unlock_bar1_resize(", ps)
    bar1_c = pci_text[ps:pe]

    harness = (
        """
#include <assert.h>
#include <stdint.h>
#include <stdio.h>

typedef uint32_t NvU32;
typedef uint64_t NvU64;
typedef uint32_t u32;
typedef uint64_t resource_size_t;
typedef int NvBool;
#define NV_TRUE  1
#define NV_FALSE 0
#define LEVEL_ERROR 0
#define NV_PRINTF(lvl, fmt, ...) ((void)0)
#define __iomem

#define SEC2_POSTBL_TIMING_CMP_170HX_8GB_PCI_DEVICE_ID   0x20C2
#define SEC2_POSTBL_TIMING_CMP_170HX_10GB_PCI_DEVICE_ID 0x2082

typedef struct {
    struct { NvU32 PCIDeviceID; } idInfo;
} OBJGPU;

struct pci_bus { unsigned int number; };
struct pci_dev {
    struct pci_bus *bus;
    unsigned int devfn;
    u32 device;
};

static int g_want_vram = 0;
static int g_want_bar1 = 0;
static int g_want_test_80gb = 0;
static NvU32 g_reg_fbp = 0;
static NvU32 g_reg_fbpa = 0;
static NvU32 g_reg_fbio = 0;
static NvU32 g_reg_num_active = 0;

static unsigned int gpuGetDomain(OBJGPU *g) { (void)g; return 0; }
static unsigned int gpuGetBus(OBJGPU *g)    { (void)g; return 1; }
static unsigned int gpuGetDevice(OBJGPU *g) { (void)g; return 0; }

static int cmp170hx_want_unlock_vram(unsigned int d, unsigned int b, unsigned int dev, unsigned int fn)
{
    (void)d; (void)b; (void)dev; (void)fn;
    return g_want_vram;
}
static int cmp170hx_want_bar1_gb(void) { return g_want_bar1; }
static int cmp170hx_want_test_80gb(unsigned int d, unsigned int b, unsigned int dev, unsigned int fn)
{
    (void)d; (void)b; (void)dev; (void)fn;
    return g_want_test_80gb;
}

static NvU32 GPU_REG_RD32(OBJGPU *g, NvU32 addr)
{
    (void)g;
    if (addr == 0x00820d38U) return g_reg_fbp;
    if (addr == 0x00820c18U) return g_reg_fbpa;
    if (addr == 0x00820c14U) return g_reg_fbio;
    if (addr == 0x009a0164U) return g_reg_num_active;
    assert(0 && "unexpected register read");
    return 0;
}

static unsigned int pci_domain_nr(struct pci_bus *bus) { (void)bus; return 0; }
#define PCI_SLOT(devfn) ((devfn) >> 3)
#define PCI_FUNC(devfn) ((devfn) & 7U)
static uint64_t pci_resource_len(struct pci_dev *p, int bar) { (void)p; (void)bar; return 0x01000000ULL; }

static uint8_t g_fake_fuse[0x1000];
static void *ioremap(resource_size_t base, size_t len) { (void)base; (void)len; return g_fake_fuse; }
static void iounmap(void *p) { (void)p; }
static u32 readl(const void *addr)
{
    uintptr_t off = (const uint8_t *)addr - g_fake_fuse;
    if (off == 0xD38U) return g_reg_fbp;
    if (off == 0xC18U) return g_reg_fbpa;
    if (off == 0xC14U) return g_reg_fbio;
    assert(0 && "unexpected fuse offset");
    return 0;
}

"""
        + geom_c
        + "\n"
        + bar1_c
        + """

static void make_masks(int active_fbps, int half_fbps, NvU32 *fbp, NvU32 *fbpa, NvU32 *fbio)
{
    *fbp = 0xfffU;
    *fbpa = 0xffffffU;
    *fbio = 0xffffffU;
    for (int f = 0; f < active_fbps; f++) {
        *fbp &= ~(1U << f);
        if (f < active_fbps - half_fbps) {
            *fbpa &= ~(0x3U << (2 * f));
            *fbio &= ~(0x3U << (2 * f));
        } else {
            *fbpa &= ~(0x1U << (2 * f));
            *fbio &= ~(0x1U << (2 * f));
        }
    }
}

static void check(NvU32 dev_id, int test80, int want_vram, int active, int half,
                  NvU32 exp_cfg1, NvU32 exp_lmr, NvU64 exp_gib, u32 exp_bar1)
{
    OBJGPU gpu = { .idInfo = { .PCIDeviceID = dev_id << 16 } };
    struct pci_bus bus = { .number = 1 };
    struct pci_dev pdev = { .bus = &bus, .devfn = 0, .device = dev_id };
    NvU32 cfg1 = 0, lmr = 0, full = 0;
    NvU64 fb_bytes = 0;

    g_want_test_80gb = test80;
    g_want_vram = want_vram;
    g_want_bar1 = 0;
    make_masks(active, half, &g_reg_fbp, &g_reg_fbpa, &g_reg_fbio);
    g_reg_num_active = (NvU32)active;

    _kgspCmp170hxComputeGeometry(&gpu, &cfg1, &lmr, &fb_bytes, &full);
    u32 bar1 = nv_cmp_bar1_target_gb(&pdev, 0x10000000ULL);

    assert(cfg1 == exp_cfg1);
    assert(lmr == exp_lmr);
    assert(fb_bytes == (exp_gib << 30));
    assert(bar1 == exp_bar1);
}

int main(void)
{
    /* 10GB card: default off -> 40 GiB */
    check(0x2082, 0, 0, 10, 0, 0x02669000U, 0x0000028AU, 40, 64);
    /* 10GB card: mode 1 (stage-only PRAMIN) -> coherent 80 GiB, BAR1 stays 64G */
    check(0x2082, 1, 0, 10, 0, 0x02779000U, 0x0000028BU, 80, 64);
    /* 10GB card: mode 2 (coherent 80 GiB full boot) -> coherent 80 GiB, BAR1=128G */
    check(0x2082, 2, 0, 10, 0, 0x02779000U, 0x0000028BU, 80, 128);
    /* 10GB card with half-FBP (9 full + 1 half) -> safe 72 GiB floor in 80GB test mode */
    check(0x2082, 1, 0, 10, 1, 0x02779000U, 0x0000024BU, 72, 64);
    /* 8GB card: completely unaffected by cmp_test_80gb=1 or 2 */
    check(0x20C2, 1, 0, 8, 0, 0x02779000U, 0x0000020BU, 64, 64);
    check(0x20C2, 2, 0, 8, 0, 0x02779000U, 0x0000020BU, 64, 64);
    puts("EXPERIMENTAL 80GB GEOMETRY TESTS PASSED");
    return 0;
}
"""
    )

    cfile = tmp_path / "test_exp80.c"
    exe = tmp_path / "test_exp80"
    cfile.write_text(harness)
    c = subprocess.run(["gcc", "-Wall", "-Wextra", "-Werror", "-O2", str(cfile), "-o", str(exe)],
                       capture_output=True, text=True)
    assert c.returncode == 0, c.stdout + c.stderr
    r = subprocess.run([str(exe)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "EXPERIMENTAL 80GB GEOMETRY TESTS PASSED" in r.stdout


def test_pramin_tool_compiles_and_passes_mock_tests(tmp_path):
    assert shutil.which("gcc"), "gcc is required"
    src_c = repo.ROOT / "tools" / "pramin-test.c"
    text = src_c.read_text().lower()
    code_only = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    code_only = re.sub(r"//.*", "", code_only)
    # Must never touch OTP fuse controller registers in code.
    for forbidden in ("0x820000", "0x00820000", "0x820060", "0x00820060", "0x820088", "0x00820088"):
        assert forbidden not in code_only, "pramin-test.c must never touch %s" % forbidden

    exe = tmp_path / "pramin-test"
    c = subprocess.run(
        ["gcc", "-O2", "-Wall", "-Wextra", "-Werror", str(src_c), "-o", str(exe)],
        capture_output=True,
        text=True,
    )
    assert c.returncode == 0, c.stdout + c.stderr

    # Create a 4 MiB mock VRAM backing file
    mock = tmp_path / "mock_vram.bin"
    mock.write_bytes(b"\x00" * (4 * 1024 * 1024))

    r_audit = subprocess.run([str(exe), "audit", "--mock-file", str(mock)],
                             capture_output=True, text=True)
    assert r_audit.returncode == 0, r_audit.stdout + r_audit.stderr

    r_sparse = subprocess.run([str(exe), "sparse", "--mock-file", str(mock), "--size-gib", "1"],
                              capture_output=True, text=True)
    assert r_sparse.returncode == 0, r_sparse.stdout + r_sparse.stderr
    assert "PASS (NO ALIAS)" in r_sparse.stdout

    r_probe = subprocess.run(
        [str(exe), "probe", "--mock-file", str(mock)],
        capture_output=True,
        text=True,
    )
    assert r_probe.returncode == 0, r_probe.stdout + r_probe.stderr
    assert "MOCK PRAMIN probe" in r_probe.stdout and "OK" in r_probe.stdout

    r_dense = subprocess.run(
        [str(exe), "dense", "--mock-file", str(mock), "--start-mib", "0", "--end-mib", "4",
         "--stride", "64", "--multi-seed"],
        capture_output=True,
        text=True,
    )
    assert r_dense.returncode == 0, r_dense.stdout + r_dense.stderr
    assert "PASS [1/3 seed1]: OK" in r_dense.stdout
    assert "PASS [2/3 seed2]: OK" in r_dense.stdout
    assert "PASS [3/3 ~seed2 (complement)]: OK" in r_dense.stdout
