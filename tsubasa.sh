#!/usr/bin/env bash
# ============================================================
# tsubasa 隧道一键安装（配合 che 中转使用）
#   wget -qO- https://raw.githubusercontent.com/Tangfffyx/tsubasa-setup/main/tsubasa.sh | bash
#
#   1. 服务端（境外 VPS）：安装 tsubasa-tun，作为隧道出口
#   2. 中间机器（国内）：安装 yamabiko（SOCKS 模式），在本机开一个 SOCKS 端口，
#      把它作为落地机粘贴到 che「中转管理」即可
#   3. 卸载
#
# 只从 tsubasa / yamabiko 官方发布页下载并校验，不转发别人的程序。
# 仅支持 Debian / Ubuntu（systemd），CPU 为 amd64 或 arm64。
# ============================================================
set -euo pipefail

SCRIPT_VERSION="1.3.0"
TSUBASA_REPO="AFK-in-RL/tsubasa"
YAMABIKO_REPO="AFK-in-RL/yamabiko"
CONF_DIR="/etc/tsubasa"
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

title() {
  local t="$1" w=46 tw left right
  tw=$(printf '%s' "$t" | wc -L)
  left=$(( (w - tw) / 2 )); right=$(( w - tw - left ))
  printf '\n  \033[48;5;24m%*s\033[0m\n' "$w" ''
  printf '  \033[48;5;24m\033[1;97m%*s%s%*s\033[0m\n' "$left" '' "$t" "$right" ''
  printf '  \033[48;5;24m%*s\033[0m\n\n' "$w" ''
}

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

# check_tunnel SOCKS端口 服务端地址：最多等 30 秒，确认能通过隧道上网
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
    [ "$ip" = "${host//[\[\]]/}" ] || printf '  %s出口 IP 和服务端地址不同也可能正常（比如服务端有多个 IP）。%s\n' "$D" "$NC"
  else
    warn "30 秒内没有打通隧道。请确认服务端在运行、已放行 UDP 端口，"
    warn "两台机器的 tsubasa 版本一致，并运行 journalctl -u yamabiko -n 50 查看原因。"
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
      printf '  %s两台机器都要更新：先更新服务端，再更新中间机器。%s\n' "$D" "$NC"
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

# write_middle_conf 密码 服务端地址 SOCKS端口：写中间机器配置
write_middle_conf() {
  umask 077
  cat > "${CONF_DIR}/yamabiko.toml" <<EOF
# 由 tsubasa-setup 写入：tsubasa 客户端（国内中间机器，SOCKS 模式）
password     = "$1"
exits        = ["vps=$2"]
socks-listen = "127.0.0.1:$3"
paths        = ${MIDDLE_PATHS}   # 同时开几条路径，哪条丢包少就多走哪条
hop          = "${MIDDLE_HOP}"  # 每隔约这么久换一组新端口重新连，传输不中断

[fec]
enabled = true

[obfs]
enabled = true
EOF
  umask 022
  chmod 600 "${CONF_DIR}/yamabiko.toml"
  ok "配置已写入 ${CONF_DIR}/yamabiko.toml"
}

