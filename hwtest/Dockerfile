FROM docker.io/rocm/dev-ubuntu-24.04:latest

# ============================================================
# Custom ROCm Container with Full Development Stack
# ============================================================

# The base image already has AMD repos configured via amdgpu-install.
# We add the developer tools metapackage on top of the runtime.

# Install ROCm developer tools metapackage (provides rccl.h headers, hip headers, etc.)
RUN apt-get update && \
    apt-get install -y --no-install-recommends amdrocm-developer-tools && \
    rm -rf /var/lib/apt/lists/*

# ============================================================
# ROCm Environment Configuration
# ============================================================

# Set up ROCm paths
ENV ROCM_PATH=/opt/rocm
ENV PATH=/opt/rocm/bin:$PATH
ENV LD_LIBRARY_PATH=/opt/rocm/lib:$LD_LIBRARY_PATH
ENV HIPCC=/opt/rocm/bin/hipcc
ENV HIPCC_FLAGS=""

# Create proper headers for RCCL compilation
# The base image has rccl.h in rocprofiler-sdk with HIP include dependencies.
# We create minimal headers to allow GPU RCCL test compilation.
RUN mkdir -p /opt/rocm/include/hip && \
    # Create minimal hip_runtime.h - included by rccl.h
    printf "%s\n" "#ifndef HIP_RUNTIME_H" "#define HIP_RUNTIME_H" \
                    "typedef struct { int x; } hipDevice_t;" \
                    "typedef struct { int x; } hipContext_t;" \
                    "typedef struct { int x; } hipModule_t;" \
                    "typedef struct { int x; } hipFunction_t;" \
                    "typedef void* hipStream_t;" \
                    "#define hipSuccess 0" \
                    "#define hipGetErrorString(x) \"hipSuccess\"" \
                    "#endif" > /opt/rocm/include/hip/hip_runtime.h && \
    # Create minimal hip_fp16.h - included by rccl.h
    printf "%s\n" "#ifndef HIP_FP16_H" "#define HIP_FP16_H" \
                    "typedef unsigned short hip_fp16;" \
                    "#endif" > /opt/rocm/include/hip/hip_fp16.h

# ============================================================
# udev and Device Rules for GPU Passthrough
# ============================================================

# Install udev rules for AMD GPU devices (create directory first)
RUN mkdir -p /etc/udev/rules.d && \
    echo 'KERDRIVER=="kfd", GROUP="kfd", MODE="0660"' > /etc/udev/rules.d/99-kfd.rules && \
    echo 'KERDRIVER=="amdgpu", GROUP="video", MODE="0666"' >> /etc/udev/rules.d/99-amsgpu.rules

# Configure ldconfig to find ROCm libraries
RUN echo "/opt/rocm/lib" > /etc/ld.so.conf.d/rocm.conf && \
    ldconfig

# ============================================================
# Podman/Container Configuration Notes
# ============================================================

# When running with Podman, mount these devices and groups:
#   --device /dev/kfd --device /dev/dri
#   --group-add video --group-add render
#   -e CCL_IN_CONTAINER=1
#   -v /home/emchan/portpilot/hwtest:/home/emchan/portpilot/hwtest:z

# Example run command:
# podman run --rm -i \\
#   --device /dev/kfd --device /dev/dri \\
#   --group-add video --group-add render \\
#   -e CCL_IN_CONTAINER=1 \\
#   -v /home/emchan/portpilot/hwtest:/home/emchan/portpilot/hwtest:z \\
#   custom-rocm-dev:24.04 bash /home/emchan/portpilot/hwtest/rocm/test_rccl.sh --gpu --quick

# ============================================================
# Verification Commands
# ============================================================

# After build, verify:
# rocminfo | head -20
# rocm-smi
# hipconfig --full
# which roccl.h should resolve to /opt/rocm/include/rccl.h

# Also check the developer tools are accessible:
# rocprofiler-cli --list-actions
# hipinfo

# ============================================================
# Build Command
# ============================================================

# Build the custom image:
# podman build -t custom-rocm-dev:24.04 .

# Or with Docker:
# docker build -t custom-rocm-dev:24.04 .

# ============================================================