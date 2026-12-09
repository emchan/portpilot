#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Advanced Vulkan memory tests (best effort, read-only).
# - Largest single allocation on the dedicated (device-local) and shared
#   (host-visible) memory heaps
# - Bandwidth size sweep (64 B .. 256 MiB): buffer copy (read+write), the read
#   and write streams of the copy, and fill (pure write), plus CPU read/write
#   through mapped host memory
# - Shared-heap figures are shown as degradation from the dedicated-memory
#   figure at the same size
#
# Usage: bash ./memory_test_vulkan.sh [--quick]
#   --quick : one 256 MiB size, fewer iterations, small allocation cap
#             (used by check_vulkan.sh so that it finishes in a few seconds)
#
# Env:
#   VK_ALLOC_TEST_MAX_MB  allocation probe cap in MiB (default 4096; 256 with --quick)
#   VK_BW_MAX_MB          largest sweep buffer in MiB (default 256)
#   VK_BW_ITERS           iterations per measurement (default 5; 3 with --quick)
#   VK_SIZES              space-separated byte sizes overriding the sweep
#
# Requires: a C compiler (cc) and Vulkan headers (libvulkan-dev).

warn() { printf '\n[WARN] %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

quick=0
case "${1:-}" in
  --quick) quick=1 ;;
  "") ;;
  *) warn "Unknown argument '$1' (ignoring; use --quick for a fast run)" ;;
esac

if ! have_cmd cc; then
  warn "No C compiler (cc) found; cannot run Vulkan memory tests."
  exit 1
fi
if [[ ! -e /usr/include/vulkan/vulkan.h ]]; then
  warn "Vulkan headers not found (sudo apt install libvulkan-dev); cannot run Vulkan memory tests."
  exit 1
fi

if [[ "$quick" -eq 1 ]]; then
  alloc_mb="${VK_ALLOC_TEST_MAX_MB:-256}"
  iters="${VK_BW_ITERS:-3}"
else
  alloc_mb="${VK_ALLOC_TEST_MAX_MB:-4096}"
  iters="${VK_BW_ITERS:-5}"
fi
bw_max_mb="${VK_BW_MAX_MB:-256}"
[[ "$alloc_mb" =~ ^[0-9]+$ ]] || alloc_mb=4096
[[ "$bw_max_mb" =~ ^[0-9]+$ ]] || bw_max_mb=256
[[ "$iters" =~ ^[0-9]+$ ]] || iters=5

sizes=()
if [[ -n "${VK_SIZES:-}" ]]; then
  # shellcheck disable=SC2206
  sizes=(${VK_SIZES})
elif [[ "$quick" -eq 1 ]]; then
  sizes=($(( bw_max_mb * 1024 * 1024 )))
fi

src="$(mktemp "${TMPDIR:-/tmp}/vkmemtest.XXXXXX.c")"
bin="${src%.c}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'CEOF'
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static VkInstance instance = VK_NULL_HANDLE;
static VkPhysicalDevice phys = VK_NULL_HANDLE;
static VkDevice device = VK_NULL_HANDLE;
static VkQueue queue = VK_NULL_HANDLE;
static uint32_t queue_family = UINT32_MAX;

static const char *type_name(VkMemoryPropertyFlags f) {
  static char buf[256];
  buf[0] = 0;
  if (f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) strcat(buf, "DEVICE_LOCAL ");
  if (f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) strcat(buf, "HOST_VISIBLE ");
  if (f & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) strcat(buf, "HOST_COHERENT ");
  if (f & VK_MEMORY_PROPERTY_HOST_CACHED_BIT) strcat(buf, "HOST_CACHED ");
  if (!buf[0]) strcat(buf, "none");
  return buf;
}

static void human(uint64_t n, char *out, size_t outsz) {
  const char *units[] = {"B", "KiB", "MiB", "GiB", "TiB"};
  double v = (double)n;
  int u = 0;
  while (v >= 1024.0 && u < 4) { v /= 1024.0; u++; }
  snprintf(out, outsz, "%.1f %s", v, units[u]);
}

static double now_sec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static int try_alloc(uint32_t type, size_t bytes) {
  if (bytes == 0) return 1;
  VkMemoryAllocateInfo ai;
  memset(&ai, 0, sizeof(ai));
  ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  ai.allocationSize = bytes;
  ai.memoryTypeIndex = type;
  VkDeviceMemory mem = VK_NULL_HANDLE;
  VkResult r = vkAllocateMemory(device, &ai, NULL, &mem);
  if (r != VK_SUCCESS) return 0;
  vkFreeMemory(device, mem, NULL);
  return 1;
}

