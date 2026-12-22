#!/usr/bin/env bash
# ============================================================
# tsubasa 隧道一键安装（配合 che 中转使用）
#   wget -qO- https://raw.githubusercontent.com/Tangfffyx/tsubasa-setup/main/tsubasa.sh | bash
#
#   1. 服务端（境外 VPS）：安装 tsubasa-tun，作为隧道出口
#   2. 中间机器（国内）：安装 yamabiko（SOCKS 模式），可同时连多台境外机，
#      每台对应本机一个 SOCKS 端口，把它作为落地机粘贴到 che「中转管理」即可
#   3. 卸载
#
# 只从 tsubasa / yamabiko 官方发布页下载并校验，不转发别人的程序。
# 仅支持 Debian / Ubuntu（systemd），CPU 为 amd64 或 arm64。
# ============================================================
set -euo pipefail

SCRIPT_VERSION="1.4.0"
TSUBASA_REPO="AFK-in-RL/tsubasa"
YAMABIKO_REPO="AFK-in-RL/yamabiko"
CONF_DIR="/etc/tsubasa"
MID_DIR="${CONF_DIR}/middle"   # 中间机器：每台境外机一个 <SOCKS 端口>.toml，对应服务 yamabiko@<SOCKS 端口>
BIN_DIR="/usr/local/bin"
UNIT_DIR="/etc/systemd/system"
DEFAULT_PORT=15300
DEFAULT_SOCKS=10808
PORT_SPAN=64        # 服务端监听的端口数（tsubasa 最多 64 个）
MIDDLE_PATHS=4      # 中间机器同时开的路径数
MIDDLE_HOP="10m"    # 中间机器约多久换一次端口（改这里时同步改提示语里的「10 分钟」）

C=$'\033[1;38;5;81m'; G=$'\033[1;38;5;78m'; Y=$'\033[1;38;5;214m'; R=$'\033[1;38;5;203m'
D=$'\033[38;5;244m'; NC=$'\033[0m'
TMPD=""
cleanup() { [ -z "$TMPD" ] || rm -rf "$TMPD"; }
trap cleanup EXIT

say()  { printf '  %s•%s %s\n' "$C" "$NC" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$NC" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$NC" "$*"; }
die()  { printf '  %s✗%s %s\n' "$R" "$NC" "$*" >&2; exit 1; }
step() { printf '\n  %s[%s/%s]%s %s\n' "$C" "$1" "$2" "$NC" "$3"; }
# param 标签 内容：标签按显示宽度对齐（中文占 2 格）
param() {
  local w
  w=$(printf '%s' "$1" | wc -L)
  printf '  %s%s%*s%s%s%s%s\n' "$D" "$1" $((12 - w)) '' "$NC" "$C" "$2" "$NC"
}

# pad 内容 宽度：按显示宽度右侧补空格
pad() {
  local w
  w=$(printf '%s' "$1" | wc -L)
  printf '%s%*s' "$1" $(( $2 > w ? $2 - w : 0 )) ''
}

title() {
  local t="$1" w=46 tw left right
  tw=$(printf '%s' "$t" | wc -L)
  left=$(( (w - tw) / 2 )); right=$(( w - tw - left ))
  printf '\n  \033[48;5;24m%*s\033[0m\n' "$w" ''
  printf '  \033[48;5;24m\033[1;97m%*s%s%*s\033[0m\n' "$left" '' "$t" "$right" ''
  printf '  \033[48;5;24m%*s\033[0m\n\n' "$w" ''
}

pause() { ask "按回车返回: " >/dev/null; }

# 通过管道运行时，标准输入是脚本本身，交互输入改从终端读
ask() {
  local msg="$1" def="${2:-}" v=""
  read -r -p "  $msg" v </dev/tty || v=""
  printf '%s' "${v:-$def}"
}

# ---------- 环境检查 ----------

