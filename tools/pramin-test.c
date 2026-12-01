/*
 * pramin-test.c — Driverless GA100 / CMP 170HX BAR0 PRAMIN memory & geometry tester
 *
 * Purely volatile BAR0 diagnostic tool for testing physical VRAM addressability,
 * aliasing/folding, multi-seed dense data integrity, and delayed DRAM retention
 * without any NVIDIA kernel driver bound.
 *
 * Zero OTP / zero fuse writes: never touches FUSECTRL (0x820000), DEBUGCTRL
 * (0x820060), or any fuse programming register. All changes are volatile and
 * cleared by FLR or a cold power cycle.
 *
 * Build:
 *   gcc -O2 -Wall -Wextra -Werror tools/pramin-test.c -o /tmp/cmp-pramin-test
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* BAR0 registers (GA100 / CMP 170HX) */
#define BAR0_MAP_SIZE            (16UL << 20)
#define REG_PMC_BOOT_0           0x00000000U
#define REG_BAR0_WINDOW          0x00001700U
#define REG_THERM_TSENSOR        0x00020460U
#define REG_MMU_LMR              0x00100ce0U
#define REG_FBHUB_NUM_LTCS       0x00100800U
#define REG_MMU_NUM_LTCS         0x00100ec0U
#define REG_FBHUB_GEO_PLM        0x00100b10U
#define REG_LTC_DECODE           0x0017e2a0U
#define REG_LTC_DECODE_1         0x0017e2a4U
#define REG_WPR_PLM              0x001fa7c4U
#define REG_WPR_CFG_PLM          0x001fa7ccU
#define REG_WPR1_LO              0x001fa81cU
#define REG_WPR1_HI              0x001fa820U
#define REG_WPR2_LO              0x001fa824U
#define REG_WPR2_HI              0x001fa828U
#define REG_PRAMIN_BASE          0x00700000U
#define PRAMIN_WINDOW_SIZE       (1ULL << 20)
#define REG_FEAT_OVR_PLM         0x00823804U
#define REG_SEC2_RESET_PLM       0x008403c4U

#define REG_FBPA_UNICAST_BASE    0x00900000U
#define FBPA_UNICAST_STRIDE      0x00004000U
#define FBPA_COUNT               24U
#define FBPA_OFF_CFG1            0x00000204U
#define FBPA_OFF_CSTATUS         0x0000020cU
#define FBPA_OFF_CONFIG4         0x000002a0U

#define REG_FBPA_GEO_PLM_2       0x009a0008U
#define REG_FBPA_GEO_PLM_3       0x009a000cU
#define REG_FBPA_PLM             0x009a0148U
#define REG_FBPA_GEO_PLM_1       0x009a014cU
#define REG_FBPA_NUM_ACTIVE      0x009a0164U
#define REG_FBPA_CONFIG_PLM      0x009a0168U
#define REG_FBPA_CFG0_BCAST      0x009a0200U
#define REG_FBPA_CFG1_BCAST      0x009a0204U
#define REG_FBPA_CSTATUS_BCAST   0x009a020cU
#define REG_FBPA_CONFIG4_BCAST   0x009a02a0U
#define REG_FBPA_ECC_CTRL        0x009a0470U
#define REG_FBPA_TRAINING_STATUS 0x009a0974U

#define CONFIG4_STOCK_TREFI      0xc4030033U
#define CONFIG4_DOUBLE_TREFI     0xc403001aU

#define MAX_GIB_BUCKETS          128
#define MAX_PRINT_MISMATCHES     32

typedef struct {
    int fd;
    uint8_t *bar0;
    size_t map_len;
    bool is_mock;
    bool writable;
    uint32_t saved_bar0_win;
    bool has_saved_win;
    uint64_t cur_win_base;
} dev_ctx_t;

static volatile sig_atomic_t g_stop_requested = 0;
static dev_ctx_t *g_active_ctx = NULL;

static void handle_signal(int sig)
{
    (void)sig;
    g_stop_requested = 1;
}

static inline bool reg_readable(uint32_t v)
{
    return (v != 0xffffffffU) && ((v & 0xffff0000U) != 0xbadf0000U);
}

static inline uint32_t bar0_rd32(const dev_ctx_t *ctx, uint32_t off)
{
    if (ctx->is_mock)
        return 0;
    return *(const volatile uint32_t *)(ctx->bar0 + off);
}

static inline void bar0_wr32(dev_ctx_t *ctx, uint32_t off, uint32_t val)
{
    if (ctx->is_mock)
        return;
    *(volatile uint32_t *)(ctx->bar0 + off) = val;
}