middle_mode() {
  clear
  title "安装中间机器（国内）"
  local info pass hostport host socks="$DEFAULT_SOCKS" newer=0 stale=0
  if [ -f "${CONF_DIR}/yamabiko.toml" ] && [ -x "${BIN_DIR}/yamabiko" ]; then
    pass=$(sed -n 's/^password *= *"\([^"]*\)".*/\1/p' "${CONF_DIR}/yamabiko.toml")
    hostport=$(sed -n 's/^exits *= *\["[^=]*=\([^"]*\)"\].*/\1/p' "${CONF_DIR}/yamabiko.toml")
    socks=$(sed -n 's/^socks-listen *= *"[^"]*:\([0-9]*\)".*/\1/p' "${CONF_DIR}/yamabiko.toml")
    host="${hostport%:*}"
    if systemctl is-active --quiet yamabiko; then
      ok "本机已安装中间机器，正在运行。"
    else
      warn "本机已安装中间机器，但没有在运行。"
    fi
    param "服务端" "$hostport"
    param "SOCKS 端口" "$socks"
    printf '\n'
    check_update "$YAMABIKO_REPO" yamabiko && newer=1
    grep -q '^paths' "${CONF_DIR}/yamabiko.toml" || stale=1
    if [ "$newer" = 1 ] || [ "$stale" = 1 ]; then
      [ "$stale" = 0 ] || say "设置需要更新：开启 ${MIDDLE_PATHS} 条路径、约每 10 分钟换一次端口。"
      printf '  %s两台机器都要更新：先更新服务端，再更新中间机器。%s\n' "$D" "$NC"
      case "$(ask '是否更新？（服务端和 SOCKS 端口不变）[Y/n]: ')" in n|N) return 0 ;; esac
      if [ "$newer" = 1 ]; then
        step 1 3 "下载并安装 yamabiko"
        install_release "$YAMABIKO_REPO" yamabiko yamabiko yamabiko.service "$LATEST_TAG"
      else
        step 1 3 "已是最新版本，只更新设置"
      fi
      step 2 3 "写入配置"
      write_middle_conf "$pass" "$hostport" "$socks"
      step 3 3 "重启服务并检查隧道"
      start_service yamabiko
    elif ! systemctl is-active --quiet yamabiko; then
      start_service yamabiko
    fi
    check_tunnel "$socks" "$host"
    param "che 对接串" "socks5://127.0.0.1:${socks}"
    printf '\n  %s要换服务端或端口，请先选「3. 卸载」，再重新安装。%s\n' "$D" "$NC"
    return 0
  fi
  printf '  %s说明：先在境外 VPS 上运行本脚本选「1. 服务端」，复制它显示的接入信息。%s\n\n' "$D" "$NC"
  while :; do
    info=$(ask "粘贴接入信息（格式 密码@IP:端口，回车返回）: ")
    info="${info//[[:space:]]/}"
    [ -n "$info" ] || return 0
    pass="${info%%@*}"
    hostport="${info#*@}"
    if [ "$pass" != "$info" ] && [ -n "$pass" ] && [[ "$hostport" =~ ^(\[[0-9A-Fa-f:]+\]|[^:]+):[0-9]+$ ]]; then
      break
    fi
    warn "接入信息格式不对，应为 密码@IP:端口。"
  done
  host="${hostport%:*}"
  while :; do
    socks=$(ask "本机 SOCKS 端口（只有本机能用，回车默认 ${DEFAULT_SOCKS}）: " "$DEFAULT_SOCKS")
    if ! [[ "$socks" =~ ^[0-9]+$ ]] || [ "$socks" -lt 1 ] || [ "$socks" -gt 65535 ]; then
      warn "端口无效。"
    elif port_in_use tcp "$socks"; then
      warn "TCP ${socks} 已被占用，请换一个。"
    else
      break
    fi
  done

  step 1 3 "下载并安装 yamabiko"
  install_release "$YAMABIKO_REPO" yamabiko yamabiko yamabiko.service

  step 2 3 "写入配置"
  write_middle_conf "$pass" "$hostport" "$socks"

  step 3 3 "启动服务并检查隧道"
  start_service yamabiko
  check_tunnel "$socks" "$host"

  printf '\n'
  ok "接下来在 che 里接上隧道："
  printf '    1. 运行 che →「3. 中转管理」→「1. 本机作为中转机」，选一个节点（推荐 SS2022 或 AnyTLS）\n'
  printf '    2. 落地标识填 tsubasa（或其他好认的名字）\n'
  printf '    3. 对接串粘贴：%s%s%s\n' "$G" "socks5://127.0.0.1:${socks}" "$NC"
  printf '    4. 到「导出配置」把这个中转节点导入 QX\n'
}

# ---------- 3. 卸载 ----------

uninstall_mode() {
  clear
  title "卸载"
  local found=0 svc
  for svc in tsubasa-tun yamabiko; do
    [ -f "${UNIT_DIR}/${svc}.service" ] && found=1
  done
  [ "$found" = 1 ] || [ -d "$CONF_DIR" ] || { ok "本机没有安装，无需卸载。"; return 0; }
  warn "将停止并删除 tsubasa 服务端、yamabiko 及其配置（${CONF_DIR}）。"
  [ "$(ask '确认卸载？[y/N]: ')" = y ] || return 0
  for svc in tsubasa-tun yamabiko; do
    if [ -f "${UNIT_DIR}/${svc}.service" ]; then
      systemctl stop "$svc" >/dev/null 2>&1 || true
      systemctl disable "$svc" >/dev/null 2>&1 || true
      rm -f "${UNIT_DIR}/${svc}.service"
    fi
  done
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