check_env() {
  [ "$(id -u)" = "0" ] || die "请用 root 账号运行（可先执行 sudo -i）。"
  [ -r /dev/tty ] || die "需要在终端里交互运行。"
  command -v systemctl >/dev/null 2>&1 || die "本脚本只支持 Debian / Ubuntu（systemd）。"
  command -v ss >/dev/null 2>&1 || die "系统缺少 ss 命令（iproute2），请先运行 apt-get install -y iproute2。"
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) die "不支持的 CPU 架构：$(uname -m)（仅支持 amd64 / arm64）" ;;
  esac
  if command -v curl >/dev/null 2>&1; then
    DL=curl
  elif command -v wget >/dev/null 2>&1; then
    DL=wget
  else
    die "系统缺少 curl 和 wget，无法下载。"
  fi
}

fetch() { # fetch URL 文件
  if [ "$DL" = curl ]; then
    curl -fsSL --connect-timeout 15 --max-time 600 -o "$2" "$1"
  else
    wget -q -T 30 -O "$2" "$1"
  fi
}

fetch_text() {
  if [ "$DL" = curl ]; then
    curl -fsSL --connect-timeout 15 --max-time 30 "$1"
  else
    wget -q -T 30 -O- "$1"
  fi
}

latest_tag() { # latest_tag 仓库
  fetch_text "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1
}

# ---------- 下载加速 ----------
# 国内机器访问 GitHub 慢时，安装包走加速地址（加在 GitHub 地址前面）；校验值始终直连。
# 本机装了 che 并设过加速地址时直接沿用。
MIRROR=""

normalize_mirror() {
  local m="${1//[[:space:]]/}"
  case "$m" in http://*|https://*) ;; *) return 1 ;; esac
  case "$m" in */) ;; *) m="$m/" ;; esac
  printf '%s' "$m"
}

# fetch_wait 地址 文件 名称 秒数：后台下载并显示已等待时间；秒数为 0 时不限时，超时返回 2
fetch_wait() {
  local pid i=0
  fetch "$1" "$2" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$4" -gt 0 ] && [ "$i" -ge "$4" ]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      printf '\r\033[K'
      return 2
    fi
    printf '\r  %s•%s 正在下载 %s... 已等待 %s 秒' "$C" "$NC" "$3" "$i"
    sleep 1
    i=$((i + 1))
  done
  printf '\r\033[K'
  wait "$pid"
}

# download_github 地址 文件 名称：设了加速地址就走加速；没设时直连，30 秒没下完就问加速地址
download_github() {
  local input
  if [ -z "$MIRROR" ]; then
    MIRROR=$(sed -n 's/.*"mirror": *"\([^"]*\)".*/\1/p' /etc/che/state.json 2>/dev/null | head -n1 || true)
  fi
  if [ -n "$MIRROR" ]; then
    fetch_wait "${MIRROR}$1" "$2" "$3" 0 || die "通过加速地址下载失败，可换个加速地址后重试。"
    ok "${3} 下载完成"
    return 0
  fi
  if fetch_wait "$1" "$2" "$3" 30; then
    ok "${3} 下载完成"
    return 0
  fi
  warn "从 GitHub 下载太慢或连不上。"
  while :; do
    input=$(ask "请输入 GitHub 加速地址（回车继续直连）: ")
    [ -n "$input" ] || break
    MIRROR=$(normalize_mirror "$input") && break
    MIRROR=""
    warn "加速地址应以 http:// 或 https:// 开头。"
  done
  if [ -n "$MIRROR" ]; then
    fetch_wait "${MIRROR}$1" "$2" "$3" 0 || die "通过加速地址下载失败，可换个加速地址后重试。"
  else
    fetch_wait "$1" "$2" "$3" 0 || die "下载失败，请检查服务器网络后重试。"
  fi
  ok "${3} 下载完成"
}

