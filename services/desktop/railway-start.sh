#!/usr/bin/env bash
# railway-start: boots the linuxserver.io webtop desktop when its /init cannot.
#
# Why: Railway runs its own init (podman-init) as PID 1. The image's /init
# (s6-overlay 3.2.1.0) execs s6-overlay-suexec, which exits with "can only run
# as pid 1" in that case, so no desktop, nginx or Selkies would ever start.
# s6-svscan and s6-rc themselves do not need PID 1, so this script does the
# PID 1 part itself and then runs the image's own stage 2 unchanged:
#
#  1. Checks PORT, CUSTOM_USER and PASSWORD. No variable fails the deploy:
#     invalid ports and login names fall back to the defaults, and without a
#     usable password (8-256 bytes, one line) the login is locked with a
#     random password nobody knows. This template never serves an open desktop.
#  2. Writes the nginx login file (SHA-512 crypt) and removes PASSWORD from
#     the environment, so no service, desktop app or terminal can read it.
#  3. Prepares /run like s6-overlay's preinit and saves the environment to
#     /run/s6/container_environment, which the image's with-contenv reads.
#  4. Starts s6-svscan on /run/service with a clean environment.
#  5. Stage 2, as in s6-overlay's rc.init: the S6_STAGE2_HOOK (docker-mods),
#     s6-rc-compile, s6-rc-init and "s6-rc change top". All upstream init
#     steps and services (Xvfb, D-Bus, PulseAudio, nginx, Selkies, XFCE,
#     cron) start in their declared order, and s6-supervise restarts any
#     service that dies.
#     Selkies is then watched: /healthz turns healthy once it has answered,
#     and a Selkies that hangs is restarted on its own. Railway keeps calling
#     /healthz on a live deploy and kills the whole container when it fails,
#     so a busy desktop must not make it fail.
#     When memory pressure stalls the container, the largest desktop app is
#     closed (guard_memory).
#  6. Reinstalls requested apt packages in the background.
#  7. SIGTERM: services go down in order, s6-svscan stops, exit 0. If
#     s6-svscan dies on its own, exit 1 so Railway restarts the container.
set -Eeuo pipefail

readonly SCANDIR="/run/service"
readonly S6_RUN_DIR="/run/s6"
readonly ENV_DIR="/run/s6/container_environment"
readonly S6_DB="/run/s6/db"
readonly S6_LIVE="/run/s6-rc"
readonly SITE_SOURCES="/etc/s6-overlay/s6-rc.d"
readonly OVERLAY_SOURCES="/package/admin/s6-overlay/etc/s6-rc/sources"
readonly HTPASSWD_FILE="/etc/nginx/.htpasswd"
readonly CONFIG_DIR="/config"
readonly MIN_PASSWORD_LENGTH=8
readonly RECOMMENDED_PASSWORD_LENGTH=12
readonly DEFAULT_PORT=3000
readonly DEFAULT_HTTPS_PORT=3001
readonly DEFAULT_WS_PORT=8082
readonly DEFAULT_USER="debian"
readonly DEFAULT_SHM_SIZE="1G"
readonly SVSCAN_START_TRIES=100
readonly STOP_TIMEOUT_MS=10000
readonly READY_DIR="/run/railway-desktop"
readonly READY_FILE="${READY_DIR}/ready"
readonly SELKIES_SERVICE="${SCANDIR}/svc-selkies"
readonly SELKIES_START_INTERVAL=2
readonly SELKIES_CHECK_INTERVAL=30
readonly SELKIES_MAX_FAILURES=6
readonly PRESSURE_FILE="/sys/fs/cgroup/memory.pressure"
readonly PRESSURE_LIMIT=5
readonly STALL_MIN_US=100000 # 5 % of the 2 s between checks
readonly APP_CHECK_INTERVAL=2
readonly PRESSURE_MAX_CHECKS=2
readonly APP_OOM_SCORE=500
readonly APP_MIN_PAGES=4096 # 16 MiB in 4 KiB pages

