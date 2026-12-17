#!/usr/bin/env bash
# T3 Code without Docker. Installs the native bundle this repository publishes
# (built from palermostest25/t3code-docker, with its Global System Prompt,
# Remote Dev Boxes and the rest) onto Debian 12 or 13 and runs it with systemd:
# started at boot, restarted if it crashes, updated by a daily timer.
#
#   install.sh migrate            move a Docker deployment (/opt/denby-t3) here,
#                                 keeping the home, threads, sign-ins, keys,
#                                 Access login and what was installed inside
#                                 the container
#   install.sh rollback-migration put the Docker deployment back exactly as it was
#   install.sh install            fresh install, no Docker involved
#   install.sh update [TAG]       newest release (or TAG); rolled back if T3
#                                 does not come back up. --force reinstalls.
#   install.sh auto-update on|off the daily update timer (on by default)
#   install.sh remove-docker      once you are happy: delete the old Docker
#                                 containers, images and volumes, stop Docker
#   install.sh status
set -Eeuo pipefail
umask 022

REPO=${T3_NATIVE_REPO:-palermostest25/t3code-web}
API=${T3_NATIVE_API:-https://api.github.com}

conf=/etc/t3code
state=/var/lib/t3code-native
units=/etc/systemd/system
libdir=/usr/local/lib/t3code-native
home=/home/t3
old_home=/home/t3dev
workspace=/workspace
services_dir=/var/lib/t3code/services
docker_root=${T3_DOCKER_DEPLOYMENT:-/opt/denby-t3}
journal=$state/migration.env
keep=/root/t3-migration
# What Setup's Updates page reads (status.json) and where it asks for a check
# or an update (request/, writable by t3's group, watched by a path unit).
updates=/var/lib/t3code-update

log() { printf '[t3-native] %s\n' "$*" >&2; }
fail() {
  printf '[t3-native] ERROR: %s\n' "$*" >&2
  if [[ ${reporting:-0} == 1 ]]; then report failed "$*"; fi
  exit 1
}
env_get() { sed -n "s/^$2=\"\\(.*\\)\"\$/\\1/p" "$1" 2> /dev/null | tail -n 1; }
gib_free() { df --output=avail -k "$1" | tail -n 1 | awk '{ printf "%d", $1 / 1048576 }'; }

# KEY=value JSON object on stdin, as a systemd EnvironmentFile (no expansion).
to_envfile() {
  jq -r 'to_entries[] | select(.value != null) |
    "\(.key)=\"\(.value | tostring | gsub("\\\\"; "\\\\") | gsub("\""; "\\\""))\""'
}

host_release() {
  local id codename
  id=$(. /etc/os-release && echo "${ID:-}")
  codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  [[ $id == debian && $codename =~ ^(bookworm|trixie)$ ]] ||
    fail "This needs Debian 12 (bookworm) or 13 (trixie); this machine is ${id:-unknown} ${codename:-}. Nothing was changed."
  printf '%s\n' "$codename"
}

require_root_systemd() {
  [[ $EUID == 0 ]] || fail 'Run as root.'
  [[ -d /run/systemd/system ]] || fail 'This machine is not running systemd. Nothing was changed.'
  command -v apt-get > /dev/null || fail 'This needs Debian (apt). Nothing was changed.'
}

