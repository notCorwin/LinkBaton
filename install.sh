#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"

LABEL="com.nowaywastaken.csustautologin"
DOMAIN="gui/$(id -u)"
APP_NAME="LinkBaton"
LEGACY_NAMES=(NetworkAuto CampusAutoLogin)
APP_DEST="${APP_DEST:-$HOME/Applications/$APP_NAME.app}"
APP_EXEC="$APP_DEST/Contents/MacOS/$APP_NAME"
DATA_DIR="${DATA_DIR:-$HOME/Library/Application Support/csust-auto-login}"
OLD_PLIST="${OLD_PLIST:-$HOME/Library/LaunchAgents/$LABEL.plist}"
ACTION="${1:-install}"
usage() {
  echo "用法：./install.sh [install|uninstall|self-test]"
  echo "默认编译并安装或替换 ${APP_DEST}，保留设置和日志。"
  echo "已有构建时可跳过编译：APP_SOURCE=/path/to/LinkBaton.app ./install.sh"
}
[[ $# -le 1 ]] || { usage >&2; exit 2; }

is_linkbaton() {
  [[ -x "$1/Contents/MacOS/$APP_NAME" &&
     "$(plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null)" == "$LABEL" &&
     "$(plutil -extract CFBundleExecutable raw -o - "$1/Contents/Info.plist" 2>/dev/null)" == "$APP_NAME" ]]
}

old_loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
stop_old_service() { old_loaded && launchctl bootout "$DOMAIN/$LABEL" || true; }
legacy_apps() {
  local dir name app
  for dir in "$HOME/Applications" /Applications; do
    for name in "${LEGACY_NAMES[@]}"; do
      app="$dir/$name.app"
      [[ "$app" != "$APP_DEST" && -x "$app/Contents/MacOS/$name" ]] || continue
      [[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)" == "$LABEL" ]] || continue
      printf '%s\n' "$app"
    done
  done
}
legacy_executable() {
  local name="${1##*/}"
  printf '%s/Contents/MacOS/%s\n' "$1" "${name%.app}"
}
app_pids() {
  {
    printf '%s\n' "$APP_EXEC"
    while IFS= read -r app; do legacy_executable "$app"; done < <(legacy_apps)
  } | awk 'NR == FNR { paths[$0] = 1; next }
    { pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 in paths) print pid }' - <(ps -axo pid=,command=)
}
# Register first so an exit or ready-file creation cannot be lost between checks.
wait_for_event() {
  /usr/bin/python3 -I - "$@" <<'PY'
import os, select, sys, time

kind, value, timeout = sys.argv[1:]
deadline = time.monotonic() + float(timeout)
queue = select.kqueue()

def next_event():
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        sys.exit(1)
    events = queue.control(None, 1, remaining)
    if not events:
        sys.exit(1)
    return events[0].ident

if kind == "exit":
    pending = set(map(int, value.split()))
    for pid in list(pending):
        try:
            queue.control([select.kevent(pid, filter=select.KQ_FILTER_PROC,
                flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)], 0)
        except ProcessLookupError:
            pending.remove(pid)
    while pending:
        pending.remove(next_event())
else:
    directory = os.open(os.path.dirname(value), os.O_RDONLY)
    queue.control([select.kevent(directory, filter=select.KQ_FILTER_VNODE,
        flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=select.KQ_NOTE_WRITE)], 0)
    while not os.path.isfile(value):
        next_event()
PY
}
wait_for_pids() {
  [[ -z "$1" ]] || wait_for_event exit "$1" 5
}
quit_app() {
  [[ -x "$APP_EXEC" ]] && "$APP_EXEC" --unregister >/dev/null 2>&1 || true
  while IFS= read -r app; do "$(legacy_executable "$app")" --unregister >/dev/null 2>&1 || true; done < <(legacy_apps)
  osascript -e "tell application id \"$LABEL\" to quit" >/dev/null 2>&1 || true
  for pid in $1; do kill -TERM "$pid" 2>/dev/null || true; done
}
reopen_installed() {
  if [[ -d "$APP_DEST" ]]; then open "$APP_DEST" >/dev/null 2>&1 || true
  else while IFS= read -r app; do open "$app" >/dev/null 2>&1 && break; done < <(legacy_apps); fi
}
switch_app() {
  rm -rf "$3"
  [[ ! -e "$2" ]] || mv "$2" "$3" || return 1
  if mv "$1" "$2"; then return 0; fi
  rm -rf "$2"; [[ -e "$3" ]] && mv "$3" "$2" || true; return 1
}
run_self_test() {
  local root; root="$(mktemp -d "${TMPDIR:-/tmp}/linkbaton-install.XXXXXX")"; trap 'rm -rf "$root"' RETURN
  true & local child=$!
  wait "$child"
  wait_for_pids "$child"
  touch "$root/ready"
  wait_for_event ready "$root/ready" 1
  if wait_for_event ready "$root/missing" 0; then return 1; fi
  mkdir -p "$root/destination/Contents" "$root/staged/Contents"
  printf 'old' > "$root/destination/Contents/version"; printf 'new' > "$root/staged/Contents/version"
  switch_app "$root/staged" "$root/destination" "$root/previous"
  [[ "$(<"$root/destination/Contents/version")" == new && "$(<"$root/previous/Contents/version")" == old ]]
  rm -rf "$root/destination"; mkdir -p "$root/destination/Contents"; printf 'old' > "$root/destination/Contents/version"
  if switch_app "$root/missing" "$root/destination" "$root/previous-failed" 2>/dev/null; then
    echo "安装事务 self-test 未捕获 staging 失败。" >&2; return 1
  fi
  [[ "$(<"$root/destination/Contents/version")" == old ]] && echo "install transaction self-test passed"
}

case "$ACTION" in
  -h|--help) usage; exit 0 ;;
  self-test) run_self_test; exit 0 ;;
  install|uninstall) ;;
  *) usage >&2; exit 2 ;;