case ":${PATH}:" in
  *:/command:*) ;;
  *) PATH="/command:${PATH}" ;;
esac
export PATH
readonly S6_PATH="$PATH"

SVSCAN_PID=""
STAGE2_PID=""
WATCH_PID=""
GUARD_PID=""

log() { printf '[railway-start] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

is_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

# free_port FIRST USED...: the first port from FIRST upwards not in USED.
free_port() {
  local port="$1" used=" ${*:2} "
  while [[ "$used" == *" ${port} "* ]]; do port=$(( port + 1 )); done
  printf '%s\n' "$port"
}

# A failed start leaves the user with a dead deploy, so unusable values are
# replaced by safe ones with a warning instead.
lock_login() {
  log "WARNING: $* The login is locked until you fix PASSWORD in the service Variables and redeploy."
  PASSWORD="$(openssl rand -hex 32)"
}

validate_settings() {
  local https_port="${CUSTOM_HTTPS_PORT:-$DEFAULT_HTTPS_PORT}"
  local ws_port="${CUSTOM_WS_PORT:-$DEFAULT_WS_PORT}"

  PORT="${PORT:-$DEFAULT_PORT}"
  if ! is_port "$PORT"; then
    log "WARNING: PORT must be a number between 1 and 65535 (got '${PORT}'). Using ${DEFAULT_PORT}."
    PORT="$DEFAULT_PORT"
  fi
  if ! is_port "$https_port"; then
    log "WARNING: CUSTOM_HTTPS_PORT must be a port number (got '${https_port}'). Using ${DEFAULT_HTTPS_PORT}."
    https_port="$DEFAULT_HTTPS_PORT"
  fi
  if ! is_port "$ws_port"; then
    log "WARNING: CUSTOM_WS_PORT must be a port number (got '${ws_port}'). Using ${DEFAULT_WS_PORT}."
    ws_port="$DEFAULT_WS_PORT"
  fi
  # Railway checks and routes to PORT, so PORT stays and the internal ports move.
  # Not possible for 3001: init-nginx rewrites that number in its site file.
  if (( PORT == DEFAULT_HTTPS_PORT )); then
    log "WARNING: PORT ${DEFAULT_HTTPS_PORT} is reserved. Using ${DEFAULT_PORT}: set PORT to ${DEFAULT_PORT} in the service Variables."
    PORT="$DEFAULT_PORT"
  fi
  if (( PORT == https_port || PORT == ws_port || https_port == ws_port )); then
    https_port="$(free_port "$DEFAULT_HTTPS_PORT" "$PORT")"
    ws_port="$(free_port "$DEFAULT_WS_PORT" "$PORT" "$https_port")"
    log "WARNING: PORT ${PORT}, CUSTOM_HTTPS_PORT and CUSTOM_WS_PORT must differ. Using ${https_port} and ${ws_port} for the last two."
  fi
  export CUSTOM_HTTPS_PORT="$https_port" CUSTOM_WS_PORT="$ws_port"
  if [[ -n "${CUSTOM_PORT:-}" && "${CUSTOM_PORT}" != "$PORT" ]]; then
    log "CUSTOM_PORT=${CUSTOM_PORT} is ignored: nginx listens on PORT=${PORT}, the port Railway routes to."
  fi
  export PORT CUSTOM_PORT="$PORT"
  # nginx does the login; Selkies' own basic auth would need the password we remove before it starts.
  export SELKIES_ENABLE_BASIC_AUTH=false

  # Names and passwords typed into the deploy form must not fail the deploy
  # or open the desktop: a bad login name falls back to the default, and an
  # unusable password locks the login.
  CUSTOM_USER="${CUSTOM_USER:-$DEFAULT_USER}"
  if [[ ! "$CUSTOM_USER" =~ ^[A-Za-z0-9._@-]{1,64}$ ]]; then
    log "WARNING: CUSTOM_USER may only contain letters, digits and . _ @ - (1-64 characters). Signing in as '${DEFAULT_USER}' instead."
    CUSTOM_USER="$DEFAULT_USER"
  fi
  export CUSTOM_USER

  PASSWORD="${PASSWORD:-}"
  if (( ${#PASSWORD} < MIN_PASSWORD_LENGTH )); then
    lock_login "PASSWORD is empty or shorter than ${MIN_PASSWORD_LENGTH} characters."
  elif [[ "$PASSWORD" == *$'\n'* ]]; then
    lock_login "PASSWORD must be a single line."
  # openssl passwd silently truncates input longer than 256 bytes; count bytes, not characters.
  elif (( $(printf '%s' "$PASSWORD" | wc -c) > 256 )); then
    lock_login "PASSWORD is longer than 256 bytes."
  elif (( ${#PASSWORD} < RECOMMENDED_PASSWORD_LENGTH )); then
    log "WARNING: PASSWORD has fewer than ${RECOMMENDED_PASSWORD_LENGTH} characters. The desktop is public and has sudo; use a longer password."
  fi

  # init-nginx removes the IPv6 listener only when DISABLE_IPV6 is set.
  if [[ -z "${DISABLE_IPV6:-}" && ! -s /proc/net/if_inet6 ]]; then
    log "No IPv6 in this container: nginx listens on IPv4 only."
    export DISABLE_IPV6=true
  fi
}

# nginx has basic auth switched on at build time (patch-image.sh), so the
# login file must exist before nginx starts. Only the hash is kept.
write_login_file() {
  local hash tmp="${HTPASSWD_FILE}.tmp"

  hash="$(printf '%s\n' "$PASSWORD" | openssl passwd -6 -stdin)" || die "Could not hash PASSWORD."
  # shellcheck disable=SC2016 # literal "$6$" prefix of a SHA-512 crypt hash
  [[ "$hash" == '$6$'* ]] || die "openssl returned an unexpected password hash format."
  (
    umask 0027
    printf '%s:%s\n' "$CUSTOM_USER" "$hash" > "$tmp"
  )
  chown root:www-data "$tmp"
  chmod 0640 "$tmp"
  mv -f "$tmp" "$HTPASSWD_FILE"
  unset PASSWORD PASSWD SELKIES_BASIC_AUTH_PASSWORD
}

check_volume() {
  if command -v mountpoint > /dev/null 2>&1 && ! mountpoint -q "$CONFIG_DIR"; then
    log "WARNING: ${CONFIG_DIR} is not a mounted volume. The home directory is lost on every redeploy."
  fi
}

# Browsers keep shared memory in /dev/shm. Debian's chromium launcher already
# switches to /tmp (--disable-dev-shm-usage) when /dev/shm has less than
# 3.8 GB free. Growing /dev/shm needs CAP_SYS_ADMIN, which most container
# runtimes withhold: this tries once and only logs the outcome.
report_shared_memory() {
  local want="${DESKTOP_SHM_SIZE:-$DEFAULT_SHM_SIZE}" have_bytes want_bytes

  have_bytes="$(df -P -B1 /dev/shm 2> /dev/null | awk 'NR == 2 { print $2 }' || true)"
  [[ "$have_bytes" =~ ^[0-9]+$ ]] || { log "/dev/shm size unknown."; return 0; }
  case "$(printf '%s' "$want" | tr '[:upper:]' '[:lower:]')" in
    '' | 0 | off | false | no) log "/dev/shm: $(( have_bytes / 1048576 )) MiB."; return 0 ;;
  esac
  want_bytes="$(numfmt --from=iec "$(printf '%s' "$want" | tr '[:lower:]' '[:upper:]')" 2> /dev/null || true)"
  if [[ ! "$want_bytes" =~ ^[0-9]+$ ]]; then
    log "WARNING: DESKTOP_SHM_SIZE '${want}' is not a size like 1G or 512M. Ignored."
  elif (( have_bytes < want_bytes )) && mount -o "remount,size=${want}" /dev/shm 2> /dev/null; then
    log "/dev/shm grown from $(( have_bytes / 1048576 )) MiB to ${want}."
    return 0
  fi
  log "/dev/shm: $(( have_bytes / 1048576 )) MiB. Chromium uses /tmp for shared memory when it is small."
}

# What s6-overlay's preinit does for a root container, minus the PID 1 parts.
prepare_s6_runtime() {
  install -d -m 0755 /run
  if [[ ! -L /var/run ]]; then
    log "WARNING: /var/run is not a symlink to /run."
  fi
  rm -rf "$S6_RUN_DIR" "$SCANDIR" /run/uncaught-logs "$S6_LIVE" "${S6_LIVE}":* "$READY_DIR"
  install -d -m 0755 "$READY_DIR"
  mkfifo -m 0600 "${READY_DIR}/watch-timer" "${READY_DIR}/guard-timer"
  install -d -m 0755 "$S6_RUN_DIR" "$SCANDIR" "${S6_RUN_DIR}/basedir/bin"
  # Same path as s6-overlay's halt, for scripts that stop the container with it.
  printf '#!/bin/sh\nexec /command/s6-svscanctl -t %s\n' "$SCANDIR" > "${S6_RUN_DIR}/basedir/bin/halt"
  chmod 0755 "${S6_RUN_DIR}/basedir/bin/halt"
}

# s6-linux-init writes one file per variable to this directory, and every
# upstream service script reads it through with-contenv.
dump_environment() {
  local entry name
  install -d -m 0755 "$ENV_DIR"
  while IFS= read -r -d '' entry; do
    name="${entry%%=*}"
    case "$name" in
      _ | SHLVL | PWD | OLDPWD) continue ;;
    esac
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    printf '%s' "${entry#*=}" > "${ENV_DIR}/${name}"
  done < <(env -0)
}

start_svscan() {
  local try
  env -i PATH="$S6_PATH" s6-svscan "$SCANDIR" < /dev/null &
  SVSCAN_PID=$!
  for (( try = 0; try < SVSCAN_START_TRIES; try++ )); do
    if s6-svscanctl -a "$SCANDIR" 2> /dev/null; then
      return 0
    fi
    kill -0 "$SVSCAN_PID" 2> /dev/null || die "s6-svscan exited during startup."
    sleep 0.1
  done
  die "s6-svscan did not answer within $(( SVSCAN_START_TRIES / 10 )) seconds."
}

verbosity() {
  local v="${S6_VERBOSITY:-2}"
  [[ "$v" =~ ^[0-9]+$ ]] || v=2
  printf '%s' "$v"
}

run_stage2_hook() {
  local -a hook=()
  local status=0
  [[ -n "${S6_STAGE2_HOOK:-}" ]] || return 0
  read -r -a hook <<< "$S6_STAGE2_HOOK"
  env -i PATH="$S6_PATH" "${hook[@]}" || status=$?
  if (( status != 0 )); then
    log "WARNING: stage 2 hook ${S6_STAGE2_HOOK} exited ${status}."
  fi
}

# Runs in the background so SIGTERM is handled at once, even while init
# steps or docker mods are still running.
stage2() {
  local v cv timeout="${S6_CMD_WAIT_FOR_SERVICES_MAXTIME:-0}"
  local url="the service's public domain"
  if [[ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ]]; then
    url="https://${RAILWAY_PUBLIC_DOMAIN}/"
  fi
  v="$(verbosity)"
  cv=$(( v > 0 ? v - 1 : 0 ))
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=0

  run_stage2_hook
  if ! s6-rc-compile -v"$cv" "$S6_DB" "$SITE_SOURCES" "$OVERLAY_SOURCES" \
    || ! s6-rc-init -c "$S6_DB" "$SCANDIR"; then
    log "ERROR: could not compile or load the image's s6-rc service database."
    s6-svscanctl -t "$SCANDIR" 2> /dev/null || true
    exit 1
  fi
  if s6-rc -v"$v" -u -t "$timeout" -- change top; then
    log "Desktop services are up. Sign in as '${CUSTOM_USER}' at ${url}"
  else
    log "WARNING: some services did not start (s6-rc exited $?). See the lines above."
  fi
  # Detached, so a slow package mirror never blocks an orderly shutdown.
  nice -n 10 /usr/local/bin/railway-apt-restore &
}

# The two background loops below use bash builtins only. Starting a program can
# fail when the container is out of processes, which ends a bash subshell, and
# stalls when it is out of memory.

# pause SECONDS: sleep without a process. Needs an open TIMER_FD.
pause() {
  read -r -t "$1" -u "$TIMER_FD" || true
}

selkies_answers() {
  local fd status=""
  { exec {fd}<> "/dev/tcp/127.0.0.1/${CUSTOM_WS_PORT}"; } 2> /dev/null || return 1
  printf 'GET %sapi/health HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n' "${SUBFOLDER:-/}" >&"$fd" 2> /dev/null
  read -r -t 10 -u "$fd" status
  exec {fd}>&-
  [[ "$status" == HTTP/*" 200"* ]]
}

# Marks the desktop ready for /healthz after Selkies' first answer, then
# restarts only Selkies when it stays silent.
watch_selkies() {
  local failures=0
  set +e
  trap '' PIPE
  exec {TIMER_FD}<> "${READY_DIR}/watch-timer"
  until selkies_answers; do pause "$SELKIES_START_INTERVAL"; done
  : > "$READY_FILE"
  while true; do
    pause "$SELKIES_CHECK_INTERVAL"
    if selkies_answers; then
      failures=0
    elif (( ++failures >= SELKIES_MAX_FAILURES )); then
      log "WARNING: Selkies has not answered for $(( failures * SELKIES_CHECK_INTERVAL )) s. Restarting it; the desktop session keeps running."
      # What "s6-svc -k" sends: SIGKILL, because a hung process may ignore
      # SIGTERM. s6 starts Selkies again.
      printf 'k' 1<> "${SELKIES_SERVICE}/supervise/control"
      failures=0
    fi
  done
}

# Gives every larger app a high OOM score and puts the largest one in APP_PID
# and APP_NAME. The parts of the desktop itself, shells and package installs are
# left alone. Without this the kernel ends Selkies or the desktop session first:
# each is bigger than a single browser tab. An inherited score does not work,
# because Chromium resets its own.
mark_apps() {
  local dir name pages adj largest=0
  APP_PID="" APP_NAME=""
  for dir in /proc/[0-9]*; do
    { read -r _ pages _ < "${dir}/statm" && read -r name < "${dir}/comm" && read -r adj < "${dir}/oom_score_adj"; } 2> /dev/null || continue
    (( pages >= APP_MIN_PAGES )) || continue
    case "$name" in
      selkies* | Xvfb | nginx | pulseaudio | s6-* | catatonit | podman-init | cupsd | polkitd | udisksd | cron) continue ;;
      xfce* | xfwm* | xfdesktop | xfsettingsd | xfconfd | wrapper-*) continue ;;
      labwc | kwin* | Xwayland | pipewire* | wireplumber) continue ;;
      dbus-* | gvfs* | at-spi* | xdg-* | polkit* | startwm* | bash | sh | sudo) continue ;;
      apt* | dpkg*) continue ;;
    esac
    if (( adj < APP_OOM_SCORE )); then
      { printf '%s' "$APP_OOM_SCORE" > "${dir}/oom_score_adj"; } 2> /dev/null
    fi
    if (( pages > largest )); then
      largest="$pages" APP_PID="${dir#/proc/}" APP_NAME="$name"
    fi
  done
}

# Share of the last 10 s in which every process waited for memory, in PRESSURE.
# That average falls slowly after memory is freed, so it only counts while the
# total stall time (in microseconds, kept in STALLED) still grows.
read_pressure() {
  local kind avg10 total _
  PRESSURE=0
  while read -r kind avg10 _ _ total; do
    if [[ "$kind" == full && "$avg10" =~ ^avg10=([0-9]+) ]]; then
      if (( ${total#total=} - STALLED >= STALL_MIN_US )); then
        PRESSURE="${avg10#avg10=}" PRESSURE="${PRESSURE%%.*}"
      fi
      STALLED="${total#total=}"
    fi
  done 2> /dev/null < "$PRESSURE_FILE"
}

# Keeps the desktop itself alive when apps need more memory than there is.
# Just below its memory limit a container can also stall for minutes, re-reading
# program code from disk, before the kernel's OOM killer acts. /healthz then
# times out and Railway restarts everything, so the largest app is closed first.
guard_memory() {
  local APP_PID="" APP_NAME="" PRESSURE=0 STALLED=0 checks=0
  set +e
  exec {TIMER_FD}<> "${READY_DIR}/guard-timer"
  while true; do
    pause "$APP_CHECK_INTERVAL"
    mark_apps
    read_pressure
    if (( PRESSURE < PRESSURE_LIMIT )); then
      checks=0
    elif (( ++checks >= PRESSURE_MAX_CHECKS )) && [[ -n "$APP_PID" ]]; then
      log "WARNING: out of memory: closing '${APP_NAME}' (pid ${APP_PID}) to keep the desktop responsive. Give the service more RAM to run more apps."
      kill -KILL "$APP_PID" 2> /dev/null
      checks=0
    fi
  done
}

# shellcheck disable=SC2329 # called from the signal trap
stop_services() {
  if [[ -n "$GUARD_PID" ]]; then
    kill "$GUARD_PID" 2> /dev/null || true
  fi
  if [[ -n "$WATCH_PID" ]]; then
    kill "$WATCH_PID" 2> /dev/null || true
  fi
  if [[ -n "$STAGE2_PID" ]] && kill -0 "$STAGE2_PID" 2> /dev/null; then
    log "Startup still running: stopping all supervised processes."
  elif [[ -e "$S6_LIVE" ]]; then
    s6-rc -v1 -bda -t "$STOP_TIMEOUT_MS" change > /dev/null 2>&1 \
      || log "WARNING: not every service stopped cleanly within $(( STOP_TIMEOUT_MS / 1000 )) s."
  fi
  if [[ -n "$SVSCAN_PID" ]]; then
    s6-svscanctl -t "$SCANDIR" 2> /dev/null || kill -TERM "$SVSCAN_PID" 2> /dev/null || true
    wait "$SVSCAN_PID" 2> /dev/null || true
  fi
}

# shellcheck disable=SC2329 # called from the signal trap
on_signal() {
  trap - TERM INT
  log "Received SIG$1: stopping the desktop."
  stop_services
  exit 0
}

supervise() {
  local status=0
  while kill -0 "$SVSCAN_PID" 2> /dev/null; do
    status=0
    wait "$SVSCAN_PID" || status=$?
  done
  log "s6-svscan exited (status ${status}). Stopping the container so Railway restarts it."
  exit 1
}

main() {
  trap 'on_signal TERM' TERM
  trap 'on_signal INT' INT
  validate_settings
  write_login_file
  check_volume
  report_shared_memory
  prepare_s6_runtime
  dump_environment
  start_svscan
  stage2 &
  STAGE2_PID=$!
  watch_selkies &
  WATCH_PID=$!
  guard_memory &
  GUARD_PID=$!
  supervise
}

main "$@"