need_tools() {
  local missing=() tool
  for tool in curl jq rsync sha256sum tar gzip; do command -v "$tool" > /dev/null || missing+=("$tool"); done
  [[ ${#missing[@]} == 0 ]] && return 0
  apt-get -o Acquire::Retries=8 update < /dev/null > /dev/null
  apt-get install -y --no-install-recommends curl jq rsync coreutils tar gzip ca-certificates < /dev/null > /dev/null
}

# --- releases ---------------------------------------------------------------------
# release_json [TAG]: the newest published release, or TAG's.
release_json() {
  local url="$API/repos/$REPO/releases/latest"
  [[ -z ${1:-} ]] || url="$API/repos/$REPO/releases/tags/$1"
  curl -fsSL --retry 4 --max-time 60 -H 'Accept: application/vnd.github+json' "$url"
}

bundle_name() { printf 't3code-native-%s-%s.tar.gz' "$(host_release)" "$(dpkg --print-architecture)"; }

# stage_bundle [TAG]: download, verify and unpack into $state/staging. Changes
# nothing that is installed.
stage_bundle() {
  local json name url sum tag
  json=$(release_json "${1:-}") || fail "Could not read the ${1:-latest} release of $REPO. Nothing was changed."
  tag=$(jq -er .tag_name <<<"$json") || fail 'The release has no tag.'
  name=$(bundle_name)
  url=$(jq -er --arg n "$name" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$json") ||
    fail "Release $tag has no $name. Nothing was changed."
  sum=$(jq -er --arg n "$name.sha256" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$json") ||
    fail "Release $tag has no checksum for $name. Nothing was changed."
  install -d -m 0700 "$state"
  rm -rf "$state/staging" "$state/download"
  mkdir -p "$state/download" "$state/staging"
  log "downloading $tag ($name)"
  curl -fSL --retry 4 --max-time 3600 -o "$state/download/$name" "$url" || fail 'The download failed. Nothing was changed.'
  curl -fsSL --retry 4 --max-time 60 -o "$state/download/$name.sha256" "$sum" || fail 'The checksum download failed. Nothing was changed.'
  (cd "$state/download" && sha256sum -c "$name.sha256" > /dev/null) || fail 'The download failed its checksum. Nothing was changed.'
  tar -xzf "$state/download/$name" -C "$state/staging" --numeric-owner || fail 'Could not unpack the bundle. Nothing was changed.'
  rm -rf "$state/download"
  [[ $(cat "$state/staging/.bundle/tag") == "$tag" ]] || fail 'The bundle does not match its release. Nothing was changed.'
  local file
  for file in .bundle/image.env .bundle/packages.txt .bundle/install.sh .bundle/access.mjs .bundle/tag \
    usr/local/bin/entrypoint.sh usr/local/lib/t3code/run-t3.sh usr/local/libexec/t3-service-process \
    opt/t3-setup/server.mjs opt/t3-services/init.mjs opt/t3-router/server.mjs; do
    [[ -e $state/staging/$file ]] || fail "The bundle is missing /$file. Nothing was changed."
  done
}

# check_bundle STAGING: its executables run on this machine (with the OS
# packages in place) before anything of T3's is replaced.
check_bundle() {
  local staging=$1
  "$staging/usr/local/bin/node" --version > /dev/null || fail 'The bundle Node does not run here. Nothing was changed.'
  "$staging/opt/t3/t3" --version > /dev/null || fail 'The T3 Code runtime does not run here. Nothing was changed.'
}

# Directories the bundle owns outright: an update replaces them, so files an
# older release shipped do not linger. Everything else is merged, leaving the
# machine's other files in /usr/local alone.
OWNED=(opt/t3 opt/t3-runtime opt/t3-harness opt/t3-provider opt/t3-setup opt/t3-services opt/t3-router opt/t3-mcp
  opt/mise opt/examples usr/local/lib/t3code usr/local/share/t3-client usr/local/lib/t3-agents usr/local/lib/t3-node-runtime
  etc/mise)

# apply_bundle STAGING: install over /. Each entry is copied on its own so /opt,
# /usr/local and /etc keep their own ownership and modes.
apply_bundle() {
  local staging=$1 entry dir file
  for dir in opt usr/local; do
    [[ -d $staging/$dir ]] || continue
    for entry in "$staging/$dir"/* "$staging/$dir"/.[!.]*; do
      [[ -e $entry || -L $entry ]] || continue
      rsync -aH --numeric-ids "$entry" "/$dir/" || return 1
    done
  done
  for dir in "${OWNED[@]}"; do
    [[ -d $staging/$dir ]] || continue
    mkdir -p "/$dir" && rsync -aH --numeric-ids --delete "$staging/$dir/" "/$dir/" || return 1
  done
  for file in etc/profile.d/t3-user-env.sh etc/t3code-image; do
    install -D -m 0644 -o root -g root "$staging/$file" "/$file" || return 1
  done
  install -d -m 0755 "$conf" "$libdir" || return 1
  install -m 0644 "$staging/.bundle/image.env" "$conf/image.env.next" && mv -f "$conf/image.env.next" "$conf/image.env" &&
    install -m 0644 "$staging/.bundle/access.mjs" "$libdir/access.mjs" &&
    install -m 0644 "$staging/.bundle/packages.txt" "$libdir/packages.txt" &&
    install -m 0755 "$staging/.bundle/install.sh" "$libdir/install.sh.next" && mv -f "$libdir/install.sh.next" "$libdir/install.sh" &&
    cp "$staging/.bundle/tag" "$state/installed-tag"
}

# backup_installed DIR: what apply_bundle replaces, laid out like a staging
# tree so apply_bundle restores it.
backup_installed() {
  local backup=$1 dir file
  rm -rf "$backup" && mkdir -p "$backup/.bundle" || return 1
  for dir in "${OWNED[@]}" usr/local/bin usr/local/libexec usr/local/lib/node_modules usr/local/include/node; do
    [[ -e /$dir ]] || continue
    mkdir -p "$backup/$(dirname -- "$dir")" && rsync -aH --numeric-ids "/$dir" "$backup/$(dirname -- "$dir")/" || return 1
  done
  for file in etc/profile.d/t3-user-env.sh etc/t3code-image; do
    mkdir -p "$backup/$(dirname -- "$file")" && cp -a "/$file" "$backup/$file" || return 1
  done
  cp "$conf/image.env" "$backup/.bundle/image.env" && cp "$libdir/access.mjs" "$backup/.bundle/access.mjs" &&
    cp "$libdir/packages.txt" "$backup/.bundle/packages.txt" && cp "$libdir/install.sh" "$backup/.bundle/install.sh" &&
    cp "$state/installed-tag" "$backup/.bundle/tag"
}

# The OS packages the image installs (the bundle's list), plus what the host
# needs. GitHub's CLI comes from GitHub's repository: Debian's is older than
# T3 Code accepts.
install_packages() {
  local list=$1
  log 'installing OS packages (a few minutes the first time)'
  export DEBIAN_FRONTEND=noninteractive
  # Finish what a power cut or killed apt left half-installed; apt refuses otherwise.
  dpkg --configure -a < /dev/null
  apt-get -o Acquire::Retries=8 update < /dev/null
  # shellcheck disable=SC2046 # one package name per line
  apt-get install -y --no-install-recommends $(grep -E '^[a-z0-9][a-z0-9.+-]+$' "$list") \
    sudo rsync openssl jq curl libatomic1 procps < /dev/null
  if ! command -v gh > /dev/null; then
    install -d -m 0755 /etc/apt/keyrings
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\n' \
      "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/github-cli.list
    apt-get -o Acquire::Retries=8 update < /dev/null
    apt-get install -y --no-install-recommends gh < /dev/null
  fi
  ln -sf "$(command -v fdfind)" /usr/local/bin/fd
  ln -sf "$(command -v batcat)" /usr/local/bin/bat
  # Outside any repository: run in one, git-lfs also wants to write its hooks.
  (cd / && git lfs install --system > /dev/null)
  update-ca-certificates > /dev/null
}

# The live (not zombie) processes a user owns, as "PID COMMAND".
live_procs() {
  ps -o pid=,stat=,comm= -u "$1" 2> /dev/null | awk '$2 !~ /^Z/ {print $1, $3}'
}

# What the Dockerfile set up outside the bundle's own files.
prepare_host() {
  local uid=$1 gid=$2
  id sshd > /dev/null 2>&1 ||
    useradd --system --no-create-home --home-dir /run/sshd --shell /usr/sbin/nologin sshd
  id t3code-access > /dev/null 2>&1 ||
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin t3code-access
  printf 'd /run/sshd 0755 root root -\nd /run/t3code-services 0755 root root -\n' > /etc/tmpfiles.d/t3code.conf
  systemd-tmpfiles --create /etc/tmpfiles.d/t3code.conf
  install -d -m 0755 "$services_dir"
  install -d -o "$uid" -g "$gid" /opt/npm-global
  if [[ ! -e $home/.npmrc ]]; then
    printf 'prefix=/opt/npm-global\n' > "$home/.npmrc"
    chown "$uid:$gid" "$home/.npmrc"
  fi
  # T3's services reach the host under this name, as they did from Docker.
  grep -qE '^[^#]*[[:space:]]host\.docker\.internal([[:space:]]|$)' /etc/hosts ||
    printf '127.0.0.1 host.docker.internal\n' >> /etc/hosts
}

# report PHASE [MESSAGE]: what Setup's Updates page shows. PHASE is checking,
# current, available, updating, updated or failed. The newest release and when
# it was checked carry over from the last report unless this run found them.
report() {
  [[ -d $updates ]] || return 0
  local tmp latest=${report_latest:-} checked=${report_checked:-}
  [[ -n $latest ]] || latest=$(jq -r '.latest // empty' "$updates/status.json" 2> /dev/null || true)
  [[ -n $checked ]] || checked=$(jq -r '.checkedAt // empty' "$updates/status.json" 2> /dev/null || true)
  tmp=$(mktemp "$updates/.status.XXXXXX") || return 0
  if jq -n --arg phase "$1" --arg message "${2:-}" --arg installed "$(cat "$state/installed-tag" 2> /dev/null || true)" \
    --arg latest "$latest" --arg checkedAt "$checked" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson autoUpdate "$([[ -e $conf/no-auto-update ]] && echo false || echo true)" \
    '{phase: $phase, message: $message, installed: $installed, latest: $latest, checkedAt: $checkedAt, at: $at, autoUpdate: $autoUpdate}
      | with_entries(select(.value != ""))' > "$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$updates/status.json"; then
    return 0
  fi
  rm -f "$tmp"
}

last_phase() { jq -r '.phase // "unchecked"' "$updates/status.json" 2> /dev/null || echo unchecked; }

# Setup runs as t3, so it cannot update anything itself. It creates
# $updates/request/check or .../update; the path unit then runs serve-requests
# as root, which installs only this repository's own published releases.
write_update_units() {
  local group
  group=$(id -gn t3 2> /dev/null) || return 0
  install -d -m 0755 "$updates"
  install -d -m 0730 -o root -g "$group" "$updates/request"
  cat > "$units/t3code-update-request.path" <<EOF
[Unit]
Description=Update requests from T3 Code's Setup page
[Path]
PathExistsGlob=$updates/request/*
Unit=t3code-update-request.service
[Install]
WantedBy=multi-user.target
EOF
  cat > "$units/t3code-update-request.service" <<EOF
[Unit]
Description=Answer an update request from T3 Code's Setup page
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
TimeoutStartSec=infinity
ExecStart=$libdir/install.sh serve-requests
EOF
  systemctl daemon-reload
  systemctl enable t3code-update-request.path > /dev/null 2>&1 || true
  systemctl start t3code-update-request.path > /dev/null 2>&1 || true
  [[ -f $updates/status.json ]] || report unchecked
}

# write_units MOUNTS ACCESS
write_units() {
  local mounts=$1 access=$2 requires='' tz
  if [[ $mounts == 1 ]]; then
    requires="RequiresMountsFor=$old_home $workspace"
    cat > "$units/home-t3dev.mount" <<EOF
[Unit]
Description=T3 home at its earlier path ($old_home)
RequiresMountsFor=$home
[Mount]
What=$home
Where=$old_home
Type=none
Options=bind
[Install]
WantedBy=local-fs.target
EOF
    cat > "$units/workspace.mount" <<EOF
[Unit]
Description=T3 projects at $workspace
RequiresMountsFor=$home
[Mount]
What=$home/projects
Where=$workspace
Type=none
Options=bind
[Install]
WantedBy=local-fs.target
EOF
  fi
  cat > "$units/t3code.service" <<EOF
[Unit]
Description=T3 Code
Wants=network-online.target
After=network-online.target local-fs.target
$requires
StartLimitIntervalSec=0
[Service]
Type=simple
EnvironmentFile=$conf/image.env
EnvironmentFile=$conf/t3code.env
Environment=T3_NATIVE=1 HOME=/root
WorkingDirectory=$workspace
ExecStart=/usr/bin/tini -s -g -- /usr/local/bin/entrypoint.sh t3-serve
KillMode=mixed
TimeoutStopSec=60
Restart=always
RestartSec=5
LimitNOFILE=1048576
TasksMax=infinity
[Install]
WantedBy=multi-user.target
EOF
  if [[ $access == 1 ]]; then
    cat > "$units/t3code-access.service" <<EOF
[Unit]
Description=T3 Code Cloudflare Access proxy
Wants=t3code.service
After=t3code.service
StartLimitIntervalSec=0
[Service]
Type=simple
User=t3code-access
EnvironmentFile=$conf/access.env
ExecStart=/usr/local/bin/node $libdir/access.mjs
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
  fi
  # Updates run at 4am in T3's own time zone.
  tz=$(env_get "$conf/t3code.env" TZ)
  [[ -n $tz && -e /usr/share/zoneinfo/$tz ]] || tz=
  cat > "$units/t3code-update.service" <<EOF
[Unit]
Description=Install the newest T3 Code release
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$libdir/install.sh update --auto
EOF
  cat > "$units/t3code-update.timer" <<EOF
[Unit]
Description=Daily T3 Code update
[Timer]
OnCalendar=*-*-* 04:00:00${tz:+ $tz}
RandomizedDelaySec=30m
Persistent=true
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

wait_for_t3() {
  local port
  port=$(env_get "$conf/t3code.env" T3CODE_PORT); port=${port:-3773}
  for _ in {1..150}; do
    curl -fsS --max-time 3 "http://127.0.0.1:$port/.well-known/t3/environment" > /dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# The Access proxy's own self test (Cloudflare's signing keys and a native T3
# session), then an unauthenticated request on its public port must be refused.
check_access() {
  local port host origin code addr
  for _ in {1..60}; do
    if systemd-run --quiet --wait --pipe --collect -p User=t3code-access -p EnvironmentFile="$conf/access.env" \
      -E SELF_TEST=1 /usr/local/bin/node "$libdir/access.mjs" > "$state/check.log" 2>&1; then
      break
    fi
    sleep 2
  done
  grep -q 'verified' "$state/check.log" || { cat "$state/check.log" >&2; return 1; }
  port=$(env_get "$conf/access.env" ACCESS_LISTEN_PORT)
  addr=$(env_get "$conf/access.env" ACCESS_LISTEN_HOST)
  [[ -n $addr && $addr != 0.0.0.0 && $addr != :: ]] || addr=127.0.0.1
  origin=$(env_get "$conf/access.env" PUBLIC_ORIGIN); host=${origin#https://}
  for _ in {1..25}; do
    code=$(curl --max-time 3 -s -o /dev/null -w '%{http_code}' -H "Host: $host" "http://$addr:$port/" || true)
    [[ $code == 401 ]] && return 0
    sleep 2
  done
  # Say what answered, so the failure explains itself.
  [[ $code == 000 ]] && code=''
  log "a request for $host to the Access proxy at $addr:${port:-<no ACCESS_LISTEN_PORT>} got ${code:-no answer}; it must get 401 (sign in)"
  case $code in
    '') log 'nothing answered there' ;;
    403) log "whatever answers there refused $host, so it is not the Access proxy running with $conf/access.env" ;;
    *) log 'something other than the Access proxy may be answering there' ;;
  esac
  if [[ -n $port ]] && command -v ss > /dev/null; then
    log "listening on port $port:"; ss -ltnpH "sport = :$port" >&2 || true
  fi
  return 1
}

verify_native() {
  wait_for_t3 || { log 'T3 Code did not come up'; journalctl -u t3code --no-pager -n 40 >&2 || true; return 1; }
  if [[ -f $units/t3code-access.service ]]; then
    # 2: T3 Code itself is up and only the Access proxy check fails.
    check_access || { log 'the Access proxy check failed'; journalctl -u t3code-access --no-pager -n 20 >&2 || true; return 2; }
  fi
  log 'T3 Code is up'
}

# --- what was installed inside the container ------------------------------------
# capture_container CONTAINER IMAGE, while it still runs. Keeps in $keep:
#   container-packages.txt    packages installed in the container on top of its image
#   container-changes.tar.gz  every file it changed outside its volumes and /tmp
#   container-apt/            its apt sources and keys
capture_container() {
  local ctr=$1 image=$2
  install -d -m 0700 "$keep"
  log 'recording what was installed inside the container'
  docker exec -u 0 "$ctr" apt-mark showmanual < /dev/null | sort -u > "$keep/container-manual.txt"
  docker run --rm --entrypoint apt-mark "$image" showmanual < /dev/null | sort -u > "$keep/image-manual.txt"
  comm -23 "$keep/container-manual.txt" "$keep/image-manual.txt" > "$keep/container-packages.txt"
  docker diff "$ctr" < /dev/null | sed -n 's/^[AC] //p' |
    grep -vE '^/(tmp|var/tmp|proc|sys|dev|run|home|workspace|var/cache|var/lib/apt/lists)(/|$)' > "$keep/container-changes.list" || true
  if [[ -s $keep/container-changes.list ]]; then
    docker exec -i -u 0 "$ctr" tar -czf - --no-recursion --ignore-failed-read -T - < "$keep/container-changes.list" \
      > "$keep/container-changes.tar.gz" 2> "$keep/container-changes.err" ||
      fail "Could not save the container's changed files (see $keep/container-changes.err). Nothing was changed."
  fi
  rm -rf "$keep/container-apt" && mkdir -p "$keep/container-apt"
  docker exec -u 0 "$ctr" sh -c 'cd / && tar -cf - etc/apt/sources.list.d etc/apt/keyrings etc/apt/trusted.gpg.d usr/share/keyrings 2>/dev/null' \
    < /dev/null | tar -xf - -C "$keep/container-apt" 2> /dev/null || true
  docker exec -u 0 "$ctr" sh -c '. /etc/os-release; echo "$VERSION_CODENAME"' < /dev/null > "$keep/container-codename" || true
  log "  $(wc -l < "$keep/container-packages.txt") added packages, $(wc -l < "$keep/container-changes.list") changed paths"
}

# install_container_extras: the same packages here, then the container's own
# files under /usr/local and /opt that nothing here already provides.
install_container_extras() {
  local host_cn pkgs=() missing=() pkg file rel
  [[ -f $keep/container-packages.txt ]] || return 0
  host_cn=$(host_release)
  # The container's extra apt sources only fit a host on the same Debian.
  if [[ $(cat "$keep/container-codename" 2> /dev/null) == "$host_cn" ]]; then
    while IFS= read -r -d '' file; do
      rel=${file#"$keep/container-apt/"}
      [[ -e /$rel ]] && continue
      install -D -m 0644 "$file" "/$rel"
      log "  added apt source /$rel from the container"
    done < <(find "$keep/container-apt" -type f -print0)
    apt-get -o Acquire::Retries=8 update < /dev/null > /dev/null 2>&1 || true
  fi
  while IFS= read -r pkg; do
    [[ -n $pkg ]] || continue
    if apt-cache show "$pkg" > /dev/null 2>&1; then pkgs+=("$pkg"); else missing+=("$pkg"); fi
  done < "$keep/container-packages.txt"
  if [[ ${#pkgs[@]} -gt 0 ]]; then
    log "installing what was added inside the container: ${pkgs[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs[@]}" < /dev/null ||
      log "WARNING: some container packages did not install; the list is in $keep/container-packages.txt"
  fi
  if [[ ${#missing[@]} -gt 0 ]]; then
    printf '%s\n' "${missing[@]}" > "$keep/not-available-here.txt"
    log "WARNING: not in this machine's apt sources: ${missing[*]} (listed in $keep/not-available-here.txt)"
  fi
  if [[ -s $keep/container-changes.tar.gz ]]; then
    tar -xzf "$keep/container-changes.tar.gz" -C / --skip-old-files --numeric-owner --wildcards \
      --exclude='opt/t3' --exclude='opt/t3-*' --exclude='opt/mise' --exclude='opt/examples' \
      --exclude='usr/local/lib/t3*' --exclude='usr/local/share/t3-client' \
      'usr/local/*' 'opt/*' 2> /dev/null || true
  fi
}

# --- migrate ----------------------------------------------------------------------
note() { printf '%s=%s\n' "$1" "$2" >> "$journal"; }
noted() { [[ -f $journal ]] && grep -qx "$1=1" "$journal"; }
dc() (cd -- "$docker_root" && docker compose --env-file "$docker_root/.env" "$@")

rollback_migration() {
  [[ -f $journal ]] || fail 'No migration to roll back.'
  local ts uid
  ts=$(sed -n 's/^TS=//p' "$journal"); uid=$(sed -n 's/^UID=//p' "$journal")
  log 'rolling back to the Docker deployment'
  systemctl disable --now t3code-update.timer t3code-access.service t3code.service 2> /dev/null || true
  systemctl disable --now workspace.mount home-t3dev.mount 2> /dev/null || true
  if noted SYMLINKS; then
    [[ ! -L $workspace ]] || rm -f "$workspace"
    [[ ! -L $old_home ]] || rm -f "$old_home"
  fi
  if noted MOVED_HOME; then
    mountpoint -q "$workspace" || rmdir "$workspace" 2> /dev/null || true
    mountpoint -q "$old_home" || rmdir "$old_home" 2> /dev/null || true
    if [[ -d $home && ! -e $docker_root/home ]]; then mv "$home" "$docker_root/home"; fi
  fi
  if noted MOVED_STOCK && [[ -d $old_home.stock-$ts && ! -e $old_home ]]; then mv "$old_home.stock-$ts" "$old_home"; fi
  if noted RENAMED_USER && id t3 > /dev/null 2>&1 && ! id t3dev > /dev/null 2>&1; then
    usermod -l t3dev -d "$old_home" t3
  fi
  if noted RENAMED_GROUP && getent group t3 > /dev/null && ! getent group t3dev > /dev/null; then groupmod -n t3dev t3; fi
  if noted LINGER; then loginctl enable-linger t3dev || true; fi
  rm -f "$units/t3code.service" "$units/t3code-access.service" "$units/workspace.mount" "$units/home-t3dev.mount" \
    "$units/t3code-update.service" "$units/t3code-update.timer" "$units/t3code-update-request.path" \
    "$units/t3code-update-request.service" "$conf/t3code.env" "$conf/access.env"
  rm -rf "$updates"
  systemctl daemon-reload
  dc up -d
  mv "$journal" "$state/migration-rolled-back-$(date +%s).env"
  log "the Docker deployment in $docker_root is running again (uid $uid)"
}

migrate() {
  require_root_systemd
  local codename; codename=$(host_release)
  [[ ! -f $journal ]] || fail "A migration was already started ($journal). Undo it with: $0 rollback-migration"
  [[ ! -f $conf/t3code.env ]] || fail "T3 Code is already installed natively here ($conf)."
  [[ -f $docker_root/compose.yaml && -f $docker_root/.env && -d $docker_root/home ]] ||
    fail "No Docker deployment with a home folder in $docker_root. Nothing was changed."
  [[ $(cat "$docker_root/migration-state" 2> /dev/null) == installed ]] || fail 'The Docker deployment is not in its installed state. Nothing was changed.'
  [[ ! -e $docker_root/image-upgrade ]] || fail "An image update is pending in $docker_root/image-upgrade. Nothing was changed."
  command -v docker > /dev/null && docker compose version > /dev/null || fail 'Docker Compose is needed to read the deployment. Nothing was changed.'
  need_tools

  local cfg uid gid owner group t3env accessenv host_ip published single volume ts ctr image need vol_kib
  cfg=$(dc config --format json) || fail 'Could not read the Docker deployment configuration. Nothing was changed.'
  uid=$(jq -er '.services.t3.environment.PUID' <<<"$cfg") && gid=$(jq -er '.services.t3.environment.PGID' <<<"$cfg") ||
    fail 'The deployment does not name its user ids. Nothing was changed.'
  owner=$(getent passwd "$uid" | cut -d: -f1)
  [[ $owner == t3dev ]] || fail "Expected uid $uid to be t3dev, found '${owner:-nobody}'. Nothing was changed."
  ! id t3 > /dev/null 2>&1 || fail 'A user named t3 already exists here. Nothing was changed.'
  [[ $(stat -c %u "$docker_root/home") == "$uid" ]] || fail "$docker_root/home is not owned by t3dev. Nothing was changed."
  [[ ! -e $home ]] || fail "$home already exists. Nothing was changed."
  [[ ! -e $workspace ]] || [[ -d $workspace && -z $(ls -A "$workspace") ]] || fail "$workspace exists and is not empty. Nothing was changed."
  [[ $(stat -c %d "$docker_root/home") == "$(stat -c %d /home)" ]] ||
    fail "$docker_root/home and /home are on different filesystems, so the home would have to be copied. Nothing was changed."
  single=$(jq -r '.services.t3.environment.T3_SINGLE_PORT // empty' <<<"$cfg")
  [[ $single =~ ^[0-9]+$ ]] || fail 'Expected the deployment to serve T3 on one port (T3_SINGLE_PORT). Nothing was changed.'
  jq -e '.services.access' > /dev/null <<<"$cfg" || fail 'Expected the deployment to have an Access proxy. Nothing was changed.'
  host_ip=$(jq -r '.services.access.ports[0].host_ip // empty' <<<"$cfg")
  [[ -n $host_ip ]] || host_ip=0.0.0.0
  published=$(jq -er '.services.access.ports[0].published' <<<"$cfg") || fail 'The Access proxy publishes no port. Nothing was changed.'
  volume=$(jq -r '.volumes.services.name // empty' <<<"$cfg")
  ctr=$(dc ps -q t3) && [[ -n $ctr ]] || fail 'The T3 container is not running; start it so what was installed in it can be read. Nothing was changed.'
  image=$(docker inspect -f '{{.Config.Image}}' "$ctr") || fail 'Could not read the container image. Nothing was changed.'
  vol_kib=0
  if [[ -n $volume ]] && docker volume inspect "$volume" > /dev/null 2>&1; then
    vol_kib=$(du -sk "$(docker volume inspect -f '{{.Mountpoint}}' "$volume")" | cut -f1)
  fi
  need=$(( 8 + vol_kib / 1048576 ))
  (( $(gib_free /) >= need )) ||
    fail "Needs ${need} GiB free on / (packages, T3 files, the container's own changes); $(gib_free /) GiB is free. Nothing was changed."
  # Bind mounts keep /home/t3dev and /workspace, the paths T3's threads and
  # projects were saved under, exactly as the container saw them.
  local probe mounts=1; probe=$(mktemp -d)
  mkdir "$probe/a" "$probe/b"
  if mount --bind "$probe/a" "$probe/b" 2> /dev/null; then
    umount "$probe/b"
  else
    mounts=0
    log 'bind mounts are not allowed here; /home/t3dev and /workspace will be symlinks'
  fi
  rm -rf "$probe"
  log "Debian $codename, Docker deployment $docker_root (uid $uid), $(gib_free /) GiB free: checks passed"

  # Everything up to the cutover runs beside the live deployment.
  stage_bundle "${T3_NATIVE_TAG:-}"
  install_packages "$state/staging/.bundle/packages.txt"
  check_bundle "$state/staging"
  capture_container "$ctr" "$image"
  install_container_extras
  apply_bundle "$state/staging" || fail 'Could not install the T3 files. T3 is still running in Docker.'

  t3env=$(jq --arg uid "$uid" --arg gid "$gid" '.services.t3.environment + {
      T3CODE_HOST: "127.0.0.1", T3_SETUP_HOST: "127.0.0.1", T3_SINGLE_PORT_HOST: "127.0.0.1",
      PUID: $uid, PGID: $gid, T3_NATIVE: "1" }' <<<"$cfg")
  accessenv=$(jq --arg host "$host_ip" --arg port "$published" --arg up "http://127.0.0.1:$single" \
    '.services.access.environment + { ACCESS_LISTEN_HOST: $host, ACCESS_LISTEN_PORT: $port, ACCESS_UPSTREAM: $up }' <<<"$cfg")
  install -d -m 0755 "$conf"
  to_envfile <<<"$t3env" > "$conf/t3code.env.next" && chmod 0600 "$conf/t3code.env.next" && mv -f "$conf/t3code.env.next" "$conf/t3code.env"
  to_envfile <<<"$accessenv" > "$conf/access.env.next" && chmod 0600 "$conf/access.env.next" && mv -f "$conf/access.env.next" "$conf/access.env"

  # --- cutover: T3 is down from here until the native service answers ----------
  ts=$(date +%s)
  printf 'TS=%s\nUID=%s\nDOCKER_ROOT=%s\n' "$ts" "$uid" "$docker_root" > "$journal"
  trap 'result=$?; if (( result != 0 )); then log "migration failed; putting Docker back"; rollback_migration || log "Finish it with: $libdir/install.sh rollback-migration"; fi' EXIT
  log 'stopping the Docker deployment'
  dc stop
  if [[ -n $volume ]] && docker volume inspect "$volume" > /dev/null 2>&1; then
    install -d -m 0755 "$services_dir"
    rsync -aH --numeric-ids "$(docker volume inspect -f '{{.Mountpoint}}' "$volume")/" "$services_dir/"
  fi
  # A stock T3's user manager would keep t3dev busy and block the rename.
  if [[ -e /var/lib/systemd/linger/t3dev ]]; then note LINGER 1; loginctl disable-linger t3dev; fi
  systemctl stop "user@$uid.service" 2> /dev/null || true
  # Zombies own nothing and cannot be killed; only live processes block it.
  for _ in {1..10}; do [[ -z $(live_procs "$uid") ]] && break; sleep 1; done
  [[ -z $(live_procs "$uid") ]] || fail "Processes still run as t3dev: $(live_procs "$uid" | head -n 3)"
  group=$(getent group "$gid" | cut -d: -f1)
  # Each step is journaled before it runs; the rollback checks what is
  # actually there, so a power cut between the two is still undone.
  note RENAMED_USER 1; usermod -l t3 -d "$home" t3dev
  if [[ $group == t3dev ]]; then note RENAMED_GROUP 1; groupmod -n t3 t3dev; fi
  if [[ -e $old_home ]]; then note MOVED_STOCK 1; mv "$old_home" "$old_home.stock-$ts"; fi
  note MOVED_HOME 1; mv "$docker_root/home" "$home"
  install -d -o "$uid" -g "$gid" "$home/projects"
  if [[ -d $workspace ]]; then rmdir "$workspace"; fi
  if [[ $mounts == 1 ]]; then
    mkdir -p "$old_home" "$workspace"
  else
    note SYMLINKS 1; ln -s "$home" "$old_home"; ln -s "$home/projects" "$workspace"
  fi
  prepare_host "$uid" "$gid"
  write_units "$mounts" 1
  write_update_units
  if [[ $mounts == 1 ]]; then systemctl enable --now home-t3dev.mount workspace.mount; fi
  systemctl enable --now t3code.service t3code-access.service
  verify_native
  trap - EXIT
  systemctl enable --now t3code-update.timer
  mv "$journal" "$state/migrated-$ts.env"
  rm -rf "$state/staging"
  log "Done. T3 Code $(cat "$state/installed-tag") runs natively and starts at boot."
  log "Your home is $home (also at $old_home and $workspace, as before)."
  log "What the container had installed is kept in $keep. The stopped Docker deployment stays in $docker_root."
  log "Undo: $libdir/install.sh rollback-migration    Delete Docker for good: $libdir/install.sh remove-docker"
}

# --- install ------------------------------------------------------------------------
fresh_install() {
  require_root_systemd
  host_release > /dev/null
  [[ ! -f $conf/t3code.env ]] || fail "T3 Code is already installed here ($conf). Use update."
  need_tools
  local bind=${T3_BIND:-127.0.0.1} port=${T3_PORT:-8080} access=0 uid gid
  [[ $port =~ ^[0-9]+$ ]] || fail 'T3_PORT must be a port number.'
  [[ -z ${ACCESS_TEAM:-} ]] || access=1
  (( $(gib_free /) >= 6 )) || fail "Needs 6 GiB free on /; $(gib_free /) GiB is free."
  stage_bundle "${T3_NATIVE_TAG:-}"
  install_packages "$state/staging/.bundle/packages.txt"
  check_bundle "$state/staging"
  if ! id t3 > /dev/null 2>&1; then useradd -m -s /bin/bash -U t3; usermod -p '*' t3; fi
  uid=$(id -u t3) gid=$(id -g t3)
  install -d -o "$uid" -g "$gid" "$home" "$workspace"
  apply_bundle "$state/staging" || fail 'Could not install the T3 files.'
  prepare_host "$uid" "$gid"
  install -d -m 0755 "$conf"
  jq -n --arg uid "$uid" --arg gid "$gid" --arg url "${T3_PUBLIC_URL:-}" --arg tz "$(cat /etc/timezone 2> /dev/null || echo UTC)" \
    --arg single "$([[ $access == 1 ]] && echo 8080 || echo "$port")" --arg bind "$([[ $access == 1 ]] && echo 127.0.0.1 || echo "$bind")" \
    --arg sudo "${T3_ALLOW_SUDO:-0}" --arg pre "${T3_PREINSTALL:-all}" --arg trust "${T3_TRUST_PROXY_HEADERS:-0}" \
    '{ PUID: $uid, PGID: $gid, TZ: $tz, T3_PUBLIC_URL: $url, T3_SINGLE_PORT: $single, T3_SINGLE_PORT_HOST: $bind,
       T3CODE_HOST: "127.0.0.1", T3_SETUP_HOST: "127.0.0.1", T3_TRUST_PROXY_HEADERS: $trust,
       T3_ALLOW_SUDO: $sudo, T3_PREINSTALL: $pre, T3_PERSIST_AGENT_CREDENTIALS: "1", T3_NATIVE: "1" }' |
    to_envfile > "$conf/t3code.env"
  chmod 0600 "$conf/t3code.env"
  if [[ $access == 1 ]]; then
    [[ -n ${T3_SETUP_KEY:-} ]] || T3_SETUP_KEY=$(openssl rand -hex 32)
    printf 'T3_SETUP_KEY="%s"\n' "$T3_SETUP_KEY" >> "$conf/t3code.env"
    jq -n --arg origin "${T3_PUBLIC_URL:?Set T3_PUBLIC_URL for the Access proxy}" --arg team "$ACCESS_TEAM" \
      --arg aud "${ACCESS_AUD:?Set ACCESS_AUD}" --arg emails "${ACCESS_EMAILS:?Set ACCESS_EMAILS}" \
      --arg key "$T3_SETUP_KEY" --arg pw "${T3_WEBUI_PASSWORD:-}" --arg host "$bind" --arg port "$port" \
      '{ PUBLIC_ORIGIN: $origin, ACCESS_TEAM: $team, ACCESS_AUD: $aud, ACCESS_EMAILS: $emails, T3_SETUP_KEY: $key,
         T3_WEBUI_PASSWORD: $pw, ACCESS_LISTEN_HOST: $host, ACCESS_LISTEN_PORT: $port, ACCESS_UPSTREAM: "http://127.0.0.1:8080" }' |
      to_envfile > "$conf/access.env"
    chmod 0600 "$conf/access.env"
  fi
  write_units 0 "$access"
  write_update_units
  systemctl enable --now t3code.service
  [[ $access == 0 ]] || systemctl enable --now t3code-access.service
  verify_native || fail 'T3 Code did not come up; see: journalctl -u t3code'
  systemctl enable --now t3code-update.timer
  rm -rf "$state/staging"
  log "T3 Code $(cat "$state/installed-tag") is running on $bind:$port and starts at boot."
}

# --- update --------------------------------------------------------------------------
restart_t3() {
  systemctl stop t3code-access.service 2> /dev/null || true
  systemctl restart t3code.service
  if [[ -f $units/t3code-access.service ]]; then systemctl start t3code-access.service; fi
}

update_native() {
  local auto=$1 force=$2 tag=$3 json latest previous=$state/previous
  require_root_systemd
  [[ -f $conf/image.env && -f $units/t3code.service ]] || fail 'T3 Code is not installed natively here.'
  write_update_units
  if [[ $auto == 1 && -e $conf/no-auto-update ]]; then log 'automatic updates are off'; return 0; fi
  need_tools
  reporting=1
  report checking
  if [[ -z $tag ]]; then
    json=$(release_json) || fail "Could not reach $REPO's releases."
    latest=$(jq -er .tag_name <<<"$json") || fail 'The latest release has no tag.'
    report_latest=$latest report_checked=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  else
    latest=$tag
  fi
  if [[ $latest == "$(cat "$state/installed-tag" 2> /dev/null)" && $force != 1 ]]; then
    log "Already up to date ($latest)."
    report current
    return 0
  fi
  report updating "Installing $latest. T3 Code restarts near the end."
  (( $(gib_free /) >= 4 )) || fail "Needs 4 GiB free on / to update safely; $(gib_free /) GiB is free. Nothing was changed."
  stage_bundle "$latest"
  if ! cmp -s "$state/staging/.bundle/packages.txt" "$libdir/packages.txt"; then
    install_packages "$state/staging/.bundle/packages.txt"
  fi
  check_bundle "$state/staging"
  # An Access proxy check that already fails says nothing about the new
  # version, so then only T3 Code itself decides whether the update worked.
  local access_ok=1 rc=1
  if [[ -f $units/t3code-access.service ]] && systemctl is-active --quiet t3code.service; then
    log 'checking the Access proxy before updating'
    if ! check_access; then
      access_ok=0
      log "the Access proxy check already fails on the installed version; updating anyway, and judging $latest on T3 Code alone"
    fi
  fi
  log "updating $(cat "$state/installed-tag" 2> /dev/null || echo '?') -> $latest"
  backup_installed "$previous" || fail 'Could not keep a copy of the installed version. Nothing was changed.'
  systemctl stop t3code-access.service 2> /dev/null || true
  systemctl stop t3code.service
  if apply_bundle "$state/staging" && restart_t3; then
    rc=0
    verify_native || rc=$?
  fi
  if [[ $rc == 0 || ( $rc == 2 && $access_ok == 0 ) ]]; then
    rm -rf "$state/staging" "$previous"
    if [[ $rc == 2 ]]; then
      log "Updated to $latest. T3 Code is up, but the Access proxy check still fails, as it did before; the lines above say what answered."
      report updated "Updated to $latest. The Access proxy check fails, as it did before this update."
    else
      log "Updated to $latest."
      report updated "Updated to $latest."
    fi
    return 0
  fi
  log 'the new version did not come up; putting the previous one back'
  systemctl stop t3code-access.service 2> /dev/null || true
  systemctl stop t3code.service
  apply_bundle "$previous" || fail "Could not restore the previous version; it is kept in $previous."
  restart_t3
  rc=0
  verify_native || rc=$?
  if [[ $rc == 2 ]]; then
    rm -rf "$state/staging" "$previous"
    fail "Update to $latest rolled back. T3 Code is running $(cat "$state/installed-tag"), but its Access proxy check fails on that version too, so the cause is this machine's Access settings ($conf/access.env), not the release. See the lines above."
  fi
  [[ $rc == 0 ]] || fail 'The previous version did not come back either; see: journalctl -u t3code'
  rm -rf "$state/staging" "$previous"
  fail "Update to $latest rolled back; $(cat "$state/installed-tag") is running."
}

remove_docker() {
  [[ $EUID == 0 ]] || fail 'Run as root.'
  compgen -G "$state/migrated-*.env" > /dev/null || fail 'No completed migration; nothing to remove.'
  systemctl is-active --quiet t3code.service || fail 'The native T3 Code service is not running; keeping Docker.'
  [[ -d $home/.t3 ]] || fail "$home/.t3 is missing; keeping Docker."
  if [[ -f $docker_root/compose.yaml ]]; then dc down --rmi all --volumes || true; fi
  docker system prune -af --volumes || true
  systemctl disable --now docker.service docker.socket containerd.service 2> /dev/null || true
  log "Docker's containers, images and volumes are gone and Docker is stopped."
  log "$docker_root keeps its .env and backups; $keep keeps what the container had installed."
}

check_native() {
  local json
  require_root_systemd
  [[ -f $conf/image.env ]] || fail 'T3 Code is not installed natively here.'
  need_tools
  reporting=1
  report checking
  json=$(release_json) || fail "Could not reach $REPO's releases."
  report_latest=$(jq -er .tag_name <<<"$json") || fail 'The latest release has no tag.'
  report_checked=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [[ $report_latest == "$(cat "$state/installed-tag" 2> /dev/null)" ]]; then
    report current
    log "Up to date ($report_latest)."
  else
    report available
    log "$report_latest is available."
  fi
}

# Answers what Setup asked for: an update wins over a check. The request files
# go first, so the path unit does not start this again for the same request.
serve_requests() {
  local want=''
  [[ -e $updates/request/check ]] && want=check
  [[ -e $updates/request/update ]] && want=update
  find "$updates/request" -mindepth 1 -delete 2> /dev/null || true
  case $want in
    update) update_native 0 0 '' ;;
    check) check_native ;;
  esac
}

status() {
  systemctl --no-pager --lines=0 status t3code.service t3code-access.service t3code-update.timer 2> /dev/null || true
  if [[ -f $state/installed-tag ]]; then log "installed: $(cat "$state/installed-tag")"; fi
}

main() {
  local cmd=${1:-} auto=0 force=0 tag='' arg
  case $cmd in
    migrate|migrate-docker) migrate ;;
    rollback-migration) [[ $EUID == 0 ]] || fail 'Run as root.'; rollback_migration ;;
    install) fresh_install ;;
    update)
      for arg in "${@:2}"; do
        case $arg in --auto) auto=1 ;; --force) force=1 ;; *) tag=$arg ;; esac
      done
      [[ -z $tag || $tag =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$ ]] || fail 'Pass a release tag.'
      update_native "$auto" "$force" "$tag" ;;
    auto-update)
      case ${2:-} in
        on) rm -f "$conf/no-auto-update"; systemctl enable --now t3code-update.timer; report "$(last_phase)"; log 'daily updates on' ;;
        off) touch "$conf/no-auto-update"; systemctl disable --now t3code-update.timer; report "$(last_phase)"; log 'daily updates off' ;;
        *) fail 'Use auto-update on or auto-update off.' ;;
      esac ;;
    remove-docker) remove_docker ;;
    check) check_native ;;
    serve-requests) serve_requests ;;
    status) status ;;
    *) fail 'Use migrate, rollback-migration, install, update [TAG], check, auto-update on|off, remove-docker or status.' ;;
  esac
}

# The tests source this file for its functions.
[[ ${T3_NATIVE_LIB:-0} == 1 ]] || main "$@"