# install_release 仓库 包名 程序 服务文件：下载最新版、校验、安装程序和服务文件
install_release() {
  local repo="$1" name="$2" bin="$3" unit="$4" tag="${5:-}" ver tmp file base want got dir
  if [ -z "$tag" ]; then
    say "正在查询 ${name} 最新版本..."
    tag=$(latest_tag "$repo") || true
    [ -n "$tag" ] || die "查询 ${name} 最新版本失败，请检查服务器能否访问 GitHub。"
  fi
  ver="${tag#v}"
  file="${name}-${ver}-linux-${ARCH}.tar.gz"
  base="https://github.com/${repo}/releases/download/${tag}"
  TMPD=$(mktemp -d)
  tmp="$TMPD"
  download_github "${base}/${file}" "${tmp}/${file}" "$file"
  # 校验值始终直连 GitHub，加速服务没法掉包
  fetch "${base}/SHA256SUMS-${ver}" "${tmp}/sums" \
    || die "连不上 GitHub，无法核对下载的文件是否完整、可信，为安全起见已取消。"
  want=$(awk -v f="$file" '{n=$2; sub(/^\*/, "", n)} n == f {print $1; exit}' "${tmp}/sums")
  got=$(sha256sum "${tmp}/${file}" | awk '{print $1}')
  [ -n "$want" ] && [ "$want" = "$got" ] || die "安装包校验不通过，可能已损坏，已取消安装。"
  ok "安装包校验通过（${name} ${ver}）"
  tar -xzf "${tmp}/${file}" -C "$tmp"
  dir="${tmp}/${name}-${ver}-linux-${ARCH}"
  install -m755 "${dir}/${bin}" "${BIN_DIR}/${bin}"
  install -m644 "${dir}/deploy/systemd/${unit}" "${UNIT_DIR}/${unit}"
  mkdir -p "$CONF_DIR"
  chmod 755 "$CONF_DIR"
}

# installed_ver 程序：本机已装的版本号（没装返回空）
installed_ver() {
  [ -x "${BIN_DIR}/$1" ] || return 0
  "${BIN_DIR}/$1" -version 2>/dev/null | awk '{print $2; exit}' || true
}

# check_update 仓库 程序：显示已装版本和最新版本。有新版本返回 0（LATEST_TAG 为新版本），
# 已是最新或查不到返回 1
check_update() {
  local cur latest
  cur=$(installed_ver "$2")
  say "正在查询最新版本..."
  LATEST_TAG=$(latest_tag "$1") || true
  latest="${LATEST_TAG#v}"
  param "已安装" "${cur:-未知}"
  if [ -z "$latest" ]; then
    param "最新版本" "查询失败"
    warn "查不到最新版本，请检查服务器能否访问 GitHub，稍后再试。"
    return 1
  fi
  param "最新版本" "$latest"
  if [ "$cur" = "$latest" ]; then
    ok "已是最新版本，无需更新。"
    return 1
  fi
  return 0
}

