#!/usr/bin/env bash
# Build the native T3 Code bundle from a t3code-docker checkout, the way its
# Dockerfile builds the browser image, but onto a plain Debian system instead
# of into an image. Run it as root on a throwaway Debian (CI uses a
# debian:<codename> job container): it installs into the real paths
# (/opt/t3, /usr/local/...) so every absolute path the image relies on holds,
# then packs those paths into one tarball.
#
#   build-bundle.sh SOURCE OUT
#
# SOURCE  a t3code-docker checkout
# OUT     where t3code-native-<codename>-<arch>.tar.gz and its .sha256 go
#
# Environment:
#   BUNDLE_TAG      the release tag stamped into the bundle (required)
#   RUNTIME_DIR     an already built patched T3 runtime (the directory
#                   build-t3-runtime.mjs writes); built here when unset
#   NODE24_VERSION  the Node 24 release for T3's own Node (default: newest 24.x)
#   RUNTIME_ONLY    1 stops after building the runtime and packs it as
#                   OUT/runtime-<arch>.tar.gz (shared by every Debian build)
#   SOURCE_SHA      the t3code-docker commit, when SOURCE is not a git checkout
#   CATALOGUE_STUB  1 writes an empty optional-services catalogue instead of
#                   resolving SSH, Tailscale and Cloudflare Tunnel (tests only)
set -Eeuo pipefail
umask 022

src=$(cd -- "${1:?SOURCE}" && pwd)
out=$(mkdir -p -- "${2:?OUT}" && cd -- "$2" && pwd)
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
: "${BUNDLE_TAG:?Set BUNDLE_TAG}"
work=$(mktemp -d /tmp/t3-bundle.XXXXXX)
trap 'rm -rf "$work"' EXIT

log() { printf '[bundle] %s\n' "$*" >&2; }
fail() { printf '[bundle] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID == 0 ]] || fail 'Run as root on a throwaway Debian system.'
. /etc/os-release
codename=${VERSION_CODENAME:?}
[[ $ID == debian ]] || fail "Build on Debian, not $ID."
arch=$(dpkg --print-architecture)
case $arch in amd64) node_arch=x64 ;; arm64) node_arch=arm64 ;; *) fail "No build for $arch." ;; esac
[[ -f $src/Dockerfile && -d $src/docker/runtime ]] || fail "$src is not a t3code-docker checkout."
# Natively, the internal ports must stay on 127.0.0.1 behind the Access proxy.
grep -q T3_SETUP_HOST "$src/docker/setup/server.mjs" && grep -q T3_SINGLE_PORT_HOST "$src/docker/router/server.mjs" &&
  grep -q ACCESS_LISTEN_HOST "$src/denby/access.mjs" || fail 'This t3code-docker commit cannot bind its ports to 127.0.0.1.'
dockerfile_arg() { sed -n "s/^ARG $1=//p" "$src/Dockerfile" | head -n 1; }

export DEBIAN_FRONTEND=noninteractive
log "Debian $codename/$arch, building $BUNDLE_TAG from $(git -C "$src" rev-parse --short HEAD 2> /dev/null || echo "$src")"
apt-get -o Acquire::Retries=8 update
apt-get install -y --no-install-recommends ca-certificates curl git build-essential python3 xz-utils jq rsync gzip

# --- Node 24: T3's own Node (the image's node:24 base) ---------------------
fetch_node() { # fetch_node VERSION DEST
  local version=$1 dest=$2 name="node-v$1-linux-$node_arch.tar.xz"
  curl -fsSL --retry 4 -o "$work/$name" "https://nodejs.org/dist/v$version/$name"
  curl -fsSL --retry 4 -o "$work/SHASUMS256-$version.txt" "https://nodejs.org/dist/v$version/SHASUMS256.txt"
  (cd "$work" && grep " $name\$" "SHASUMS256-$version.txt" | sha256sum -c - > /dev/null) || fail "Node $version failed its checksum."
  mkdir -p "$dest" && tar -xJf "$work/$name" -C "$dest" --strip-components=1 --no-same-owner
}
node24=${NODE24_VERSION:-$(curl -fsSL --retry 4 https://nodejs.org/dist/index.json |
  jq -r '[.[] | select(.version | startswith("v24."))][0].version | ltrimstr("v")')}
[[ $node24 =~ ^24\.[0-9]+\.[0-9]+$ ]] || fail 'Could not find the newest Node 24 release.'
log "Node $node24"
fetch_node "$node24" "$work/node24"
for dir in bin include lib share; do
  [[ -d $work/node24/$dir ]] && cp -a "$work/node24/$dir" /usr/local/
