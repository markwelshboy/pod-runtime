#!/usr/bin/env bash
# Official Blender Linux build + headless Cycles/OptiX smoke test.
# The pod's NVIDIA runtime supplies the driver libraries; never install host drivers here.
set -euo pipefail

log() { printf '[blender] %s\n' "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

version="${BLENDER_VERSION:-4.5.17}"
root="${BLENDER_ROOT:-/opt/blender}"
root="${root%/}"
logs="${COMFY_LOGS:-/workspace/logs}"
bin_link="${BLENDER_BIN_LINK-/usr/local/bin/blender}"
verify="${BLENDER_VERIFY_OPTIX:-true}"
probe_timeout="${BLENDER_OPTIX_TIMEOUT:-300}"
[[ "$(uname -s)" == Linux && "$(uname -m)" == x86_64 ]] || die "Linux x86_64 required."
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "BLENDER_VERSION must be an exact X.Y.Z release."
[[ "$root" == /* && -n "$root" ]] || die "BLENDER_ROOT must be an absolute non-root path."
[[ "$verify" == true || "$verify" == false ]] || die "BLENDER_VERIFY_OPTIX must be true or false."
[[ "$probe_timeout" =~ ^[1-9][0-9]*$ ]] || die "BLENDER_OPTIX_TIMEOUT must be a positive number of seconds."
series="${version%.*}"
prefix="$root-$version"
asset="blender-$version-linux-x64.tar.xz"
base="https://download.blender.org/release/Blender$series"
mkdir -p "$(dirname "$root")" "$logs"
# Serialize installation, including smoke tests, on the same pod.
exec 9>"$root.install.lock"
flock -w 600 9 || die "Could not acquire Blender installer lock."
stage=""
probe=""
cleanup() {
  [[ -z "$stage" ]] || rm -rf -- "$stage"
  [[ -z "$probe" ]] || rm -rf -- "$probe"
}
trap cleanup EXIT

if [[ "${BLENDER_INSTALL_DEPS:-true}" == true ]]; then
  # GL/EGL are userspace loaders, not NVIDIA driver packages. Headless Blender
  # still links against a number of display libraries.
  packages=(ca-certificates curl xz-utils libx11-6 libxext6 libxi6 libxrender1
    libxxf86vm1 libxfixes3 libxrandr2 libxkbcommon0 libsm6 libice6 libgl1
    libegl1 libopengl0 libgomp1 libfontconfig1 libdbus-1-3)
  missing=()
  for pkg in "${packages[@]}"; do
    if [[ "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)" != "install ok installed" ]]; then
      missing+=("$pkg")
    fi
  done
  if ((${#missing[@]})); then
    [[ "$(id -u)" == 0 ]] || die "Root required to install packages: ${missing[*]}"
    log "Installing missing userspace packages: ${missing[*]}"
    timeout --kill-after=30s 600s apt-get update -o Acquire::Retries=2
    DEBIAN_FRONTEND=noninteractive timeout --kill-after=30s 600s apt-get install -y --no-install-recommends "${missing[@]}"
  fi
fi

check_version() {
  local executable="$1" reported first_line rc
  [[ -x "$executable" ]] || return 1
  if reported="$(timeout --kill-after=5s 30s "$executable" --version)"; then
    first_line="${reported%%$'\n'*}"
    # Official LTS builds append " LTS" to the numeric version.
    if [[ "$first_line" == "Blender $version" || "$first_line" == "Blender $version LTS" ]]; then
      return 0
    fi
    log "Version check for $executable: expected Blender $version (optional LTS), got ${first_line:-<empty output>}." >&2
  else
    rc=$?
    log "Version check failed for $executable (exit $rc)." >&2
    [[ -z "$reported" ]] || printf '%s\n' "$reported" >&2
  fi
  return 1
}

if check_version "$root/blender"; then
  log "Reusing Blender $version at $root (including image-baked installs)."
else
  # Never overwrite an existing operator-managed directory.
  if [[ -e "$root" && ! -L "$root" ]]; then
    die "Existing $root does not contain Blender $version; move it aside or set BLENDER_VERSION/BLENDER_ROOT."
  fi
  if [[ -e "$prefix" || -L "$prefix" ]]; then
    check_version "$prefix/blender" || die "Incomplete/mismatched installation at $prefix; move it aside and rerun."
    log "Reusing Blender $version at $prefix."
  else
    stage="$(mktemp -d "$(dirname "$root")/.blender-install.XXXXXX")"
    log "Downloading official Blender $version Linux x64 (~360 MiB)."
    curl_args=(--fail --location --retry 3 --connect-timeout 20 --proto '=https' --proto-redir '=https')
    # Check the exact archive against Blender's published SHA256 manifest.
    curl "${curl_args[@]}" --max-time 120 "$base/blender-$version.sha256" -o "$stage/sha256"
    checksum="$(awk -v asset="$asset" '$2 == asset || $2 == "*" asset {print $1}' "$stage/sha256")"
    [[ "$checksum" =~ ^[[:xdigit:]]{64}$ ]] || die "Missing/ambiguous SHA256 for $asset."
    if [[ -n "${BLENDER_SHA256:-}" && "${BLENDER_SHA256,,}" != "${checksum,,}" ]]; then
      die "Published checksum differs from BLENDER_SHA256."
    fi
    curl "${curl_args[@]}" --max-time 900 "$base/$asset" -o "$stage/$asset"
    printf '%s  %s\n' "$checksum" "$stage/$asset" | sha256sum -c -
    mkdir "$stage/release"
    tar -xJf "$stage/$asset" --strip-components=1 -C "$stage/release"
    check_version "$stage/release/blender" || die "Extracted Blender could not run or is the wrong version."
    printf '%s\n' "$checksum" > "$stage/release/.archive-sha256"
    mv -T "$stage/release" "$prefix"
  fi
  ln -sfnT "$prefix" "$root"
fi

exe="$root/blender"
check_version "$exe" || die "Blender version check failed at $exe."
# Preserve any separate operator-installed Blender on PATH.
if [[ -n "$bin_link" ]]; then
  if [[ -e "$bin_link" || -L "$bin_link" ]]; then
    if [[ "$(readlink -f "$bin_link" || true)" != "$(readlink -f "$exe")" ]]; then
      log "Preserving existing $bin_link; use $exe explicitly."
    fi
  else
    mkdir -p "$(dirname "$bin_link")"
    ln -s "$exe" "$bin_link"
  fi
fi
log "Blender $version installed: $exe"

if [[ "$verify" == false ]]; then
  log "OptiX test skipped (BLENDER_VERIFY_OPTIX=false); GPU readiness not verified."
  exit 0
fi

# Use the actual Blender process to load the NVIDIA libraries, discover OptiX
# devices, and render a small PNG with CPU explicitly disabled. No X server.
# A successful nvidia-smi alone does not prove that OptiX works.
log "Checking headless Cycles/OptiX (NVIDIA_DRIVER_CAPABILITIES=${NVIDIA_DRIVER_CAPABILITIES:-unset})."
if command -v nvidia-smi >/dev/null 2>&1; then
  timeout 15 nvidia-smi --query-gpu=name,driver_version,memory.free --format=csv || true
fi
probe="$(mktemp -d)"
cat > "$probe/smoke.py" <<'PY'
import bpy
import ctypes
import os
from pathlib import Path

for lib in ("libcuda.so.1", "libnvoptix.so.1"):
    ctypes.CDLL(lib)
    print("Loaded", lib, flush=True)

prefs = bpy.context.preferences.addons["cycles"].preferences
prefs.compute_device_type = "OPTIX"
prefs.refresh_devices()
devices = [d for d in prefs.devices if d.type == "OPTIX"]
if not devices:
    raise RuntimeError("No OptiX-capable device visible to Cycles")
for d in prefs.devices:
    d.use = d.type == "OPTIX"
    print(f"Cycles device: {d.name} ({d.type}) enabled={d.use}", flush=True)

scene = bpy.context.scene
scene.render.engine = "CYCLES"
scene.cycles.device = "GPU"
scene.cycles.samples = 2
scene.cycles.use_denoising = True
scene.cycles.denoiser = "OPTIX"
scene.render.resolution_x = 64
scene.render.resolution_y = 64
scene.render.resolution_percentage = 100
scene.render.image_settings.file_format = "PNG"
output = Path(os.environ["BLENDER_SMOKE_OUTPUT"])
scene.render.filepath = str(output)
bpy.ops.render.render(write_still=True)
if not output.is_file() or output.stat().st_size == 0:
    raise RuntimeError("Cycles did not create the smoke-test image")
print("OPTIX_SMOKE_OK", flush=True)
PY

# Clear stale result so a failed probe never leaves an apparent success image.
rm -f -- "$logs/blender-optix-smoke.png"
if BLENDER_SMOKE_OUTPUT="$probe/smoke.png" timeout --kill-after=15s "${probe_timeout}s" \
    "$exe" --background --factory-startup --python-exit-code 1 \
    --python "$probe/smoke.py" >"$logs/blender-optix.log" 2>&1 &&
    grep -qx OPTIX_SMOKE_OK "$logs/blender-optix.log" &&
    [[ -s "$probe/smoke.png" ]]; then
  cp "$probe/smoke.png" "$logs/blender-optix-smoke.png"
  grep -E 'Loaded lib|Cycles device:|OPTIX_SMOKE_OK' "$logs/blender-optix.log"
  log "Cycles OptiX GPU render and denoise passed: $logs/blender-optix-smoke.png"
else
  tail -n 60 "$logs/blender-optix.log" >&2 || true
  die "Blender installed, but OptiX test failed. See $logs/blender-optix.log. Check GPU/VRAM and host driver compatibility; if driver libraries are missing, recreate the pod with compute,utility,graphics (preserve any other required NVIDIA_DRIVER_CAPABILITIES). An export inside a running pod cannot mount them."
fi