static inline uint64_t splitmix64(uint64_t x)
{
    x += 0x9e3779b97f4a7c15ULL;
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

static inline uint64_t pattern64(uint64_t phys_addr, uint64_t seed, bool invert)
{
    uint64_t v = splitmix64(phys_addr ^ splitmix64(seed));
    return invert ? ~v : v;
}

static double now_sec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void pramin_set_window(dev_ctx_t *ctx, uint64_t phys_addr)
{
    uint64_t win_base = phys_addr & ~(PRAMIN_WINDOW_SIZE - 1ULL);
    if (ctx->is_mock) {
        ctx->cur_win_base = win_base;
        return;
    }
    if (win_base != ctx->cur_win_base) {
        /* TARGET[25:24]=0 (VID_MEM), BASE[23:0]=(phys_addr >> 16) */
        uint32_t win_reg = (uint32_t)((win_base >> 16) & 0x00ffffffU);
        bar0_wr32(ctx, REG_BAR0_WINDOW, win_reg);
        (void)bar0_rd32(ctx, REG_BAR0_WINDOW); /* posted-write fence */
        ctx->cur_win_base = win_base;
    }
}

static inline void pramin_wr64(dev_ctx_t *ctx, uint64_t phys_addr, uint64_t val)
{
    if (ctx->is_mock) {
        if (phys_addr + 8ULL <= (uint64_t)ctx->map_len)
            memcpy(ctx->bar0 + phys_addr, &val, sizeof(val));
        return;
    }
    pramin_set_window(ctx, phys_addr);
    uint32_t off = REG_PRAMIN_BASE + (uint32_t)(phys_addr & (PRAMIN_WINDOW_SIZE - 1ULL));
    *(volatile uint32_t *)(ctx->bar0 + off)     = (uint32_t)(val & 0xffffffffU);
    *(volatile uint32_t *)(ctx->bar0 + off + 4) = (uint32_t)(val >> 32);
}

static inline uint64_t pramin_rd64(dev_ctx_t *ctx, uint64_t phys_addr)
{
    if (ctx->is_mock) {
        uint64_t val = 0;
        if (phys_addr + 8ULL <= (uint64_t)ctx->map_len)
            memcpy(&val, ctx->bar0 + phys_addr, sizeof(val));
        return val;
    }
    pramin_set_window(ctx, phys_addr);
    uint32_t off = REG_PRAMIN_BASE + (uint32_t)(phys_addr & (PRAMIN_WINDOW_SIZE - 1ULL));
    uint32_t lo = *(const volatile uint32_t *)(ctx->bar0 + off);
    uint32_t hi = *(const volatile uint32_t *)(ctx->bar0 + off + 4);
    return ((uint64_t)hi << 32) | (uint64_t)lo;
}

static bool read_temp_c(const dev_ctx_t *ctx, double *out_c)
{
    if (ctx->is_mock)
        return false;
    uint32_t ts = bar0_rd32(ctx, REG_THERM_TSENSOR);
    if (!reg_readable(ts) || (ts & 0x20000000U) == 0U)
        return false;
    *out_c = (double)(ts & 0x0001fff8U) / 256.0;
    return true;
}

static bool check_driver_bound(const char *bdf, char *drv_out, size_t drv_len)
{
    char path[256], link[256];
    snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/driver", bdf);
    ssize_t n = readlink(path, link, sizeof(link) - 1);
    if (n <= 0) {
        if (drv_out && drv_len > 0)
            snprintf(drv_out, drv_len, "unbound");
        return false;
    }
    link[n] = '\0';
    const char *base = strrchr(link, '/');
    if (drv_out && drv_len > 0)
        snprintf(drv_out, drv_len, "%.*s", (int)(drv_len - 1), base ? base + 1 : link);
    return true;
}

static void ensure_pci_mem_enabled(const char *bdf)
{
    char path[256];
    snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/config", bdf);
    int fd = open(path, O_RDWR);
    if (fd < 0)
        return;
    uint16_t cmd = 0;
    if (pread(fd, &cmd, sizeof(cmd), 0x04) == (ssize_t)sizeof(cmd)) {
        if ((cmd & 0x0006U) != 0x0006U) {
            uint16_t next = (uint16_t)(cmd | 0x0006U);
            if (pwrite(fd, &next, sizeof(next), 0x04) != (ssize_t)sizeof(next))
                fprintf(stderr, "WARNING: failed to enable PCI memory space on %s\n", bdf);
        }
    }
    close(fd);
}

static int open_device(dev_ctx_t *ctx, const char *bdf, const char *mock_file,
                       bool writable, bool force)
{
    memset(ctx, 0, sizeof(*ctx));
    ctx->fd = -1;
    ctx->cur_win_base = UINT64_MAX;
    ctx->writable = writable;

    if (mock_file != NULL) {
        ctx->is_mock = true;
        ctx->fd = open(mock_file, writable ? O_RDWR : O_RDONLY);
        if (ctx->fd < 0) {
            fprintf(stderr, "ERROR: open(%s): %s\n", mock_file, strerror(errno));
            return -1;
        }
        struct stat st;
        if (fstat(ctx->fd, &st) < 0 || st.st_size < 8) {
            fprintf(stderr, "ERROR: invalid mock file size\n");
            close(ctx->fd);
            ctx->fd = -1;
            return -1;
        }
        ctx->map_len = (size_t)st.st_size;
        ctx->bar0 = mmap(NULL, ctx->map_len,
                         writable ? (PROT_READ | PROT_WRITE) : PROT_READ,
                         MAP_SHARED, ctx->fd, 0);
        if (ctx->bar0 == MAP_FAILED) {
            fprintf(stderr, "ERROR: mmap(%s): %s\n", mock_file, strerror(errno));
            close(ctx->fd);
            ctx->fd = -1;
            return -1;
        }
        return 0;
    }

    char drv[64];
    bool bound = check_driver_bound(bdf, drv, sizeof(drv));
    if (writable && bound && !force) {
        fprintf(stderr,
                "ABORT: %s is bound to '%s'. Unbind or unload the driver (NO FLR) first:\n"
                "  echo %s | sudo tee /sys/bus/pci/devices/%s/driver/unbind\n"
                "  (or pass --force only if you know what you are doing)\n",
                bdf, drv, bdf, bdf);
        return -1;
    }
    if (!bound)
        ensure_pci_mem_enabled(bdf);

    char res0[256];
    snprintf(res0, sizeof(res0), "/sys/bus/pci/devices/%s/resource0", bdf);
    int flags = writable ? (O_RDWR | O_SYNC) : (O_RDONLY | O_SYNC);
    ctx->fd = open(res0, flags);
    if (ctx->fd < 0) {
        fprintf(stderr, "ERROR: open(%s): %s (run as root, ensure iomem=relaxed if needed)\n",
                res0, strerror(errno));
        return -1;
    }
    struct stat st;
    if (fstat(ctx->fd, &st) < 0 || (size_t)st.st_size < BAR0_MAP_SIZE) {
        fprintf(stderr, "ERROR: BAR0 size too small (%lld bytes)\n", (long long)st.st_size);
        close(ctx->fd);
        ctx->fd = -1;
        return -1;
    }
    ctx->map_len = BAR0_MAP_SIZE;
    ctx->bar0 = mmap(NULL, ctx->map_len,
                     writable ? (PROT_READ | PROT_WRITE) : PROT_READ,
                     MAP_SHARED, ctx->fd, 0);
    if (ctx->bar0 == MAP_FAILED) {
        fprintf(stderr, "ERROR: mmap(%s): %s\n", res0, strerror(errno));
        close(ctx->fd);
        ctx->fd = -1;
        return -1;
    }

    uint32_t boot0 = bar0_rd32(ctx, REG_PMC_BOOT_0);
    if (boot0 == 0U || !reg_readable(boot0)) {
        fprintf(stderr, "ERROR: invalid PMC_BOOT_0=0x%08x (device lost or BAR0 disabled)\n", boot0);
        munmap(ctx->bar0, ctx->map_len);
        close(ctx->fd);
        ctx->fd = -1;
        return -1;
    }

    if (writable) {
        ctx->saved_bar0_win = bar0_rd32(ctx, REG_BAR0_WINDOW);
        ctx->has_saved_win = true;
    }
    g_active_ctx = ctx;
    return 0;
}

static void close_device(dev_ctx_t *ctx)
{
    if (ctx->bar0 && ctx->bar0 != MAP_FAILED) {
        if (!ctx->is_mock && ctx->writable && ctx->has_saved_win) {
            bar0_wr32(ctx, REG_BAR0_WINDOW, ctx->saved_bar0_win);
            (void)bar0_rd32(ctx, REG_BAR0_WINDOW);
        }
        munmap(ctx->bar0, ctx->map_len);
    }
    if (ctx->fd >= 0)
        close(ctx->fd);
    ctx->bar0 = NULL;
    ctx->fd = -1;
    g_active_ctx = NULL;
}

static uint64_t detect_cstatus_mib(const dev_ctx_t *ctx, uint32_t *live_out,
                                   uint32_t *cstatus_4g_out)
{
    if (ctx->is_mock) {
        if (live_out) *live_out = 20;
        if (cstatus_4g_out) *cstatus_4g_out = 20;
        return (uint64_t)ctx->map_len >> 20;
    }
    uint64_t total_mib = 0;
    uint32_t live = 0, cnt4g = 0;
    for (uint32_t n = 0; n < FBPA_COUNT; n++) {
        uint32_t cst = bar0_rd32(ctx, REG_FBPA_UNICAST_BASE + n * FBPA_UNICAST_STRIDE + FBPA_OFF_CSTATUS);
        if (reg_readable(cst)) {
            uint32_t mib = cst & 0x0000ffffU;
            live++;
            total_mib += mib;
            if (mib == 0x1000U)
                cnt4g++;
        }
    }
    if (live_out) *live_out = live;
    if (cstatus_4g_out) *cstatus_4g_out = cnt4g;
    return total_mib;
}

static const char *cfg1_tier_name(uint32_t cfg1)
{
    uint32_t tier = (cfg1 >> 16) & 0xffU;
    if (tier == 0x44U) return "0x44 (512 MiB/FBPA = stock)";
    if (tier == 0x66U) return "0x66 (2048 MiB/FBPA = 40 GiB)";
    if (tier == 0x77U) return "0x77 (4096 MiB/FBPA = 80 GiB)";
    return "unknown";
}

static int cmd_audit(const dev_ctx_t *ctx, const char *bdf)
{
    if (ctx->is_mock) {
        printf("MOCK FILE audit: size=%zu bytes (%.2f MiB)\n",
               ctx->map_len, (double)ctx->map_len / (1024.0 * 1024.0));
        return 0;
    }

    char drv[64];
    check_driver_bound(bdf, drv, sizeof(drv));
    uint32_t boot0 = bar0_rd32(ctx, REG_PMC_BOOT_0);
    uint32_t cfg0  = bar0_rd32(ctx, REG_FBPA_CFG0_BCAST);
    uint32_t cfg1  = bar0_rd32(ctx, REG_FBPA_CFG1_BCAST);
    uint32_t cst_b = bar0_rd32(ctx, REG_FBPA_CSTATUS_BCAST);
    uint32_t lmr   = bar0_rd32(ctx, REG_MMU_LMR);
    uint32_t ltc0  = bar0_rd32(ctx, REG_LTC_DECODE);
    uint32_t ltc1  = bar0_rd32(ctx, REG_LTC_DECODE_1);
    uint32_t cfg4  = bar0_rd32(ctx, REG_FBPA_CONFIG4_BCAST);
    uint32_t train = bar0_rd32(ctx, REG_FBPA_TRAINING_STATUS);
    uint32_t ecc   = bar0_rd32(ctx, REG_FBPA_ECC_CTRL);
    uint32_t wpr2_lo = bar0_rd32(ctx, REG_WPR2_LO);
    uint32_t wpr2_hi = bar0_rd32(ctx, REG_WPR2_HI);
    double temp_c = 0.0;
    bool has_temp = read_temp_c(ctx, &temp_c);

    uint32_t lmr_mag   = (lmr >> 4) & 0x3fU;
    uint32_t lmr_scale = lmr & 0x0fU;
    uint64_t lmr_mib   = (lmr_scale < 24U) ? ((uint64_t)lmr_mag << lmr_scale) : 0ULL;

    printf("=== GA100 / CMP 170HX Driverless Register Audit (%s) ===\n", bdf);
    printf("  Driver binding        : %s\n", drv);
    printf("  PMC_BOOT_0  (0x000000): 0x%08x %s\n",
           boot0, (boot0 == 0x170000a1U) ? "(GA100 OK)" : "(unexpected chip ID)");
    if (has_temp)
        printf("  GPU die temp(0x020460): %.2f C\n", temp_c);
    else
        printf("  GPU die temp(0x020460): unavailable (raw=0x%08x)\n",
               bar0_rd32(ctx, REG_THERM_TSENSOR));

    printf("\nMemory Geometry:\n");
    printf("  FBPA_CFG0   (0x9a0200): 0x%08x\n", cfg0);
    printf("  FBPA_CFG1   (0x9a0204): 0x%08x  tier=%s\n", cfg1, cfg1_tier_name(cfg1));
    printf("  FBPA_CSTATUS(0x9a020c): 0x%08x  (%u MiB/FBPA broadcast)\n", cst_b, cst_b & 0xffffU);
    printf("  MMU_LMR     (0x100ce0): 0x%08x  (MAG=%u SCALE=%u -> %" PRIu64 " MiB = %.2f GiB)\n",
           lmr, lmr_mag, lmr_scale, lmr_mib, (double)lmr_mib / 1024.0);
    printf("  LTC_DECODE  (0x17e2a0): 0x%08x %s  (0x17e2a4=0x%08x)\n",
           ltc0,
           (ltc0 == 0x10000300U) ? "(4 GiB/ch)" :
           (ltc0 == 0x70000300U) ? "(2 GiB/ch)" : "(other)",
           ltc1);
    printf("  NUM_LTCS    (fbh/mmu) : 0x%08x / 0x%08x  FBPA_NUM_ACTIVE=0x%08x\n",
           bar0_rd32(ctx, REG_FBHUB_NUM_LTCS),
           bar0_rd32(ctx, REG_MMU_NUM_LTCS),
           bar0_rd32(ctx, REG_FBPA_NUM_ACTIVE));
    printf("  FBPA_CONFIG4(0x9a02a0): 0x%08x  (tREFI=0x%x%s)\n",
           cfg4, cfg4 & 0x7fffU,
           ((cfg4 & 0x7fffU) == 0x33U) ? " stock" :
           ((cfg4 & 0x7fffU) == 0x1aU) ? " doubled-refresh" : "");
    printf("  TRAIN_STATUS(0x9a0974): 0x%08x  ECC_CTRL(0x9a0470)=0x%08x\n", train, ecc);
    printf("  WPR2 lo/hi            : 0x%08x / 0x%08x %s\n",
           wpr2_lo, wpr2_hi,
           (wpr2_hi == 0U || wpr2_lo > wpr2_hi) ? "(DOWN - PRAMIN unobstructed)" : "(UP - WARNING: may block PRAMIN!)");

    printf("\nPrivilege Level Masks (bit 4 = PL0 write):\n");
    static const struct { uint32_t addr; const char *name; } plms[] = {
        { REG_FBPA_PLM,       "FBPA_PLM       " },
        { REG_FBPA_GEO_PLM_1, "FBPA_GEO_PLM_1 " },
        { REG_FBPA_GEO_PLM_2, "FBPA_GEO_PLM_2 " },
        { REG_FBPA_GEO_PLM_3, "FBPA_GEO_PLM_3 " },
        { REG_FBPA_CONFIG_PLM,"FBPA_CONFIG_PLM" },
        { REG_FBHUB_GEO_PLM,  "FBHUB_GEO_PLM  " },
        { REG_WPR_PLM,        "WPR/LMR_PLM    " },
        { REG_WPR_CFG_PLM,    "WPR_CFG_PLM    " },
        { REG_FEAT_OVR_PLM,   "FEAT_OVR_PLM   " },
        { REG_SEC2_RESET_PLM, "SEC2_RESET_PLM " },
    };
    for (size_t i = 0; i < sizeof(plms) / sizeof(plms[0]); i++) {
        uint32_t v = bar0_rd32(ctx, plms[i].addr);
        printf("  %s (0x%06x): 0x%08x  [%s]\n",
               plms[i].name, plms[i].addr, v,
               (reg_readable(v) && ((v >> 4) & 1U)) ? "PL0-OPEN" : "LOCKED");
    }

    uint32_t live = 0, cnt4g = 0;
    uint64_t total_mib = 0;
    printf("\nPer-FBPA Instances (0..23):\n");
    for (uint32_t n = 0; n < FBPA_COUNT; n++) {
        uint32_t base = REG_FBPA_UNICAST_BASE + n * FBPA_UNICAST_STRIDE;
        uint32_t uc = bar0_rd32(ctx, base + FBPA_OFF_CFG1);
        uint32_t us = bar0_rd32(ctx, base + FBPA_OFF_CSTATUS);
        uint32_t u4 = bar0_rd32(ctx, base + FBPA_OFF_CONFIG4);
        if (!reg_readable(us)) {
            printf("  FBPA %2u: floorswept (0x%08x)\n", n, us);
            continue;
        }
        uint32_t mib = us & 0xffffU;
        live++;
        total_mib += mib;
        if (mib == 0x1000U)
            cnt4g++;
        printf("  FBPA %2u: CFG1=0x%08x  CSTATUS=0x%04x (%4u MiB)  CONFIG4=0x%08x\n",
               n, uc, mib, mib, u4);
    }
    printf("Summary: %u/24 live FBPAs, %u at 4096 MiB (0x1000), CSTATUS sum = %" PRIu64 " MiB (%.2f GiB)\n",
           live, cnt4g, total_mib, (double)total_mib / 1024.0);
    return 0;
}

static void check_alias_hint(uint64_t addr, uint64_t actual, uint64_t seed,
                             bool invert, uint64_t total_bytes)
{
    static const uint64_t deltas_gib[] = { 40, 32, 20, 16, 10, 8, 64, 48 };
    for (size_t i = 0; i < sizeof(deltas_gib) / sizeof(deltas_gib[0]); i++) {
        uint64_t d = deltas_gib[i] << 30;
        if (addr + d < total_bytes && pattern64(addr + d, seed, invert) == actual) {
            printf("  <-- ALIAS HIT: matches +%" PRIu64 " GiB (0x%010" PRIx64 ")",
                   deltas_gib[i], addr + d);
            return;
        }
        if (addr >= d && pattern64(addr - d, seed, invert) == actual) {
            printf("  <-- ALIAS HIT: matches -%" PRIu64 " GiB (0x%010" PRIx64 ")",
                   deltas_gib[i], addr - d);
            return;
        }
    }
}

static int cmd_sparse(dev_ctx_t *ctx, uint64_t size_gib, uint64_t chunk_kib,
                      uint64_t seed, uint64_t delay_sec)
{
    uint64_t total_bytes = size_gib << 30;
    uint64_t chunk_bytes = chunk_kib << 10;
    if (chunk_bytes == 0 || chunk_bytes > PRAMIN_WINDOW_SIZE)
        chunk_bytes = PRAMIN_WINDOW_SIZE;
    if (ctx->is_mock && total_bytes > (uint64_t)ctx->map_len)
        total_bytes = (uint64_t)ctx->map_len;

    uint64_t step_bytes = 1ULL << 30;
    if (ctx->is_mock && total_bytes < step_bytes) {
        step_bytes = 1ULL << 20;
        if (chunk_bytes > 4096ULL)
            chunk_bytes = 4096ULL;
    }

    uint64_t num_regions = total_bytes / step_bytes;
    if (num_regions == 0) {
        fprintf(stderr, "ERROR: target size too small for sparse walk\n");
        return 2;
    }

    double temp_start = 0.0;
    bool has_t0 = read_temp_c(ctx, &temp_start);
    uint64_t total_written_mb = (num_regions * chunk_bytes) >> 20;

    printf("=== SPARSE PRAMIN ALIAS / FOLD WALK ===\n");
    printf("  Range     : 0 .. %" PRIu64 " %s (%" PRIu64 " regions x %" PRIu64 " KiB = %" PRIu64 " MiB%s)\n",
           num_regions, (step_bytes == (1ULL << 30)) ? "GiB" : "MiB",
           num_regions, chunk_bytes >> 10, total_written_mb,
           (total_written_mb > 40ULL) ? " > 40 MiB L2" : " (note: <=40 MiB L2)");
    printf("  Seed      : 0x%016" PRIx64 "  Delay: %" PRIu64 " s", seed, delay_sec);
    if (has_t0)
        printf("  Temp: %.2f C", temp_start);
    printf("\n");

    double t0 = now_sec();
    uint64_t words_per_region = chunk_bytes / 8ULL;

    /* Phase 1: Write all regions BEFORE reading anything back. */
    for (uint64_t r = 0; r < num_regions && !g_stop_requested; r++) {
        uint64_t base = r * step_bytes;
        for (uint64_t w = 0; w < words_per_region; w++) {
            uint64_t addr = base + w * 8ULL;
            pramin_wr64(ctx, addr, pattern64(addr, seed, false));
        }
        if ((r + 1) % 8 == 0 || r + 1 == num_regions) {
            printf("\r  [WRITE] %" PRIu64 "/%" PRIu64 " regions (%.1f s)   ",
                   r + 1, num_regions, now_sec() - t0);
            fflush(stdout);
        }
    }
    double t_wr = now_sec() - t0;
    printf("\n  Write complete in %.2f s (%.2f MB/s)\n",
           t_wr, t_wr > 0 ? ((double)(num_regions * chunk_bytes) / (1024.0 * 1024.0)) / t_wr : 0.0);

    if (g_stop_requested) {
        fprintf(stderr, "Interrupted during write phase.\n");
        return 130;
    }

    if (delay_sec > 0) {
        double td = 0.0;
        if (read_temp_c(ctx, &td))
            printf("  Sleeping %" PRIu64 " s for retention check (temp=%.2f C)...\n", delay_sec, td);
        else
            printf("  Sleeping %" PRIu64 " s for retention check...\n", delay_sec);
        fflush(stdout);
        for (uint64_t s = 0; s < delay_sec && !g_stop_requested; s++)
            sleep(1);
    }

    /* Phase 2: Read back and verify every word across every region. */
    double t1 = now_sec();
    uint64_t total_errors = 0;
    uint64_t distinct_ok = 0;
    uint64_t printed = 0;

    for (uint64_t r = 0; r < num_regions && !g_stop_requested; r++) {
        uint64_t base = r * step_bytes;
        uint64_t reg_errs = 0;
        for (uint64_t w = 0; w < words_per_region; w++) {
            uint64_t addr = base + w * 8ULL;
            uint64_t exp  = pattern64(addr, seed, false);
            uint64_t got  = pramin_rd64(ctx, addr);
            if (got != exp) {
                reg_errs++;
                total_errors++;
                if (printed < MAX_PRINT_MISMATCHES) {
                    uint64_t diff = got ^ exp;
                    printf("\n  MISMATCH @ 0x%010" PRIx64 " (region %" PRIu64 "): "
                           "exp=0x%016" PRIx64 " got=0x%016" PRIx64 " xor=0x%016" PRIx64 " (%d bits)",
                           addr, r, exp, got, diff, __builtin_popcountll(diff));
                    check_alias_hint(addr, got, seed, false, total_bytes);
                    printed++;
                }
            }
        }
        if (reg_errs == 0)
            distinct_ok++;
        if ((r + 1) % 8 == 0 || r + 1 == num_regions) {
            printf("\r  [READ ] %" PRIu64 "/%" PRIu64 " regions | errors=%" PRIu64 " (%.1f s)   ",
                   r + 1, num_regions, total_errors, now_sec() - t1);
            fflush(stdout);
        }
    }
    double t_rd = now_sec() - t1;
    double temp_end = 0.0;
    bool has_t1 = read_temp_c(ctx, &temp_end);
    printf("\n  Verify complete in %.2f s (%.2f MB/s)",
           t_rd, t_rd > 0 ? ((double)(num_regions * chunk_bytes) / (1024.0 * 1024.0)) / t_rd : 0.0);
    if (has_t1)
        printf("  Temp: %.2f C", temp_end);
    printf("\n");

    printf("  RESULT: %" PRIu64 "/%" PRIu64 " distinct regions PASSED, %" PRIu64 " word mismatches -> %s\n",
           distinct_ok, num_regions, total_errors,
           (total_errors == 0 && !g_stop_requested) ? "PASS (NO ALIAS)" : "FAIL");
    return (total_errors == 0 && !g_stop_requested) ? 0 : 1;
}

static int run_dense_pass(dev_ctx_t *ctx, uint64_t start_bytes, uint64_t end_bytes,
                          uint64_t stride, uint64_t seed, bool invert,
                          uint64_t delay_sec, const char *label)
{
    uint64_t span = end_bytes - start_bytes;
    uint64_t total_words = span / stride;
    uint64_t total_io_bytes = total_words * 8ULL;
    uint64_t gib_errs[MAX_GIB_BUCKETS];
    memset(gib_errs, 0, sizeof(gib_errs));

    double temp_before = 0.0;
    bool has_tb = read_temp_c(ctx, &temp_before);

    printf("\n--- DENSE PASS [%s] ---\n", label);
    printf("  Range   : 0x%010" PRIx64 " .. 0x%010" PRIx64 " (%.2f GiB, stride=%" PRIu64 " B)\n",
           start_bytes, end_bytes, (double)span / (1024.0 * 1024.0 * 1024.0), stride);
    printf("  Payload : %" PRIu64 " x 64-bit words = %.2f MiB touched | seed=0x%016" PRIx64 " invert=%d | delay=%" PRIu64 " s",
           total_words, (double)total_io_bytes / (1024.0 * 1024.0), seed, invert ? 1 : 0, delay_sec);
    if (has_tb)
        printf(" | temp=%.2f C", temp_before);
    printf("\n");

    double t0 = now_sec();
    uint64_t last_pct = 999;
    uint64_t done_words = 0;

    /* Phase 1: Write entire range before reading anything back. */
    for (uint64_t addr = start_bytes; addr < end_bytes && !g_stop_requested; addr += stride) {
        pramin_wr64(ctx, addr, pattern64(addr, seed, invert));
        done_words++;
        if ((done_words & 0x3ffffULL) == 0ULL || done_words == total_words) {
            uint64_t pct = (done_words * 100ULL) / total_words;
            if (pct != last_pct) {
                double el = now_sec() - t0;
                double mbps = el > 0 ? ((double)(done_words * 8ULL) / (1024.0 * 1024.0)) / el : 0.0;
                printf("\r  [WRITE] %3" PRIu64 "%% (%" PRIu64 "/%" PRIu64 " words, %.1f MB/s, %.1f s)   ",
                       pct, done_words, total_words, mbps, el);
                fflush(stdout);
                last_pct = pct;
            }
        }
    }
    double t_wr = now_sec() - t0;
    printf("\n  Write phase done in %.2f s (%.2f MB/s)\n",
           t_wr, t_wr > 0 ? ((double)total_io_bytes / (1024.0 * 1024.0)) / t_wr : 0.0);

    if (g_stop_requested) {
        fprintf(stderr, "Interrupted during write phase.\n");
        return 130;
    }

    if (delay_sec > 0) {
        double td = 0.0;
        if (read_temp_c(ctx, &td))
            printf("  Retention wait: sleeping %" PRIu64 " s (temp before wait=%.2f C)...\n",
                   delay_sec, td);
        else
            printf("  Retention wait: sleeping %" PRIu64 " s...\n", delay_sec);
        fflush(stdout);
        for (uint64_t s = 0; s < delay_sec && !g_stop_requested; s++)
            sleep(1);
        if (read_temp_c(ctx, &td))
            printf("  Retention wait finished (temp after wait=%.2f C)\n", td);
    }

    /* Phase 2: Read back and verify every written 64-bit word. */
    double t1 = now_sec();
    last_pct = 999;
    done_words = 0;
    uint64_t errors = 0;
    uint64_t single_bit_errs = 0;
    uint64_t multi_bit_errs = 0;
    uint64_t printed = 0;

    for (uint64_t addr = start_bytes; addr < end_bytes && !g_stop_requested; addr += stride) {
        uint64_t exp = pattern64(addr, seed, invert);
        uint64_t got = pramin_rd64(ctx, addr);
        if (got != exp) {
            uint64_t diff = got ^ exp;
            int bits = __builtin_popcountll(diff);
            errors++;
            if (bits == 1)
                single_bit_errs++;
            else
                multi_bit_errs++;
            uint64_t gb = addr >> 30;
            if (gb < MAX_GIB_BUCKETS)
                gib_errs[gb]++;
            if (printed < MAX_PRINT_MISMATCHES) {
                printf("\n  MISMATCH @ 0x%010" PRIx64 " (GiB %" PRIu64 "): "
                       "exp=0x%016" PRIx64 " got=0x%016" PRIx64 " xor=0x%016" PRIx64 " (%d bits)",
                       addr, gb, exp, got, diff, bits);
                check_alias_hint(addr, got, seed, invert, end_bytes);
                printed++;
            }
        }
        done_words++;
        if ((done_words & 0x3ffffULL) == 0ULL || done_words == total_words) {
            uint64_t pct = (done_words * 100ULL) / total_words;
            if (pct != last_pct) {
                double el = now_sec() - t1;
                double mbps = el > 0 ? ((double)(done_words * 8ULL) / (1024.0 * 1024.0)) / el : 0.0;
                printf("\r  [READ ] %3" PRIu64 "%% | errors=%" PRIu64 " (%.1f MB/s, %.1f s)   ",
                       pct, errors, mbps, el);
                fflush(stdout);
                last_pct = pct;
            }
        }
    }
    double t_rd = now_sec() - t1;
    double temp_after = 0.0;
    bool has_ta = read_temp_c(ctx, &temp_after);
    printf("\n  Read/verify done in %.2f s (%.2f MB/s)",
           t_rd, t_rd > 0 ? ((double)total_io_bytes / (1024.0 * 1024.0)) / t_rd : 0.0);
    if (has_ta)
        printf(" | temp=%.2f C", temp_after);
    printf("\n");

    if (errors > 0) {
        printf("  Error breakdown: total=%" PRIu64 " (1-bit=%" PRIu64 ", multi-bit=%" PRIu64 ")\n",
               errors, single_bit_errs, multi_bit_errs);
        printf("  Per-GiB error histogram (non-zero GiBs):\n");
        uint64_t max_gb = (end_bytes + (1ULL << 30) - 1ULL) >> 30;
        if (max_gb > MAX_GIB_BUCKETS) max_gb = MAX_GIB_BUCKETS;
        for (uint64_t gb = 0; gb < max_gb; gb++) {
            if (gib_errs[gb] > 0)
                printf("    GiB %2" PRIu64 ": %" PRIu64 " errors\n", gb, gib_errs[gb]);
        }
    }

    printf("  PASS [%s]: %s (%" PRIu64 " mismatches)\n",
           label, (errors == 0 && !g_stop_requested) ? "OK" : "FAIL", errors);
    return (errors == 0 && !g_stop_requested) ? 0 : 1;
}

static int cmd_refresh(dev_ctx_t *ctx, const char *arg)
{
    if (ctx->is_mock) {
        fprintf(stderr, "ERROR: refresh not supported in mock mode\n");
        return 2;
    }
    uint32_t plm = bar0_rd32(ctx, REG_FBPA_CONFIG_PLM);
    uint32_t cur = bar0_rd32(ctx, REG_FBPA_CONFIG4_BCAST);
    printf("FBPA_CONFIG_PLM (0x9a0168) = 0x%08x [%s]\n",
           plm, (reg_readable(plm) && ((plm >> 4) & 1U)) ? "PL0-OPEN" : "LOCKED");
    printf("FBPA_CONFIG4    (0x9a02a0) = 0x%08x (tREFI=0x%x)\n", cur, cur & 0x7fffU);

    if (arg == NULL || strcmp(arg, "show") == 0)
        return 0;

    if (!reg_readable(plm) || ((plm >> 4) & 1U) == 0U) {
        fprintf(stderr, "ABORT: FBPA_CONFIG_PLM (0x9a0168) is LOCKED; stage with cmp_test_80gb=1 first\n");
        return 1;
    }

    uint32_t target = 0;
    if (strcmp(arg, "stock") == 0)
        target = CONFIG4_STOCK_TREFI;
    else if (strcmp(arg, "double") == 0)
        target = CONFIG4_DOUBLE_TREFI;
    else
        target = (uint32_t)strtoul(arg, NULL, 0);

    bar0_wr32(ctx, REG_FBPA_CONFIG4_BCAST, target);
    uint32_t live = 0, matched = 0;
    for (uint32_t n = 0; n < FBPA_COUNT; n++) {
        uint32_t base = REG_FBPA_UNICAST_BASE + n * FBPA_UNICAST_STRIDE;
        uint32_t cst = bar0_rd32(ctx, base + FBPA_OFF_CSTATUS);
        if (!reg_readable(cst))
            continue;
        live++;
        bar0_wr32(ctx, base + FBPA_OFF_CONFIG4, target);
        uint32_t rb = bar0_rd32(ctx, base + FBPA_OFF_CONFIG4);
        if (rb == target)
            matched++;
    }
    uint32_t after = bar0_rd32(ctx, REG_FBPA_CONFIG4_BCAST);
    printf("Wrote FBPA_CONFIG4 = 0x%08x -> bcast=0x%08x, per-FBPA matched=%u/%u\n",
           target, after, matched, live);
    return (matched == live && live > 0) ? 0 : 1;
}

static int cmd_set_decode(dev_ctx_t *ctx, const char *arg)
{
    if (ctx->is_mock) {
        fprintf(stderr, "ERROR: set-decode not supported in mock mode\n");
        return 2;
    }
    uint32_t before = bar0_rd32(ctx, REG_LTC_DECODE);
    printf("LTC_DECODE (0x17e2a0) before = 0x%08x\n", before);
    if (arg == NULL || strcmp(arg, "show") == 0)
        return 0;

    uint32_t target = 0;
    if (strcmp(arg, "4g") == 0)
        target = 0x10000300U;
    else if (strcmp(arg, "2g") == 0)
        target = 0x70000300U;
    else
        target = (uint32_t)strtoul(arg, NULL, 0);

    bar0_wr32(ctx, REG_LTC_DECODE, target);
    uint32_t after = bar0_rd32(ctx, REG_LTC_DECODE);
    printf("Wrote 0x17e2a0 = 0x%08x -> readback = 0x%08x (%s)\n",
           target, after, (after == target) ? "OK" : "LOCKED/REVERTED - use cmp_test_80gb_decode=1 at staging");
    return (after == target) ? 0 : 1;
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "Usage: %s <command> [options]\n\n"
            "Commands:\n"
            "  audit                         Read-only BAR0 register, CSTATUS, PLM, WPR2 & temp audit\n"
            "  sparse                        Sparse 1 GiB + interleave alias/fold walk\n"
            "  dense                         Deterministic 64-bit SplitMix64 write-all then read-all test\n"
            "  refresh [show|stock|double|0xHEX]\n"
            "                                Show or change volatile FBPA_CONFIG4 tREFI (requires open PLM)\n"
            "  set-decode [show|4g|2g|0xHEX] Show or test PL0 write to LTC decode 0x17e2a0\n\n"
            "Options:\n"
            "  --bdf <0000:bb:dd.f>          PCI BDF of target GPU\n"
            "  --mock-file <path>            Offline test file instead of PCI BAR0 (for unit tests)\n"
            "  --size-gib <N>                Override total size in GiB (default: auto from CSTATUS)\n"
            "  --start-mib <N>               Dense test start offset in MiB (default: 0)\n"
            "  --end-mib <N>                 Dense test end offset in MiB (default: full detected size)\n"
            "  --stride <bytes>              Dense stride in bytes, multiple of 8 (default: 4096; 8 = 100%% dense)\n"
            "  --chunk-kib <N>               Sparse chunk size per GiB in KiB (default: 1024 = 80 MiB total > L2)\n"
            "  --seed <hex>                  64-bit PRNG seed (default: 0x170a80c0ffee0001)\n"
            "  --invert                      Bitwise-invert pattern (~SplitMix64)\n"
            "  --multi-seed                  Run 3 full passes: seed1, seed2, and ~seed2 (bitwise complement)\n"
            "  --delay <sec>                 Sleep seconds between write and readback (DRAM retention test)\n"
            "  --force                       Bypass bound-driver safety check (NOT recommended)\n",
            prog);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        usage(argv[0]);
        return 2;
    }

    const char *cmd = argv[1];
    if (strcmp(cmd, "-h") == 0 || strcmp(cmd, "--help") == 0) {
        usage(argv[0]);
        return 0;
    }

    const char *bdf = NULL;
    const char *mock_file = NULL;
    const char *subarg = NULL;
    uint64_t size_gib = 0;
    uint64_t start_mib = 0;
    uint64_t end_mib = 0;
    uint64_t stride = 4096ULL;
    uint64_t chunk_kib = 1024ULL;
    uint64_t seed = 0x170a80c0ffee0001ULL;
    uint64_t delay_sec = 0;
    bool invert = false;
    bool multi_seed = false;
    bool force = false;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--bdf") == 0 && i + 1 < argc) {
            bdf = argv[++i];
        } else if (strcmp(argv[i], "--mock-file") == 0 && i + 1 < argc) {
            mock_file = argv[++i];
        } else if (strcmp(argv[i], "--size-gib") == 0 && i + 1 < argc) {
            size_gib = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--start-mib") == 0 && i + 1 < argc) {
            start_mib = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--end-mib") == 0 && i + 1 < argc) {
            end_mib = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--stride") == 0 && i + 1 < argc) {
            stride = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--chunk-kib") == 0 && i + 1 < argc) {
            chunk_kib = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--seed") == 0 && i + 1 < argc) {
            seed = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--delay") == 0 && i + 1 < argc) {
            delay_sec = strtoull(argv[++i], NULL, 0);
        } else if (strcmp(argv[i], "--invert") == 0) {
            invert = true;
        } else if (strcmp(argv[i], "--multi-seed") == 0) {
            multi_seed = true;
        } else if (strcmp(argv[i], "--force") == 0) {
            force = true;
        } else if (argv[i][0] != '-' && subarg == NULL) {
            subarg = argv[i];
        } else {
            fprintf(stderr, "Unknown option: %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
    }

    if (bdf == NULL && mock_file == NULL) {
        fprintf(stderr, "ERROR: specify --bdf <0000:bb:dd.f> (or --mock-file <path>)\n");
        return 2;
    }

    bool need_write = (strcmp(cmd, "audit") != 0) &&
                      !((strcmp(cmd, "refresh") == 0 || strcmp(cmd, "set-decode") == 0) &&
                        (subarg == NULL || strcmp(subarg, "show") == 0));

    signal(SIGINT, handle_signal);
    signal(SIGTERM, handle_signal);

    dev_ctx_t ctx;
    if (open_device(&ctx, bdf, mock_file, need_write, force) != 0)
        return 2;

    int rc = 0;
    if (strcmp(cmd, "audit") == 0) {
        rc = cmd_audit(&ctx, bdf);
    } else if (strcmp(cmd, "refresh") == 0) {
        rc = cmd_refresh(&ctx, subarg);
    } else if (strcmp(cmd, "set-decode") == 0) {
        rc = cmd_set_decode(&ctx, subarg);
    } else if (strcmp(cmd, "sparse") == 0) {
        if (!ctx.is_mock) {
            uint32_t wlo = bar0_rd32(&ctx, REG_WPR2_LO);
            uint32_t whi = bar0_rd32(&ctx, REG_WPR2_HI);
            if (whi != 0U && wlo <= whi) {
                fprintf(stderr, "WARNING: WPR2 appears active (lo=0x%08x hi=0x%08x); upper VRAM reads may be blocked!\n",
                        wlo, whi);
            }
        }
        if (size_gib == 0) {
            uint64_t mib = detect_cstatus_mib(&ctx, NULL, NULL);
            size_gib = (mib >= 1024ULL) ? (mib / 1024ULL) : 1ULL;
        }
        rc = cmd_sparse(&ctx, size_gib, chunk_kib, seed, delay_sec);
    } else if (strcmp(cmd, "dense") == 0) {
        if (stride < 8ULL || (stride % 8ULL) != 0ULL) {
            fprintf(stderr, "ERROR: --stride must be a multiple of 8 bytes (>= 8)\n");
            rc = 2;
        } else {
            if (!ctx.is_mock) {
                uint32_t wlo = bar0_rd32(&ctx, REG_WPR2_LO);
                uint32_t whi = bar0_rd32(&ctx, REG_WPR2_HI);
                if (whi != 0U && wlo <= whi) {
                    fprintf(stderr, "WARNING: WPR2 appears active (lo=0x%08x hi=0x%08x); upper VRAM reads may be blocked!\n",
                            wlo, whi);
                }
            }
            uint64_t total_mib = (size_gib > 0) ? (size_gib * 1024ULL)
                                                : detect_cstatus_mib(&ctx, NULL, NULL);
            if (end_mib == 0)
                end_mib = total_mib;
            if (ctx.is_mock && (end_mib << 20) > (uint64_t)ctx.map_len)
                end_mib = (uint64_t)ctx.map_len >> 20;
            if (end_mib <= start_mib) {
                fprintf(stderr, "ERROR: invalid range start_mib=%" PRIu64 " end_mib=%" PRIu64 "\n",
                        start_mib, end_mib);
                rc = 2;
            } else {
                uint64_t s_bytes = start_mib << 20;
                uint64_t e_bytes = end_mib << 20;
                if (multi_seed) {
                    uint64_t seed2 = seed ^ 0x55aa33cc9966f00fULL;
                    int r1 = run_dense_pass(&ctx, s_bytes, e_bytes, stride, seed,  false, delay_sec, "1/3 seed1");
                    int r2 = g_stop_requested ? 130 :
                             run_dense_pass(&ctx, s_bytes, e_bytes, stride, seed2, false, delay_sec, "2/3 seed2");
                    int r3 = g_stop_requested ? 130 :
                             run_dense_pass(&ctx, s_bytes, e_bytes, stride, seed2, true,  delay_sec, "3/3 ~seed2 (complement)");
                    rc = (r1 == 0 && r2 == 0 && r3 == 0) ? 0 : 1;
                } else {
                    rc = run_dense_pass(&ctx, s_bytes, e_bytes, stride, seed, invert, delay_sec,
                                        invert ? "single (complement)" : "single");
                }
            }
        }
    } else {
        fprintf(stderr, "Unknown command: %s\n", cmd);
        usage(argv[0]);
        rc = 2;
    }

    close_device(&ctx);
    return rc;
}