esac

if [[ -L "$APP_DEST" ]] || { [[ -e "$APP_DEST" ]] && ! is_linkbaton "$APP_DEST"; }; then
  echo "目标是符号链接或不是 ${APP_NAME}，已停止操作：$APP_DEST" >&2
  exit 1
fi
if [[ "$ACTION" == uninstall ]]; then
  stop_old_service; old_pids="$(app_pids)"; quit_app "$old_pids"; wait_for_pids "$old_pids" || true
  rm -rf "$APP_DEST" "$OLD_PLIST"; while IFS= read -r app; do rm -rf "$app"; done < <(legacy_apps)
  echo "已卸载 App 和旧登录启动配置；配置与日志已保留。"; exit 0
fi

if [[ -z "${APP_SOURCE:-}" ]]; then
  bash build.sh
  APP_SOURCE="$(pwd)/target/$APP_NAME.app"
fi
is_linkbaton "$APP_SOURCE" || { echo "无效的 $APP_NAME 应用：$APP_SOURCE" >&2; exit 1; }
install -d -m 700 "$DATA_DIR" "$HOME/Applications"
STAGING_DIR="$(mktemp -d "$DATA_DIR/install.XXXXXX")"
NEW_APP="$STAGING_DIR/new-app"; PREVIOUS_APP="$STAGING_DIR/previous-app"
PREVIOUS_LOADED=false; SWITCH_STARTED=false; STOPPED_APPS=false
old_loaded && PREVIOUS_LOADED=true

cleanup() {
  local result=$?
  if [[ $result -ne 0 && "$SWITCH_STARTED" == true ]]; then
    echo "安装失败，恢复此前的 App 和后台配置..." >&2
    quit_app "$(app_pids)"; wait_for_pids "$(app_pids)" || true
    rm -rf "$APP_DEST"; [[ -d "$PREVIOUS_APP" ]] && mv "$PREVIOUS_APP" "$APP_DEST"
    if [[ -f "$STAGING_DIR/previous.plist" ]]; then
      install -m 600 "$STAGING_DIR/previous.plist" "$OLD_PLIST"
      [[ "$PREVIOUS_LOADED" == true ]] && launchctl bootstrap "$DOMAIN" "$OLD_PLIST" || true
    fi
    reopen_installed
  elif [[ $result -ne 0 && "$STOPPED_APPS" == true ]]; then reopen_installed; fi
  rm -rf "$STAGING_DIR"; return "$result"
}
trap cleanup EXIT

ditto "$APP_SOURCE" "$NEW_APP"
codesign --verify --deep --strict "$NEW_APP"
EXPECTED_VERSION="$(plutil -extract CFBundleVersion raw -o - "$NEW_APP/Contents/Info.plist")"
[[ -f "$OLD_PLIST" ]] && cp -p "$OLD_PLIST" "$STAGING_DIR/previous.plist"

stop_old_service; old_pids="$(app_pids)"; STOPPED_APPS=true; quit_app "$old_pids"; wait_for_pids "$old_pids"
if ! switch_app "$NEW_APP" "$APP_DEST" "$PREVIOUS_APP"; then
  echo "无法切换 App，现有安装未改动。" >&2
  [[ "$PREVIOUS_LOADED" == true && -f "$OLD_PLIST" ]] && launchctl bootstrap "$DOMAIN" "$OLD_PLIST" || true; exit 1
fi
SWITCH_STARTED=true

READY_FILE="$STAGING_DIR/ready"
open --env "LINKBATON_READY_FILE=$READY_FILE" "$APP_DEST"; new_pid=""
if wait_for_event ready "$READY_FILE" 10; then
  candidate="$(app_pids | head -n 1)"
  if [[ -n "$candidate" && "$(ps -p "$candidate" -o command= | sed 's/^[[:space:]]*//')" == "$APP_EXEC" && "$(plutil -extract CFBundleVersion raw -o - "$APP_DEST/Contents/Info.plist")" == "$EXPECTED_VERSION" ]]; then
    new_pid="$candidate"
  fi
fi
[[ -n "$new_pid" ]] || { echo "App 未能启动或版本校验失败，请检查系统日志。" >&2; exit 1; }

rm -f "$OLD_PLIST"; while IFS= read -r app; do rm -rf "$app"; done < <(legacy_apps)
SWITCH_STARTED=false
echo "$APP_DEST 安装完成（PID ${new_pid}，构建号 ${EXPECTED_VERSION}）。配置：菜单栏 → 设置…；卸载：./install.sh uninstall"