# check_tunnel SOCKS端口 境外机地址：最多等 30 秒，确认能通过隧道上网
check_tunnel() {
  local socks="$1" host="$2" i ip=""
  if ! command -v curl >/dev/null 2>&1; then
    warn "本机没有 curl，跳过隧道检查。"
    return 0
  fi
  for i in $(seq 1 30); do
    ip=$(curl -fsS --max-time 5 -x "socks5h://127.0.0.1:${socks}" https://api.ipify.org 2>/dev/null || true)
    [ -n "$ip" ] && break
    printf '\r  %s•%s 正在检查隧道...（已等待 %s 秒）' "$C" "$NC" "$i"
    sleep 1
  done
  printf '\r\033[K'
  if [ -n "$ip" ]; then
    ok "隧道已打通，出口 IP：${ip}"
    [ "$ip" = "${host//[\[\]]/}" ] || printf '  %s出口 IP 和境外机地址不同也可能正常（比如境外机有多个 IP）。%s\n' "$D" "$NC"
  else
    warn "30 秒内没有打通隧道。请确认境外机的服务端在运行、已放行 UDP 端口，"
    warn "两边版本一致，并运行 journalctl -u yamabiko@${socks} -n 50 查看原因。"
  fi
}

# start_service 服务名：设开机自启并（重新）启动，最多等 15 秒
start_service() {
  local svc="$1" i
  systemctl daemon-reload
  systemctl enable "$svc" >/dev/null 2>&1
  systemctl restart "$svc"
  for i in $(seq 1 15); do
    systemctl is-active --quiet "$svc" && { ok "${svc} 已启动"; return 0; }
    printf '\r  %s•%s 正在等待 %s 启动...（已等待 %s 秒）' "$C" "$NC" "$svc" "$i"
    sleep 1
  done
  printf '\n'
  die "${svc} 没能启动，可运行 journalctl -u ${svc} -n 50 查看原因。"
}

port_in_use() { # port_in_use tcp|udp 端口
  ss -H -ln"${1:0:1}" "sport = :$2" 2>/dev/null | grep -q .
}

public_ip() {
  local ip=""
  if [ "$DL" = curl ]; then
    ip=$(curl -4 -fsS --max-time 6 https://api.ipify.org 2>/dev/null || true)
    [ -n "$ip" ] || ip=$(curl -6 -fsS --max-time 6 https://api64.ipify.org 2>/dev/null || true)
  else
    ip=$(wget -4 -q -T 6 -O- https://api.ipify.org 2>/dev/null || true)
    [ -n "$ip" ] || ip=$(wget -6 -q -T 6 -O- https://api64.ipify.org 2>/dev/null || true)
  fi
  printf '%s' "$ip"
}

host_for() { # IPv6 加方括号
  case "$1" in *:*) printf '[%s]' "$1" ;; *) printf '%s' "$1" ;; esac
}

new_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  else
    head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

# ---------- 1. 服务端 ----------

show_server_info() {
  local pass port ip
  pass=$(sed -n 's/^TSUBASA_PASSWORD=//p' "${CONF_DIR}/tun.env")
  port=$(sed -n 's/.*-listen :\([0-9]*\).*/\1/p' "${CONF_DIR}/tun.env")
  ip=$(public_ip)
  printf '\n'
  if [ -z "$ip" ]; then
    warn "没取到本机公网 IP，请把下面的「本机IP」换成这台机器的公网 IP。"
    ip="本机IP"
  fi
  ok "接入信息（复制整行，到国内中间机器上运行本脚本时粘贴）："
  printf '\n    %s%s@%s:%s%s\n\n' "$G" "$pass" "$(host_for "$ip")" "$port" "$NC"
  warn "请在 VPS 厂商的控制台（安全组 / 防火墙）放行 UDP $(port_range "$port") 端口。"
  printf '  %s接入信息里含密码，不要发给别人。%s\n' "$D" "$NC"
}

# port_range 起始端口：服务端监听的整段端口，如 15300-15363
port_range() { printf '%s-%s' "$1" $(($1 + PORT_SPAN - 1)); }

# write_server_conf 密码 起始端口：写服务端配置并放行本机防火墙（ufw）
write_server_conf() {
  local range
  range=$(port_range "$2")
  umask 077
  cat > "${CONF_DIR}/tun.env" <<EOF
# 由 tsubasa-setup 写入：tsubasa 服务端（境外出口）
# 监听一段端口：中间机器会在这段端口里挑丢包最少的连，某个端口被封或限速时自动换
TSUBASA_PASSWORD=$1
TSUBASA_FLAGS=-mode server -listen :${range} -tun-addr 10.9.0.1/24 -gateway -fec -obfs -streams
EOF
  umask 022
  chmod 600 "${CONF_DIR}/tun.env"
  ok "配置已写入 ${CONF_DIR}/tun.env"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow "${range/-/:}/udp" >/dev/null && ok "本机防火墙（ufw）已放行 UDP ${range}"
  fi
}

server_mode() {
  clear
  title "安装服务端（境外 VPS）"
  local pass="" port="$DEFAULT_PORT" tag="" newer=0 stale=0 p
  if [ -f "${CONF_DIR}/tun.env" ]; then
    pass=$(sed -n 's/^TSUBASA_PASSWORD=//p' "${CONF_DIR}/tun.env")
    port=$(sed -n 's/.*-listen :\([0-9]*\).*/\1/p' "${CONF_DIR}/tun.env")
    if systemctl is-active --quiet tsubasa-tun; then
      ok "本机已安装服务端，正在运行。"
      show_server_info
      check_update "$TSUBASA_REPO" tsubasa-tun && newer=1
      grep -q -- "-listen :${port}-" "${CONF_DIR}/tun.env" || stale=1
      if [ "$newer" = 0 ] && [ "$stale" = 0 ]; then
        return 0
      fi
      [ "$stale" = 0 ] || say "设置需要更新：改为监听 $(port_range "$port") 共 ${PORT_SPAN} 个端口。"
      printf '  %s请先更新所有境外机，再更新中间机器；新旧版本可能连不通。%s\n' "$D" "$NC"
      case "$(ask '是否更新？（密码不变）[Y/n]: ')" in n|N) return 0 ;; esac
      if [ "$newer" = 0 ]; then
        # 只更新设置，不用重新下载
        step 1 2 "写入配置"
        write_server_conf "$pass" "$port"
        step 2 2 "重启服务"
        start_service tsubasa-tun
        show_server_info
        return 0
      fi
      tag="$LATEST_TAG"
    fi
  else
    while :; do
      port=$(ask "起始端口（UDP，往后连续占 ${PORT_SPAN} 个，回车默认 ${DEFAULT_PORT}）: " "$DEFAULT_PORT")
      if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ $((port + PORT_SPAN - 1)) -gt 65535 ]; then
        warn "端口无效（起始端口最大 $((65536 - PORT_SPAN))）。"
        continue
      fi
      for ((p = port; p < port + PORT_SPAN; p++)); do
        port_in_use udp "$p" && break
      done
      if [ "$p" -lt $((port + PORT_SPAN)) ]; then
        warn "UDP ${p} 已被占用，请换一个起始端口。"
        continue
      fi
      break
    done
  fi
  [ -n "$pass" ] || pass=$(new_password)

  step 1 3 "下载并安装 tsubasa"
  # 服务端要替中间机器访问互联网（NAT），需要系统里有 iptables 或 nft
  if ! command -v iptables >/dev/null 2>&1 && ! command -v nft >/dev/null 2>&1; then
    say "正在安装 nftables（服务端转发需要）..."
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nftables; } >/dev/null 2>&1 \
      || die "nftables 安装失败，请手动运行 apt-get install -y nftables 后重试。"
    ok "nftables 已安装"
  fi
  install_release "$TSUBASA_REPO" tsubasa tsubasa-tun tsubasa-tun.service "$tag"

  step 2 3 "写入配置"
  write_server_conf "$pass" "$port"

  step 3 3 "启动服务"
  start_service tsubasa-tun
  show_server_info
}

