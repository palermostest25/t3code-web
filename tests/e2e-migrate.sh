#!/usr/bin/env bash
# End-to-end test of install.sh on a real Debian, without systemd or Docker:
#
#   tests/e2e-migrate.sh BUNDLE_DIR
#
# Run as root inside a throwaway Debian 12/13 (a chroot or a container). The
# directory holds t3code-native-<codename>-<arch>.tar.gz from build-bundle.sh.
#
# Real: the bundle download and checksum, apt installing the image's package
# list and the container's extra packages, the user rename, the home move, bind
# mounts, T3 Code, Setup, the router, the Access proxy and setup-key sessions,
# updates and their rollback. Stubbed: Docker (a fake /opt/denby-t3 and a fake
# container filesystem), systemd (a runner that starts each unit with only its
# EnvironmentFiles), GitHub (a local release server) and Cloudflare (the
# Access self test's signing-key fetch).
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(dirname -- "$here")
bundles=$(cd -- "${1:?BUNDLE_DIR}" && pwd)
E=$(mktemp -d /tmp/t3-e2e.XXXXXX)
LOGS=$E/logs; mkdir -p "$LOGS"
KEY=$(printf 'a%.0s' {1..64})
PORT=8765
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
arch=$(dpkg --print-architecture)
name=t3code-native-$codename-$arch.tar.gz
pass() { printf 'PASS %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*"; exit 1; }

# --- a release server with three releases: v1, v2, and a broken v3 ------------
srv=$E/srv
release() { # release TAG [broken]
  local tag=$1 dir=$E/pack-$1
  rm -rf "$dir" && mkdir -p "$dir" "$srv/assets/$tag" "$srv/repos/palermostest25/t3code-web/releases/tags"
  tar -xzf "$bundles/$name" -C "$dir"
  printf '%s\n' "$tag" > "$dir/.bundle/tag"
  printf 'version=%s\nvariant=browser\n' "$tag" > "$dir/etc/t3code-image"
  sed -i "s/^T3_IMAGE_VERSION=.*/T3_IMAGE_VERSION=\"$tag\"/" "$dir/.bundle/image.env"
  install -m 0755 "$repo/install.sh" "$dir/.bundle/install.sh"
  [[ ${2:-} != broken ]] || printf 'throw new Error("broken release");\n' > "$dir/opt/t3-router/server.mjs"
  tar --owner=0 --group=0 -C "$dir" -I "gzip -1" -cf "$srv/assets/$tag/$name" .
  (cd "$srv/assets/$tag" && sha256sum "$name" > "$name.sha256")
  jq -n --arg tag "$tag" --arg base "http://127.0.0.1:$PORT/assets/$tag" --arg n "$name" \
    '{tag_name: $tag, assets: [{name: $n, browser_download_url: "\($base)/\($n)"},
                               {name: "\($n).sha256", browser_download_url: "\($base)/\($n).sha256"}]}' \
    > "$srv/repos/palermostest25/t3code-web/releases/tags/$tag"
  rm -rf "$dir"
}
publish() { cp "$srv/repos/palermostest25/t3code-web/releases/tags/$1" "$srv/repos/palermostest25/t3code-web/releases/latest"; }
release native-v1; release native-v2; release native-v3 broken; publish native-v1
(cd "$srv" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 > "$LOGS/http.log" 2>&1) & srv_pid=$!