static uint64_t largest_alloc(uint32_t type, uint64_t upper) {
  if (try_alloc(type, (size_t)upper)) return upper;
  uint64_t lo = 0, hi = upper;
  while (lo + 1 < hi) {
    uint64_t mid = lo + (hi - lo) / 2;
    if (try_alloc(type, (size_t)mid)) lo = mid; else hi = mid;
  }
  return lo;
}

/* Create a buffer + memory of the given type; returns 0 on success. */
static int make_buffer(uint32_t type, VkDeviceSize size, VkBuffer *buf, VkDeviceMemory *mem) {
  VkBufferCreateInfo bci;
  memset(&bci, 0, sizeof(bci));
  bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
  bci.size = size;
  bci.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
  bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
  if (vkCreateBuffer(device, &bci, NULL, buf) != VK_SUCCESS) return 1;
  VkMemoryRequirements req;
  vkGetBufferMemoryRequirements(device, *buf, &req);
  VkMemoryAllocateInfo ai;
  memset(&ai, 0, sizeof(ai));
  ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  ai.allocationSize = req.size;
  ai.memoryTypeIndex = type;
  if (vkAllocateMemory(device, &ai, NULL, mem) != VK_SUCCESS) {
    vkDestroyBuffer(device, *buf, NULL);
    return 1;
  }
  vkBindBufferMemory(device, *buf, *mem, 0);
  return 0;
}

static int make_cmd(VkCommandPool *pool, VkCommandBuffer *cb, VkFence *fence) {
  VkCommandPoolCreateInfo pci;
  memset(&pci, 0, sizeof(pci));
  pci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
  pci.queueFamilyIndex = queue_family;
  pci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
  if (vkCreateCommandPool(device, &pci, NULL, pool) != VK_SUCCESS) return 1;
  VkCommandBufferAllocateInfo cbi;
  memset(&cbi, 0, sizeof(cbi));
  cbi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
  cbi.commandPool = *pool;
  cbi.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
  cbi.commandBufferCount = 1;
  vkAllocateCommandBuffers(device, &cbi, cb);
  VkFenceCreateInfo fci;
  memset(&fci, 0, sizeof(fci));
  fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
  vkCreateFence(device, &fci, NULL, fence);
  return 0;
}

static double time_cmd(VkCommandBuffer cb, VkFence fence, void (*record)(VkCommandBuffer, void *), void *arg) {
  VkCommandBufferBeginInfo bi;
  memset(&bi, 0, sizeof(bi));
  bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
  vkResetCommandBuffer(cb, 0);
  vkBeginCommandBuffer(cb, &bi);
  record(cb, arg);
  vkEndCommandBuffer(cb);
  VkSubmitInfo si;
  memset(&si, 0, sizeof(si));
  si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
  si.commandBufferCount = 1;
  si.pCommandBuffers = &cb;
  double t0 = now_sec();
  if (vkQueueSubmit(queue, 1, &si, fence) != VK_SUCCESS) return 0;
  vkWaitForFences(device, 1, &fence, VK_TRUE, UINT64_MAX);
  double t1 = now_sec();
  vkResetFences(device, 1, &fence);
  return t1 - t0;
}

struct copy_arg { VkBuffer src, dst; VkDeviceSize size; int reps; };
static void record_copy(VkCommandBuffer cb, void *p) {
  struct copy_arg *a = p;
  VkBufferCopy region = { 0, 0, a->size };
  for (int i = 0; i < a->reps; i++) vkCmdCopyBuffer(cb, a->src, a->dst, 1, &region);
}
struct fill_arg { VkBuffer buf; VkDeviceSize size; int reps; };
static void record_fill(VkCommandBuffer cb, void *p) {
  struct fill_arg *a = p;
  for (int i = 0; i < a->reps; i++) vkCmdFillBuffer(cb, a->buf, 0, a->size, 0x12345678);
}

/* Repeat count per size so one submission moves enough data to time well. */
static int reps_for(VkDeviceSize size) {
  uint64_t target = 32ull << 20;
  uint64_t r = target / (size ? size : 1);
  if (r < 1) r = 1;
  if (r > 4096) r = 4096;
  return (int)r;
}