# ---------- 2. 中间机器 ----------

# mid_ports：已连接的境外机对应的 SOCKS 端口，每行一个
mid_ports() {
  local f
  for f in "$MID_DIR"/*.toml; do
    if [ -f "$f" ]; then basename "$f" .toml; fi
  done | sort -n
}

mid_name() { sed -n 's/^# 名称：//p' "${MID_DIR}/$1.toml"; }
mid_pass() { sed -n 's/^password *= *"\([^"]*\)".*/\1/p' "${MID_DIR}/$1.toml"; }
mid_addr() { sed -n 's/^exits *= *\["[^=]*=\([^"]*\)"\].*/\1/p' "${MID_DIR}/$1.toml"; }

mid_name_used() {
  local p
  for p in $(mid_ports); do
    if [ "$(mid_name "$p")" = "$1" ]; then return 0; fi
  done
  return 1
}

# write_middle_conf 名称 密码 境外机地址 SOCKS端口：写一台境外机的连接配置
write_middle_conf() {
  local f="${MID_DIR}/$4.toml"
  mkdir -p "$MID_DIR"
  umask 077
  cat > "$f" <<EOF
# 由 tsubasa-setup 写入：tsubasa 客户端（国内中间机器，SOCKS 模式）
# 名称：$1
password     = "$2"
exits        = ["vps=$3"]
socks-listen = "127.0.0.1:$4"
paths        = ${MIDDLE_PATHS}   # 同时开几条路径，哪条丢包少就多走哪条
hop          = "${MIDDLE_HOP}"  # 每隔约这么久换一组新端口重新连，传输不中断

[fec]
enabled = true

[obfs]
enabled = true
EOF
  umask 022
  chmod 600 "$f"
}

# install_yamabiko [版本]：安装 yamabiko，并把官方服务文件改成可同时跑多份的模板
install_yamabiko() {
  install_release "$YAMABIKO_REPO" yamabiko yamabiko yamabiko.service "${1:-}"
  sed -e "s#^Description=.*#Description=yamabiko（tsubasa 客户端，SOCKS 端口 %i）#" \
      -e "s#${CONF_DIR}/yamabiko\.toml#${MID_DIR}/%i.toml#g" \
      "${UNIT_DIR}/yamabiko.service" > "${UNIT_DIR}/yamabiko@.service"
  rm -f "${UNIT_DIR:?}/yamabiko.service"
  grep -q "^ExecStart=.*${MID_DIR}/%i.toml" "${UNIT_DIR}/yamabiko@.service" \
    || die "yamabiko 的服务文件格式变了，脚本需要更新，已停止。"
}

# show_middles：列出已连接的境外机（编号、名称、地址、SOCKS 端口、状态）
show_middles() {
  local p i=0 n a w1=4 w2=4 w state
  for p in $(mid_ports); do
    w=$(mid_name "$p" | wc -L); if [ "$w" -gt "$w1" ]; then w1=$w; fi
    w=$(mid_addr "$p" | wc -L); if [ "$w" -gt "$w2" ]; then w2=$w; fi
  done
  printf '  %s    %s  %s  %s  状态%s\n' "$D" "$(pad 名称 "$w1")" "$(pad 地址 "$w2")" "$(pad 'SOCKS 端口' 10)" "$NC"
  for p in $(mid_ports); do
    i=$((i + 1))
    n=$(mid_name "$p"); a=$(mid_addr "$p")
    if systemctl is-active --quiet "yamabiko@${p}"; then
      state="${G}● 运行中${NC}"
    else
      state="${R}○ 未运行${NC}"
    fi
    printf '  %s%2d.%s %s  %s  %s%s%s  %s\n' "$C" "$i" "$NC" "$(pad "$n" "$w1")" "$(pad "$a" "$w2")" "$C" "$(pad "$p" 10)" "$NC" "$state"
  done
}

add_middle() {
  local info pass hostport name socks p def="$DEFAULT_SOCKS" n=1
  printf '\n  %s先在境外机上运行本脚本选「1. 服务端」，复制它显示的接入信息。%s\n\n' "$D" "$NC"
  while :; do
    info=$(ask "粘贴接入信息（格式 密码@IP:端口，回车返回）: ")
    info="${info//[[:space:]]/}"
    [ -n "$info" ] || return 0
    pass="${info%%@*}"
    hostport="${info#*@}"
    if [ "$pass" = "$info" ] || ! [[ "$pass" =~ ^[A-Za-z0-9._~+/=-]+$ ]] \
      || ! [[ "$hostport" =~ ^(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+):[0-9]+$ ]]; then
      warn "接入信息格式不对，应为 密码@IP:端口。"
      continue
    fi
    for p in $(mid_ports); do
      if [ "$(mid_addr "$p")" = "$hostport" ]; then
        warn "这台境外机已经连接过了（$(mid_name "$p")，SOCKS 端口 ${p}）。"
        continue 2
      fi
    done
    break
  done

  while mid_name_used "境外机${n}"; do n=$((n + 1)); done
  while :; do
    name=$(ask "名称（如 美国，回车默认 境外机${n}）: " "境外机${n}")
    if [[ "$name" =~ [[:space:]@/:\"\'] ]] || [[ "$name" == *-to-* ]]; then
      warn "名称不能包含空格、@ / : 引号或 -to-。"
    elif mid_name_used "$name"; then
      warn "名称 ${name} 已被使用，请换一个。"
    else
      break
    fi
  done

  while [ -f "${MID_DIR}/${def}.toml" ] || port_in_use tcp "$def"; do def=$((def + 1)); done
  while :; do
    socks=$(ask "本机 SOCKS 端口（只有本机能用，回车默认 ${def}）: " "$def")
    if ! [[ "$socks" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$socks" -gt 65535 ]; then
      warn "端口无效。"
    elif [ -f "${MID_DIR}/${socks}.toml" ] || port_in_use tcp "$socks"; then
      warn "TCP ${socks} 已被占用，请换一个。"
    else
      break
    fi
  done

  step 1 3 "安装 yamabiko"
  if [ -x "${BIN_DIR}/yamabiko" ] && [ -f "${UNIT_DIR}/yamabiko@.service" ]; then
    ok "已安装（$(installed_ver yamabiko)），直接使用"
  else
    install_yamabiko
  fi

  step 2 3 "写入配置"
  write_middle_conf "$name" "$pass" "$hostport" "$socks"
  ok "配置已写入 ${MID_DIR}/${socks}.toml"

  step 3 3 "启动服务并检查隧道"
  start_service "yamabiko@${socks}"
  check_tunnel "$socks" "${hostport%:*}"

  printf '\n'
  ok "接下来在 che 里接上隧道："
  printf '    1. 运行 che →「3. 中转管理」→「1. 本机作为中转机」，选一个节点（推荐 SS2022 或 AnyTLS）\n'
  printf '    2. 落地标识填 %s%s%s\n' "$G" "$name" "$NC"
  printf '    3. 对接串粘贴：%s%s%s\n' "$G" "socks5://127.0.0.1:${socks}" "$NC"
  printf '    4. 到「导出配置」把这个中转节点导入 QX\n'
  pause
}

delete_middle() {
  local ports v p name
  mapfile -t ports < <(mid_ports)
  v=$(ask "请输入要删除的编号（回车返回）: ")
  [ -n "$v" ] || return 0
  if ! [[ "$v" =~ ^[1-9][0-9]{0,2}$ ]] || [ "$v" -gt "${#ports[@]}" ]; then
    warn "无效输入：${v}"
    pause
    return 0
  fi
  p="${ports[$((v - 1))]}"
  name=$(mid_name "$p")
  case "$(ask "确认删除 ${name}（SOCKS 端口 ${p}）？[y/N]: ")" in y|Y) ;; *) return 0 ;; esac
  systemctl disable --now "yamabiko@${p}" >/dev/null 2>&1 || true
  rm -f "${MID_DIR:?}/${p:?}.toml"
  ok "已删除 ${name}，其他境外机不受影响。"
  warn "如果在 che 里加过它的中转，记得到「中转管理」里删掉。"
  pause
}

# update_middle 版本：更新程序和全部连接的设置，再逐台检查隧道
update_middle() {
  local p a
  warn "请先把上面的境外机都更新到 ${1#v}，没更新的可能会连不上。"
  case "$(ask '境外机都更新好了，现在更新中间机器？[y/N]: ')" in y|Y) ;; *) return 0 ;; esac
  step 1 3 "下载并安装 yamabiko"
  install_yamabiko "$1"
  step 2 3 "更新配置"
  for p in $(mid_ports); do
    write_middle_conf "$(mid_name "$p")" "$(mid_pass "$p")" "$(mid_addr "$p")" "$p"
  done
  ok "密码、地址、SOCKS 端口不变，che 和手机里不用改"
  step 3 3 "重启服务并检查隧道"
  for p in $(mid_ports); do
    a=$(mid_addr "$p")
    printf '\n  %s%s%s\n' "$C" "$(mid_name "$p")" "$NC"
    start_service "yamabiko@${p}"
    check_tunnel "$p" "${a%:*}"
  done
  pause
}

middle_mode() {
  local cur newer="" checked=0
  if [ -f "${CONF_DIR}/yamabiko.toml" ]; then
    clear
    title "中间机器（国内）"
    warn "本机的中间机器是旧版脚本装的，只能连一台境外机。"
    say "请先选「3. 卸载」，再回到这里重新添加。SOCKS 端口仍用原来的，che 和手机里就不用改。"
    return 0
  fi
  while :; do
    clear
    title "中间机器（国内）"
    if [ -z "$(mid_ports)" ]; then
      add_middle
      # 没添加（直接回车）就退出，否则显示列表
      [ -n "$(mid_ports)" ] || return 0
      continue
    fi
    if [ "$checked" = 0 ]; then
      checked=1
      if check_update "$YAMABIKO_REPO" yamabiko; then newer="$LATEST_TAG"; fi
    else
      cur=$(installed_ver yamabiko)
      param "已安装" "${cur:-未知}"
      if [ "$cur" = "${newer#v}" ]; then newer=""; fi
      if [ -n "$newer" ]; then param "最新版本" "${newer#v}"; fi
    fi
    printf '\n'
    show_middles
    printf '\n  %s1.%s 添加境外机\n' "$C" "$NC"
    printf '  %s2.%s 删除境外机\n' "$R" "$NC"
    if [ -n "$newer" ]; then printf '  %s3.%s 更新到 %s\n' "$C" "$NC" "${newer#v}"; fi
    printf '  %s0. 退出%s\n\n' "$D" "$NC"
    case "$(ask '请选择操作（回车退出）: ')" in
      1)
        if [ -n "$newer" ]; then
          warn "中间机器还是旧版，新装的境外机可能连不上，建议先选 3 更新。"
        fi
        add_middle ;;
      2) delete_middle ;;
      3) if [ -n "$newer" ]; then update_middle "$newer"; fi ;;
      ''|0|q|Q) return 0 ;;
      *) ;;
    esac
  done
}