# --- a Docker deployment as CT 137 has it ---------------------------------------
cleanup() {
  set +e
  kill "$srv_pid" 2> /dev/null
  for f in "$E"/*.pid; do [[ -f $f ]] && kill -KILL -- "-$(cat "$f")" 2> /dev/null; done
  umount /workspace /home/t3dev 2> /dev/null
}
trap cleanup EXIT
groupadd -g 1500 t3dev 2> /dev/null || true
id t3dev > /dev/null 2>&1 || useradd -m -u 1500 -g 1500 -s /bin/bash t3dev
echo stock > /home/t3dev/STOCK-MARKER
D=/opt/denby-t3
mkdir -p "$D/home/projects/demo" "$D/home/.t3/userdata"
echo docker > "$D/home/DOCKER-MARKER"
echo thread-history > "$D/home/.t3/userdata/HISTORY-MARKER"
mkdir -p "$D/home/projects/demo/.git"; echo "ref: refs/heads/main" > "$D/home/projects/demo/.git/HEAD"
chown -R 1500:1500 "$D/home"
echo installed > "$D/migration-state"; : > "$D/compose.yaml"; : > "$D/.env"
cat > "$E/compose.json" <<EOF
{"services":{
 "t3":{"environment":{"PUID":"1500","PGID":"1500","TZ":"Australia/Perth","T3_PUBLIC_URL":"https://t3.denby.dev",
  "T3_SINGLE_PORT":"8080","T3_TRUST_PROXY_HEADERS":"1","T3_SETUP_KEY":"$KEY","T3_SETUP_ACCEPT_T3_SESSIONS":"1",
  "T3_PREINSTALL":"none","T3_ALLOW_SUDO":"1","T3_AUTO_ADD_PROJECTS":"0","T3_PERSIST_AGENT_CREDENTIALS":"1"}},
 "access":{"environment":{"PUBLIC_ORIGIN":"https://t3.denby.dev","ACCESS_TEAM":"fixture","ACCESS_AUD":"$(printf 'b%.0s' {1..64})",
  "ACCESS_EMAILS":"owner@example.com","T3_WEBUI_PASSWORD":"pa\$\$ \"word\"","T3_SETUP_KEY":"$KEY"},
  "ports":[{"host_ip":"","published":"80","target":8081}]}},
 "volumes":{"services":{"name":"denby-t3_services"}}}
EOF
mkdir -p "$E/volume"; echo svc > "$E/volume/state"
# The container's own filesystem: a tool installed by hand, an apt source.
C=$E/container
mkdir -p "$C/usr/local/bin" "$C/opt/mytool" "$C/etc/apt/sources.list.d" "$C/usr/local/lib/t3code"
printf '#!/bin/sh\necho mytool\n' > "$C/usr/local/bin/mytool"; chmod +x "$C/usr/local/bin/mytool"
echo data > "$C/opt/mytool/data"
echo 'stale image file' > "$C/usr/local/lib/t3code/run-t3.sh"
echo '# from the container' > "$C/etc/apt/sources.list.d/extra.list"

export T3_NATIVE_API=http://127.0.0.1:$PORT T3_NATIVE_LIB=1
# shellcheck source=../install.sh
. "$repo/install.sh"
set +e +u

docker() {
  printf 'docker %s\n' "$*" >> "$LOGS/calls"
  case "$*" in
    'compose version') return 0 ;;
    *' config --format json') cat "$E/compose.json" ;;
    *' ps -q t3') echo ctr123 ;;
    'inspect -f {{.Config.Image}} ctr123') echo denby-t3-sudo:local ;;
    'exec -u 0 ctr123 apt-mark showmanual') printf 'bash\ncoreutils\nsudo\ntree\nno-such-package-t3\n' ;;
    'run --rm --entrypoint apt-mark denby-t3-sudo:local showmanual') printf 'bash\ncoreutils\nsudo\n' ;;
    'diff ctr123') printf 'C /usr\nC /usr/local\nA /usr/local/bin/mytool\nA /opt/mytool\nA /opt/mytool/data\nC /usr/local/lib/t3code/run-t3.sh\nA /tmp/junk\nC /etc/apt/sources.list.d/extra.list\n' ;;
    'exec -i -u 0 ctr123 tar -czf - --no-recursion --ignore-failed-read -T -')
      sed 's|^/||' | tar -C "$C" -czf - --no-recursion --ignore-failed-read -T - ;;
    'exec -u 0 ctr123 sh -c cd / && tar'*) tar -C "$C" -cf - etc/apt/sources.list.d ;;
    'exec -u 0 ctr123 sh -c . /etc/os-release'*) echo "$codename" ;;
    'volume inspect -f'*) echo "$E/volume" ;;
    *) return 0 ;;
  esac
}

# --- systemd, as a runner ----------------------------------------------------------
start_t3() {
  (cd /workspace && setsid python3 "$here/runenv.py" -e T3_E2E_UNIT=t3 -e T3_NATIVE=1 -e HOME=/root /etc/t3code/image.env /etc/t3code/t3code.env -- \
    /usr/bin/tini -s -g -- /usr/local/bin/entrypoint.sh t3-serve >> "$LOGS/t3.log" 2>&1 & echo $! > "$E/t3.pid")
}
start_access() {
  setsid python3 "$here/runenv.py" -e T3_E2E_UNIT=access /etc/t3code/access.env -- setpriv --reuid=t3code-access --regid="$(id -g t3code-access)" \
    --init-groups --inh-caps=+net_bind_service --ambient-caps=+net_bind_service /usr/local/bin/node \
    /usr/local/lib/t3code-native/access.mjs >> "$LOGS/access.log" 2>&1 & echo $! > "$E/access.pid"
}
stop_pid() {
  [[ -f $E/$1.pid ]] || return 0
  kill -TERM -- "-$(cat "$E/$1.pid")" 2> /dev/null || true
  for _ in {1..20}; do kill -0 -- "-$(cat "$E/$1.pid")" 2> /dev/null || break; sleep 0.5; done
  kill -KILL -- "-$(cat "$E/$1.pid")" 2> /dev/null || true
  rm -f "$E/$1.pid"
  # systemd stops the unit's whole cgroup, including what left the process
  # group (s6 and the service supervisors): everything started with its marker.
  local proc
  for proc in /proc/[0-9]*; do
    if { tr '\0' '\n' < "$proc/environ"; } 2> /dev/null | grep -qx "T3_E2E_UNIT=$1"; then
      kill -KILL "${proc#/proc/}" 2> /dev/null || true
    fi
  done
  # Supervisors may start services with a clean environment: the rest of
  # T3's tree is recognisable by its user and its programs.
  if [[ $1 == t3 ]]; then
    pkill -KILL -u 1500 2> /dev/null || true
    pkill -KILL -f '^(/usr/bin/)?(s6-|/usr/local/bin/node /opt/t3|/usr/local/libexec/t3-service)' 2> /dev/null || true
  fi
  sleep 1
}
systemctl() {
  printf 'systemctl %s\n' "$*" >> "$LOGS/calls"
  local word
  for word in "$@"; do
    case $word in
      home-t3dev.mount) [[ $1 == disable ]] && umount /home/t3dev 2> /dev/null; [[ $1 == enable ]] && mount --bind /home/t3 /home/t3dev ;;
      workspace.mount) [[ $1 == disable ]] && umount /workspace 2> /dev/null; [[ $1 == enable ]] && mount --bind /home/t3/projects /workspace ;;
      t3code.service)
        case $1 in enable) start_t3 ;; stop|disable) stop_pid t3 ;; restart) stop_pid t3; start_t3 ;; esac ;;
      t3code-access.service)
        case $1 in enable|start) start_access ;; stop|disable) stop_pid access ;; esac ;;
    esac
  done
  return 0
}
require_root_systemd() { [[ $EUID == 0 ]] || die 'run the test as root'; }
systemd-tmpfiles() { mkdir -p /run/sshd /run/t3code-services; }
loginctl() { printf 'loginctl %s\n' "$*" >> "$LOGS/calls"; }
journalctl() { tail -n 30 "$LOGS/t3.log" "$LOGS/access.log" 2> /dev/null; }
# Cloudflare is out of reach: in place of the self test, the same native
# session it opens, through the router with the setup key, then the 401.
check_access() {
  [[ ${FAIL_ACCESS:-0} != 1 ]] || return 1
  for _ in {1..90}; do
    if runuser -u t3code-access -- /usr/local/bin/node --input-type=module -e '
      import { nativeSession } from "/usr/local/lib/t3code-native/access.mjs";
      const open = nativeSession({ upstream: "http://127.0.0.1:8080", origin: "https://t3.denby.dev", setupKey: process.argv[1] });
      const { session } = await open(); if (!session.authenticated) process.exit(1);' "$KEY" > "$LOGS/session.log" 2>&1; then
      break
    fi
    sleep 2
  done
  grep -q . "$LOGS/session.log" && { cat "$LOGS/session.log"; return 1; }
  [[ $(curl -s -o /dev/null -w '%{http_code}' -H 'Host: t3.denby.dev' http://127.0.0.1:80/) == 401 ]]
}
# GitHub's CLI repository is not reachable from the test sandbox.
gh_stub() { [[ -x /usr/local/bin/gh ]] || printf '#!/bin/sh\necho "gh version 2.99.0"\n' > /usr/local/bin/gh; chmod +x /usr/local/bin/gh; }
gh_stub


# run LOG COMMAND...: as the installer runs, with errexit live (so never
# call this inside an if, && or ||).
run() { local log=$1; shift; ( set -Eeuo pipefail; "$@" ) > "$log" 2>&1; }

expect_running() { # expect_running TAG
  [[ $(cat /var/lib/t3code-native/installed-tag) == "$1" ]] || die "installed tag is $(cat /var/lib/t3code-native/installed-tag), not $1"
  curl -fsS --max-time 5 http://127.0.0.1:3773/.well-known/t3/environment > /dev/null || die 'T3 is not answering'
  [[ $(curl -s -o /dev/null -w '%{http_code}' -H 'Host: t3.denby.dev' http://127.0.0.1:80/) == 401 ]] || die 'Access does not refuse'
  pass "$1 is running and Access refuses unauthenticated requests"
}

# --- 1. a migration that fails its final check puts Docker back ---------------------
export FAIL_ACCESS=1; run "$LOGS/fail.log" migrate; rc=$?; unset FAIL_ACCESS
(( rc != 0 )) || die 'a failed migration reported success'
grep -q 'putting Docker back' "$LOGS/fail.log" || { tail -30 "$LOGS/fail.log"; die 'no rollback after a failed check'; }
id t3dev > /dev/null 2>&1 && ! id t3 > /dev/null 2>&1 || die 'the user was not renamed back'
[[ -f $D/home/DOCKER-MARKER && -f /home/t3dev/STOCK-MARKER && ! -e /home/t3 ]] || die 'the homes were not put back'
grep -q 'compose --env-file /opt/denby-t3/.env up -d' "$LOGS/calls" || die 'Docker was not started again'
pass 'a failed migration put the Docker deployment back as it was'

# --- 2. the real migration ------------------------------------------------------------------
run "$LOGS/migrate.log" migrate; rc=$?
(( rc == 0 )) || { tail -40 "$LOGS/migrate.log"; die 'migration failed'; }
id t3 > /dev/null 2>&1 && [[ $(id -u t3) == 1500 ]] && ! id t3dev > /dev/null 2>&1 || die 't3dev was not renamed to t3'
[[ -f /home/t3/DOCKER-MARKER && -f /home/t3/.t3/userdata/HISTORY-MARKER ]] || die 'the home did not move'
[[ -f /home/t3dev/DOCKER-MARKER && -d /workspace/demo/.git ]] || die '/home/t3dev and /workspace do not show the home'
compgen -G '/home/t3dev.stock-*/STOCK-MARKER' > /dev/null || die 'the stock home was not kept'
[[ $(cat /var/lib/t3code/services/state) == svc ]] || die 'the services volume was not copied'
grep -q "T3_SETUP_KEY=\"$KEY\"" /etc/t3code/t3code.env && grep -q 'T3_WEBUI_PASSWORD="pa$$ \\"word\\""' /etc/t3code/access.env ||
  die 'settings were not carried over exactly'
[[ $(stat -c %a /etc/t3code/t3code.env) == 600 && $(stat -c %a /etc/t3code/access.env) == 600 ]] || die 'secrets are readable by others'
dpkg -s tree > /dev/null 2>&1 || die 'the container package was not installed'
grep -qx no-such-package-t3 /root/t3-migration/not-available-here.txt || die 'the unavailable package was not reported'
[[ $(/usr/local/bin/mytool) == mytool && -f /opt/mytool/data ]] || die 'the hand-installed tool did not come across'
grep -q 'stale image file' /usr/local/lib/t3code/run-t3.sh && die 'a container file overwrote the bundle'
[[ -f /etc/apt/sources.list.d/extra.list ]] || die 'the container apt source was not carried over'
rm -f /etc/apt/sources.list.d/extra.list
ss -ltn | grep -qE '127\.0\.0\.1:(3773|3774|8080) ' || die 'internal ports are missing'
ss -ltn | grep -qE '0\.0\.0\.0:(3773|3774|8080) ' && die 'internal ports are open to the network'
[[ -f /etc/systemd/system/t3code-update.timer ]] && grep -q 'Australia/Perth' /etc/systemd/system/t3code-update.timer ||
  die 'the update timer is missing or not in local time'
grep -q 'systemctl enable --now t3code-update.timer' "$LOGS/calls" || die 'the update timer was not enabled'
[[ -f /etc/sudoers.d/t3code ]] && grep -q '^t3 ' /etc/sudoers.d/t3code || die 'sudo was not carried over'
expect_running native-v1
pass 'migration kept the home, history, settings, keys, services and container software'

# --- 3. update to a new release, then a broken one that rolls back --------------------------
publish native-v2
run "$LOGS/update.log" update_native 1 0 ''; rc=$?
(( rc == 0 )) || { tail -30 "$LOGS/update.log"; die 'update failed'; }
expect_running native-v2
[[ -f /home/t3/.t3/userdata/HISTORY-MARKER ]] || die 'an update touched the history'
run "$LOGS/noop.log" update_native 1 0 ''
grep -q 'Already up to date' "$LOGS/noop.log" || die 'a second update did not notice it was current'
publish native-v3
run "$LOGS/broken.log" update_native 1 0 ''; rc=$?
(( rc != 0 )) || die 'a broken update reported success'
grep -q 'rolled back' "$LOGS/broken.log" || { tail -30 "$LOGS/broken.log"; die 'the broken update was not rolled back'; }
grep -q 'broken release' /opt/t3-router/server.mjs && die 'the broken router is still installed'
expect_running native-v2
pass 'updates install, skip when current, and roll back a release that does not come up'

# --- 4. turning off automatic updates -----------------------------------------------------
touch /etc/t3code/no-auto-update
run "$LOGS/off.log" update_native 1 0 ''
grep -q 'automatic updates are off' "$LOGS/off.log" || die 'auto-update off was ignored'
rm -f /etc/t3code/no-auto-update
pass 'automatic updates can be turned off'
# --- 5. Setup's Update now: a request file that root's updater answers ------------------
U=/var/lib/t3code-update
[[ $(stat -c '%a %U %G' "$U/request") == '730 root t3' ]] || die "the request folder is $(stat -c '%a %U %G' "$U/request"), not 730 root t3"
[[ -f /etc/systemd/system/t3code-update-request.path ]] && grep -q "PathExistsGlob=$U/request/\*" /etc/systemd/system/t3code-update-request.path ||
  die 'the request path unit is missing'
jq -e '.phase == "failed" and .installed == "native-v2" and (.message | test("rolled back"))' "$U/status.json" > /dev/null ||
  die "the report after the broken update is wrong: $(cat "$U/status.json")"
setup_api() { curl -fsS --max-time 10 -H "x-t3-setup-key: $KEY" -H 'content-type: application/json' "$@"; }
setup_api http://127.0.0.1:3774/status | jq -e '.nativeUpdate.installed == "native-v2" and .nativeUpdate.canRequest and .nativeUpdate.phase == "failed"' > /dev/null ||
  die "Setup does not show the native release: $(setup_api http://127.0.0.1:3774/status | jq -c .nativeUpdate)"
publish native-v1
setup_api -X POST -d '{}' http://127.0.0.1:3774/native/check > /dev/null || die 'Setup could not ask for a check'
[[ $(stat -c %U "$U/request/check" 2> /dev/null) == t3 ]] || die 'Setup (as t3) left no check request'
runuser -u t3 -- ls "$U/request" > /dev/null 2>&1 && die 't3 can list the request folder'
run "$LOGS/serve-check.log" serve_requests
[[ ! -e $U/request/check ]] || die 'the check request was not removed'
jq -e '.phase == "available" and .latest == "native-v1" and .installed == "native-v2"' "$U/status.json" > /dev/null ||
  die "after the check: $(cat "$U/status.json")"
setup_api -X POST -d '{}' http://127.0.0.1:3774/native/update > /dev/null || die 'Setup could not ask for an update'
run "$LOGS/serve-update.log" serve_requests; rc=$?
(( rc == 0 )) || { tail -30 "$LOGS/serve-update.log"; die 'the requested update failed'; }
expect_running native-v1
jq -e '.phase == "updated" and .installed == "native-v1"' "$U/status.json" > /dev/null || die "after the update: $(cat "$U/status.json")"
for _ in {1..30}; do setup_api http://127.0.0.1:3774/status > "$E/status.json" 2> /dev/null && break; sleep 1; done
jq -e '.nativeUpdate.phase == "updated" and .nativeUpdate.installed == "native-v1"' "$E/status.json" > /dev/null ||
  die "Setup does not show the update: $(jq -c .nativeUpdate "$E/status.json")"
pass "Setup's Update now asks root's updater, which checks, updates and reports back"

# --- 6. an Access check that already fails before the update ------------------------------
# The update cannot be blamed for it: a good release stays, a broken one still rolls back.
export FAIL_ACCESS=1
publish native-v2
run "$LOGS/preaccess.log" update_native 1 0 ''; rc=$?
(( rc == 0 )) || { tail -30 "$LOGS/preaccess.log"; die 'an update was undone for an Access check that already failed'; }
grep -q 'already fails on the installed version' "$LOGS/preaccess.log" || die 'the update did not check Access first'
expect_running native-v2
jq -e '.phase == "updated" and (.message | test("Access proxy check fails"))' "$U/status.json" > /dev/null ||
  die "status after the update: $(cat "$U/status.json")"
publish native-v3
run "$LOGS/preaccess-broken.log" update_native 1 0 ''; rc=$?
(( rc != 0 )) || die 'a broken update reported success'
grep -q "this machine's Access settings" "$LOGS/preaccess-broken.log" || { tail -30 "$LOGS/preaccess-broken.log"; die 'the rollback did not name the Access settings'; }
unset FAIL_ACCESS
expect_running native-v2
pass 'an Access check that already failed neither blocks an update nor hides a broken one'
printf 'ALL PASSED on Debian %s (logs in %s)\n' "$codename" "$LOGS"
