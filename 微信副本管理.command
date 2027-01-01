#!/bin/bash
# 微信副本管理.command
# 从官方微信（只读母本）生成独立副本：改 Bundle ID + 改显示名 + 去沙盒授权 + ad-hoc 重签。
# 构建在临时目录完成，全部校验通过后才原子替换，失败不影响现有副本。
# 副本列表动态扫描 /Applications 下 Bundle ID 为 com.tencent.xinWeChat<数字> 的 App，数量和名称由用户自定义。

set -u

SRC="/Applications/WeChat.app"
SRC_ID="com.tencent.xinWeChat"
SRC_TEAM="5A4RE8SF68"
PB="/usr/libexec/PlistBuddy"
MAX_BATCH=10
# 1=副本保留 Hardened Runtime（推荐，防 DYLD 注入）；如遇副本无法启动可改为 0 再重建
ENABLE_RUNTIME=1

# 当前扫描到的副本（由 scan_copies 填充）
COPY_NAMES=()
COPY_BIDS=()
COPY_DESTS=()
# 无对应副本的残留数据容器编号（由 list_orphan_nums 填充）
ORPHAN_NUMS=()
# 位于其他目录（非 /Applications、~/Applications）的副本路径（由 scan_other_copies 填充）
OTHER_COPY_APPS=()
# 最近一次 Spotlight 查询是否可信：1=成功取得结果（含“确实没有结果”）；0=超时/失败/不可用
OTHER_SCAN_OK=0
# Spotlight 查询设置与缓存（避免一次操作内重复调用 mdfind；超时/失败不计为成功）
MDFIND_BIN="/usr/bin/mdfind"
MDFIND_CACHE=""
MDFIND_CACHE_OK=0
MDFIND_CACHE_TS=0
# in_use_copy_nums 的结果写入该变量（不通过命令替换输出，避免子 shell 丢失上面的缓存与状态）
IN_USE_NUMS=""
# 1=发现无法识别身份的运行中 App 进程（读不到 Info.plist 也读不到签名），无法排除其占用数据容器的可能
IN_USE_UNKNOWN=0

C_RESET=$'\033[0m'
C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'
C_RED=$'\033[31m'
C_BOLD=$'\033[1m'

PS_SNAPSHOT=""
# 1=最近一次 refresh_ps 成功取得进程列表；0=失败（此时必须按“无法确认进程状态”处理，不能当成没有进程）
PS_OK=0
TMP_PARENT=""
TMP_BUILD=""
TMP_ENT=""
SRC_VERIFIED=0
SRC_FP=""
LOCK_ROOT=""
LOCK_DIR=""
LOCK_HELD=0
REAP_DIR=""
REAP_HELD=0
STALE_CLEANED=0
# 最近一次移入废纸篓失败的原因；TRASH_NEED_PERM=1 表示属于权限不足类错误
TRASH_ERR=""
TRASH_NEED_PERM=0
TRASH_HINT_SHOWN=0

# 读取 pid 文件内容，失败/不存在返回空字符串
read_pid_file() {
  local f="$1" p=""
  if [[ -r "$f" ]]; then
    read -r p < "$f" 2>/dev/null || p=""
  fi
  printf '%s' "$p"
}