# ---------- 3. 卸载 ----------

uninstall_mode() {
  clear
  title "卸载"
  local found=0 svc p
  for svc in tsubasa-tun yamabiko yamabiko@; do
    [ -f "${UNIT_DIR}/${svc}.service" ] && found=1
  done
  [ "$found" = 1 ] || [ -d "$CONF_DIR" ] || { ok "本机没有安装，无需卸载。"; return 0; }
  warn "将停止并删除 tsubasa 服务端、yamabiko 及其配置（${CONF_DIR}）。"
  [ "$(ask '确认卸载？[y/N]: ')" = y ] || return 0
  for p in $(mid_ports); do
    systemctl disable --now "yamabiko@${p}" >/dev/null 2>&1 || true
  done
  for svc in tsubasa-tun yamabiko; do
    if [ -f "${UNIT_DIR}/${svc}.service" ]; then
      systemctl stop "$svc" >/dev/null 2>&1 || true
      systemctl disable "$svc" >/dev/null 2>&1 || true
      rm -f "${UNIT_DIR}/${svc}.service"
    fi
  done
  rm -f "${UNIT_DIR:?}/yamabiko@.service"
  systemctl daemon-reload
  rm -f "${BIN_DIR}/tsubasa-tun" "${BIN_DIR}/yamabiko"
  rm -rf "$CONF_DIR"
  ok "已卸载。中间机器上如果在 che 里加过 tsubasa 中转，记得到「中转管理」里删掉。"
}

# ---------- 菜单 ----------

main() {
  check_env
  clear
  title "tsubasa 隧道一键安装 v${SCRIPT_VERSION}"
  printf '  %s说明：tsubasa 在丢包严重的国际线路上补回丢失的数据包。境外 VPS 装服务端，%s\n' "$D" "$NC"
  printf '  %s国内中间机器装客户端，再在 che 里把它接成中转。tsubasa 仅限非商业使用。%s\n\n' "$D" "$NC"
  printf '  %s1.%s 服务端（境外 VPS）\n' "$C" "$NC"
  printf '  %s2.%s 中间机器（国内）\n' "$C" "$NC"
  printf '  %s3.%s 卸载\n' "$R" "$NC"
  printf '  %s0. 退出%s\n\n' "$D" "$NC"
  case "$(ask '请选择操作（回车退出）: ')" in
    1) server_mode ;;
    2) middle_mode ;;
    3) uninstall_mode ;;
    *) ;;
  esac
}

main "$@"
