# Experimental Driverless 80 GiB PRAMIN Test (10 GB CMP 170HX / `10de:2082`)

> **Experimental & Purely Volatile (Zero OTP):** Nothing in this workflow writes `FUSECTRL CMD_WRITE`, `DEBUGCTRL`, or any permanent fuse/RIR/FF row. All changes are volatile register writes cleared by FLR or a cold power cycle.
>
> Shipping default remains **40 GiB** (`cmp_test_80gb=0`). This tooling is strictly opt-in for isolating physical DRAM capacity, address decoding, and DRAM retention on Samsung-equipped 10 GB (`10de:2082`) cards **without GSP-RM or CUDA running**.

---

## What It Adds

1. **`driver/patches/experimental-10gb-80gb-test.patch`** (opt-in, default off):
   - `cmp_test_80gb=0` (default): zero change to normal `cmpunlocker_fused` behavior.
   - `cmp_test_80gb=1` (**Driverless PRAMIN staging mode**, `0x2082` only):
     - Uses the proven SEC2 Booter ROP path to open the FB-geometry PLMs (`0x00100b10`, `0x009a0148`, `0x009a014c`, `0x009a0008`, `0x009a000c`, `0x001fa7c4`, `0x001fa7cc`) plus `FBPA_CONFIG_PLM` (`0x009a0168`).
     - Writes coherent 80 GiB geometry: `FBPA_CFG1 = 0x02779000` (HS broadcast + all 20 live per-FBPA instances) and `LMR = 0x0000028B` (40 × 2¹¹ MiB = 81920 MiB).
     - Optionally writes L2/LTC decode `0x0017e2a0 = 0x10000300` (4 GiB/ch) when `cmp_test_80gb_decode=1`.
     - Tears down WPR1/WPR2/LOCK ranges so all 80 GiB of VRAM is unobstructed via BAR0 PRAMIN.
     - Audits all 24 per-FBPA `CSTATUS_RAMAMOUNT` (`0x0090020c + n*0x4000`) registers to `dmesg`.
     - **Intentionally aborts before ECC and before GSP-RM boots** (`NV_ERR_NOT_SUPPORTED`), leaving GSP-RM never started, PLMs still PL0-open, and all 80 GiB of VRAM untouched.
   - `cmp_test_80gb=2` (**Optional coherent 80 GiB full-boot mode**, `0x2082` only):
     - Applies the same coherent triple (`CFG1=0x02779000`, `LMR=0x0000028B`, `fb_length=80 GiB`, `BAR1=128 GiB`) and continues into normal GSP-RM boot for optional follow-up CUDA testing.

2. **`tools/pramin-test.c` & `tools/pramin-test.sh`**:
   - Standalone compiled C BAR0 `NV_PRAMIN` (`0x00700000` via `NV_PBUS_BAR0_WINDOW` `0x00001700`) tester.
   - Refuses to write while any driver is bound to the target BDF.
   - Restores `NV_PBUS_BAR0_WINDOW` cleanly on exit / `SIGINT`.
   - Implements:
     - `audit`: Read-only register, per-FBPA `CFG1`/`CSTATUS`, `LMR`, `LTC_DECODE`, `CONFIG4`, WPR2, PLM, and GPU die temperature (`0x00020460`) snapshot.
     - `sparse`: 80-region walk (default 1 MiB/GiB = 80 MiB > 40 MiB GA100 L2 cache) to catch large-scale and channel-interleaved aliasing.
     - `dense`: Deterministic 64-bit `SplitMix64(phys_addr, seed)` **write-all-first, then read-all-back** verification, with `--multi-seed` (3 passes: `seed1`, `seed2`, `~seed2` bitwise complement), configurable `--stride` (`4096` B default, `8` B for 100% byte-dense), and `--delay <sec>` for DRAM retention testing with before/after die temperature.
     - `refresh`: Live volatile toggle of `FBPA_CONFIG4` (`stock` = `0xc4030033` vs `double` = `0xc403001a` halved tREFI) while `FBPA_CONFIG_PLM` (`0x009a0168`) is open.

---

## Step-by-Step Procedure

### 0. Build & install this branch (one time)
```bash
sudo ./install.sh --profile=10gb
```
*(Normal boots stay at 40 GiB because `cmp_test_80gb=0` by default.)*