cleanup() {
  [[ -n "$TMP_ENT" && -f "$TMP_ENT" ]] && rm -f "$TMP_ENT"
  if [[ -n "$TMP_PARENT" && "$TMP_PARENT" == /Applications/.wechat-build.* && -d "$TMP_PARENT" ]]; then
    rm -rf -- "$TMP_PARENT"
  fi
  if (( REAP_HELD )) && [[ -n "$REAP_DIR" && -d "$REAP_DIR" ]]; then
    if [[ "$(read_pid_file "$REAP_DIR/pid")" == "$$" ]]; then
      rm -rf -- "$REAP_DIR" 2>/dev/null || true
    fi
  fi
  if (( LOCK_HELD )) && [[ -n "$LOCK_DIR" && -d "$LOCK_DIR" ]]; then
    if [[ "$(read_pid_file "$LOCK_DIR/pid")" == "$$" ]]; then
      rm -rf -- "$LOCK_DIR" 2>/dev/null || true
      [[ -n "$LOCK_ROOT" ]] && rmdir "$LOCK_ROOT" 2>/dev/null || true
    fi
  fi
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 放弃当前构建：清掉本次临时目录并重置变量（不影响已就绪副本）
discard_build() {
  if [[ -n "$TMP_PARENT" && "$TMP_PARENT" == /Applications/.wechat-build.* && -d "$TMP_PARENT" ]]; then
    rm -rf -- "$TMP_PARENT"
  fi
  TMP_PARENT=""
  TMP_BUILD=""
}

# 单实例锁：防止两个脚本实例同时修改副本/编号
# 锁目录固定在 ~/Library/Caches 下，不依赖 $TMPDIR（避免 cron/env -i 退到 /tmp，或被不同 TMPDIR 隔离）
# 规则：
#   1) mkdir 原子建锁目录，写入 pid；
#   2) pid 存活则拒绝；pid 为空或已死才视为陈旧锁；
#   3) 清理陈旧锁必须持有二级目录 reap（同一时刻只有一个实例能清理/接管），
#      并在持 reap 期间重新读取、复核，避免依据过期判断误删别人刚建的新锁；
#   4) 刚建好尚未写入 pid 的锁目录有 5 秒宽限期，不当作陈旧锁。
acquire_lock() {
  local pid reap reap_pid reap_moved moved_pid now mtime tries=0
  [[ -n "${HOME:-}" && -d "$HOME" ]] || { err "无法确定当前用户主目录，拒绝继续"; return 1; }
  LOCK_ROOT="$HOME/Library/Caches/wechat-copy-manager"
  LOCK_DIR="$LOCK_ROOT/lock"
  [[ "$LOCK_DIR" == "$HOME/Library/Caches/wechat-copy-manager/lock" ]] || { err "锁路径异常，拒绝继续"; return 1; }
  if ! mkdir -p "$LOCK_ROOT" 2>/dev/null; then
    err "无法创建锁目录：${LOCK_ROOT}"
    return 1
  fi
  chmod 700 "$LOCK_ROOT" 2>/dev/null || true

  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
    LOCK_HELD=1
    return 0
  fi

  # 已有锁：先快速判断持有者是否存活
  pid=$(read_pid_file "$LOCK_DIR/pid")
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    err "已有另一个管理脚本在运行（PID: ${pid}），请先关闭它再试"
    return 1
  fi

  # 需要清理陈旧锁：用 reap 目录串行化
  reap="$LOCK_ROOT/reap"
  local reap_stale=0
  while ! mkdir "$reap" 2>/dev/null; do
    reap_pid=$(read_pid_file "$reap/pid")
    reap_stale=0
    if [[ -z "$reap_pid" ]]; then
      reap_stale=1
    elif [[ "$reap_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$reap_pid" 2>/dev/null; then
      reap_stale=1
    fi
    if (( reap_stale )); then
      # reap 可能是上次清理者被强杀遗留的：仅当超过 5 秒才尝试回收
      now=$(date +%s)
      mtime=$(stat -f '%m' "$reap" 2>/dev/null || echo 0)
      if [[ "$mtime" =~ ^[0-9]+$ ]] && (( now - mtime >= 5 )); then
        reap_moved="$LOCK_ROOT/reap.stale.$$"
        if mv "$reap" "$reap_moved" 2>/dev/null; then
          # 复核摘下来的确实是残留 reap，避免误摘别的实例刚开始用的新 reap
          moved_pid=$(read_pid_file "$reap_moved/pid")
          if [[ -n "$moved_pid" ]] && kill -0 "$moved_pid" 2>/dev/null; then
            # 原属主仍存活：仅当原路径没有被别的实例重新占用时才放回；
            # 若已被占用，则保留在 reap.stale.$$ 不再动它（避免把目录嵌进新 reap）
            if [[ ! -e "$reap" ]]; then
              mv "$reap_moved" "$reap" 2>/dev/null || true
            fi
          else
            rm -rf -- "$reap_moved" 2>/dev/null || true
          fi
        fi
      fi
    fi
    tries=$((tries + 1))
    if (( tries >= 20 )); then
      if [[ "$(read_pid_file "$LOCK_DIR/pid")" =~ ^[0-9]+$ ]] && kill -0 "$(read_pid_file "$LOCK_DIR/pid")" 2>/dev/null; then
        err "已有另一个管理脚本在运行（PID: $(read_pid_file "$LOCK_DIR/pid")），请先关闭它再试"
      else
        err "另一个管理脚本正在初始化或清理运行锁，请稍后重试"
      fi
      return 1
    fi
    sleep 0.1
  done
  REAP_DIR="$reap"
  REAP_HELD=1
  printf '%s\n' "$$" > "$reap/pid" 2>/dev/null || true

  # 持 reap 期间重新读取、复核锁状态
  local got=0
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    got=1
  else
    pid=$(read_pid_file "$LOCK_DIR/pid")
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      got=0
    elif [[ -z "$pid" ]]; then
      now=$(date +%s)
      mtime=$(stat -f '%m' "$LOCK_DIR" 2>/dev/null || echo 0)
      if [[ "$mtime" =~ ^[0-9]+$ ]] && (( now - mtime >= 5 )); then
        rm -rf -- "$LOCK_DIR" 2>/dev/null || true
        mkdir "$LOCK_DIR" 2>/dev/null && got=1
      fi
    else
      rm -rf -- "$LOCK_DIR" 2>/dev/null || true
      mkdir "$LOCK_DIR" 2>/dev/null && got=1
    fi
  fi
  if (( got )); then
    printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
    LOCK_HELD=1
  fi
  rm -rf -- "$reap" 2>/dev/null || true
  REAP_HELD=0
  REAP_DIR=""
  if (( got )); then
    return 0
  fi
  pid=$(read_pid_file "$LOCK_DIR/pid")
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    err "已有另一个管理脚本在运行（PID: ${pid}），请先关闭它再试"
  elif [[ -z "$pid" ]]; then
    err "另一个管理脚本正在启动（锁初始化中），请稍后重试"
  else
    err "无法获取运行锁：${LOCK_DIR}"
  fi
  return 1
}

ok()   { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n'  "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '%s[✗]%s %s\n'  "$C_RED" "$C_RESET" "$*"; }
hr()   { printf '%s\n' "──────────────────────────────────────────────"; }
pause() { printf '\n按回车键返回菜单...'; read -r _ || true; }

# 确认提示：直接回车或输入 y/yes 视为同意，n/no 视为取消；其它输入重新询问
confirm() {
  local prompt="$1" ans
  while true; do
    printf '%s [回车/y=是, n=否] ' "$prompt"
    read -r ans || { printf '\n'; return 1; }
    ans=$(trim "$ans")
    case "$ans" in
      ""|y|Y|yes|YES|Yes) return 0 ;;
      n|N|no|NO|No) return 1 ;;
      *) warn "请输入 y 或 n（直接回车视为同意）" ;;
    esac
  done
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# 不可见/控制字符的字节匹配模式（供 safe_text 与 has_unsafe_chars 共用）：
#   C0 控制符与 DEL、C1 控制符 U+0080–U+009F、软连字符 U+00AD、阿拉伯字母标记 U+061C、
#   零宽字符 U+200B–U+200F、行/段分隔符 U+2028–U+2029、
#   双向控制符 U+202A–U+202E、不可见数学运算符 U+2060–U+2069、BOM U+FEFF
UNSAFE_BYTES_RE='[\x00-\x1F\x7F]|\xC2[\x80-\x9F]|\xC2\xAD|\xD8\x9C|\xE2\x80[\x8B-\x8F\xA8-\xAE]|\xE2\x81[\xA0-\xA9]|\xEF\xBB\xBF'

# 终端展示用文本清洗：控制字符与不可见格式字符替换为 ?，
# 避免名称/版本中的 ESC、bidi 覆盖、零宽字符等注入或伪装终端输出
safe_text() {
  local s="$1" out
  [[ -n "$s" ]] || return 0
  if [[ -x /usr/bin/perl ]]; then
    if out=$(printf '%s' "$s" | LC_ALL=C /usr/bin/perl -0777 -pe "s/${UNSAFE_BYTES_RE}/?/g" 2>/dev/null); then
      printf '%s' "$out"
      return 0
    fi
  fi
  printf '%s' "$s" | LC_ALL=C tr '\000-\037\177' '?'
}

# 检测字符串是否含控制字符或不可见格式字符（规则同 safe_text）
has_unsafe_chars() {
  local s="$1" rc=0
  [[ -n "$s" ]] || return 1
  if [[ -x /usr/bin/perl ]]; then
    printf '%s' "$s" | LC_ALL=C /usr/bin/perl -0777 -ne "exit(/${UNSAFE_BYTES_RE}/ ? 0 : 1)" 2>/dev/null || rc=$?
    (( rc <= 1 )) && return "$rc"
  fi
  printf '%s' "$s" | LC_ALL=C grep -q '[[:cntrl:]]'
}

get_version() {
  local v
  v=$("$PB" -c "Print :CFBundleShortVersionString" "$1/Contents/Info.plist" 2>/dev/null) || v="未知"
  [[ -n "$v" ]] || v="未知"
  safe_text "$v"
}

get_bid() {
  local v
  v=$("$PB" -c "Print :CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null) || v="未知"
  [[ -n "$v" ]] || v="未知"
  safe_text "$v"
}

# App 主可执行文件名：从 Info.plist 的 CFBundleExecutable 读取；异常或缺失时回退为 WeChat
app_exe_name() {
  local app="$1" exe
  exe=$("$PB" -c "Print :CFBundleExecutable" "$app/Contents/Info.plist" 2>/dev/null || true)
  case "$exe" in
    ""|.|..|*/*|*$'\n'*|*$'\r'*) exe="WeChat" ;;
  esac
  printf '%s' "$exe"
}

# App 主可执行文件完整路径
app_exe_path() {
  printf '%s/Contents/MacOS/%s' "$1" "$(app_exe_name "$1")"
}

# 版本比较：$1 < $2 时返回 0
ver_lt() {
  [[ "$1" == "未知" || "$2" == "未知" ]] && return 1
  local a b
  a=$(printf '%s' "$1" | tr '.' ' ' | awk '{for(i=1;i<=NF;i++) printf "%05d", $i+0}')
  b=$(printf '%s' "$2" | tr '.' ' ' | awk '{for(i=1;i<=NF;i++) printf "%05d", $i+0}')
  [[ "$a" < "$b" ]]
}

# Bundle ID 是否为副本身份（com.tencent.xinWeChat<数字>）
is_copy_bid() {
  local re='^com\.tencent\.xinWeChat[0-9]+$'
  [[ "$1" =~ $re ]]
}

is_copy_app() {
  is_copy_bid "$(get_bid "$1")"
}

# 动态扫描 /Applications 下的微信副本，结果写入三个全局数组
scan_copies() {
  COPY_NAMES=()
  COPY_BIDS=()
  COPY_DESTS=()
  local app base bid
  for app in /Applications/*.app; do
    [[ -d "$app" ]] || continue
    [[ "$app" == "$SRC" ]] && continue
    bid=$(get_bid "$app")
    is_copy_bid "$bid" || continue
    base=$(basename "$app")
    base="${base%.app}"
    COPY_NAMES+=("$(safe_text "$base")")
    COPY_BIDS+=("$bid")
    COPY_DESTS+=("$app")
  done
}

# 带超时的 Spotlight 查询：mdfind 在索引繁忙时可能长时间阻塞，这里限制 2 秒。
# 成功（含 0 条结果）返回 0 并输出路径；超时、被信号终止、报错或命令不可用均返回非零，
# 调用方据此区分“确实没有其他位置副本”和“查不到/查失败”，不能把后者当成前者。
spotlight_bundle_ids() {
  local q="kMDItemCFBundleIdentifier == 'com.tencent.xinWeChat*'" out rc=0
  [[ -x "$MDFIND_BIN" ]] || return 1
  if [[ -x /usr/bin/perl ]]; then
    out=$(LC_ALL=C /usr/bin/perl -e 'alarm shift; exec @ARGV' 2 "$MDFIND_BIN" "$q" 2>/dev/null) || rc=$?
  else
    out=$("$MDFIND_BIN" "$q" 2>/dev/null) || rc=$?
  fi
  (( rc == 0 )) || return 1
  printf '%s' "$out"
  return 0
}

# 扫描其他位置（不在 /Applications 与 ~/Applications，也不在废纸篓/系统与用户库目录）的微信副本，
# 写入全局数组 OTHER_COPY_APPS，并把查询是否可信写入 OTHER_SCAN_OK（1=可信，0=超时/失败/不可用）。
# 查询结果缓存 5 秒，避免一次操作内重复调用多次 mdfind；缓存同时保存成功标记。
# 参数 "fresh"：忽略缓存强制重新查询（清理前确认时使用）。
# 用途：保护这些副本的数据容器不被当作残留清理，并在分配新编号时避让。
scan_other_copies() {
  OTHER_COPY_APPS=()
  local force="${1:-}" p bid rel home_apps="$HOME/Applications/" now found
  now=$(date +%s)
  if [[ "$force" != "fresh" ]] && (( MDFIND_CACHE_TS > 0 && now >= MDFIND_CACHE_TS && now - MDFIND_CACHE_TS < 5 )); then
    found="$MDFIND_CACHE"
    OTHER_SCAN_OK="$MDFIND_CACHE_OK"
  else
    if found=$(spotlight_bundle_ids); then
      OTHER_SCAN_OK=1
    else
      found=""
      OTHER_SCAN_OK=0
    fi
    MDFIND_CACHE="$found"
    MDFIND_CACHE_OK="$OTHER_SCAN_OK"
    MDFIND_CACHE_TS=$now
  fi
  (( OTHER_SCAN_OK )) || return 0
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    case "$p" in
      /Applications/*)
        rel="${p#/Applications/}"; [[ "$rel" == */* ]] || continue ;;
      "$home_apps"*)
        rel="${p:${#home_apps}}"; [[ "$rel" == */* ]] || continue ;;
      /System/*|/usr/*|/private/*|"$HOME"/Library/*|"$HOME"/.Trash/*|*/.Trash/*|*/.Trashes/*)
        continue ;;
    esac
    [[ "$p" == *.app && -d "$p" && -f "$p/Contents/Info.plist" ]] || continue
    bid=$(get_bid "$p")
    is_copy_bid "$bid" || continue
    OTHER_COPY_APPS+=("$p")
  done <<< "$found"
}

# 计算已使用的最大副本编号：同时参考 /Applications 副本、~/Applications 副本、
# 其他位置副本（Spotlight 可查到的话）与残留数据容器，避免新编号撞容器。
max_used_bid_num() {
  scan_copies
  scan_other_copies
  local max=1 bid num c base app
  if (( ${#COPY_BIDS[@]} > 0 )); then
    for bid in "${COPY_BIDS[@]}"; do
      num="${bid#com.tencent.xinWeChat}"
      [[ "$num" =~ ^[0-9]{1,6}$ ]] || continue
      (( 10#$num > max )) && max=$((10#$num))
    done
  fi
  for app in "$HOME/Applications"/*.app; do
    [[ -d "$app" && -f "$app/Contents/Info.plist" ]] || continue
    bid=$(get_bid "$app")
    is_copy_bid "$bid" || continue
    num="${bid#com.tencent.xinWeChat}"
    [[ "$num" =~ ^[0-9]{1,6}$ ]] || continue
    (( 10#$num > max )) && max=$((10#$num))
  done
  if (( ${#OTHER_COPY_APPS[@]} > 0 )); then
    for app in "${OTHER_COPY_APPS[@]}"; do
      [[ -d "$app" && -f "$app/Contents/Info.plist" ]] || continue
      bid=$(get_bid "$app")
      is_copy_bid "$bid" || continue
      num="${bid#com.tencent.xinWeChat}"
      [[ "$num" =~ ^[0-9]{1,6}$ ]] || continue
      (( 10#$num > max )) && max=$((10#$num))
    done
  fi
  for c in "$HOME/Library/Containers/com.tencent.xinWeChat"[0-9]*; do
    [[ -d "$c" ]] || continue
    base="${c##*/com.tencent.xinWeChat}"
    [[ "$base" =~ ^[0-9]{1,6}$ ]] || continue
    (( 10#$base > max )) && max=$((10#$base))
  done
  printf '%s' "$max"
}

# ---- 数据容器辅助（残留识别 / 清理 / 移除时选择是否保留数据）----

# 容器名 -> 编号：仅匹配 com.tencent.xinWeChat<数字> 及其 .<后缀> 派生子容器
# 官方 com.tencent.xinWeChat、.WeChatFileProviderExtension、.WeChatMacShare 不会匹配
container_num_of() {
  local base="$1" re='^com\.tencent\.xinWeChat([0-9]{1,6})(\.|$)'
  [[ "$base" =~ $re ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

# 当前扫描到的副本中是否已使用该编号（调用前需先 scan_copies）
copy_num_exists() {
  local num="$1" b n
  if (( ${#COPY_BIDS[@]} > 0 )); then
    for b in "${COPY_BIDS[@]}"; do
      n="${b#com.tencent.xinWeChat}"
      [[ "$n" == "$num" ]] && return 0
    done
  fi
  return 1
}

# 某编号对应的全部数据容器路径（主容器 + 派生子容器）
container_paths_for_num() {
  local num="$1" c
  for c in "$HOME/Library/Containers/com.tencent.xinWeChat${num}" "$HOME/Library/Containers/com.tencent.xinWeChat${num}".*; do
    [[ -e "$c" ]] && printf '%s\n' "$c"
  done
}

# 进程快照中所有以 App 主程序形式运行的进程（路径形如 .../Contents/MacOS/<name>），每行输出 "pid 可执行路径"
list_wechat_procs() {
  printf '%s\n' "$PS_SNAPSHOT" | awk '
    match($0, /^[[:space:]]*[0-9]+[[:space:]]+/) {
      pid = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", pid)
      exe = substr($0, RSTART + RLENGTH)
      if (exe ~ /\/Contents\/MacOS\/[^\/]+$/) print pid " " exe
    }'
}

# 正在使用中的副本编号（这些编号的容器不能当残留清理），结果写入全局 IN_USE_NUMS（每行一个编号）：
#   1) 正在运行的微信主程序所属副本（不限所在目录，如 ~/Applications 或已被移走的 App）
#      读不到 Info.plist 时退而读取可执行文件的代码签名 Identifier；
#      两者都读不到且是顶层 .app 进程时，置 IN_USE_UNKNOWN=1，调用方必须按“无法确认”处理，拒绝清理。
#   2) 放在 ~/Applications 下的副本，以及其他位置（Spotlight 可查到）的副本
# 返回：0 成功；1 无法读取进程列表；2 存在无法识别身份的运行中 App 进程（IN_USE_UNKNOWN=1）。
# 参数 "reuse"：沿用调用方刚取得的进程快照（仅状态页这种同一时刻展示用，避免重复 ps）；
# 参数 "fresh"：强制重新查询 Spotlight（清理确认时用，避免使用旧缓存）；
# 其它调用方不传参，始终重新读取进程列表（确认清理/移除前必须用最新状态）。
in_use_copy_nums() {
  local mode="${1:-}" scan_mode="" pid exe app bid num a
  IN_USE_NUMS=""
  IN_USE_UNKNOWN=0
  if [[ "$mode" != "reuse" || "$PS_OK" -ne 1 ]]; then
    if ! refresh_ps; then
      return 1
    fi
  fi
  if [[ "$mode" == "fresh" ]]; then
    scan_mode="fresh"
  fi
  scan_other_copies "$scan_mode"
  local seen=" "
  while read -r pid exe; do
    [[ -n "$exe" ]] || continue
    app="${exe%/Contents/MacOS/*}"
    if [[ -f "$app/Contents/Info.plist" ]]; then
      # 只认该 App 自己的主可执行文件（排除名字碰巧以 /Contents/MacOS/xxx 结尾的无关进程）
      [[ "$exe" == "$(app_exe_path "$app")" ]] || continue
      bid=$(get_bid "$app")
    else
      # 磁盘上的 Info.plist 读不到（App 被移动/清空）：尝试从可执行文件的代码签名取 Identifier
      bid=$(codesign -dv --verbose=2 "$exe" 2>&1 | sed -n 's/^Identifier=//p' | head -1)
      if [[ -z "$bid" ]]; then
        # 只对顶层 .app 进程保守处理；嵌套 helper 无法确定时忽略
        if [[ "$app" != *"/Contents/"* ]]; then
          IN_USE_UNKNOWN=1
        fi
        continue
      fi
    fi
    is_copy_bid "$bid" || continue
    num="${bid#com.tencent.xinWeChat}"
    case "$seen" in *" $num "*) continue ;; esac
    seen="$seen$num "
    IN_USE_NUMS="${IN_USE_NUMS}${num}"$'\n'
  done <<< "$(list_wechat_procs)"
  for a in "$HOME/Applications"/*.app; do
    [[ -d "$a" && -f "$a/Contents/Info.plist" ]] || continue
    bid=$(get_bid "$a")
    is_copy_bid "$bid" || continue
    num="${bid#com.tencent.xinWeChat}"
    case "$seen" in *" $num "*) continue ;; esac
    seen="$seen$num "
    IN_USE_NUMS="${IN_USE_NUMS}${num}"$'\n'
  done
  if (( ${#OTHER_COPY_APPS[@]} > 0 )); then
    for a in "${OTHER_COPY_APPS[@]}"; do
      [[ -d "$a" && -f "$a/Contents/Info.plist" ]] || continue
      bid=$(get_bid "$a")
      is_copy_bid "$bid" || continue
      num="${bid#com.tencent.xinWeChat}"
      case "$seen" in *" $num "*) continue ;; esac
      seen="$seen$num "
      IN_USE_NUMS="${IN_USE_NUMS}${num}"$'\n'
    done
  fi
  if (( IN_USE_UNKNOWN )); then
    return 2
  fi
  return 0
}

# 编号是否出现在多行编号列表中
num_in_lines() {
  local target="$1" n
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    [[ "$n" == "$target" ]] && return 0
  done <<< "$2"
  return 1
}

# 一组容器路径的总占用（KB）
containers_size_kb() {
  local paths="$1" p s total=0
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    s=$(du -sk "$p" 2>/dev/null | awk '{print $1}')
    [[ "$s" =~ ^[0-9]+$ ]] && total=$((total + s))
  done <<< "$paths"
  printf '%s' "$total"
}

human_size() {
  local kb="${1:-0}"
  if (( kb >= 1048576 )); then
    awk -v k="$kb" 'BEGIN { printf "%.1fG", k / 1048576 }'
  elif (( kb >= 1024 )); then
    awk -v k="$kb" 'BEGIN { printf "%.0fM", k / 1024 }'
  else
    printf '%dK' "$kb"
  fi
}

# 扫描残留数据容器编号（没有对应副本、也没有正在使用的），按数字升序写入全局数组 ORPHAN_NUMS
# 无法读取进程列表（无法确认是否正在使用）时返回非零，不产生任何结果。
# 参数 "reuse"：沿用调用方已取得的进程快照（供状态页复用同一次 ps 结果）
list_orphan_nums() {
  ORPHAN_NUMS=()
  scan_copies
  local c base num seen=" " inuse ps_mode="${1:-}" rc=0
  in_use_copy_nums "$ps_mode" || rc=$?
  if (( rc != 0 )); then
    return "$rc"
  fi
  inuse="$IN_USE_NUMS"
  for c in "$HOME/Library/Containers/com.tencent.xinWeChat"[0-9]*; do
    [[ -e "$c" ]] || continue
    base="${c##*/}"
    num=$(container_num_of "$base") || continue
    copy_num_exists "$num" && continue
    num_in_lines "$num" "$inuse" && continue
    case "$seen" in *" $num "*) continue ;; esac
    seen="$seen$num "
    ORPHAN_NUMS+=("$num")
  done
  if (( ${#ORPHAN_NUMS[@]} > 1 )); then
    ORPHAN_NUMS=($(printf '%s\n' "${ORPHAN_NUMS[@]}" | sort -n))
  fi
}

# 把路径移入废纸篓：优先 /usr/bin/trash；若报权限不足，尝试让访达删除
# （终端默认无权移动其它 App 的容器；访达有权限，首次会弹出“终端想控制访达”授权）。
# 成功返回 0；失败返回 1，原因写入 TRASH_ERR；权限类失败置 TRASH_NEED_PERM=1。
move_to_trash() {
  local p="$1" out="" rc=0 esc out2="" rc2=0 osa_script
  TRASH_ERR=""
  TRASH_NEED_PERM=0
  out=$(/usr/bin/trash "$p" 2>&1) || rc=$?
  if (( rc == 0 )) && [[ ! -e "$p" ]]; then
    return 0
  fi
  [[ -n "$out" ]] || out="trash 退出码 ${rc}"
  case "$out" in
    *513*|*-5000*|*afpAccessDenied*|*"not permitted"*|*"permission"*|*"Permission"*)
      TRASH_NEED_PERM=1
      # AppleScript 字符串里无法安全表示换行/回车：这类路径直接跳过访达回退，提示手动处理
      case "$p" in
        *$'\n'*|*$'\r'*)
          TRASH_ERR="${out}；路径含换行符，无法通过访达删除，请在访达中手动移入废纸篓"
          return 1 ;;
      esac
      # 转义反斜杠与双引号，避免路径破坏 AppleScript 字符串
      esc="${p//\\/\\\\}"
      esc="${esc//\"/\\\"}"
      osa_script="tell application \"Finder\" to delete POSIX file \"${esc}\""
      # 加超时：等待“终端想控制访达”授权弹窗时不能无限挂起（尤其在替换临界区屏蔽了中断信号时）
      if [[ -x /usr/bin/perl ]]; then
        out2=$(LC_ALL=C /usr/bin/perl -e 'alarm shift; exec @ARGV' 15 /usr/bin/osascript -e "$osa_script" 2>&1) || rc2=$?
      else
        out2=$(/usr/bin/osascript -e "$osa_script" 2>&1) || rc2=$?
      fi
      if (( rc2 == 0 )) && [[ ! -e "$p" ]]; then
        TRASH_NEED_PERM=0
        TRASH_ERR=""
        return 0
      fi
      if (( rc2 == 142 )); then
        TRASH_ERR="${out}；等待访达授权或删除超时（15 秒）"
      elif [[ -n "$out2" ]]; then
        TRASH_ERR="${out}；访达回退失败：${out2}"
      else
        TRASH_ERR="$out"
      fi
      return 1 ;;
  esac
  TRASH_ERR="$out"
  return 1
}

# 打印最近一次移入废纸篓失败的原因与处理建议（建议只提示一次，避免刷屏）
report_trash_failure() {
  if [[ -n "$TRASH_ERR" ]]; then
    printf '    原因：%s\n' "$(safe_text "$TRASH_ERR")"
  fi
  if (( TRASH_NEED_PERM )) && (( ! TRASH_HINT_SHOWN )); then
    warn "权限不足：请到「系统设置 → 隐私与安全性 → 完全磁盘访问权限」给终端授权后重试，或在访达中手动移入废纸篓"
    TRASH_HINT_SHOWN=1
  fi
}

# 把某编号的数据容器（含派生子容器）移入废纸篓；不清空废纸篓则可恢复
# 若该编号仍被运行中的副本或其它目录下的副本使用，则拒绝处理
trash_containers_for_num() {
  local num="$1" paths p failed=0 rc=0
  # 确认清理期间若有同编号副本被放进 /Applications，必须重新复核并拒绝
  scan_copies
  if copy_num_exists "$num"; then
    err "com.tencent.xinWeChat${num} 已对应 /Applications 下的现有副本，已跳过"
    return 1
  fi
  in_use_copy_nums || rc=$?
  if (( rc != 0 )); then
    if (( rc == 2 )); then
      err "存在无法识别身份的运行中 App 进程，无法确认 com.tencent.xinWeChat${num} 是否被占用，已跳过"
    else
      err "无法读取进程列表，无法确认 com.tencent.xinWeChat${num} 是否正在使用，已跳过"
    fi
    return 1
  fi
  if (( OTHER_SCAN_OK == 0 )); then
    err "Spotlight 查询超时或失败，无法确认桌面/外置盘等其他位置是否存在同编号副本，为避免误删已跳过"
    return 1
  fi
  if num_in_lines "$num" "$IN_USE_NUMS"; then
    err "com.tencent.xinWeChat${num} 正在被运行中的副本或其他位置的副本使用，已跳过"
    return 1
  fi
  paths=$(container_paths_for_num "$num")
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    if move_to_trash "$p"; then
      ok "已移入废纸篓：$(safe_text "${p##*/}")"
    else
      err "无法移入废纸篓：$(safe_text "$p")"
      report_trash_failure
      failed=1
    fi
  done <<< "$paths"
  return "$failed"
}

# 名称校验：禁止路径穿越、隐藏名、引号注入、控制字符、官方保留名
validate_name() {
  local name="$1"
  [[ -n "$name" ]] || { warn "名称不能为空"; return 1; }
  if (( ${#name} > 40 )); then
    warn "名称过长（最多 40 个字符）"
    return 1
  fi
  case "$name" in
    .*|*..*)
      warn "名称不能以 . 开头，也不能包含 .."
      return 1 ;;
    */*|*:*|*\"*|*\\*)
      warn "名称不能包含 / : \" \\ 这些字符"
      return 1 ;;
    *$'\n'*)
      warn "名称不能包含换行"
      return 1 ;;
  esac
  if has_unsafe_chars "$name"; then
    warn "名称不能包含控制字符或不可见格式字符（换行、制表符、ESC、bidi 控制符、零宽字符等）"
    return 1
  fi
  if [[ "$name" == [Ww][Ee][Cc][Hh][Aa][Tt] ]]; then
    warn "不能使用 WeChat（官方微信的保留名称）"
    return 1
  fi
  return 0
}

# 用 plutil 设置字符串键，必要时新增。
# 值作为独立参数传入，不经 PlistBuddy 命令解析，单引号 / & / < > 等字符均安全。
set_plist_string() {
  local key="$1" val="$2" file="$3"
  plutil -replace "$key" -string "$val" "$file" >/dev/null 2>&1 \
    || plutil -insert "$key" -string "$val" "$file" >/dev/null 2>&1
}

# 覆盖包内所有本地化 InfoPlist.strings 的显示名，防止本地化文件盖掉 Info.plist
# 任何一份文件转换或写入失败都返回非零（调用方据此中止构建，避免产出名字不对的副本）
set_localized_name() {
  local build="$1" name="$2" f failed=0
  for f in "$build"/Contents/Resources/*.lproj/InfoPlist.strings; do
    [[ -f "$f" ]] || continue
    if ! plutil -convert xml1 "$f" >/dev/null 2>&1; then
      failed=$((failed + 1))
      continue
    fi
    set_plist_string CFBundleDisplayName "$name" "$f" || failed=$((failed + 1))
    set_plist_string CFBundleName "$name" "$f" || failed=$((failed + 1))
  done
  (( failed == 0 ))
}

# 单次进程快照，供后续所有查询复用（comm= 输出完整可执行路径，路径含空格也完整保留）
# 返回非零表示无法读取进程列表（此时 PS_OK=0，调用方必须中止“确认进程已退出/未运行”类操作）
refresh_ps() {
  local out=""
  PS_OK=0
  if ! out=$(ps -axww -o pid=,comm= 2>/dev/null) || [[ -z "$out" ]]; then
    PS_SNAPSHOT=""
    return 1
  fi
  PS_SNAPSHOT="$out"
  PS_OK=1
  return 0
}

# 精确匹配完整可执行路径：先取出前导 PID，剩余整行与路径逐字符比较（兼容带空格路径）
# 路径经环境变量传入，避免 awk -v 解释路径中的反斜杠转义（如名称含 \n、\t 时匹配失效）
matching_pids() {
  local exe="$1"
  printf '%s\n' "$PS_SNAPSHOT" | WCM_MATCH_EXE="$exe" awk '
    BEGIN { e = ENVIRON["WCM_MATCH_EXE"] }
    match($0, /^[[:space:]]*[0-9]+[[:space:]]+/) {
      pid = substr($0, RSTART, RLENGTH)
      gsub(/[^0-9]/, "", pid)
      if (substr($0, RSTART + RLENGTH) == e) print pid
    }'
}

# 快照中可执行路径以 "$1/" 为前缀的进程（主程序与 App 包内的 helper / 扩展进程）
pids_under_bundle() {
  local bundle="$1"
  printf '%s\n' "$PS_SNAPSHOT" | WCM_BUNDLE_PREFIX="$bundle/" awk '
    BEGIN { b = ENVIRON["WCM_BUNDLE_PREFIX"] }
    match($0, /^[[:space:]]*[0-9]+[[:space:]]+/) {
      pid = substr($0, RSTART, RLENGTH)
      gsub(/[^0-9]/, "", pid)
      if (index(substr($0, RSTART + RLENGTH), b) == 1) print pid
    }'
}

# 发信号前按 PID 复核完整可执行路径，防止 PID 复用误杀
pid_matches() {
  local cur
  cur=$(ps -ww -p "$1" -o comm= 2>/dev/null) || return 1
  cur="${cur#"${cur%%[![:space:]]*}"}"
  cur="${cur%"${cur##*[![:space:]]}"}"
  [[ "$cur" == "$2" ]]
}

# 发信号前按 PID 复核可执行路径仍以 "$2" 为前缀（用于 App 包内 helper 进程，$2 需带结尾 /）
pid_under_bundle() {
  local cur
  cur=$(ps -ww -p "$1" -o comm= 2>/dev/null) || return 1
  cur="${cur#"${cur%%[![:space:]]*}"}"
  cur="${cur%"${cur##*[![:space:]]}"}"
  [[ "$cur" == "$2"* ]]
}

# 确保指定副本没有任何进程在运行（主进程 + App 包内 helper）。
# 无法读取进程列表时一律拒绝继续（fail closed），避免把“读不到”当成“没在运行”。
stop_copy_process() {
  local dest="$1" exe src_exe pids pid i=0 left
  src_exe=$(app_exe_path "$SRC")
  exe=$(app_exe_path "$dest")
  if [[ "$exe" == "$src_exe" || "$dest" == "$SRC" ]]; then
    err "安全校验失败：拒绝操作官方微信路径"
    return 1
  fi
  if ! refresh_ps; then
    err "无法读取进程列表，无法确认副本是否正在运行，已中止以避免误操作"
    return 1
  fi
  pids=$(matching_pids "$exe")
  [[ -z "$pids" && -z "$(pids_under_bundle "$dest")" ]] && return 0
  if [[ -n "$pids" ]]; then
    warn "发现运行中的副本进程（PID: ${pids//$'\n'/ }），正在退出..."
    for pid in $pids; do pid_matches "$pid" "$exe" && kill "$pid" 2>/dev/null || true; done
  fi
  while (( i < 50 )); do
    if ! refresh_ps; then
      err "无法读取进程列表，无法确认副本是否已退出，已中止替换"
      return 1
    fi
    if [[ -z "$(matching_pids "$exe")" && -z "$(pids_under_bundle "$dest")" ]]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  warn "进程（含辅助进程）未优雅退出，强制结束..."
  if ! refresh_ps; then
    err "无法读取进程列表，无法确认副本是否已退出，已中止替换"
    return 1
  fi
  for pid in $(matching_pids "$exe"); do
    pid_matches "$pid" "$exe" && kill -9 "$pid" 2>/dev/null || true
  done
  for pid in $(pids_under_bundle "$dest"); do
    pid_under_bundle "$pid" "$dest/" && kill -9 "$pid" 2>/dev/null || true
  done
  sleep 0.3
  if ! refresh_ps; then
    err "无法读取进程列表，无法确认副本是否已退出，已中止替换"
    return 1
  fi
  left=$(pids_under_bundle "$dest")
  if [[ -n "$left" ]]; then
    err "副本进程未能结束（PID: ${left//$'\n'/ }），已中止替换"
    return 1
  fi
  return 0
}

# 母本指纹：版本 + 关键路径 mtime；母本被替换/升级后缓存自动失效
src_fingerprint() {
  local info="$SRC/Contents/Info.plist" exe m1 m2 m3 v
  exe=$(app_exe_path "$SRC")
  m1=$(stat -f '%m' "$info" 2>/dev/null || echo x)
  m2=$(stat -f '%m' "$exe" 2>/dev/null || echo x)
  m3=$(stat -f '%m' "$SRC" 2>/dev/null || echo x)
  v=$(get_version "$SRC")
  printf '%s|%s|%s|%s' "$v" "$m1" "$m2" "$m3"
}

# S2：校验母本身份、来源、签名者与完整性（同一母本指纹只深校验一次，母本变化后重验）
verify_source() {
  local fp; fp=$(src_fingerprint)
  if (( SRC_VERIFIED )) && [[ "$fp" == "$SRC_FP" ]]; then return 0; fi
  SRC_VERIFIED=0
  [[ -d "$SRC" ]] || { err "找不到官方微信：${SRC}"; return 1; }
  [[ -d "$SRC/Contents/_MASReceipt" ]] && { err "母本是 App Store 版（含 _MASReceipt），请改用官网版"; return 1; }
  local bid; bid=$(get_bid "$SRC")
  [[ "${bid}" == "${SRC_ID}" ]] || { err "母本 Bundle ID 异常：${bid}（期望 ${SRC_ID}）"; return 1; }

  # 来源确权（完整性不等于来源可信）：
  # 1) 必须是 Developer ID 签名并带 Apple 公证（Gatekeeper 评估），拒绝 ad-hoc / 自签伪造包
  # 2) 签名 Team ID 必须是腾讯官方 5A4RE8SF68
  local sig team sp
  sig=$(codesign -dv --verbose=4 "$SRC" 2>&1 || true)
  if printf '%s\n' "$sig" | grep -q '^Signature=adhoc'; then
    err "母本为 ad-hoc 签名（非官方），已中止"; return 1
  fi
  printf '%s\n' "$sig" | grep -q '^Authority=Developer ID Application: ' || { err "母本缺少 Developer ID 签名链，已中止"; return 1; }
  team=$(printf '%s\n' "$sig" | sed -n 's/^TeamIdentifier=//p' | head -1)
  [[ "$team" == "$SRC_TEAM" ]] || { err "母本签名 Team ID 异常：${team:-无}（期望 ${SRC_TEAM}），已中止"; return 1; }
  sp=$(spctl --assess --type execute --verbose=2 "$SRC" 2>&1) || { err "母本未通过 Gatekeeper 评估：${sp}"; return 1; }
  printf '%s\n' "$sp" | grep -q 'source=Notarized Developer ID' || { err "母本不是 Apple 公证的 Developer ID 签名：${sp}"; return 1; }

  printf '正在校验母本签名（约 1.5 GB，首次稍慢）...\n'
  if ! codesign --verify --deep --strict "$SRC" >/dev/null 2>&1; then
    err "母本签名校验未通过，可能已被篡改，已中止"
    return 1
  fi
  SRC_VERIFIED=1
  SRC_FP="$fp"
  ok "母本校验通过（$(get_version "$SRC")，Team ${team}，Developer ID 公证签名完好）"
}

# 去沙盒副本允许保留的“能力声明”授权：这些键不开启沙盒，只供微信自检能力清单、
# 并让系统按 TCC 在首次使用时询问麦克风/摄像头/照片等权限。白名单之外一律拒绝继承。
CAP_ENT_KEYS=(
  com.apple.security.device.audio-input
  com.apple.security.device.camera
  com.apple.security.device.usb
  com.apple.security.files.bookmarks.app-scope
  com.apple.security.files.downloads.read-write
  com.apple.security.files.user-selected.read-write
  com.apple.security.network.client
  com.apple.security.network.server
  com.apple.security.personal-information.location
  com.apple.security.personal-information.photos-library
  com.apple.security.print
)

is_allowed_cap_ent_key() {
  local k
  for k in "${CAP_ENT_KEYS[@]}"; do
    [[ "$k" == "$1" ]] && return 0
  done
  return 1
}

# S4：从母本读取授权，按白名单只保留 Hardened Runtime 授权与能力声明授权，
# 删除全部沙盒授权、application-groups/identifier 与 temporary-exception 授权，
# 并补足副本运行所需的运行时授权；完成后锁定只读。
load_entitlements() {
  [[ -n "$TMP_ENT" && -f "$TMP_ENT" ]] && return 0
  local td="${TMPDIR:-/tmp}"; td="${td%/}"
  TMP_ENT=$(mktemp "${td}/wechat-copy-ent.XXXXXX") || { err "创建临时文件失败"; return 1; }
  if ! codesign -d --entitlements :- "$SRC" > "$TMP_ENT" 2>/dev/null; then
    err "读取母本签名权限失败"; rm -f "$TMP_ENT"; TMP_ENT=""; return 1
  fi
  if ! plutil -lint "$TMP_ENT" >/dev/null 2>&1; then
    err "读取到的 entitlements 不是合法 plist"; rm -f "$TMP_ENT"; TMP_ENT=""; return 1
  fi

  # 白名单策略：
  #   - Hardened Runtime：只保留 com.apple.security.cs.allow-jit；其余 cs.*（DYLD 注入、
  #     调试器、关闭页保护、可写可执行内存等）即便官方未来新增也不继承，删除并提示。
  #   - 能力声明：保留 CAP_ENT_KEYS（麦克风/摄像头/网络/照片等），微信启动时会自检这些
  #     键，缺失会误判“没有权限”而不向系统发起 TCC 请求；这些键本身不构成沙盒约束。
  #   - 沙盒与临时例外：app-sandbox、application-groups、application-identifier、
  #     temporary-exception.* 一律删除（副本本就脱离沙盒运行）。
  #   - 其余未知键：默认拒绝并提示。
  local keys k
  keys=$(plutil -p "$TMP_ENT" | sed -n 's/^  "\([^"]*\)" =>.*/\1/p')
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    case "$k" in
      com.apple.security.cs.allow-jit) continue ;;
      com.apple.security.cs.*)
        warn "已移除官方母本中的额外运行时授权：${k}"
        ;;
      com.apple.security.app-sandbox|com.apple.application-identifier|com.apple.security.application-groups|com.apple.security.temporary-exception.*)
        ;;
      *)
        if is_allowed_cap_ent_key "$k"; then
          continue
        fi
        warn "已移除官方母本中的未知授权：${k}"
        ;;
    esac
    "$PB" -c "Delete :$k" "$TMP_ENT" >/dev/null 2>&1 || true
  done <<< "$keys"

  if (( ENABLE_RUNTIME )); then
    "$PB" -c "Set :com.apple.security.cs.allow-jit true" "$TMP_ENT" >/dev/null 2>&1 \
      || "$PB" -c "Add :com.apple.security.cs.allow-jit bool true" "$TMP_ENT" >/dev/null 2>&1 || {
        err "写入 allow-jit 授权失败"; rm -f "$TMP_ENT"; TMP_ENT=""; return 1; }
    # ad-hoc 签名没有 Team ID，Hardened Runtime 的 Library Validation 需要显式放行；
    # 该授权不会放行 DYLD_* 注入（那需要 allow-dyld-environment-variables，本脚本不添加）。
    "$PB" -c "Add :com.apple.security.cs.disable-library-validation bool true" "$TMP_ENT" >/dev/null 2>&1 \
      || "$PB" -c "Set :com.apple.security.cs.disable-library-validation true" "$TMP_ENT" >/dev/null 2>&1 || {
        err "写入 disable-library-validation 授权失败"; rm -f "$TMP_ENT"; TMP_ENT=""; return 1; }
  fi

  if ! plutil -lint "$TMP_ENT" >/dev/null 2>&1; then
    err "生成的 entitlements 不是合法 plist"; rm -f "$TMP_ENT"; TMP_ENT=""; return 1
  fi
  if grep -qE 'app-sandbox|application-groups|application-identifier|temporary-exception' "$TMP_ENT"; then
    err "entitlements 中仍残留沙盒/临时例外授权，已中止"; rm -f "$TMP_ENT"; TMP_ENT=""; return 1
  fi
  chmod 400 "$TMP_ENT"
  return 0
}

# 替换前断言：产物的 Bundle ID、签名标识、显示名、Hardened Runtime 与授权过滤必须全部符合预期
verify_build() {
  local build="$1" name="$2" bid="$3"
  local info="$build/Contents/Info.plist" sig ent f got
  [[ -d "$build" && -f "$info" ]] || { err "产物不完整：缺少 Info.plist"; return 1; }
  got=$(get_bid "$build")
  [[ "$got" == "$bid" ]] || { err "产物 Bundle ID 异常：${got}（期望 ${bid}）"; return 1; }
  got=$("$PB" -c "Print :CFBundleDisplayName" "$info" 2>/dev/null || true)
  [[ "$got" == "$name" ]] || { err "产物 Info.plist 显示名异常：${got}（期望 ${name}）"; return 1; }
  got=$("$PB" -c "Print :CFBundleName" "$info" 2>/dev/null || true)
  [[ "$got" == "$name" ]] || { err "产物 Info.plist 名称异常：${got}（期望 ${name}）"; return 1; }
  local exe_name
  exe_name=$("$PB" -c "Print :CFBundleExecutable" "$info" 2>/dev/null || true)
  if [[ -z "$exe_name" || "$exe_name" == "." || "$exe_name" == ".." || "$exe_name" == */* || "$exe_name" == *$'\n'* ]]; then
    err "产物 CFBundleExecutable 异常：${exe_name:-空}"
    return 1
  fi
  if [[ ! -f "$build/Contents/MacOS/$exe_name" || ! -x "$build/Contents/MacOS/$exe_name" ]]; then
    err "产物缺少主可执行文件：Contents/MacOS/${exe_name}"
    return 1
  fi
  for f in "$build"/Contents/Resources/*.lproj/InfoPlist.strings; do
    [[ -f "$f" ]] || continue
    got=$("$PB" -c "Print :CFBundleDisplayName" "$f" 2>/dev/null || true)
    [[ "$got" == "$name" ]] || { err "产物本地化显示名异常：${f##*/Resources/}"; return 1; }
  done
  sig=$(codesign -dv --verbose=4 "$build" 2>&1 || true)
  printf '%s\n' "$sig" | grep -qx "Identifier=${bid}" || { err "产物签名 Identifier 与目标不一致"; return 1; }
  if (( ENABLE_RUNTIME )); then
    printf '%s\n' "$sig" | grep -qE '^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*runtime' || { err "产物未启用 Hardened Runtime"; return 1; }
  fi
  ent=$(codesign -d --entitlements :- "$build" 2>/dev/null || true)
  [[ -n "$ent" ]] || { err "读取产物 entitlements 失败"; return 1; }
  if printf '%s\n' "$ent" | grep -qE 'app-sandbox|application-groups|application-identifier|temporary-exception'; then
    err "产物仍带沙盒/临时例外授权"; return 1
  fi
  if (( ENABLE_RUNTIME )); then
    printf '%s\n' "$ent" | grep -q 'com.apple.security.cs.allow-jit' || { err "产物缺少 allow-jit 授权"; return 1; }
    printf '%s\n' "$ent" | grep -q 'com.apple.security.cs.disable-library-validation' || { err "产物缺少 disable-library-validation 授权"; return 1; }
  fi
  # 白名单之外不允许出现任何 com.apple.security.cs.*（防止从母本继承危险运行时授权）
  local cs_extra ent_keys extra_keys kk
  cs_extra=$(printf '%s\n' "$ent" | grep -oE 'com\.apple\.security\.cs\.[A-Za-z0-9._-]+' | sort -u \
    | grep -vxE 'com\.apple\.security\.cs\.(allow-jit|disable-library-validation)' || true)
  if [[ -n "$cs_extra" ]]; then
    err "产物含有白名单外的运行时授权：$(printf '%s' "$cs_extra" | tr '\n' ' ')"
    return 1
  fi
  # 顶层授权键必须严格落在白名单内（不依赖 NAME 前缀判断，防止 get-task-allow、private.* 等混入）
  local ent_dump
  if ! ent_dump=$(printf '%s\n' "$ent" | plutil -p - 2>/dev/null); then
    err "无法解析产物 entitlements"
    return 1
  fi
  ent_keys=$(printf '%s\n' "$ent_dump" | sed -n 's/^  "\([^"]*\)" =>.*/\1/p')
  extra_keys=""
  while IFS= read -r kk; do
    [[ -n "$kk" ]] || continue
    case "$kk" in
      com.apple.security.cs.allow-jit|com.apple.security.cs.disable-library-validation) continue ;;
    esac
    if is_allowed_cap_ent_key "$kk"; then
      continue
    fi
    extra_keys="${extra_keys}${kk} "
  done <<< "$ent_keys"
  if [[ -n "$extra_keys" ]]; then
    err "产物含有白名单外的授权键：${extra_keys}"
    return 1
  fi
  return 0
}

# 原子替换临界区：把新副本从临时目录换到目标路径。
# 从“旧副本即将被移入废纸篓”到“新副本就位”之间屏蔽 INT/TERM/HUP/QUIT，
# 避免中断触发 cleanup 删掉新副本、而旧副本又已在废纸篓里导致 /Applications 下副本消失。
# 移动使用 rename(2)（perl 直接调用）：目标若在检查后被并发创建为非空目录，
# rename 会失败而不是像 mv 那样把新 App 嵌套进该目录；失败后保留临时副本并报告失败。
# 参数：$1 目标路径，$2 期望的 Bundle ID
# 返回：0 成功；1 旧副本进程未能停止；2 旧副本移入废纸篓失败；3 目标被占用；4 移动/校验失败
swap_build_into_place() {
  local dest="$1" bid="$2" rc=0 got=""
  if [[ -d "$dest" ]]; then
    stop_copy_process "$dest" || return 1
  fi
  trap '' INT TERM HUP QUIT
  if [[ -d "$dest" ]]; then
    if ! move_to_trash "$dest"; then rc=2; fi
  fi
  if (( rc == 0 )) && [[ -e "$dest" ]]; then
    rc=3
  fi
  if (( rc == 0 )); then
    if [[ -x /usr/bin/perl ]]; then
      /usr/bin/perl -e 'exit(rename($ARGV[0], $ARGV[1]) ? 0 : 1)' "$TMP_BUILD" "$dest" 2>/dev/null || rc=4
    else
      if ! mv "$TMP_BUILD" "$dest" 2>/dev/null; then
        rc=4
      elif [[ ! -f "$dest/Contents/Info.plist" ]]; then
        # 目标在检查后被并发创建为目录，mv 把新副本嵌进了目标目录：尽量取回，避免留下半截结果
        if [[ -f "$dest/WeChat.app/Contents/Info.plist" && -d "$TMP_PARENT" ]]; then
          mv "$dest/WeChat.app" "$TMP_BUILD" 2>/dev/null || true
        fi
        rc=3
      fi
    fi
  fi
  if (( rc == 0 )); then
    got=$(get_bid "$dest")
    if [[ "$got" != "$bid" ]]; then
      rc=4
    fi
  fi
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap - HUP QUIT
  return "$rc"
}

# 重置副本的麦克风授权记录（重建/新建副本落地后调用）：
# 副本是 ad-hoc 签名，每次重建签名指纹都会变化，旧的麦克风授权会失效；
# 重置后系统在副本下次请求麦克风时会重新弹授权框。仅处理副本自己的 Bundle ID，绝不碰官方微信。
reset_copy_mic_permission() {
  local bid="$1" out="" rc=0
  is_copy_bid "$bid" || { warn "跳过麦克风授权重置：非副本 Bundle ID（${bid}）"; return 1; }
  if [[ ! -x /usr/bin/tccutil ]]; then
    warn "未找到 /usr/bin/tccutil，未重置麦克风授权；如麦克风不可用，请在系统设置中重新授权"
    return 1
  fi
  out=$(/usr/bin/tccutil reset Microphone "$bid" 2>&1) || rc=$?
  if (( rc == 0 )); then
    ok "已重置 ${bid} 的旧麦克风授权记录，需在副本内重新授权"
    return 0
  fi
  warn "重置 ${bid} 的麦克风授权失败：${out:-未知错误}（可稍后在终端执行：tccutil reset Microphone ${bid}）"
  return 1
}

# 副本去沙盒后，微信主程序会把运行日志/崩溃统计写到真实 ~/Documents/app_data（而非容器内）。
# 构建完成后在访达中隐藏该目录：位置与内容不变，微信仍可正常写入；失败只提示不影响构建。
hide_copy_app_data() {
  local d="$HOME/Documents/app_data" flags=""
  [[ -d "$d" && ! -L "$d" && -O "$d" ]] || return 0
  flags=$(ls -ldO "$d" 2>/dev/null || true)
  case "$flags" in
    *hidden*) return 0 ;;
  esac
  if [[ -x /usr/bin/chflags ]] && /usr/bin/chflags hidden "$d" 2>/dev/null; then
    ok "已在访达中隐藏副本日志目录：${d/#$HOME/~}（位置与内容不变）"
    return 0
  fi
  warn "未能在访达中隐藏 ${d/#$HOME/~}（不影响使用；可手动执行 chflags hidden 或忽略）"
  return 1
}

# 是否还有其它副本（/Applications、~/Applications、Spotlight 能查到的其他位置）。
# 返回：0=还有副本（日志目录被共用，不应删除）；1=确认没有；2=无法确认（Spotlight 查询失败）
other_copies_remain() {
  scan_copies
  (( ${#COPY_DESTS[@]} > 0 )) && return 0
  local a bid
  for a in "$HOME/Applications"/*.app; do
    [[ -d "$a" && -f "$a/Contents/Info.plist" ]] || continue
    bid=$(get_bid "$a")
    is_copy_bid "$bid" && return 0
  done
  scan_other_copies fresh
  (( ${#OTHER_COPY_APPS[@]} > 0 )) && return 0
  (( OTHER_SCAN_OK )) || return 2
  return 1
}

# 构建 / 原子替换副本：build_copy <显示名> <Bundle ID> <目标路径>
build_copy() {
  local name="$1" bid="$2" dest="$3"
  local rel="${dest#/Applications/}"
  local cs_out swap_rc=0

  hr
  printf '%s开始创建副本：%s%s\n' "$C_BOLD" "$name" "$C_RESET"
  hr

  [[ -n "$name" && -n "$bid" && -n "$dest" ]] || { err "内部参数缺失"; return 1; }
  is_copy_bid "$bid" || { err "Bundle ID 非法：$bid"; return 1; }
  if [[ "$dest" != /Applications/*.app || "$rel" == */* || "$dest" == "$SRC" ]]; then
    err "安全校验失败：目标路径非法（$(safe_text "$dest")）"
    return 1
  fi

  verify_source || return 1
  printf '母本：%s（版本 %s）\n目标：%s（Bundle ID: %s）\n\n' "$SRC" "$(get_version "$SRC")" "$(safe_text "$dest")" "$bid"

  discard_build
  TMP_PARENT=$(mktemp -d "/Applications/.wechat-build.XXXXXX") || { err "创建临时目录失败"; return 1; }
  TMP_BUILD="$TMP_PARENT/WeChat.app"

  printf '\n[1/5] 复制到临时目录（APFS 克隆优先）...\n'
  if ! cp -c -R "$SRC" "$TMP_BUILD" 2>/dev/null; then
    rm -rf -- "$TMP_BUILD"
    cp -R "$SRC" "$TMP_BUILD" || { err "复制失败"; discard_build; return 1; }
  fi
  [[ -f "$TMP_BUILD/Contents/Info.plist" ]] || { err "复制结果不完整，已中止"; discard_build; return 1; }
  # 复制后、修改前立刻复核：母本指纹未变，且克隆出来的仍是通过官方签名的完整包。
  # 防止“刚校验完母本，复制期间官方恰好自动升级/被替换”导致把新旧混杂或被换掉的内容重签成副本。
  if [[ "$(src_fingerprint)" != "$SRC_FP" ]]; then
    err "复制期间官方微信发生变化（可能正在升级），已中止，请稍后重试"
    discard_build
    return 1
  fi
  if ! cs_out=$(codesign --verify --deep --strict "$TMP_BUILD" 2>&1); then
    err "复制结果未通过官方签名校验（可能复制期间母本变化或内容不完整），已中止"
    discard_build
    return 1
  fi
  ok "复制完成（现有副本未受影响）"

  printf '[2/5] 修改 Bundle ID 与显示名...\n'
  "$PB" -c "Set :CFBundleIdentifier $bid" "$TMP_BUILD/Contents/Info.plist" || { err "修改 Bundle ID 失败"; discard_build; return 1; }
  set_plist_string CFBundleName "$name" "$TMP_BUILD/Contents/Info.plist" || { err "写入 CFBundleName 失败"; discard_build; return 1; }
  set_plist_string CFBundleDisplayName "$name" "$TMP_BUILD/Contents/Info.plist" || { err "写入 CFBundleDisplayName 失败"; discard_build; return 1; }
  if ! set_localized_name "$TMP_BUILD" "$name"; then
    err "本地化显示名文件写入失败，已中止（现有副本未受影响）"
    discard_build
    return 1
  fi
  ok "身份已改为 ${bid}，显示名已改为 ${name}（含本地化文件）"

  printf '[3/5] 生成去沙盒的 entitlements...\n'
  load_entitlements || { discard_build; return 1; }
  if (( ENABLE_RUNTIME )); then
    ok "已移除沙盒/临时例外授权，保留 Hardened Runtime 与能力声明授权（麦克风/摄像头/网络等）"
  else
    ok "已移除沙盒与临时例外授权，保留能力声明授权"
  fi

  printf '[4/5] 清理扩展属性、本地重签并校验...\n'
  xattr -cr "$TMP_BUILD" 2>/dev/null || warn "清理扩展属性有警告（继续）"
  local -a sign_opts
  sign_opts=(--force --deep --sign - --entitlements "$TMP_ENT")
  if (( ENABLE_RUNTIME )); then
    sign_opts+=(--options runtime)
  fi
  if ! cs_out=$(codesign "${sign_opts[@]}" "$TMP_BUILD" 2>&1); then
    err "重签失败：${cs_out}"
    discard_build
    return 1
  fi
  if ! cs_out=$(codesign --verify --deep --strict "$TMP_BUILD" 2>&1); then
    err "新副本签名校验失败：${cs_out}"
    discard_build
    return 1
  fi
  verify_build "$TMP_BUILD" "$name" "$bid" || { discard_build; return 1; }
  ok "重签、签名校验与产物断言全部通过"

  printf '[5/5] 原子替换...\n'
  swap_build_into_place "$dest" "$bid" || swap_rc=$?
  case "$swap_rc" in
    0) ;;
    1) discard_build; return 1 ;;
    2)
      err "无法移走旧副本（可能需要管理员权限）"
      report_trash_failure
      warn "新副本已构建在：${TMP_BUILD}；旧副本仍完好在 $(safe_text "$dest")，请手动处理。"
      TMP_BUILD=""; TMP_PARENT=""
      return 1 ;;
    3)
      err "替换前目标路径被占用：$(safe_text "$dest")，已中止"
      warn "新副本已构建在：${TMP_BUILD}，请手动处理后重试。"
      TMP_BUILD=""; TMP_PARENT=""
      return 1 ;;
    4)
      err "替换失败或替换后校验未通过，新副本保留在：${TMP_BUILD:-$dest}"
      if [[ ! -d "$TMP_BUILD" ]]; then
        warn "请检查 $(safe_text "$dest") 的实际内容；旧副本可能在废纸篓中可恢复"
      fi
      TMP_BUILD=""; TMP_PARENT=""
      return 1 ;;
    *)
      err "替换阶段出现未知错误，新副本保留在：${TMP_BUILD:-未知}"
      return 1 ;;
  esac
  TMP_BUILD=""
  rm -rf -- "$TMP_PARENT" 2>/dev/null || true
  TMP_PARENT=""
  ok "替换完成"
  local mic_reset_rc=0
  reset_copy_mic_permission "$bid" || mic_reset_rc=$?
  hide_copy_app_data || true

  hr
  printf '%s副本 %s 已就绪%s\n' "$C_GREEN" "$name" "$C_RESET"
  printf 'App 路径：%s\n' "$(safe_text "$dest")"
  printf '数据目录：~/Library/Containers/%s/\n' "$bid"
  printf '启动方式：open "%s"\n' "$(safe_text "$dest")"
  printf '\n首次打开若提示「无法验证开发者」：在访达中右键该 App →「打开」。\n'
  if (( mic_reset_rc == 0 )); then
    printf '麦克风授权已自动重置：首次在副本里使用语音/视频通话时，按系统弹窗点「允许」即可。\n'
    printf '若微信仍先弹出自己的「麦克风权限未开启」提示，请先完全退出副本再重新打开并再次发起语音通话。\n'
  else
    printf '麦克风授权未能自动重置：请在副本里发起语音通话，按系统弹窗完成授权；\n'
    printf '或在终端执行 tccutil reset Microphone %s 后重试。\n' "$bid"
  fi
  printf '摄像头、通知等其余权限仍需在「系统设置 → 隐私与安全性」里给副本单独授权。\n'
  if (( ENABLE_RUNTIME )); then
    printf '注意：副本已去掉 App Sandbox（权限范围大于官方微信），保留 Hardened Runtime；请仅用于本人账号。\n'
  else
    printf '注意：副本已去掉 App Sandbox 与 Hardened Runtime，权限范围大于官方微信，请仅用于本人账号。\n'
  fi
  printf '微信官方升级后，用本脚本的「更新副本」重建即可，聊天记录不会丢。\n'
}

