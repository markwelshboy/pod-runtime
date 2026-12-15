#!/usr/bin/env bash
# Native Spirula/Vulkan runtime for SplatKit World. No Python or NVIDIA driver installs.
set -euo pipefail

log() { printf "[splatkit] %s\n" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# Pin the upstream Linux Vulkan archive and published SHA256 for repeatable pods.
version=2026.11.27
asset="spirula-${version}-ubuntu-vulkan-x86_64.zip"
url="https://github.com/harry7557558/spirula-studio/releases/download/v${version}/${asset}"
sha256=83c15a7e660f583a017f7203f1ae9a1368130f0b807c3764db0bcb7afe74e348
state="${COMFY_STATE:-${COMFY_HOME:-/workspace/ComfyUI}}"
world="${CUSTOM_DIR:-$state/custom_nodes}/ComfyUI-SplatKit-World"
root="${SPLATKIT_SPIRULA_ROOT:-$state/tools/spirula}"
prefix="$root/$version"
logs="${COMFY_LOGS:-/workspace/logs}"

[[ "$(uname -s)" == Linux && "$(uname -m)" == x86_64 ]] || die "Linux x86_64 required."
[[ -f "$world/trainer.py" ]] || die "SplatKit World node pack missing: $world (enable custom node installation)."
mkdir -p "$root" "$logs"

# Install only missing userspace packages. Never install a kernel/host NVIDIA driver.
packages=(libvulkan1 vulkan-tools unzip libgl1 libopengl0 libglfw3 libx11-6 libxrandr2 libxi6 libxcursor1 libxinerama1 libgomp1)
missing=()
for pkg in "${packages[@]}"; do
  if [[ "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)" != "install ok installed" ]]; then
    missing+=("$pkg")
  fi
done
if ((${#missing[@]})); then
  [[ "$(id -u)" == 0 ]] || die "Root required to install missing packages: ${missing[*]}"
  log "Installing missing OS packages: ${missing[*]}"
  apt-get update -o Acquire::Retries=2
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
fi

# Probe the real GPU, not merely the presence of libvulkan or a CPU Vulkan ICD.
runtime_dir="$(mktemp -d)"
stage=""
cleanup() { rm -rf -- "$runtime_dir"; if [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi; }
trap cleanup EXIT
export XDG_RUNTIME_DIR="$runtime_dir"
if ! timeout 30 vulkaninfo --summary >"$logs/splatkit-vulkan.log" 2>&1; then
  die "Vulkan probe failed; inspect $logs/splatkit-vulkan.log. Host must expose NVIDIA graphics capability and ICD."
fi
if ! grep -Eiq "vendorID[[:space:]]*=[[:space:]]*0x10de" "$logs/splatkit-vulkan.log"; then
  die "No NVIDIA Vulkan physical device (CPU Vulkan is not sufficient). See $logs/splatkit-vulkan.log; recreate pod with graphics capability."
fi
grep -E "deviceName|deviceType|vendorID" "$logs/splatkit-vulkan.log" || true

# Cache the complete release outside custom_nodes so node updates do not erase it.
# Verify the release checksum before extracting and publish only a complete install.
exe=""
if [[ -f "$prefix/.archive-sha256" && "$(cat "$prefix/.archive-sha256")" == "$sha256" ]]; then
  exe="$(find "$prefix" -type f -name spirula -print -quit)"
fi
if [[ -z "$exe" || ! -x "$exe" ]]; then
  [[ ! -e "$prefix" ]] || die "Incomplete or unrecognized install at $prefix; move it aside and rerun."
  stage="$(mktemp -d "$root/.install.XXXXXX")"
  log "Downloading Spirula v$version"
  curl -fL --retry 3 --connect-timeout 20 --max-time 600 "$url" -o "$stage/$asset"
  printf "%s  %s\n" "$sha256" "$stage/$asset" | sha256sum -c -
  mkdir "$stage/release"
  unzip -q "$stage/$asset" -d "$stage/release"
  exe="$(find "$stage/release" -type f -name spirula -print -quit)"
  [[ -n "$exe" ]] || die "No spirula binary in release archive."
  chmod +x "$exe"
  printf "%s\n" "$sha256" > "$stage/release/.archive-sha256"
  mv -T "$stage/release" "$prefix"
  exe="$(find "$prefix" -type f -name spirula -print -quit)"
fi
[[ -x "$exe" ]] || die "Spirula executable missing."
# Diagnose dynamic linker failures before attempting the native CLI.
ldd_log="$logs/splatkit-spirula-ldd.log"
if ldd "$exe" >"$ldd_log" 2>&1; then
  if grep -E "=>[[:space:]]*not found" "$ldd_log" >&2; then
    die "Spirula has unresolved shared libraries; inspect $ldd_log."
  fi
else
  rc=$?
  cat "$ldd_log" >&2
  die "Spirula dependency inspection failed (exit $rc); inspect $ldd_log."
fi
if timeout 30 "$exe" --help >"$logs/splatkit-spirula.log" 2>&1; then
  log "Spirula CLI smoke test passed."
else
  rc=$?
  cat "$logs/splatkit-spirula.log" >&2
  die "Spirula CLI smoke test failed (exit $rc); inspect $logs/splatkit-spirula.log."
fi

# Upstream trainer discovers bin/**/spirula on demand, even after ComfyUI starts.
# Keep an explicit operator-installed executable intact.
mkdir -p "$world/bin"
link="$world/bin/spirula"
if [[ -e "$link" && ! -L "$link" ]]; then
  die "Manual binary already exists at $link; refusing to overwrite it. Move it aside or use it explicitly."
fi
ln -sfn "$exe" "$link"
log "Spirula v$version ready: $link -> $exe"
log "NVIDIA Vulkan device verified; CLI help passed (training not yet tested)."