### 1. Stage volatile 80 GiB geometry with NO GSP-RM boot
```bash
# Isolation run (stock clocks, stock refresh, native 0x17e2a0):
sudo ./tools/pramin-test.sh stage

# Or, if you want to also test with LTC decode forced to 0x10000300:
# sudo ./tools/pramin-test.sh stage --decode
```
Confirm in the printed audit output:
- `Driver binding        : unbound`
- `FBPA_CFG1   (0x9a0204): 0x02779000  tier=0x77 (4096 MiB/FBPA = 80 GiB)`
- `MMU_LMR     (0x100ce0): 0x0000028b  (MAG=40 SCALE=11 -> 81920 MiB = 80.00 GiB)`
- `WPR2 lo/hi            : ... (DOWN - PRAMIN unobstructed)`
- `Summary: 20/24 live FBPAs, 20 at 4096 MiB (0x1000), CSTATUS sum = 81920 MiB (80.00 GiB)`

### 2. Run the driverless PRAMIN test suite
```bash
sudo ./tools/pramin-test.sh suite --delay 60
```
This runs:
1. Full register & temperature audit
2. Sparse 80 GiB walk (1 MiB per GiB = 80 MiB > 40 MiB L2)
3. Dense 3-pass (`seed1`, `seed2`, `~seed2`) across all 80 GiB at 4 KiB stride (160 MiB/pass)
4. 100% byte-dense (`--stride 8`) 3-pass windows at 0 GiB, straddling exact 40 GiB (`40944..40976 MiB`), and top (`81888..81920 MiB`)
5. 60-second delayed readback DRAM retention check across all 80 GiB

> **PRAMIN bandwidth note:** BAR0 `NV_PRAMIN` is uncacheable MMIO (~8–16 MB/s reads). The default suite takes ~2–3 minutes. For a full 100% byte-dense (`--stride 8`) sweep of all 80 GiB (~2 hours per pass), run:
> ```bash
> sudo ./tools/pramin-test.sh dense --size-gib 80 --stride 8 --multi-seed
> ```

### 3. Optional: Retention / Refresh A/B (still driverless, no reboot)
If delayed readback shows scattered bit-flips (not aliasing), test whether doubling refresh clears them:
```bash
sudo ./tools/pramin-test.sh refresh double          # sets FBPA_CONFIG4 = 0xc403001a on all 20 FBPAs
sudo ./tools/pramin-test.sh dense --size-gib 80 --stride 65536 --delay 120
sudo ./tools/pramin-test.sh refresh stock           # restores 0xc4030033
```

### 4. Revert cleanly to stock (FLR)
```bash
sudo ./tools/pramin-test.sh reset
```
Confirm `FBPA_CFG1 = 0x02449000` and `MMU_LMR = 0x00000288` (stock), then reload normal `nvidia`:
```bash
sudo modprobe nvidia nvidia-modeset nvidia-uvm nvidia-drm
```

### 5. Optional: Follow-up Coherent 80 GiB Driver / CUDA Test
Only if driverless PRAMIN passes cleanly and you want to test the coherent `LMR=0x0000028B` driver boot (the experiment described in `Consensus-Protocol/cmp170hx` `docs/frontier/80gb.md`):
```bash
sudo ./tools/pramin-test.sh reset
sudo modprobe nvidia cmp_test_80gb=2 cmp_test_80gb_decode=1 cmp_bdf=0000:01:00.0
sudo modprobe nvidia-modeset nvidia-uvm nvidia-drm
nvidia-smi
sudo dmesg | grep -E '80GB-TEST|POST-WRITE|POST-BooterLoad'
```
If the GPU hangs or hits Xid 154 during CUDA testing, a cold power cycle returns the card completely to stock.

---

## Interpreting the Results

| Observation | Likely Explanation |
|---|---|
| `sparse` or `dense` shows `ALIAS HIT: matches ±40 GiB` | Address decode / L2 decode fold (re-test with `stage --decode`) |
| Immediate `sparse` + 3-pass `dense` + 40 GiB boundary pass with **0 errors** | Full 80 GiB of distinct physical HBM cells is present and addressable |
| Immediate passes, `--delay 60/300` fails with scattered 1-bit / multi-bit flips | DRAM retention issue (re-test with `refresh double` and/or at higher die temp) |
| Errors disappear with `refresh double` (`0xc403001a`) | Strong confirmation of retention / tREFI insufficiency |
| Driverless PRAMIN passes completely, but `cmp_test_80gb=2` CUDA fails / Xid 154 | GPU-side MMU/L2/PMA mapping, GSP firmware, or driver teardown issue |