# 批量创建：输入数量后自动命名 微信2、微信3…（从第一个空闲名称开始）
create_batch() {
  local raw="$1" n k name bid dest max_id made=0
  if [[ ! "$raw" =~ ^[0-9]{1,2}$ ]]; then
    warn "数量需在 1-${MAX_BATCH} 之间"
    return 1
  fi
  n=$((10#$raw))
  if (( n < 1 || n > MAX_BATCH )); then
    warn "数量需在 1-${MAX_BATCH} 之间"
    return 1
  fi
  max_id=$(max_used_bid_num)
  k=2
  while (( made < n )); do
    while [[ -e "/Applications/微信${k}.app" ]]; do
      k=$((k + 1))
    done
    name="微信${k}"
    bid="com.tencent.xinWeChat$((max_id + 1))"
    dest="/Applications/${name}.app"
    if ! build_copy "$name" "$bid" "$dest"; then
      err "第 $((made + 1)) 个副本创建失败，已停止后续创建"
      break
    fi
    max_id=$((max_id + 1))
    made=$((made + 1))
    k=$((k + 1))
  done
  if (( made > 0 )); then
    ok "本轮成功创建 $made 个副本"
  fi
  pause
}

# 按名称创建：重名时提示 跳过 / 原子重建 / 换个名字
create_named() {
  local name="$1" ans dest exist_bid exist_ver bid
  while true; do
    name=$(trim "$name")
    name="${name%.[Aa][Pp][Pp]}"
    validate_name "$name" || return 1
    dest="/Applications/${name}.app"
    if [[ "$dest" == "$SRC" ]]; then
      warn "不能使用官方微信的名称"
      return 1
    fi
    if [[ -e "$dest" ]]; then
      if [[ ! -d "$dest" ]] || ! is_copy_app "$dest"; then
        warn "该名称已被其他应用占用：${dest}（不是微信副本），不会覆盖"
        return 1
      fi
      exist_bid=$(get_bid "$dest")
      exist_ver=$(get_version "$dest")
      warn "重名：${dest} 已存在（版本 ${exist_ver}）"
      printf '  s) 跳过\n'
      printf '  r) 原子重建（保留 Bundle ID %s 与聊天数据）\n' "$exist_bid"
      printf '  n) 换个名字\n'
      printf '选择 [s/r/n]：'
      read -r ans || { warn "输入中断"; return 1; }
      case "$ans" in
        r|R)
          build_copy "$name" "$exist_bid" "$dest"
          pause
          return 0 ;;
        n|N)
          printf '输入新名称（0 返回菜单）：'
          read -r name || { warn "输入中断"; return 1; }
          [[ "$name" == "0" ]] && return 0
          [[ -z "$(trim "$name")" ]] && { warn "名称不能为空"; return 1; }
          continue ;;
        *)
          printf '已跳过。\n'
          return 0 ;;
      esac
    fi
    bid="com.tencent.xinWeChat$(( $(max_used_bid_num) + 1 ))"
    build_copy "$name" "$bid" "$dest"
    pause
    return 0
  done
}

