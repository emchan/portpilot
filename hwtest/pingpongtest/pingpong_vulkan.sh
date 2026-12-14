#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Ping-pong (host <-> device) test through Vulkan, working on discrete and
# integrated GPUs from any vendor (NVIDIA, AMD, Intel).
# Vulkan has no managed memory, so the ping-pong is a pair of buffer copies:
# device-local buffer -> host-visible buffer (d2h) and back (h2d), each one
# submitted and waited on, best of N.
# - Prints one machine-readable row per size:
#     pingpong copy <size_bytes> <h2d_gib_s> <d2h_gib_s> <h2d_ms> <d2h_ms>
#
# Usage: bash ./pingpong_vulkan.sh [--quick]
#   --quick : one 256 MiB size (default sizes: 64 256 1024 MiB)
#
# Env:
#   PP_SIZES_MB  space-separated sizes in MiB (overrides the defaults)
#   PP_ITERS     iterations per direction (default 5)
#   PP_VK_DEVICE physical device index to use (default 0)
#   CC           C compiler (default cc)
#   VK_ICD_FILENAMES / VK_DRIVER_FILES
#                override the Vulkan ICD, e.g. to pick the integrated GPU
#
# Requires: a C compiler, the Vulkan headers and a Vulkan loader/ICD.

warn() { printf '\n[WARN] %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

quick=0
case "${1:-}" in
  --quick) quick=1 ;;
  "") ;;
  *) warn "Unknown argument '$1' (ignoring; use --quick for a fast run)" ;;
esac

iters="${PP_ITERS:-5}"
[[ "$iters" =~ ^[0-9]+$ ]] && (( iters > 0 )) || iters=5

if [[ -n "${PP_SIZES_MB:-}" ]]; then
  # shellcheck disable=SC2206
  sizes=(${PP_SIZES_MB})
elif [[ "$quick" -eq 1 ]]; then
  sizes=(256)
else
  sizes=(64 256 1024)
fi
for s in "${sizes[@]}"; do
  [[ "$s" =~ ^[0-9]+$ ]] || { warn "invalid size '$s' in PP_SIZES_MB"; exit 1; }
done

cc_bin="${CC:-cc}"
if ! have_cmd "$cc_bin"; then
  warn "No C compiler ($cc_bin) found; cannot run Vulkan ping-pong tests."
  exit 1
fi
if [[ ! -e /usr/include/vulkan/vulkan.h ]]; then
  warn "Vulkan headers not found (/usr/include/vulkan/vulkan.h)."
  exit 1
fi

src="$(mktemp "${TMPDIR:-/tmp}/ppvk.XXXXXX.c")"
bin="${src%.c}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'VKEOF'
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_sec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

#define VK_CHECK(x) do { VkResult _r = (x); if (_r != VK_SUCCESS) { \
  fprintf(stderr, "Vulkan error %d at %s:%d\n", _r, __FILE__, __LINE__); exit(1); } } while (0)

static uint32_t pick_memory_type(VkPhysicalDevice pd, uint32_t bits,
                                 VkMemoryPropertyFlags want, VkMemoryPropertyFlags avoid) {
  VkPhysicalDeviceMemoryProperties mp;
  vkGetPhysicalDeviceMemoryProperties(pd, &mp);
  for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
    VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
    if ((bits & (1u << i)) && (f & want) == want && (avoid == 0 || !(f & avoid)))
      return i;
  }
  for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
    if (bits & (1u << i)) return i;
  return 0;
}