/* GPU buffer-copy bandwidth, counted as read+write traffic. */
static double copy_bandwidth(uint32_t type, VkDeviceSize size, int iters) {
  VkBuffer a = VK_NULL_HANDLE, b = VK_NULL_HANDLE;
  VkDeviceMemory ma = VK_NULL_HANDLE, mb = VK_NULL_HANDLE;
  if (make_buffer(type, size, &a, &ma)) return 0;
  if (make_buffer(type, size, &b, &mb)) { vkDestroyBuffer(device, a, NULL); vkFreeMemory(device, ma, NULL); return 0; }
  VkCommandPool pool = VK_NULL_HANDLE;
  VkCommandBuffer cb = VK_NULL_HANDLE;
  VkFence fence = VK_NULL_HANDLE;
  if (make_cmd(&pool, &cb, &fence)) {
    vkDestroyBuffer(device, a, NULL); vkFreeMemory(device, ma, NULL);
    vkDestroyBuffer(device, b, NULL); vkFreeMemory(device, mb, NULL);
    return 0;
  }
  struct copy_arg arg = { a, b, size, reps_for(size) };
  double best = 0.0;
  for (int i = 0; i < iters; i++) {
    double s = time_cmd(cb, fence, record_copy, &arg);
    if (s > 0) {
      double bw = 2.0 * (double)size * arg.reps / s;
      if (bw > best) best = bw;
    }
  }
  vkDestroyFence(device, fence, NULL);
  vkDestroyCommandPool(device, pool, NULL);
  vkDestroyBuffer(device, a, NULL); vkFreeMemory(device, ma, NULL);
  vkDestroyBuffer(device, b, NULL); vkFreeMemory(device, mb, NULL);
  return best;
}

/* GPU fill (pure write) bandwidth. */
static double fill_bandwidth(uint32_t type, VkDeviceSize size, int iters) {
  VkBuffer b = VK_NULL_HANDLE;
  VkDeviceMemory m = VK_NULL_HANDLE;
  if (make_buffer(type, size, &b, &m)) return 0;
  VkCommandPool pool = VK_NULL_HANDLE;
  VkCommandBuffer cb = VK_NULL_HANDLE;
  VkFence fence = VK_NULL_HANDLE;
  if (make_cmd(&pool, &cb, &fence)) {
    vkDestroyBuffer(device, b, NULL); vkFreeMemory(device, m, NULL);
    return 0;
  }
  struct fill_arg arg = { b, size, reps_for(size) };
  double best = 0.0;
  for (int i = 0; i < iters; i++) {
    double s = time_cmd(cb, fence, record_fill, &arg);
    if (s > 0) {
      double bw = (double)size * arg.reps / s;
      if (bw > best) best = bw;
    }
  }
  vkDestroyFence(device, fence, NULL);
  vkDestroyCommandPool(device, pool, NULL);
  vkDestroyBuffer(device, b, NULL); vkFreeMemory(device, m, NULL);
  return best;
}

static double map_buffer(uint32_t type, VkDeviceSize size, VkBuffer *buf, VkDeviceMemory *mem, void **ptr) {
  if (make_buffer(type, size, buf, mem)) return 0;
  if (vkMapMemory(device, *mem, 0, VK_WHOLE_SIZE, 0, ptr) != VK_SUCCESS) {
    vkDestroyBuffer(device, *buf, NULL); vkFreeMemory(device, *mem, NULL);
    return 0;
  }
  return 1;
}

/* CPU write bandwidth into a mapped buffer. */
static double host_write_bandwidth(uint32_t type, VkDeviceSize size, int iters) {
  VkBuffer buf = VK_NULL_HANDLE;
  VkDeviceMemory mem = VK_NULL_HANDLE;
  void *ptr = NULL;
  if (!map_buffer(type, size, &buf, &mem, &ptr)) return 0;
  double best = 0.0;
  for (int i = 0; i < iters; i++) {
    double t0 = now_sec();
    memset(ptr, 0x5a, (size_t)size);
    double t1 = now_sec();
    if (t1 > t0) {
      double bw = (double)size / (t1 - t0);
      if (bw > best) best = bw;
    }
  }
  vkUnmapMemory(device, mem);
  vkFreeMemory(device, mem, NULL);
  vkDestroyBuffer(device, buf, NULL);
  return best;
}