menu_create() {
  hr
  printf '%s创建副本%s\n' "$C_BOLD" "$C_RESET"
  scan_copies
  local count=${#COPY_DESTS[@]} i input
  if (( count > 0 )); then
    printf '现有副本：\n'
    for (( i=0; i<count; i++ )); do
      printf '  · %s（版本 %s，ID %s）\n' "${COPY_NAMES[$i]}" "$(get_version "${COPY_DESTS[$i]}")" "${COPY_BIDS[$i]}"
    done
    printf '\n'
  fi
  printf '输入创建数量（1-%s，自动命名 微信2、微信3…）\n' "$MAX_BATCH"
  printf '或输入副本名称（如 工作微信），0 返回菜单：'
  read -r input || { warn "输入中断"; return 1; }
  [[ "$input" == "0" ]] && return 0
  input=$(trim "$input")
  [[ -z "$input" ]] && { warn "输入为空"; return 0; }
  if [[ "$input" =~ ^[0-9]+$ ]]; then
    create_batch "$input"
  else
    create_named "$input"
  fi
}

menu_update() {
  hr
  printf '%s更新副本%s\n' "$C_BOLD" "$C_RESET"
  verify_source || { pause; return; }
  local src_ver; src_ver=$(get_version "$SRC")
  printf '官方微信当前版本：%s\n\n' "$src_ver"
  scan_copies
  local count=${#COPY_DESTS[@]} i dest name bid v
  if (( count == 0 )); then
    ok "暂无副本，无需更新"
    pause
    return
  fi
  local need=()
  for (( i=0; i<count; i++ )); do
    dest="${COPY_DESTS[$i]}"
    name="${COPY_NAMES[$i]}"
    v=$(get_version "$dest")
    if [[ "$v" == "$src_ver" ]]; then
      ok "${name} 已是最新版本（${v}）"
    elif ver_lt "$v" "$src_ver"; then
      warn "${name} 版本 ${v}，落后于母本 ${src_ver}，需要重建"
      need+=("$i")
    elif ver_lt "$src_ver" "$v"; then
      warn "${name} 版本 ${v} 高于母本 ${src_ver}，跳过以避免降级"
    else
      warn "${name} 版本 ${v} 与母本不一致，跳过"
    fi
  done
  if (( ${#need[@]} == 0 )); then
    ok "无需更新"
    pause
    return
  fi
  if ! confirm "将重建 ${#need[@]} 个副本（只替换 App 包，聊天数据保留），继续吗？"; then
    warn "已取消"; pause; return
  fi
  for i in "${need[@]}"; do
    build_copy "${COPY_NAMES[$i]}" "${COPY_BIDS[$i]}" "${COPY_DESTS[$i]}"
  done
  pause
}

menu_status() {
  hr
  printf '%s当前状态%s\n' "$C_BOLD" "$C_RESET"
  if ! refresh_ps; then
    warn "无法读取进程列表，副本运行状态将显示为「未知」"
  fi
  if [[ -d "$SRC" ]]; then
    printf '官方母本：%s  版本 %s  ID %s\n' "$SRC" "$(get_version "$SRC")" "$(get_bid "$SRC")"
  else
    err "官方母本不存在：$SRC"
  fi
  printf '\n'
  scan_copies
  local count=${#COPY_DESTS[@]} i dest bid name
  if (( count == 0 )); then
    printf '  （暂无副本，使用「创建副本」生成）\n'
  else
    for (( i=0; i<count; i++ )); do
      dest="${COPY_DESTS[$i]}"
      bid="${COPY_BIDS[$i]}"
      name="${COPY_NAMES[$i]}"
      printf '  %s) %s\n' "$((i + 1))" "$name"
      printf '     App：%s，版本 %s，ID %s\n' "$(safe_text "$dest")" "$(get_version "$dest")" "$(get_bid "$dest")"
      if (( PS_OK )); then
        if [[ -n "$(matching_pids "$(app_exe_path "$dest")")" ]]; then
          printf '     进程：%s运行中%s\n' "$C_GREEN" "$C_RESET"
        else
          printf '     进程：未运行\n'
        fi
      else
        printf '     进程：未知（无法读取进程列表）\n'
      fi
      printf '     数据：~/Library/Containers/%s/\n' "$bid"
    done
  fi
  printf '\n官方数据容器：~/Library/Containers/com.tencent.xinWeChat/\n'

  # 其他位置的副本（如桌面、外置盘）：其数据容器受保护，不按残留处理
  scan_other_copies
  if (( OTHER_SCAN_OK == 0 )); then
    warn "Spotlight 查询超时或失败，未能确认桌面/外置盘等其他位置是否有副本；残留数据清理将跳过，请稍后重试"
  fi
  local other_p
  if (( ${#OTHER_COPY_APPS[@]} > 0 )); then
    printf '\n%s其他位置的副本（其数据容器受保护，不计入残留）%s\n' "$C_YELLOW" "$C_RESET"
    for other_p in "${OTHER_COPY_APPS[@]}"; do
      printf '  · %s\n' "$(safe_text "$other_p")"
    done
  fi

  local orphan_rc=0
  list_orphan_nums reuse || orphan_rc=$?
  if (( orphan_rc != 0 )); then
    if (( orphan_rc == 2 )); then
      err "存在无法识别身份的运行中 App 进程，无法确认哪些数据容器正在使用，已跳过残留数据扫描（以免误删正在使用的数据）"
    else
      err "无法读取进程列表，无法确认哪些数据容器正在使用，已跳过残留数据扫描（以免误删正在使用的数据）"
    fi
    pause
    return
  fi
  local ocnt=${#ORPHAN_NUMS[@]}
  if (( ocnt == 0 )); then
    printf '\n%s没有残留数据。%s\n' "$C_GREEN" "$C_RESET"
    pause
    return
  fi
  printf '\n%s残留数据（无对应副本）%s\n' "$C_BOLD" "$C_RESET"
  local k num paths first total mt p ans t tkb matched
  for (( k=0; k<ocnt; k++ )); do
    num="${ORPHAN_NUMS[$k]}"
    paths=$(container_paths_for_num "$num")
    first=$(printf '%s\n' "$paths" | head -1)
    total=$(containers_size_kb "$paths")
    mt=$(stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$first" 2>/dev/null || echo "未知")
    printf '  · com.tencent.xinWeChat%s  占用 %s  最后修改 %s\n' "$num" "$(human_size "$total")" "$mt"
    while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      printf '     %s\n' "$(safe_text "$p")"
    done <<< "$paths"
  done
  printf '\n清理会把容器移入废纸篓（清空废纸篓后不可恢复）。\n'
  printf '输入容器编号清理（com.tencent.xinWeChat 后面的数字，如 2），a 清理全部，0 跳过：'
  read -r ans || { printf '\n'; return; }
  ans=$(trim "$ans")
  local targets=()
  case "$ans" in
    ""|0|n|N)
      pause
      return ;;
    a|A)
      for (( k=0; k<ocnt; k++ )); do
        targets+=("${ORPHAN_NUMS[$k]}")
      done ;;
    *)
      if [[ ! "$ans" =~ ^[0-9]{1,6}$ ]]; then
        warn "无效输入，已跳过"
        pause
        return
      fi
      matched=""
      for (( k=0; k<ocnt; k++ )); do
        if (( 10#${ORPHAN_NUMS[$k]} == 10#$ans )); then
          matched="${ORPHAN_NUMS[$k]}"
          break
        fi
      done
      if [[ -z "$matched" ]]; then
        warn "没有编号为 ${ans} 的残留数据，已跳过"
        pause
        return
      fi
      targets+=("$matched")
      ;;
  esac
  printf '\n以下数据将移入废纸篓：\n'
  tkb=0
  for t in "${targets[@]}"; do
    paths=$(container_paths_for_num "$t")
    tkb=$((tkb + $(containers_size_kb "$paths")))
    while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      printf '  %s\n' "$(safe_text "$p")"
    done <<< "$paths"
  done
  printf '合计占用：%s\n' "$(human_size "$tkb")"
  if ! confirm "确认清理这些残留数据吗？"; then
    warn "已取消"
    pause
    return
  fi
  # 确认后首次清理强制刷新一次 Spotlight 结果，之后的编号在 5 秒内复用本次结果
  MDFIND_CACHE_TS=0
  for t in "${targets[@]}"; do
    trash_containers_for_num "$t" || true
  done
  pause
}

menu_remove() {
  hr
  printf '%s移除副本（可选是否保留聊天数据）%s\n' "$C_BOLD" "$C_RESET"
  scan_copies
  local count=${#COPY_DESTS[@]} i n idx dest bid j dup=0
  if (( count == 0 )); then
    ok "暂无副本可移除"
    pause
    return
  fi
  for (( i=0; i<count; i++ )); do
    printf '  %s) %s（版本 %s）\n' "$((i + 1))" "${COPY_NAMES[$i]}" "$(get_version "${COPY_DESTS[$i]}")"
  done
  printf '  0) 返回菜单\n选择要移除的编号：'
  read -r n || { warn "输入中断"; return 1; }
  [[ "$n" == "0" ]] && return 0
  if [[ ! "$n" =~ ^[0-9]{1,4}$ ]] || (( 10#$n < 1 || 10#$n > count )); then
    warn "无效选择"
    return 0
  fi
  idx=$((10#$n - 1))
  dest="${COPY_DESTS[$idx]}"
  bid="${COPY_BIDS[$idx]}"
  for (( j=0; j<count; j++ )); do
    (( j == idx )) && continue
    [[ "${COPY_BIDS[$j]}" == "$bid" ]] && dup=1
  done
  local num="${bid#com.tencent.xinWeChat}" paths p total remove_data=0 choice prompt
  paths=$(container_paths_for_num "$num")
  printf '\n副本：%s\n' "$(safe_text "$dest")"
  if [[ -n "$paths" ]]; then
    total=$(containers_size_kb "$paths")
    printf '数据容器（占用 %s）：\n' "$(human_size "$total")"
    while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      printf '  %s\n' "$(safe_text "$p")"
    done <<< "$paths"
    printf '\n移除 App 后如何处理聊天数据？\n'
    printf '  1) 保留数据（默认，只移走 App，聊天记录留在容器中）\n'
    printf '  2) App 与数据一起移入废纸篓（清空废纸篓后不可恢复）\n'
    printf '  0) 取消\n选择 [1]：'
    read -r choice || { warn "输入中断"; return 1; }
    choice=$(trim "$choice")
    case "$choice" in
      ""|1)
        remove_data=0 ;;
      2)
        remove_data=1 ;;
      0|n|N)
        warn "已取消"; return 0 ;;
      *)
        warn "无效选择，已取消"; return 0 ;;
    esac
  else
    printf '该副本没有数据容器（尚未启动登录过）。\n'
  fi

  if (( remove_data && dup )); then
    warn "该副本与另一个副本共用 Bundle ID（${bid}）与数据容器，为避免影响另一个副本，本次只移除 App，聊天数据保留"
    remove_data=0
  fi

  if (( remove_data )); then
    prompt="确认将 App 与数据一起移入废纸篓吗？"
  else
    prompt="确认将 App 移入废纸篓吗？（聊天数据保留）"
  fi
  if ! confirm "$prompt"; then
    warn "已取消"
    return 0
  fi
  if ! stop_copy_process "$dest"; then
    pause
    return 1
  fi
  if ! move_to_trash "$dest"; then
    err "移除失败：$(safe_text "$dest")"
    report_trash_failure
    pause
    return 1
  fi
  ok "App 已移入废纸篓：$(safe_text "$dest")"
  if (( remove_data )); then
    if trash_containers_for_num "$num"; then
      ok "数据容器已一并移入废纸篓"
    else
      warn "部分数据容器移入失败，请查看上面的提示"
    fi
    # 副本运行时日志目录（~/Documents/app_data）不在容器内，按需提示并一并清理
    local ad="$HOME/Documents/app_data" ad_kb=0 ad_rc=0
    if [[ -d "$ad" && ! -L "$ad" && -O "$ad" ]]; then
      other_copies_remain || ad_rc=$?
      if (( ad_rc == 0 )); then
        printf '\n副本运行时日志目录 ~/Documents/app_data 由所有副本共用，仍有其他副本存在，已保留（不影响使用）。\n'
      elif (( ad_rc == 2 )); then
        printf '\n无法确认其他位置是否还有副本，副本运行时日志目录 ~/Documents/app_data 已保留（不影响使用）。\n'
        printf '如确认不再需要，可手动把它移入废纸篓。\n'
      else
        ad_kb=$(du -sk "$ad" 2>/dev/null | awk '{print $1}')
        [[ "$ad_kb" =~ ^[0-9]+$ ]] || ad_kb=0
        printf '\n副本运行时日志目录（不含聊天记录）：%s（占用 %s）\n' "$(safe_text "$ad")" "$(human_size "$ad_kb")"
        if confirm "是否将它一并移入废纸篓？"; then
          if move_to_trash "$ad"; then
            ok "日志目录已移入废纸篓"
          else
            err "日志目录移入废纸篓失败：$(safe_text "$ad")"
            report_trash_failure
          fi
        else
          printf '已保留 %s（可随时手动移入废纸篓）。\n' "$(safe_text "$ad")"
        fi
      fi
    fi
  else
    if [[ -n "$paths" ]]; then
      printf '聊天数据已保留：~/Library/Containers/%s/\n' "$bid"
      printf '之后可在「查看状态」中看到它并随时清理。\n'
    else
      ok "已移除（该副本没有数据容器）"
    fi
  fi
  pause
}

# 清理异常中断（SIGKILL/崩溃/断电）遗留的临时构建目录。
# 只处理当前用户所有、且最后修改时间超过 24 小时的 /Applications/.wechat-build.*，
# 避免误删刚中断、可能还需要手动找回新副本的目录。
cleanup_stale_builds() {
  local d mt now age
  now=$(date +%s)
  for d in /Applications/.wechat-build.*; do
    [[ -d "$d" && ! -L "$d" && -O "$d" ]] || continue
    mt=$(stat -f '%m' "$d" 2>/dev/null || true)
    [[ "$mt" =~ ^[0-9]+$ ]] || continue
    age=$((now - mt))
    if (( age >= 86400 )); then
      if rm -rf -- "$d" 2>/dev/null; then
        STALE_CLEANED=$((STALE_CLEANED + 1))
      fi
    fi
  done
}

main() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    err "请勿使用 sudo 运行本脚本：副本会归 root 所有，后续将无法正常管理与移除"
    exit 1
  fi
  acquire_lock || exit 1
  cleanup_stale_builds
  printf '%s\n' "$C_BOLD"
  cat <<'EOF'
   ╔══════════════════════════════════════╗
   ║        微信副本管理（macOS）          ║
   ║  官方微信只读 · 副本数据相互隔离      ║
   ╚══════════════════════════════════════╝
EOF
  printf '%s\n' "$C_RESET"
  if (( STALE_CLEANED > 0 )); then
    ok "已清理 ${STALE_CLEANED} 个此前异常中断遗留的临时构建目录"
  fi
  while true; do
    if [[ -d "$SRC" ]]; then
      printf '官方微信：%s\n' "$(get_version "$SRC")"
    else
      warn "未找到 ${SRC}，请确认官方微信已安装"
    fi
    hr
    printf '  1) 创建副本（自定义数量或名称）\n  2) 更新副本（微信升级后重建，保留聊天数据）\n  3) 查看状态 / 清理残留数据\n  4) 移除副本（可选是否保留数据）\n  0) 退出\n选择：'
    read -r choice || exit 0
    case "$choice" in
      1) menu_create ;;
      2) menu_update ;;
      3) menu_status ;;
      4) menu_remove ;;
      0) printf '再见。\n'; exit 0 ;;
      *) warn "无效选择，请输入 0-4" ;;
    esac
  done
}

main
