# Headless Blender / Cycles on GPU pods

The standard inference `start.sh` has an optional Blender provisioning section. Enable it using a pod template environment variable:

```dotenv
ENABLE_BLENDER=true
```

No Blender daemon, additional listening port, or desktop/X server is needed. Frame Studio can use its existing SSH connection to submit background Blender jobs; the ComfyUI tunnel is unchanged. The application and source scenes can remain local.

## NVIDIA runtime

The default installer uses the official Blender 4.5.17 LTS Linux x64 binary, not the distro Blender package. Blender includes its Cycles OptiX integration; do **not** install a different NVIDIA driver, CUDA toolkit or standalone OptiX SDK into an inference container for this purpose.

The pod provider must expose a driver compatible with the GPU and Blender (Blender 4.5 documents driver 535 as the minimum for OptiX; newer GPUs may require newer drivers). CUDA visibility alone does not guarantee the OptiX driver libraries are mounted. Set the container capability variable at **pod creation** if necessary:

```dotenv
NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics
```

Keep any other capabilities already required by the template. Exporting that variable after the container starts does not mount missing libraries. The installer reports the current capability setting and tests both `libcuda.so.1` and `libnvoptix.so.1` inside Blender.

References:
- [Blender Cycles GPU rendering](https://docs.blender.org/manual/en/4.5/render/cycles/gpu_rendering.html)
- [NVIDIA Container Toolkit driver capabilities](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/docker-specialized.html#driver-capabilities)
- [Official Blender 4.5 releases and checksums](https://download.blender.org/release/Blender4.5/)

## Install on an existing pod

No restart of ComfyUI is necessary. Prefer running the GPU smoke test while the inference queue is idle.

```bash
cd /workspace/pod-runtime
git pull --ff-only origin main
bash bin/install_blender.sh
/opt/blender/blender --version
```

An opt-in startup automatically runs this same installer. It downloads and verifies the exact release against Blender's published SHA256, extracts atomically to a versioned directory (default `/opt/blender-4.5.17`), and exposes a stable `/opt/blender/blender` path. It reuses an existing matching installation on subsequent starts, including one baked into an image. It also creates `/usr/local/bin/blender` if not already managed by the operator.

## Verification and diagnostics

The smoke test runs in factory-startup/background mode, discovers OptiX devices, disables CPU devices, and renders/denoises a 64×64 test scene. It must produce a PNG and a success marker before the bootstrap reports GPU readiness.

- `/workspace/logs/blender-install.log`: installation log when called from `start.sh`
- `/workspace/logs/blender-optix.log`: device list, Blender output, or actionable errors
- `/workspace/logs/blender-optix-smoke.png`: result of the latest successful probe (removed before a new probe)

If OptiX cannot initialize, the Blender binary remains installed and the normal pod bootstrap continues. Check the driver, injected libraries, GPU allocation, and available VRAM before retrying. This does not automatically fall back to CPU.

For application jobs, use `/opt/blender/blender --background ...` and configure Cycles to use the desired GPU backend. The smoke test does not modify the user's Blender preferences or scene files.

## Configuration / baking into an image

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_BLENDER` | `false` | Enable the section in standard inference startup |
| `BLENDER_VERSION` | `4.5.17` | Exact upstream release (Linux x64 asset naming) |
| `BLENDER_ROOT` | `/opt/blender` | Stable install path |
| `BLENDER_SHA256` | unset | Optional independently pinned hash; must match upstream manifest for a new download |
| `BLENDER_INSTALL_DEPS` | `true` | Install missing Debian/Ubuntu userspace libraries; no NVIDIA driver packages |
| `BLENDER_BIN_LINK` | `/usr/local/bin/blender` | Optional PATH symlink (empty disables it) |
| `BLENDER_VERIFY_OPTIX` | `true` | Verify GPU rendering; false is useful at image build time |
| `BLENDER_OPTIX_TIMEOUT` | `300` | Maximum GPU probe runtime in seconds |

The binary and userspace dependencies can later be baked into your image without a GPU:

```dockerfile
# after the runtime checkout/helper is present:
RUN BLENDER_VERIFY_OPTIX=false bash /workspace/pod-runtime/bin/install_blender.sh
```

Keep `ENABLE_BLENDER=true` and `BLENDER_VERIFY_OPTIX=true` (the latter is the default) for runtime verification. Existing ComfyUI, VLM, and SplatKit setup is unchanged.