done
rm -rf /usr/local/share/doc/node /usr/local/share/man/man1/node.1 /usr/local/share/systemtap
/usr/local/bin/node --version > /dev/null

# --- the patched T3 runtime ----------------------------------------------------
t3_version=$(dockerfile_arg T3_VERSION)
[[ $t3_version =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || fail 'The Dockerfile pins no T3_VERSION.'
if [[ -z ${RUNTIME_DIR:-} ]]; then
  build_node=$(dockerfile_arg T3_BUILD_NODE_IMAGE); build_node=${build_node#node:}; build_node=${build_node%%-*}
  [[ $build_node =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'The Dockerfile pins no T3 build Node.'
  log "building T3 Code $t3_version with Node $build_node"
  fetch_node "$build_node" "$work/node-build"
  (export PATH="$work/node-build/bin:$PATH" npm_config_store_dir=/var/cache/pnpm
   corepack enable --install-directory "$work/node-build/bin"
   node "$src/scripts/build-t3-runtime.mjs" "$t3_version" "$node_arch" "$work/runtime")
  RUNTIME_DIR=$work/runtime
fi
[[ -x $RUNTIME_DIR/t3 ]] || fail "$RUNTIME_DIR holds no T3 runtime."
if [[ ${RUNTIME_ONLY:-0} == 1 ]]; then
  tar --owner=0 --group=0 -C "$RUNTIME_DIR" -czf "$out/runtime-$node_arch.tar.gz" .
  log "$out/runtime-$node_arch.tar.gz"
  exit 0
fi

# --- the image's own files, at the paths the image uses --------------------------
log 'installing T3 Code infrastructure'
rm -rf /opt/t3 /opt/t3-runtime /opt/t3-harness /opt/t3-provider /opt/t3-setup /opt/t3-services /opt/t3-router \
  /opt/t3-mcp /opt/mise /opt/examples /usr/local/lib/t3code /usr/local/share/t3-client /usr/local/lib/t3-agents \
  /usr/local/lib/t3-node-runtime /etc/mise
cp -a "$RUNTIME_DIR" /opt/t3
chown -R root:root /opt/t3 && chmod -R go-w /opt/t3
cp -a "$src/docker/runtime" /opt/t3-runtime
install -d /usr/local/lib/t3code /usr/local/libexec
install -m 0755 "$src/docker/entrypoint.sh" /usr/local/bin/entrypoint.sh
install -m 0755 "$src/docker/run-t3.sh" /usr/local/lib/t3code/run-t3.sh
cp -a "$src/docker/bin/." /usr/local/bin/
cp -a "$src/docker/lib/." /usr/local/lib/t3code/
cp -a "$src/docker/harness" /opt/t3-harness
install -d /usr/local/lib/t3-node-runtime
for command in node npm npx; do ln -s /usr/local/bin/t3-node-runtime "/usr/local/lib/t3-node-runtime/$command"; done
cp -a "$src/docker/provider-integration" /opt/t3-provider
cp -a "$src/docker/setup" /opt/t3-setup
cp -a "$src/docker/services" /opt/t3-services
cc -std=c11 -Wall -Wextra -Werror -O2 /opt/t3-services/process.c -o /usr/local/libexec/t3-service-process
cp -a "$src/docker/router" /opt/t3-router
cp -a "$src/examples" /opt/examples
cp -a "$src/docker/t3-client" /usr/local/share/t3-client
T3_INFRA_PREFIX=/opt/t3 /usr/local/bin/node /usr/local/share/t3-client/patch.mjs
chmod +x /usr/local/bin/entrypoint.sh /usr/local/lib/t3code/run-t3.sh /usr/local/bin/t3-* /usr/local/bin/cloudflared \
  /opt/t3-setup/credentials/askpass.sh
ln -sfn t3-admin /usr/local/bin/t3
install -d /usr/local/lib/t3-agents
for agent in claude codex opencode grok cursor-agent muse; do
  ln -sfn /usr/local/bin/t3-agent "/usr/local/lib/t3-agents/$agent"
done
install -D -m 0644 "$src/docker/user-env.sh" /etc/profile.d/t3-user-env.sh

# Optional services (SSH, Tailscale, Cloudflare Tunnel): exact payloads for
# this Debian release, resolved from its authenticated apt indexes. A package
# the release does not carry (trixie's libwtmpdb0 on bookworm) is left out.
if [[ ${CATALOGUE_STUB:-0} == 1 ]]; then
  printf '{"schema":1,"revision":1,"arch":"%s","baseline":"debian-%s","trust":"image-pinned","services":{}}\n' \
    "$arch" "$codename" > /opt/t3-services/catalogue.json
else
  sed -e "s/\"debian-trixie\"/\"debian-$codename\"/" "$src/scripts/service-catalogue.mjs" > "$work/catalogue.mjs"
  available=()
  for name in openssh-server libwrap0 libwtmpdb0 libtalloc2; do
    apt-cache show --no-all-versions "$name" > /dev/null 2>&1 && available+=("\"$name\"")
  done
  list=$(IFS=,; echo "${available[*]}")
  sed -i -E "s/for \(const name of \[[^]]*\]\)/for (const name of [$list])/" "$work/catalogue.mjs"
  grep -q "for (const name of \[$list\])" "$work/catalogue.mjs" || fail 'The optional-service catalogue script changed shape.'
  /usr/local/bin/node "$work/catalogue.mjs" /opt/t3-services/catalogue.json \
    "$(dockerfile_arg TAILSCALE_VERSION)" "$(dockerfile_arg CLOUDFLARED_VERSION)"
fi

# mise, pinned and checksum-verified as in the image.
mise_version=$(dockerfile_arg MISE_VERSION)
case $arch in amd64) mise_arch=x64 ;; arm64) mise_arch=arm64 ;; esac
asset="mise-v${mise_version}-linux-${mise_arch}"
curl -fsSL --retry 4 -o "$work/mise" "https://github.com/jdx/mise/releases/download/v${mise_version}/${asset}"
checksum=$(awk -v asset="$asset" '$2 == asset { print $1 }' "$src/docker/mise/SHA256SUMS")
[[ -n $checksum ]] || fail "No checksum for $asset."
echo "$checksum  $work/mise" | sha256sum -c - > /dev/null || fail 'mise failed its checksum.'
install -m 0755 "$work/mise" /usr/local/bin/mise
cp -a "$src/docker/mise" /opt/mise
install -D -m 0644 /opt/mise/config.toml /etc/mise/config.toml
/usr/local/bin/mise --version > /dev/null

# Browser automation MCP servers, from the checked-in lockfile.
install -d /opt/t3-mcp
cp "$src/docker/browser-mcp/package.json" "$src/docker/browser-mcp/package-lock.json" /opt/t3-mcp/
/usr/local/bin/npm ci --prefix /opt/t3-mcp --no-audit --no-fund
/usr/local/bin/npm cache clean --force > /dev/null 2>&1 || true
for bin in chrome-devtools chrome-devtools-mcp playwright-mcp; do
  ln -sfn "/opt/t3-mcp/node_modules/.bin/$bin" "/usr/local/bin/$bin"
done
chown -R root:root /opt/t3-mcp && chmod -R go-w /opt/t3-mcp

printf 'version=%s\nvariant=browser\n' "$BUNDLE_TAG" > /etc/t3code-image

# --- metadata the installer reads ------------------------------------------------
meta=$work/root/.bundle
mkdir -p "$meta"
node "$here/dockerfile-facts.mjs" packages "$src/Dockerfile" > "$meta/packages.txt"
node "$here/dockerfile-facts.mjs" env "$src/Dockerfile" \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin NODE_VERSION="$node24" \
  IMAGE_VERSION="$BUNDLE_TAG" IMAGE_VARIANT=browser > "$meta/image.env"
printf '%s\n' "$BUNDLE_TAG" > "$meta/tag"
printf '%s\n' "$codename" > "$meta/codename"
printf '%s\n' "$arch" > "$meta/arch"
printf '%s\n' "$t3_version" > "$meta/t3-version"
printf '%s\n' "${SOURCE_SHA:-$(git -C "$src" rev-parse HEAD 2> /dev/null || echo unknown)}" > "$meta/source"
install -m 0755 "$here/../install.sh" "$meta/install.sh"
install -m 0644 "$src/denby/access.mjs" "$meta/access.mjs"

# --- pack ----------------------------------------------------------------------------
paths=(opt/t3 opt/t3-runtime opt/t3-harness opt/t3-provider opt/t3-setup opt/t3-services opt/t3-router opt/t3-mcp
  opt/mise opt/examples usr/local/bin usr/local/include/node usr/local/lib/node_modules usr/local/lib/t3code
  usr/local/lib/t3-agents usr/local/lib/t3-node-runtime usr/local/libexec/t3-service-process usr/local/share/t3-client
  etc/mise etc/profile.d/t3-user-env.sh etc/t3code-image)
for path in "${paths[@]}"; do
  [[ -e /$path || -L /$path ]] || fail "/$path is missing."
  mkdir -p "$work/root/$(dirname -- "$path")"
  cp -a "/$path" "$work/root/$path"
done
name="t3code-native-$codename-$arch.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner -C "$work/root" -czf "$out/$name" .
(cd "$out" && sha256sum "$name" > "$name.sha256")
log "$out/$name ($(du -h "$out/$name" | cut -f1))"