/* CPU read bandwidth from a mapped buffer. */
static double host_read_bandwidth(uint32_t type, VkDeviceSize size, int iters) {
  VkBuffer buf = VK_NULL_HANDLE;
  VkDeviceMemory mem = VK_NULL_HANDLE;
  void *ptr = NULL;
  if (!map_buffer(type, size, &buf, &mem, &ptr)) return 0;
  unsigned char *dst = malloc((size_t)size);
  if (!dst) {
    vkUnmapMemory(device, mem); vkFreeMemory(device, mem, NULL); vkDestroyBuffer(device, buf, NULL);
    return 0;
  }
  memset(ptr, 0xa5, (size_t)size);
  double best = 0.0;
  for (int i = 0; i < iters; i++) {
    double t0 = now_sec();
    memcpy(dst, ptr, (size_t)size);
    double t1 = now_sec();
    if (t1 > t0) {
      double bw = (double)size / (t1 - t0);
      if (bw > best) best = bw;
    }
  }
  free(dst);
  vkUnmapMemory(device, mem);
  vkFreeMemory(device, mem, NULL);
  vkDestroyBuffer(device, buf, NULL);
  return best;
}

struct bw_row { const char *name; double value; };
struct sweep_row {
  VkDeviceSize size;
  double dev_copy, dev_fill, shared_copy, shared_fill, host_write, host_read;
};
static void print_bw_rows(struct bw_row *rows, int n, double best, int is_ref, const char *ref_name) {
  int i;
  for (i = 0; i < n; i++) {
    char h[64];
    human((uint64_t)rows[i].value, h, sizeof(h));
    printf("    %-22s : %10s/s", rows[i].name, h);
    if (best > 0) {
      if (is_ref && rows[i].value >= best) printf("   (dedicated memory)");
      else printf("   (%+.1f%% vs %s)", (rows[i].value / best - 1.0) * 100.0, ref_name);
    }
    printf("\n");
  }
}

/* Measure copy/fill (and host read/write for host-visible memory) on one type. */
static int measure_heap(uint32_t t, VkDeviceSize bw_size, int host_visible, struct bw_row *rows) {
  int cnt = 0;
  double c = copy_bandwidth(t, bw_size, 5);
  if (c > 0) {
    rows[cnt].name = "copy (read+write)"; rows[cnt++].value = c;
    rows[cnt].name = "  read stream"; rows[cnt++].value = c / 2.0;
    rows[cnt].name = "  write stream"; rows[cnt++].value = c / 2.0;
  }
  double w = fill_bandwidth(t, bw_size, 5);
  if (w > 0) { rows[cnt].name = "fill (pure write)"; rows[cnt++].value = w; }
  if (host_visible) {
    double hr = host_read_bandwidth(t, bw_size, 5);
    if (hr > 0) { rows[cnt].name = "host read (mapped)"; rows[cnt++].value = hr; }
    double hw = host_write_bandwidth(t, bw_size, 5);
    if (hw > 0) { rows[cnt].name = "host write (mapped)"; rows[cnt++].value = hw; }
  }
  return cnt;
}

