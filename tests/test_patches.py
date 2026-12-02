import os
import pathlib
import shutil
import subprocess
import tempfile
import urllib.request

import pytest

import repo

URL = "https://github.com/NVIDIA/open-gpu-kernel-modules/archive/refs/tags/%s.tar.gz"
CACHE = pathlib.Path(os.environ.get("CMPUNLOCKER_BUILD_DIR", repo.ROOT / "driver" / ".build"))
PATCHES = repo.ROOT / "driver" / "patches"
ORDER = repo.patch_order()
VERSIONS = repo.versions()
assert VERSIONS, "driver/VERSION lists no versions"


def tarball(version):
    path = CACHE / ("open-gpu-kernel-modules-%s.tar.gz" % version)
    if not path.is_file():
        CACHE.mkdir(parents=True, exist_ok=True)
        partial = path.with_name(path.name + ".partial")
        with urllib.request.urlopen(URL % version, timeout=60) as resp, open(partial, "wb") as out:
            shutil.copyfileobj(resp, out)
        partial.replace(path)
    return path


def test_patch_order_covers_patch_dir():
    assert sorted(ORDER) == sorted(p.name for p in PATCHES.glob("*.patch"))


@pytest.mark.parametrize("version", VERSIONS)
def test_patches_apply(version):
    assert shutil.which("patch"), "GNU patch is not installed"
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["tar", "-xzf", str(tarball(version)), "-C", tmp], check=True)
        src = pathlib.Path(tmp, "open-gpu-kernel-modules-" + version)
        assert src.is_dir(), os.listdir(tmp)
        for name in ORDER:
            r = subprocess.run(["patch", "-p1", "-i", str(PATCHES / name)], cwd=src,
                               stdin=subprocess.DEVNULL, capture_output=True, text=True)
            assert r.returncode == 0, "%s on %s:\n%s%s" % (name, version, r.stdout, r.stderr)
        nv_pci = (src / "kernel-open" / "nvidia" / "nv-pci.c").read_text()
        assert "int cmp_p2p = 1;" in nv_pci
        assert "module_param(cmp_p2p, int, 0444);" in nv_pci
        assert "int cmp170hx_want_p2p(void)\n{" in nv_pci
        gsp_c = (src / "src" / "nvidia" / "src" / "kernel" / "gpu" / "gsp" / "kernel_gsp.c").read_text()
        assert "p2pTable[]" in gsp_c
        assert "extern int cmp170hx_want_p2p(void);" in gsp_c
        assert "int cmp_hwmon = 1;" in nv_pci
        assert "module_param(cmp_hwmon, int, 0444);" in nv_pci
        assert '#include "nv-cmp-hwmon.h"' in nv_pci
        nv_c = (src / "kernel-open" / "nvidia" / "nv.c").read_text()
        assert "cmp_hwmon_register_pending();" in nv_c
        dyn_c = (src / "src" / "nvidia" / "arch" / "nvalloc" / "unix" / "src" / "dynamic-power.c").read_text()
        assert "rm_get_gpu_temp_info(" in dyn_c
        assert "rm_disable_gpu_hwmon_poll(" in dyn_c
        assert (src / "kernel-open" / "nvidia" / "nv-cmp-hwmon.h").is_file()