int main(int argc, char **argv) {
  int iters = (argc > 1) ? atoi(argv[1]) : 5;
  if (iters < 1) iters = 1;
  int dev_index = getenv("PP_VK_DEVICE") ? atoi(getenv("PP_VK_DEVICE")) : 0;

  VkApplicationInfo app = {0};
  app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
  app.pApplicationName = "pingpong";
  app.apiVersion = VK_API_VERSION_1_0;
  VkInstanceCreateInfo ici = {0};
  ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
  ici.pApplicationInfo = &app;
  VkInstance inst;
  VK_CHECK(vkCreateInstance(&ici, NULL, &inst));

  uint32_t ndev = 0;
  VK_CHECK(vkEnumeratePhysicalDevices(inst, &ndev, NULL));
  if (ndev == 0) { fprintf(stderr, "no Vulkan devices\n"); return 1; }
  VkPhysicalDevice *devs = calloc(ndev, sizeof(*devs));
  VK_CHECK(vkEnumeratePhysicalDevices(inst, &ndev, devs));
  if ((uint32_t)dev_index >= ndev) dev_index = 0;
  VkPhysicalDevice pd = devs[dev_index];

  VkPhysicalDeviceProperties props;
  vkGetPhysicalDeviceProperties(pd, &props);
  printf("device: %s (Vulkan %u.%u.%u)\n", props.deviceName,
         VK_VERSION_MAJOR(props.apiVersion), VK_VERSION_MINOR(props.apiVersion),
         VK_VERSION_PATCH(props.apiVersion));

  uint32_t nq = 0;
  vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
  VkQueueFamilyProperties *qs = calloc(nq, sizeof(*qs));
  vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qs);
  uint32_t family = UINT32_MAX;
  for (uint32_t i = 0; i < nq; i++)
    if (qs[i].queueFlags & (VK_QUEUE_TRANSFER_BIT | VK_QUEUE_GRAPHICS_BIT)) { family = i; break; }
  if (family == UINT32_MAX) { fprintf(stderr, "no transfer queue\n"); return 1; }
  free(qs);

  float prio = 1.0f;
  VkDeviceQueueCreateInfo qci = {0};
  qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
  qci.queueFamilyIndex = family;
  qci.queueCount = 1;
  qci.pQueuePriorities = &prio;
  VkDeviceCreateInfo dci = {0};
  dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
  dci.queueCreateInfoCount = 1;
  dci.pQueueCreateInfos = &qci;
  VkDevice dev;
  VK_CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
  VkQueue queue;
  vkGetDeviceQueue(dev, family, 0, &queue);

  VkCommandPoolCreateInfo pci = {0};
  pci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
  pci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
  pci.queueFamilyIndex = family;
  VkCommandPool pool;
  VK_CHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
  VkCommandBufferAllocateInfo cbi = {0};
  cbi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
  cbi.commandPool = pool;
  cbi.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
  cbi.commandBufferCount = 1;
  VkCommandBuffer cmd;
  VK_CHECK(vkAllocateCommandBuffers(dev, &cbi, &cmd));
  VkFenceCreateInfo fci = {0};
  fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
  VkFence fence;
  VK_CHECK(vkCreateFence(dev, &fci, NULL, &fence));

  for (int ai = 2; ai < argc; ai++) {
    size_t mib = strtoull(argv[ai], NULL, 0);
    size_t bytes = mib << 20;
    double gib = (double)bytes / (1024.0 * 1024.0 * 1024.0);

    VkBufferCreateInfo bci = {0};
    bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bci.size = bytes;
    bci.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    VkBuffer devbuf, hostbuf;
    VkDeviceMemory devmem, hostmem;
    VkMemoryRequirements req;
    VkMemoryAllocateInfo ai = {0};
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;

    VK_CHECK(vkCreateBuffer(dev, &bci, NULL, &devbuf));
    vkGetBufferMemoryRequirements(dev, devbuf, &req);
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = pick_memory_type(pd, req.memoryTypeBits,
                                          VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0);
    VK_CHECK(vkAllocateMemory(dev, &ai, NULL, &devmem));
    VK_CHECK(vkBindBufferMemory(dev, devbuf, devmem, 0));

    VK_CHECK(vkCreateBuffer(dev, &bci, NULL, &hostbuf));
    vkGetBufferMemoryRequirements(dev, hostbuf, &req);
    ai.allocationSize = req.size;
    /* Integrated GPUs expose the only host-visible type as DEVICE_LOCAL too,
       so do not exclude it here. */
    ai.memoryTypeIndex = pick_memory_type(pd, req.memoryTypeBits,
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0);
    VK_CHECK(vkAllocateMemory(dev, &ai, NULL, &hostmem));
    VK_CHECK(vkBindBufferMemory(dev, hostbuf, hostmem, 0));
    void *mapped = NULL;
    VK_CHECK(vkMapMemory(dev, hostmem, 0, VK_WHOLE_SIZE, 0, &mapped));
    memset(mapped, 0x5a, bytes);

    double best_h2d = 1e30, best_d2h = 1e30;
    for (int it = 0; it < iters + 1; it++) { /* first pass is warm-up */
      VkCommandBufferBeginInfo bi = {0};
      bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
      VkBufferCopy region = {0, 0, bytes};
      VkSubmitInfo si = {0};
      si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
      si.commandBufferCount = 1;
      si.pCommandBuffers = &cmd;

      double t0 = now_sec();
      VK_CHECK(vkBeginCommandBuffer(cmd, &bi));
      vkCmdCopyBuffer(cmd, devbuf, hostbuf, 1, &region);
      VK_CHECK(vkEndCommandBuffer(cmd));
      VK_CHECK(vkQueueSubmit(queue, 1, &si, fence));
      VK_CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));
      VK_CHECK(vkResetFences(dev, 1, &fence));
      double t1 = now_sec();

      double t2 = now_sec();
      VK_CHECK(vkBeginCommandBuffer(cmd, &bi));
      vkCmdCopyBuffer(cmd, hostbuf, devbuf, 1, &region);
      VK_CHECK(vkEndCommandBuffer(cmd));
      VK_CHECK(vkQueueSubmit(queue, 1, &si, fence));
      VK_CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));
      VK_CHECK(vkResetFences(dev, 1, &fence));
      double t3 = now_sec();

      if (it > 0) {
        if (t1 - t0 < best_d2h) best_d2h = t1 - t0;
        if (t3 - t2 < best_h2d) best_h2d = t3 - t2;
      }
    }
    printf("pingpong copy %zu %.2f %.2f %.2f %.2f\n", bytes,
           gib / best_h2d, gib / best_d2h, best_h2d * 1e3, best_d2h * 1e3);

    vkUnmapMemory(dev, hostmem);
    vkDestroyBuffer(dev, hostbuf, NULL);
    vkFreeMemory(dev, hostmem, NULL);
    vkDestroyBuffer(dev, devbuf, NULL);
    vkFreeMemory(dev, devmem, NULL);
  }

  vkDestroyFence(dev, fence, NULL);
  vkDestroyCommandPool(dev, pool, NULL);
  vkDestroyDevice(dev, NULL);
  free(devs);
  vkDestroyInstance(inst, NULL);
  return 0;
}
VKEOF

log "Compiling Vulkan ping-pong test..."
if ! "$cc_bin" -O2 -o "$bin" "$src" -lvulkan 2>"$err"; then
  warn "Could not compile the Vulkan ping-pong test:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running Vulkan ping-pong test ($([[ "$quick" -eq 1 ]] && echo quick || echo full) mode, ${iters} iters)..."
rc=0
"$bin" "$iters" "${sizes[@]}" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  warn "Vulkan ping-pong test exited with rc=$rc"
fi
exit "$rc"