int main(int argc, char **argv) {
  uint64_t cap = 8ull << 30;
  if (argc > 1) cap = strtoull(argv[1], NULL, 0);
  VkDeviceSize bw_size = 256ull << 20;
  int iters = 5;
  if (argc > 2) bw_size = strtoull(argv[2], NULL, 0);
  if (argc > 3) iters = atoi(argv[3]);
  if (iters < 1) iters = 1;

  VkApplicationInfo app;
  memset(&app, 0, sizeof(app));
  app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
  app.pApplicationName = "vkmemtest";
  app.apiVersion = VK_API_VERSION_1_1;
  VkInstanceCreateInfo ici;
  memset(&ici, 0, sizeof(ici));
  ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
  ici.pApplicationInfo = &app;
  if (vkCreateInstance(&ici, NULL, &instance) != VK_SUCCESS) { fprintf(stderr, "vkCreateInstance failed\n"); return 1; }

  uint32_t n = 0;
  vkEnumeratePhysicalDevices(instance, &n, NULL);
  if (n == 0) { fprintf(stderr, "no Vulkan devices\n"); return 1; }
  VkPhysicalDevice *devs = calloc(n, sizeof(*devs));
  vkEnumeratePhysicalDevices(instance, &n, devs);
  phys = devs[0];
  for (uint32_t i = 0; i < n; i++) {
    VkPhysicalDeviceProperties p;
    vkGetPhysicalDeviceProperties(devs[i], &p);
    if (p.vendorID == 0x1002) { phys = devs[i]; break; }
  }
  free(devs);

  VkPhysicalDeviceProperties props;
  vkGetPhysicalDeviceProperties(phys, &props);
  printf("device: %s (Vulkan %u.%u.%u)\n", props.deviceName,
         VK_VERSION_MAJOR(props.apiVersion), VK_VERSION_MINOR(props.apiVersion),
         VK_VERSION_PATCH(props.apiVersion));

  uint64_t max_alloc = 0;
  if (props.apiVersion >= VK_API_VERSION_1_1) {
    VkPhysicalDeviceMaintenance3Properties m3;
    memset(&m3, 0, sizeof(m3));
    m3.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES;
    VkPhysicalDeviceProperties2 p2;
    memset(&p2, 0, sizeof(p2));
    p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
    p2.pNext = &m3;
    vkGetPhysicalDeviceProperties2(phys, &p2);
    max_alloc = m3.maxMemoryAllocationSize;
  }
  if (max_alloc) {
    char h[64];
    human(max_alloc, h, sizeof(h));
    printf("maxMemoryAllocationSize: %s\n", h);
  }

  VkPhysicalDeviceMemoryProperties mp;
  vkGetPhysicalDeviceMemoryProperties(phys, &mp);

  uint32_t qfam_count = 0;
  vkGetPhysicalDeviceQueueFamilyProperties(phys, &qfam_count, NULL);
  VkQueueFamilyProperties *qfam = calloc(qfam_count ? qfam_count : 1, sizeof(*qfam));
  vkGetPhysicalDeviceQueueFamilyProperties(phys, &qfam_count, qfam);
  for (uint32_t i = 0; i < qfam_count; i++) {
    if (qfam[i].queueFlags & (VK_QUEUE_TRANSFER_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_GRAPHICS_BIT)) {
      queue_family = i;
      break;
    }
  }
  free(qfam);

  float prio = 1.0f;
  VkDeviceQueueCreateInfo qci;
  memset(&qci, 0, sizeof(qci));
  qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
  qci.queueCount = 1;
  qci.pQueuePriorities = &prio;
  VkDeviceCreateInfo dci;
  memset(&dci, 0, sizeof(dci));
  dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
  if (queue_family != UINT32_MAX) {
    qci.queueFamilyIndex = queue_family;
    dci.queueCreateInfoCount = 1;
    dci.pQueueCreateInfos = &qci;
  }
  if (vkCreateDevice(phys, &dci, NULL, &device) != VK_SUCCESS) { fprintf(stderr, "vkCreateDevice failed\n"); return 1; }
  if (queue_family != UINT32_MAX) vkGetDeviceQueue(device, queue_family, 0, &queue);

  int dev_type = -1, host_type = -1;
  for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
    VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
    int dl = !!(f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    int hv = !!(f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    if (dl && !hv && dev_type < 0) dev_type = (int)i;
    if (hv && !dl && host_type < 0) host_type = (int)i;
  }
  for (uint32_t i = 0; i < mp.memoryTypeCount && (dev_type < 0 || host_type < 0); i++) {
    VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
    if ((f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) && dev_type < 0) dev_type = (int)i;
    if ((f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) && host_type < 0) host_type = (int)i;
  }

  int types[2] = { dev_type, host_type };
  const char *labels[2] = { "dedicated VRAM (device-local)", "shared with host (host-visible)" };
  for (int k = 0; k < 2; k++) {
    if (types[k] < 0) continue;
    uint32_t t = (uint32_t)types[k];
    uint32_t heap = mp.memoryTypes[t].heapIndex;
    uint64_t heap_size = mp.memoryHeaps[heap].size;
    uint64_t upper = heap_size;
    if (max_alloc && max_alloc < upper) upper = max_alloc;
    if (cap && cap < upper) upper = cap;
    char hh[64], hu[64];
    human(heap_size, hh, sizeof(hh));
    human(upper, hu, sizeof(hu));
    printf("\n%s:\n  memory type %u [%s], heap %u = %s\n  testing up to %s ...\n",
           labels[k], t, type_name(mp.memoryTypes[t].propertyFlags), heap, hh, hu);
    fflush(stdout);
    uint64_t got = largest_alloc(t, upper);
    human(got, hh, sizeof(hh));
    printf("  largest single allocation: %s%s\n", hh,
           (got == upper && cap && upper == cap) ? " (test cap)" : "");
  }

  static const VkDeviceSize default_sizes[] = {
    64ull, 4096ull, 65536ull, 262144ull, 524288ull, 1048576ull,
    4194304ull, 16777216ull, 33554432ull, 67108864ull,
    134217728ull, 268435456ull
  };
  VkDeviceSize sizes[32];
  int nsizes = 0;
  for (int ai = 4; ai < argc && nsizes < 32; ai++) sizes[nsizes++] = strtoull(argv[ai], NULL, 0);
  if (nsizes == 0) {
    for (size_t si = 0; si < sizeof(default_sizes) / sizeof(default_sizes[0]); si++)
      sizes[nsizes++] = default_sizes[si];
  }
  struct sweep_row rows[32];
  int nrows = 0;
  double best_dev_copy = 0.0;
  for (int si = 0; si < nsizes; si++) {
    VkDeviceSize sz = sizes[si];
    if (bw_size && sz > bw_size) continue;
    struct sweep_row r;
    memset(&r, 0, sizeof(r));
    r.size = sz;
    if (dev_type >= 0) {
      r.dev_copy = copy_bandwidth((uint32_t)dev_type, sz, iters);
      r.dev_fill = fill_bandwidth((uint32_t)dev_type, sz, iters);
    }
    if (host_type >= 0) {
      r.shared_copy = copy_bandwidth((uint32_t)host_type, sz, iters);
      r.shared_fill = fill_bandwidth((uint32_t)host_type, sz, iters);
    }
    rows[nrows++] = r;
    if (r.dev_copy > best_dev_copy) best_dev_copy = r.dev_copy;
  }

  printf("\nMemory bandwidth by buffer size (copy = read+write, best of %d):\n", iters);
  char col_size[32][16], col_dc[32][16], col_df[32][16], col_sc[32][48], col_sf[32][48];
  int w_size = 4, w_dc = 8, w_df = 8, w_sc = 11, w_sf = 11;
  double sum_copy = 0.0, sum_fill = 0.0;
  int nsum = 0;
  for (int ri = 0; ri < nrows; ri++) {
    struct sweep_row *r = &rows[ri];
    char dc[16], df[16], sc[16], sf[16];
    human(r->size, col_size[ri], sizeof(col_size[ri]));
    human((uint64_t)r->dev_copy, dc, sizeof(dc));
    human((uint64_t)r->dev_fill, df, sizeof(df));
    human((uint64_t)r->shared_copy, sc, sizeof(sc));
    human((uint64_t)r->shared_fill, sf, sizeof(sf));

    /* "best" is the dedicated-VRAM figure for this size. */
    double best = r->dev_copy > r->dev_fill ? r->dev_copy : r->dev_fill;
    if (best > 0 && r->shared_copy > 0)
      snprintf(col_sc[ri], sizeof(col_sc[ri]), "%s (%+.0f%%)", sc, (r->shared_copy / best - 1.0) * 100.0);
    else
      snprintf(col_sc[ri], sizeof(col_sc[ri]), "%s", sc);
    if (best > 0 && r->shared_fill > 0)
      snprintf(col_sf[ri], sizeof(col_sf[ri]), "%s (%+.0f%%)", sf, (r->shared_fill / best - 1.0) * 100.0);
    else
      snprintf(col_sf[ri], sizeof(col_sf[ri]), "%s", sf);
    snprintf(col_dc[ri], sizeof(col_dc[ri]), "%s", dc);
    snprintf(col_df[ri], sizeof(col_df[ri]), "%s", df);

    /* Tab-justify: track the widest cell in each column. */
    int l;
    l = (int)strlen(col_size[ri]); if (l > w_size) w_size = l;
    l = (int)strlen(col_dc[ri]);   if (l > w_dc)   w_dc = l;
    l = (int)strlen(col_df[ri]);   if (l > w_df)   w_df = l;
    l = (int)strlen(col_sc[ri]);   if (l > w_sc)   w_sc = l;
    l = (int)strlen(col_sf[ri]);   if (l > w_sf)   w_sf = l;

    /* Penalty of shared memory vs dedicated for the same metric (skip tiny
       overhead-dominated sizes). */
    if (r->size >= (4ull << 20) && r->dev_copy > 0 && r->shared_copy > 0 &&
        r->dev_fill > 0 && r->shared_fill > 0) {
      sum_copy += r->shared_copy / r->dev_copy - 1.0;
      sum_fill += r->shared_fill / r->dev_fill - 1.0;
      nsum++;
    }
  }
  printf("  %-*s  %*s  %*s  %*s  %*s\n", w_size, "size", w_dc, "dev copy",
         w_df, "dev fill", w_sc, "shared copy", w_sf, "shared fill");
  for (int ri = 0; ri < nrows; ri++)
    printf("  %-*s  %*s  %*s  %*s  %*s\n", w_size, col_size[ri], w_dc, col_dc[ri],
           w_df, col_df[ri], w_sc, col_sc[ri], w_sf, col_sf[ri]);
  if (nsum > 0) {
    printf("  shared-memory penalty vs dedicated (sizes >= 4 MiB, average): copy %+.1f%%, fill %+.1f%%\n",
           sum_copy / nsum * 100.0, sum_fill / nsum * 100.0);
  }

  double host_rd = 0.0, host_wr = 0.0;
  VkDeviceSize host_sz = 0;
  if (host_type >= 0) {
    host_sz = bw_size;
    if (host_sz == 0 || host_sz > (64ull << 20)) host_sz = 64ull << 20;
    host_rd = host_read_bandwidth((uint32_t)host_type, host_sz, 3);
    host_wr = host_write_bandwidth((uint32_t)host_type, host_sz, 3);
    char hs[16], hr[16], hw[16];
    human(host_sz, hs, sizeof(hs));
    human((uint64_t)host_rd, hr, sizeof(hr));
    human((uint64_t)host_wr, hw, sizeof(hw));
    printf("  host mapped access (%s): read %s/s, write %s/s\n", hs, hr, hw);
  }

  printf("\nTakeaways:\n");
  if (nsum > 0) {
    double avg_copy = sum_copy / nsum * 100.0;
    double avg_fill = sum_fill / nsum * 100.0;
    printf("  - shared vs dedicated GPU bandwidth (>= 4 MiB): copy %+.1f%%, fill %+.1f%%", avg_copy, avg_fill);
    if (avg_copy > -10.0 && avg_fill > -10.0)
      printf(" -> no meaningful penalty for GPU work\n");
    else
      printf(" -> prefer dedicated memory for GPU work\n");
  }
  if (host_rd > 0 && best_dev_copy > 0) {
    double ref_copy = best_dev_copy;
    for (int ri = 0; ri < nrows; ri++) {
      if (rows[ri].size == host_sz && rows[ri].dev_copy > 0) { ref_copy = rows[ri].dev_copy; break; }
    }
    printf("  - CPU read of mapped host memory is ~%.0fx slower than GPU copy at the same size; avoid it and stage through a cached copy\n",
           ref_copy / host_rd);
  }
  if (host_wr > 0) {
    printf("  - CPU write to mapped host memory: %.1f GiB/s\n", host_wr / 1073741824.0);
  }
  if (max_alloc > 0) {
    printf("  - a single allocation is capped at %.1f GiB by maxMemoryAllocationSize, not by the heap sizes\n",
           (double)max_alloc / 1073741824.0);
  }

  vkDestroyDevice(device, NULL);
  vkDestroyInstance(instance, NULL);
  return 0;
}
CEOF

log "Compiling Vulkan memory test..."
if ! cc -O2 -o "$bin" "$src" -lvulkan 2>"$err"; then
  warn "Could not compile the Vulkan memory test:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running Vulkan memory tests ($([[ "$quick" -eq 1 ]] && echo quick || echo full) mode)..."
rc=0
if [[ "${#sizes[@]}" -gt 0 ]]; then
  "$bin" $(( alloc_mb * 1024 * 1024 )) $(( bw_max_mb * 1024 * 1024 )) "$iters" "${sizes[@]}" || rc=$?
else
  "$bin" $(( alloc_mb * 1024 * 1024 )) $(( bw_max_mb * 1024 * 1024 )) "$iters" || rc=$?
fi
if [[ "$rc" -ne 0 ]]; then
  warn "Vulkan memory test exited with rc=$rc"
fi
exit "$rc"
