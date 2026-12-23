#!/usr/bin/env bash
# ==============================================================================
# 3X-UI & VPS 综合运维工具箱（独立菜单脚本）
# 脚本制作人：etianwang
# GitHub 主页：https://github.com/etianwang
# 项目仓库  ：https://github.com/etianwang/3x-ui
# 适用系统  ：Ubuntu / Debian / CentOS / AlmaLinux / Rocky / Fedora
# 使用方式  ：bash <(curl -sL https://raw.githubusercontent.com/etianwang/3x-ui/main/vps-menu.sh)
# ==============================================================================
set -u

INSTALL_URL="${INSTALL_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/install.sh}"
UPSTREAM_INSTALL_URL="${UPSTREAM_INSTALL_URL:-https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh}"
AUTO_DEPLOY_URL="${AUTO_DEPLOY_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/auto-deploy.sh}"
SELF_URL="${SELF_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/vps-menu.sh}"
GH_MIRRORS=("https://ghfast.top" "https://gh-proxy.org")
APT_UPDATED=0
XUI_BIN="/usr/local/x-ui/x-ui"
XUI_DB="/etc/x-ui/x-ui.db"
STATE_FILE="/etc/x-ui/auto-deploy.state"
NODES_FILE="/root/nodes-info.txt"
ACME_BIN="/root/.acme.sh/acme.sh"

# 颜色与输出辅助函数
C_RESET='\033[0m'
C_BOLD='\033[1m'
C_DIM='\033[2m'
C_RED='\033[1;31m'
C_GREEN='\033[1;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[1;34m'
C_CYAN='\033[1;36m'

info() { echo -e "${C_GREEN}[INFO]${C_RESET} $*"; }
warn() { echo -e "${C_YELLOW}[WARN]${C_RESET} $*"; }
err()  { echo -e "${C_RED}[ERR ]${C_RESET} $*" >&2; }

pause_menu() {
  echo ""
  read -rp "按回车键返回主菜单..." _
}

ask_yn() {
  local prompt="$1" default="${2:-N}" ans=""
  if [[ "$default" =~ ^[Yy]$ ]]; then
    read -rp "${prompt} [Y/n]: " ans
    ans="${ans:-Y}"
  else
    read -rp "${prompt} [y/N]: " ans
    ans="${ans:-N}"
  fi
  [[ "$ans" =~ ^[Yy]$ ]]
}

IS_MACOS=0
[[ "$(uname -s)" == "Darwin" ]] && IS_MACOS=1

require_root() {
  if [[ "$IS_MACOS" -eq 1 ]]; then
    return 0
  fi
  if [[ "$(id -u)" -ne 0 ]]; then
    err "请使用 root 身份运行此脚本（例如：sudo bash $0）"
    exit 1
  fi
}

require_linux_vps() {
  if [[ "$IS_MACOS" -eq 1 ]]; then
    warn "当前系统为 macOS (Darwin)：3X-UI 服务端及 BBR / Swap / 防火墙管理仅支持 Linux VPS。"
    warn "提示：macOS 本机可直接使用【在线 TLS 证书链诊断】【端口检查】【软件包更新】。"
    return 1
  fi
  return 0
}

# 跨平台就地替换文本（兼容 macOS BSD sed 与 Linux GNU/BusyBox sed）
inplace_sed() {
  local expr="$1" file="$2"
  [[ -f "$file" ]] || return 1
  if [[ "$IS_MACOS" -eq 1 ]]; then
    sed -i '' -e "$expr" "$file"
  else
    sed -i -e "$expr" "$file"
  fi
}

# 跨平台服务管理抽象层（兼容 Linux systemd 与 Alpine OpenRC）
svc_mgr_type() {
  if [[ "$IS_MACOS" -eq 1 ]]; then
    echo "macos"
  elif command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    echo "systemd"
  elif command -v rc-service >/dev/null 2>&1; then
    echo "openrc"
  elif command -v systemctl >/dev/null 2>&1; then
    echo "systemd"
  else
    echo "none"
  fi
}

svc_exists() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl list-unit-files "${s}.service" >/dev/null 2>&1 || [[ -f "/etc/systemd/system/${s}.service" || -f "/lib/systemd/system/${s}.service" ]] ;;
    openrc)  [[ -x "/etc/init.d/${s}" ]] ;;
    *)       return 1 ;;
  esac
}

svc_is_active() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl is-active --quiet "$s" 2>/dev/null ;;
    openrc)  rc-service "$s" status >/dev/null 2>&1 ;;
    *)       pgrep -x "$s" >/dev/null 2>&1 ;;
  esac
}

svc_is_enabled() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl is-enabled --quiet "$s" 2>/dev/null ;;
    openrc)  rc-update show 2>/dev/null | grep -qw "$s" ;;
    *)       return 1 ;;
  esac
}

svc_start() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl start "$s" ;;
    openrc)  rc-service "$s" start ;;
    *)       return 1 ;;
  esac
}

svc_stop() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl stop "$s" ;;
    openrc)  rc-service "$s" stop ;;
    *)       return 1 ;;
  esac
}

svc_restart() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl restart "$s" ;;
    openrc)  rc-service "$s" restart ;;
    *)       return 1 ;;
  esac
}

svc_enable() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl enable "$s" ;;
    openrc)  rc-update add "$s" default ;;
    *)       return 1 ;;
  esac
}

svc_disable() {
  local s="$1"
  case "$(svc_mgr_type)" in
    systemd) systemctl disable "$s" ;;
    openrc)  rc-update del "$s" default ;;
    *)       return 1 ;;
  esac
}

svc_daemon_reload() {
  [[ "$(svc_mgr_type)" == "systemd" ]] && systemctl daemon-reload 2>/dev/null || true
}

svc_logs() {
  local s="$1" lines="${2:-20}"
  if command -v journalctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    journalctl -u "$s" -n "$lines" --no-pager 2>/dev/null || true
  elif [[ -f "/var/log/${s}.log" ]]; then
    tail -n "$lines" "/var/log/${s}.log" 2>/dev/null || true
  elif [[ -f "/var/log/${s}/access.log" ]]; then
    tail -n "$lines" "/var/log/${s}/access.log" 2>/dev/null || true
  elif [[ -f /var/log/messages ]]; then
    grep -i "$s" /var/log/messages 2>/dev/null | tail -n "$lines" || true
  fi
}

# 识别包管理器并按需跨发行版安装基础命令
detect_pkg_mgr() {
  if [[ "$IS_MACOS" -eq 1 ]] && command -v brew >/dev/null 2>&1; then
    echo "brew"
  elif command -v apt-get >/dev/null 2>&1; then
    echo "apt"
  elif command -v dnf >/dev/null 2>&1; then
    echo "dnf"
  elif command -v yum >/dev/null 2>&1; then
    echo "yum"
  elif command -v zypper >/dev/null 2>&1; then
    echo "zypper"
  elif command -v pacman >/dev/null 2>&1; then
    echo "pacman"
  elif command -v apk >/dev/null 2>&1; then
    echo "apk"
  else
    echo ""
  fi
}

# 将通用工具名映射到各发行版真实包名（解决 Minimal 系统缺依赖与包名差异）
resolve_pkg_name() {
  local mgr="$1" req="$2"
  case "${mgr}:${req}" in
    apt:cron|zypper:cron) echo "cron" ;;
    dnf:cron|yum:cron|pacman:cron) echo "cronie" ;;
    apk:cron) echo "dcron" ;;
    apt:ss|apk:ss|pacman:ss|zypper:ss) echo "iproute2" ;;
    dnf:ss|yum:ss) echo "iproute" ;;
    apt:pgrep|pacman:pgrep|apk:pgrep|zypper:pgrep) echo "procps" ;;
    dnf:pgrep|yum:pgrep) echo "procps-ng" ;;
    dnf:sqlite3|yum:sqlite3|pacman:sqlite3|apk:sqlite3) echo "sqlite" ;;
    zypper:sqlite3|apt:sqlite3) echo "sqlite3" ;;
    apt:uuidgen|apk:uuidgen) echo "uuid-runtime" ;;
    dnf:uuidgen|yum:uuidgen|pacman:uuidgen|zypper:uuidgen) echo "util-linux" ;;
    brew:sqlite3) echo "sqlite" ;;
    *) echo "$req" ;;
  esac
}

ensure_pkgs() {
  local mgr missing=() req mapped cmd_name
  mgr="$(detect_pkg_mgr)"
  for req in "$@"; do
    # macOS 原生已提供 lsof / pgrep / launchd / 钥匙串，跳过 Linux 专属包
    if [[ "$IS_MACOS" -eq 1 ]] && [[ "$req" == "cron" || "$req" == "ss" || "$req" == "iproute2" || "$req" == "ca-certificates" || "$req" == "pgrep" ]]; then
      continue
    fi
    cmd_name="$req"
    [[ "$req" == "iproute2" || "$req" == "iproute" ]] && cmd_name="ss"
    [[ "$req" == "procps" || "$req" == "procps-ng" ]] && cmd_name="pgrep"
    [[ "$req" == "uuid-runtime" ]] && cmd_name="uuidgen"
    [[ "$req" == "cronie" || "$req" == "dcron" || "$req" == "cron" ]] && cmd_name="crontab"
    if [[ "$req" == "ca-certificates" ]]; then
      [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt ]] && continue
    elif command -v "$cmd_name" >/dev/null 2>&1; then
      continue
    fi
    mapped="$(resolve_pkg_name "$mgr" "$req")"
    missing+=("$mapped")
  done
  [[ "${#missing[@]}" -eq 0 ]] && return 0

  info "正在安装缺少的基础工具: ${missing[*]} ..."
  case "$mgr" in
    apt)
      if [[ "${APT_UPDATED}" -eq 0 ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        APT_UPDATED=1
      fi
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
      apt-get clean >/dev/null 2>&1 || true
      ;;
    dnf) dnf install -y -q "${missing[@]}" && dnf clean all >/dev/null 2>&1 || true ;;
    yum) yum install -y -q "${missing[@]}" && yum clean all >/dev/null 2>&1 || true ;;
    zypper) zypper --non-interactive install -y "${missing[@]}" && zypper clean --all >/dev/null 2>&1 || true ;;
    pacman) pacman -Sy --noconfirm --needed "${missing[@]}" ;;
    apk) apk add --no-cache "${missing[@]}" ;;
    brew)
      [[ "$(id -u)" -eq 0 ]] && { warn "Homebrew 不支持以 root 安装，请手动执行: brew install ${missing[*]}"; return 1; }
      brew install "${missing[@]}"
      ;;
    *)
      err "无法识别包管理器，请手动安装: ${missing[*]}"
      return 1
      ;;
  esac
}

# 多源拉取可执行脚本（依次尝试传入 URL -> 镜像加速），并校验其确实为 shell 脚本
download_script_with_fallback() {
  local dst="$1"
  shift
  local candidates=() url mir
  for url in "$@"; do
    [[ -n "$url" ]] || continue
    candidates+=("$url")
    if [[ "$url" == https://raw.githubusercontent.com/* || "$url" == https://github.com/* ]]; then
      for mir in "${GH_MIRRORS[@]}"; do
        candidates+=("${mir}/${url}")
      done
    fi
  done

  for url in "${candidates[@]}"; do
    if curl -fsSL --retry 2 --connect-timeout 6 --max-time 25 "$url" -o "$dst" 2>/dev/null; then
      if head -n 3 "$dst" | grep -q "^#!/" && ! head -n 5 "$dst" | grep -qiE "<html|<!doctype"; then
        info "已成功获取脚本源: ${url}"
        return 0
      fi
    fi
    warn "源不可用或内容异常，尝试下一个备选源: ${url}"
  done
  return 1
}

# 探测可用的 GitHub 下载镜像（仅在直连 github.com 失败时启用）
pick_working_gh_mirror() {
  if curl -sIL --connect-timeout 4 --max-time 8 "https://github.com/MHSanaei/3x-ui/releases/latest" >/dev/null 2>&1; then
    echo ""
    return 0
  fi
  local mir
  for mir in "${GH_MIRRORS[@]}"; do
    if curl -sIL --connect-timeout 4 --max-time 10 "${mir}/https://github.com/MHSanaei/3x-ui/releases/latest" >/dev/null 2>&1; then
      echo "$mir"
      return 0
    fi
  done
  echo ""
}

# 端口监听占用检查与空闲端口扫描（兼容 ss / lsof / netstat）
is_port_busy() {
  local proto="${1:-tcp}" port="$2"
  if command -v ss >/dev/null 2>&1; then
    local flag="-tln"
    [[ "$proto" == "udp" ]] && flag="-uln"
    ss -H "$flag" 2>/dev/null | grep -qE "[:.]${port}\b"
  elif command -v lsof >/dev/null 2>&1; then
    if [[ "$proto" == "udp" ]]; then
      lsof -nP -iUDP:"$port" >/dev/null 2>&1
    else
      lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
    fi
  elif command -v netstat >/dev/null 2>&1; then
    netstat -an 2>/dev/null | grep -qE "[.:]${port}\b"
  else
    return 1
  fi
}

find_next_free_port() {
  local proto="${1:-tcp}" p="$2" tries=0
  while [[ "$tries" -lt 200 ]]; do
    if ! is_port_busy "$proto" "$p"; then
      echo "$p"
      return 0
    fi
    p=$((p + 1))
    [[ "$p" -gt 65000 ]] && p=10000
    tries=$((tries + 1))
  done
  echo "$2"
}

# 读取本机公网 IPv4（带超时兜底，不卡住菜单刷新）
get_public_ip() {
  local ip=""
  for api in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ipv4.icanhazip.com"; do
    ip="$(curl -s4 --max-time 2 "$api" 2>/dev/null | tr -d ' \r\n')"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  echo "获取失败"
}

# 读取面板实时设置或状态文件中的配置
read_xui_setting() {
  local field="$1" raw=""
  [[ -x "$XUI_BIN" ]] || return 1
  raw="$("$XUI_BIN" setting -show 2>/dev/null || true)"
  echo "$raw" | awk -v k="${field}:" '$1==k {print $2; exit}' | tr -d ' \r\n'
}

read_xui_db_setting() {
  local key="$1"
  [[ -f "$XUI_DB" ]] || return 1
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$XUI_DB" "SELECT value FROM settings WHERE key='${key}' LIMIT 1;" 2>/dev/null | tr -d '\r\n'
  fi
}

# 写入 SQLite settings 表（带备份保护与参数绑定，用于同步更新订阅页证书）
upsert_xui_db_setting() {
  local key="$1" val="$2"
  [[ -f "$XUI_DB" ]] || return 1
  ensure_pkgs sqlite3 || return 1
  local esc_val="${val//\'/\'\'}"
  sqlite3 "$XUI_DB" "
    UPDATE settings SET value='${esc_val}' WHERE key='${key}';
    INSERT INTO settings(key, value) SELECT '${key}', '${esc_val}'
      WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='${key}');
  "
}

# 跨平台解析 OpenSSL 证书时间字符串为 Unix 秒（兼容 GNU date / macOS BSD date / Python3）
parse_cert_epoch() {
  local dt="$1" ts=""
  ts="$(date -d "$dt" +%s 2>/dev/null || true)"
  if [[ -z "$ts" && "$IS_MACOS" -eq 1 ]]; then
    ts="$(date -j -f "%b %e %T %Y %Z" "$dt" +%s 2>/dev/null || date -j -f "%b %d %T %Y %Z" "$dt" +%s 2>/dev/null || true)"
  fi
  if [[ -z "$ts" ]] && command -v python3 >/dev/null 2>&1; then
    ts="$(python3 -c '
import datetime, sys
s = " ".join(sys.argv[1].split())
for fmt in ("%b %d %H:%M:%S %Y %Z", "%b %d %H:%M:%S %Y"):
    try:
        dt = datetime.datetime.strptime(s, fmt)
        print(int(dt.replace(tzinfo=datetime.timezone.utc).timestamp()))
        sys.exit(0)
    except Exception:
        pass
' "$dt" 2>/dev/null || true)"
  fi
  echo "${ts:-0}"
}

# 检查指定证书文件是否受正规 CA 信任及剩余天数
inspect_cert_file() {
  local file="$1"
  [[ -s "$file" ]] || { echo "未配置"; return; }
  local issuer not_after end_ts now_ts days_left trust_tag="自签/未信任"
  issuer="$(openssl x509 -in "$file" -noout -issuer 2>/dev/null || true)"
  not_after="$(openssl x509 -in "$file" -noout -enddate 2>/dev/null | cut -d= -f2 || true)"
  if echo "$issuer" | grep -qiE "Let's Encrypt|ZeroSSL|Google Trust|DigiCert|Sectigo|GlobalSign|R[0-9]+|E[0-9]+"; then
    trust_tag="正规CA"
  fi
  if [[ -n "$not_after" ]]; then
    end_ts="$(parse_cert_epoch "$not_after")"
    now_ts="$(date +%s)"
    if [[ "$end_ts" -gt 0 ]]; then
      days_left="$(( (end_ts - now_ts) / 86400 ))"
      echo "${trust_tag} · 剩余 ${days_left} 天"
    else
      echo "${trust_tag}"
    fi
  else
    echo "${trust_tag}"
  fi
}

# ------------------------- 顶部实时系统看板 -------------------------
# 检测 Web/反代服务状态（Nginx / Caddy / Apache），便于排查 80/443 端口占用与反代架构
detect_web_proxy_status() {
  local items=() svc st installed=0
  for svc in nginx caddy apache2 httpd; do
    if command -v "$svc" >/dev/null 2>&1 || svc_exists "$svc"; then
      installed=1
      if svc_is_active "$svc" || pgrep -x "$svc" >/dev/null 2>&1; then
        items+=("${svc}:${C_GREEN}运行中${C_RESET}")
      else
        items+=("${svc}:${C_DIM}未运行${C_RESET}")
      fi
    fi
  done
  if [[ "$installed" -eq 0 ]]; then
    echo "${C_DIM}Nginx/Caddy 未安装${C_RESET}"
  else
    local IFS=' | '
    echo "${items[*]}"
  fi
}

print_banner() {
  clear 2>/dev/null || true
  local os kernel arch virt uptime_s cpu_cores load_avg mem_info swap_info disk_info
  local tz_now pub_ip xui_state xui_ver xray_state singbox_state ad_state
  local p_port s_port inbound_ports bbr_algo cert_file cert_summary
  local db_info web_info fw_info acme_info f2b_info docker_info

  if [[ "$IS_MACOS" -eq 1 ]]; then
    os="$(sw_vers -productName 2>/dev/null || echo macOS) $(sw_vers -productVersion 2>/dev/null || true)"
    kernel="$(uname -r)"
    arch="$(uname -m)"
    virt="Apple/Darwin"
    uptime_s="$(uptime 2>/dev/null | sed -E 's/.*up ([^,]+(, [0-9:]+)?),.*/\1/' | xargs || echo "N/A")"
    cpu_cores="$(sysctl -n hw.ncpu 2>/dev/null || echo 1)"
    load_avg="$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{print $1" "$2" "$3}' || echo "N/A")"
    mem_info="$(python3 -c '
import subprocess, re
try:
    tot = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"]).strip()) // (1024*1024)
    vm = subprocess.check_output(["vm_stat"]).decode()
    ps = int(re.search(r"page size of (\d+)", vm).group(1))
    def g(k):
        m = re.search(rf"{k}:\s+(\d+)", vm)
        return int(m.group(1)) if m else 0
    used = (g("Pages active") + g("Pages wired down") + g("Pages occupied by compressor")) * ps // (1024*1024)
    print(f"{used}/{tot}MB ({used*100//tot if tot else 0}%)")
except Exception:
    print("N/A")
' 2>/dev/null || echo "N/A")"
    swap_info="$(sysctl -n vm.swapusage 2>/dev/null | sed -n 's/.*used = \([^ ]*\) .*/\1/p' || echo "自动")"
    [[ -z "$swap_info" ]] && swap_info="自动"
    disk_info="$(df -h / 2>/dev/null | awk 'NR==2 {printf "%s/%s (%s)", $3, $2, $5}' || echo "N/A")"
  else
    os="$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || uname -s)"
    kernel="$(uname -r)"
    arch="$(uname -m)"
    virt="$(systemd-detect-virt 2>/dev/null || (grep -qi container /proc/1/environ 2>/dev/null && echo "container") || echo "unknown")"
    uptime_s="$(uptime -p 2>/dev/null | sed 's/^up //' || uptime 2>/dev/null | sed -E 's/.*up ([^,]+).*/\1/' || echo "N/A")"
    cpu_cores="$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null || echo 1)"
    load_avg="$(awk '{print $1" "$2" "$3}' /proc/loadavg 2>/dev/null || echo "N/A")"
    mem_info="$(free -m 2>/dev/null | awk '/^Mem:/ {printf "%s/%sMB (%.0f%%)", $3, $2, ($2>0?$3*100/$2:0)}' || echo "N/A")"
    swap_info="$(free -m 2>/dev/null | awk '/^Swap:/ {if($2>0) printf "%s/%sMB", $3, $2; else print "未开启"}' || echo "未开启")"
    disk_info="$(df -h / 2>/dev/null | awk 'NR==2 {printf "%s/%s (%s)", $3, $2, $5}' || echo "N/A")"
  fi
  tz_now="$(date '+%Y-%m-%d %H:%M:%S %Z')"
  pub_ip="${CACHED_PUBLIC_IP:-$(get_public_ip)}"
  CACHED_PUBLIC_IP="$pub_ip"

  xui_ver=""
  if [[ -x "$XUI_BIN" ]]; then
    xui_ver="${CACHED_XUI_VER:-$("$XUI_BIN" -v 2>/dev/null | head -n 1 | awk '{print $NF}' | tr -d '\r\n' || true)}"
    CACHED_XUI_VER="$xui_ver"
  fi

  if svc_is_active x-ui; then
    xui_state="${C_GREEN}运行中${C_RESET}${xui_ver:+ (${xui_ver})}"
  elif [[ -x "$XUI_BIN" ]]; then
    xui_state="${C_RED}已安装未运行${C_RESET}${xui_ver:+ (${xui_ver})}"
  else
    xui_state="${C_DIM}未安装${C_RESET}"
  fi

  if pgrep -f "xray-linux-|/usr/local/x-ui/bin/xray|bin/xray" >/dev/null 2>&1 || pgrep -x "xray" >/dev/null 2>&1; then
    xray_state="${C_GREEN}运行中${C_RESET}"
  elif [[ -x "$XUI_BIN" ]]; then
    xray_state="${C_RED}未运行${C_RESET}"
  else
    xray_state="${C_DIM}未安装${C_RESET}"
  fi

  if svc_is_active sing-box || pgrep -x "sing-box" >/dev/null 2>&1; then
    singbox_state="${C_GREEN}运行中${C_RESET}"
  elif command -v sing-box >/dev/null 2>&1 || svc_exists sing-box; then
    singbox_state="${C_YELLOW}已装未运行${C_RESET}"
  else
    singbox_state="${C_DIM}未安装${C_RESET}"
  fi

  if [[ ! -x "$XUI_BIN" ]]; then
    ad_state="${C_DIM}-${C_RESET}"
  elif grep -qaE "MHSanaei/sponsors|sponsors\.sanaei\.dev" "$XUI_BIN" 2>/dev/null; then
    ad_state="${C_YELLOW}含原版广告${C_RESET}"
  else
    ad_state="${C_GREEN}已去广告${C_RESET}"
  fi

  p_port="$(read_xui_setting "port" || true)"
  s_port="$(read_xui_db_setting "subPort" || true)"
  [[ -z "$p_port" && -f "$STATE_FILE" ]] && p_port="$(grep -E '^PANEL_PORT=' "$STATE_FILE" | cut -d= -f2 | tr -d "'" || true)"
  [[ -z "$s_port" && -f "$STATE_FILE" ]] && s_port="$(grep -E '^SUB_PORT=' "$STATE_FILE" | cut -d= -f2 | tr -d "'" || true)"

  if [[ "$IS_MACOS" -eq 1 ]]; then
    bbr_algo="${C_DIM}macOS 无需${C_RESET}"
  else
    bbr_algo="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")"
    if [[ "$bbr_algo" == "bbr" ]]; then
      bbr_algo="${C_GREEN}已开启 (bbr)${C_RESET}"
    else
      bbr_algo="${C_YELLOW}未开启 (${bbr_algo})${C_RESET}"
    fi
  fi

  cert_file="$(read_xui_db_setting "subCertFile" || true)"
  [[ -z "$cert_file" ]] && cert_file="$(read_xui_db_setting "webCertFile" || true)"
  cert_summary="$(inspect_cert_file "${cert_file:-}")"

  # SQLite3 与 x-ui.db 状态（含已启用入站端口汇总与 HWID 拦截预警）
  inbound_ports="无"
  if [[ -f "$XUI_DB" ]]; then
    local db_size sql_st in_cnt hwid_cnt
    db_size="$(du -h "$XUI_DB" 2>/dev/null | awk '{print $1}' || echo "?")"
    if command -v sqlite3 >/dev/null 2>&1; then
      sql_st="${C_GREEN}sqlite3就绪${C_RESET}"
      in_cnt="$(sqlite3 "$XUI_DB" "SELECT COUNT(*) FROM inbounds WHERE enable=1;" 2>/dev/null || echo 0)"
      inbound_ports="$(sqlite3 "$XUI_DB" "SELECT port FROM inbounds WHERE enable=1 ORDER BY port;" 2>/dev/null | paste -sd, - || true)"
      [[ -z "$inbound_ports" ]] && inbound_ports="无"
      hwid_cnt="$(sqlite3 "$XUI_DB" "SELECT COUNT(*) FROM clients WHERE limit_hwid > 0;" 2>/dev/null || echo 0)"
      if [[ "$hwid_cnt" -gt 0 ]]; then
        db_info="x-ui.db (${db_size} · ${sql_st} · 入站:${in_cnt} · ${C_YELLOW}HWID拦截:${hwid_cnt}条${C_RESET})"
      else
        db_info="x-ui.db (${db_size} · ${sql_st} · 启用入站:${in_cnt} · HWID拦截:0)"
      fi
    else
      db_info="x-ui.db (${db_size} · ${C_YELLOW}缺sqlite3命令${C_RESET})"
    fi
  else
    command -v sqlite3 >/dev/null 2>&1 && db_info="${C_DIM}未生成x-ui.db (sqlite3已装)${C_RESET}" || db_info="${C_DIM}未安装 (缺sqlite3)${C_RESET}"
  fi

  web_info="$(detect_web_proxy_status)"

  if [[ "$IS_MACOS" -eq 1 ]]; then
    fw_info="$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -qi enabled && echo "${C_GREEN}macOS防火墙开${C_RESET}" || echo "${C_DIM}默认${C_RESET}")"
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    fw_info="${C_GREEN}UFW启用${C_RESET}"
  elif command -v firewall-cmd >/dev/null 2>&1 && svc_is_active firewalld; then
    fw_info="${C_GREEN}firewalld启用${C_RESET}"
  else
    fw_info="${C_DIM}未启用${C_RESET}"
  fi

  [[ -x "$ACME_BIN" ]] && acme_info="${C_GREEN}已安装${C_RESET}" || acme_info="${C_DIM}未安装${C_RESET}"

  if svc_is_active fail2ban; then
    f2b_info="${C_GREEN}运行中${C_RESET}"
  elif command -v fail2ban-client >/dev/null 2>&1; then
    f2b_info="${C_YELLOW}未运行${C_RESET}"
  else
    f2b_info="${C_DIM}未安装${C_RESET}"
  fi

  if svc_is_active docker || pgrep -x "dockerd" >/dev/null 2>&1 || pgrep -x "Docker" >/dev/null 2>&1; then
    docker_info="${C_GREEN}运行中${C_RESET}"
  elif command -v docker >/dev/null 2>&1; then
    docker_info="${C_YELLOW}未运行${C_RESET}"
  else
    docker_info="${C_DIM}未安装${C_RESET}"
  fi

  echo -e "${C_CYAN}================================================================${C_RESET}"
  echo -e "${C_BOLD}              3X-UI & VPS 综合运维工具箱 (独立版)${C_RESET}"
  echo -e "  ${C_DIM}制作人: etianwang  |  GitHub: https://github.com/etianwang${C_RESET}"
  echo -e "  ${C_DIM}项目仓: https://github.com/etianwang/3x-ui${C_RESET}"
  echo -e "${C_CYAN}================================================================${C_RESET}"
  echo -e " 系统信息 : ${os} (${kernel} · ${arch} · ${virt})"
  echo -e " 运行时长 : ${uptime_s}   系统时间: ${tz_now}"
  echo -e " 公网 IP  : ${C_BOLD}${pub_ip}${C_RESET}       BBR 加速: ${bbr_algo}"
  echo -e " 硬件资源 : ${cpu_cores} 核 (${load_avg})  内存: ${mem_info}  Swap: ${swap_info}  磁盘: ${disk_info}"
  echo -e " 3X-UI    : ${xui_state}   Xray核心: ${xray_state}   sing-box: ${singbox_state}   去广告: ${ad_state}"
  echo -e " 端口汇总 : 面板=${p_port:-未设}  订阅=${s_port:-未设}  启用入站=${inbound_ports}"
  echo -e " 证书状态 : ${cert_summary} ${C_DIM}(${cert_file:-无})${C_RESET}"
  echo -e " 数据库   : ${db_info}"
  echo -e " Web 反代 : ${web_info}   防火墙: ${fw_info}   acme.sh: ${acme_info}"
  echo -e " 安全/容器: Fail2Ban=${f2b_info}   Docker=${docker_info}"
  echo -e "${C_CYAN}----------------------------------------------------------------${C_RESET}"
}

# ------------------------- 1. 安装 3x-ui -------------------------
action_install_xui() {
  require_linux_vps || return 0
  echo ""
  echo "请选择安装方式："
  echo "  1) 仅安装 3X-UI 面板 (install.sh)"
  echo "  2) 执行全自动部署脚本 (auto-deploy.sh · 配置面板/多协议/分流/订阅)"
  echo "  0) 返回"
  read -rp "选择 [1/2/0]: " sub
  case "$sub" in
    1)
      ensure_pkgs curl socat sqlite3 cron tar gzip ca-certificates ss pgrep
      local tmp_inst="/tmp/xui-install.$$.sh" gh_mir=""
      if ! download_script_with_fallback "$tmp_inst" "$INSTALL_URL" "$UPSTREAM_INSTALL_URL"; then
        rm -f "$tmp_inst"
        err "所有安装源均拉取失败，请检查服务器外网连通性。"
        return 1
      fi
      gh_mir="$(pick_working_gh_mirror)"
      if [[ -n "$gh_mir" ]]; then
        warn "检测到直连 github.com 受限，已自动为临时安装脚本启用镜像加速: ${gh_mir}"
        inplace_sed "s|https://github.com/MHSanaei/3x-ui|${gh_mir}/https://github.com/MHSanaei/3x-ui|g; s|https://raw.githubusercontent.com/MHSanaei/3x-ui|${gh_mir}/https://raw.githubusercontent.com/MHSanaei/3x-ui|g" "$tmp_inst"
      fi
      bash "$tmp_inst"
      rm -f "$tmp_inst"
      echo ""
      info "安装流程结束，正在自动执行面板去广告（屏蔽登录页与页首顶部赞助商广告）..."
      patch_xui_ads_binary "auto" || warn "自动去广告未完成，稍后可在主菜单 [8 -> 6] 手动重试。"
      ;;
    2)
      ensure_pkgs curl socat sqlite3 jq openssl tar gzip ca-certificates ss pgrep
      local local_dir tmp_auto="/tmp/xui-auto-deploy.$$.sh"
      local_dir="$(cd "$(dirname "$0")" && pwd)"
      if [[ -f "${local_dir}/auto-deploy.sh" ]]; then
        info "检测到本地 ${local_dir}/auto-deploy.sh，直接运行..."
        bash "${local_dir}/auto-deploy.sh"
      elif download_script_with_fallback "$tmp_auto" "$AUTO_DEPLOY_URL"; then
        bash "$tmp_auto"
        rm -f "$tmp_auto"
      else
        rm -f "$tmp_auto"
        err "auto-deploy.sh 所有下载源均不可达。"
        return 1
      fi
      patch_xui_ads_binary "auto" >/dev/null 2>&1 || true
      ;;
    *) return 0 ;;
  esac
}

# ------------------------- 2. 重启 3x-ui 面板与服务 -------------------------
# 重启 3x-ui 面板及 Xray 核心并核验端口监听；若宿主机额外安装了 sing-box / nginx / caddy 可按需联查/重启
action_restart_xui() {
  require_linux_vps || return 0
  echo ""
  local has_sb=0
  if command -v sing-box >/dev/null 2>&1 || svc_exists sing-box; then
    has_sb=1
  fi

  echo "请选择要重启的服务："
  echo "  1) 重启 3X-UI 面板与 Xray 核心服务 [默认直接回车]"
  echo "  2) 仅使用官方 x-ui restart 命令重启并输出状态"
  if [[ "$has_sb" -eq 1 ]]; then
    echo "  3) 重启独立 sing-box 服务"
  fi
  echo "  4) 重启常见 Web 反代服务 (nginx / caddy)"
  echo "  0) 返回"
  read -rp "选择 [默认 1]: " sub
  sub="${sub:-1}"

  case "$sub" in
    1|2)
      [[ -x "$XUI_BIN" ]] || { err "未检测到已安装的 3X-UI"; return 1; }
      info "正在重启 3X-UI 面板与核心服务..."
      if [[ "$sub" == "2" ]] && command -v x-ui >/dev/null 2>&1; then
        x-ui restart || svc_restart x-ui
      else
        svc_restart x-ui
      fi
      sleep 2
      if svc_is_active x-ui; then
        info "✅ x-ui 面板服务运行中"
      else
        err "x-ui 启动失败，最近 20 行日志："
        svc_logs x-ui 20
        return 1
      fi
      if pgrep -f "xray-linux-|/usr/local/x-ui/bin/xray|bin/xray" >/dev/null 2>&1 || pgrep -x "xray" >/dev/null 2>&1; then
        info "✅ Xray 核心进程运行中"
      else
        warn "暂未检测到 Xray 进程（若刚启动且入站为空属正常；若有启用入站请查看日志）"
      fi
      if [[ -f "$XUI_DB" ]] && command -v sqlite3 >/dev/null 2>&1; then
        while IFS='|' read -r iid iport iproto iremark; do
          [[ -z "$iid" ]] && continue
          if is_port_busy "tcp" "$iport" || is_port_busy "udp" "$iport"; then
            info "  ✓ 入站 #${iid} [${iproto}] ${iremark:-无备注} (${iport}) 监听正常"
          else
            warn "  ✗ 入站 #${iid} [${iproto}] ${iremark:-无备注} (${iport}) 未检测到监听"
          fi
        done < <(list_enabled_inbounds)
      fi
      ;;
    3)
      if [[ "$has_sb" -eq 1 ]]; then
        svc_restart sing-box && sleep 1
        svc_is_active sing-box && info "✅ sing-box 服务重启成功并运行中" || { err "sing-box 启动失败，日志："; svc_logs sing-box 20; }
      fi
      ;;
    4)
      local svc restarted=0
      for svc in nginx caddy apache2 httpd; do
        if svc_exists "$svc" && (svc_is_enabled "$svc" || svc_is_active "$svc"); then
          svc_restart "$svc" && info "✅ ${svc} 重启完成" || err "${svc} 重启失败"
          restarted=1
        fi
      done
      [[ "$restarted" -eq 0 ]] && warn "未检测到已启用的 Nginx / Caddy / Apache 服务。"
      ;;
    *) return 0 ;;
  esac
}

# ------------------------- 3. 卸载 3x-ui -------------------------
action_uninstall_xui() {
  require_linux_vps || return 0
  echo ""
  if [[ ! -x "$XUI_BIN" && ! -f /etc/systemd/system/x-ui.service && ! -f /etc/init.d/x-ui ]]; then
    warn "当前系统未检测到已安装的 3X-UI。"
    return 0
  fi
  warn "即将停止并卸载 3X-UI 程序。"
  ask_yn "确认继续卸载 3X-UI 吗？" "N" || return 0

  svc_stop x-ui 2>/dev/null || true
  svc_disable x-ui 2>/dev/null || true
  rm -f /etc/systemd/system/x-ui.service /etc/init.d/x-ui /usr/local/bin/x-ui /usr/bin/x-ui
  rm -rf /usr/local/x-ui
  svc_daemon_reload
  info "3X-UI 服务与程序文件已移除。"

  if [[ -d /etc/x-ui ]] && ask_yn "是否同时删除面板数据库与配置目录 /etc/x-ui ？(选 N 可保留配置)" "N"; then
    rm -rf /etc/x-ui
    info "已删除 /etc/x-ui。"
  fi
  if [[ -d /root/cert ]] && ask_yn "是否同时清理 /root/cert 下的 SSL 证书？(选 N 保留证书)" "N"; then
    rm -rf /root/cert
    info "已删除 /root/cert。"
  fi
}

# ------------------------- 4. 查看默认 / 当前面板与节点信息 -------------------------
action_show_panel_info() {
  echo ""
  echo -e "${C_BOLD}--- [3X-UI 运行配置] ---${C_RESET}"
  if [[ -x "$XUI_BIN" ]]; then
    "$XUI_BIN" setting -show 2>/dev/null || true
  else
    warn "未安装 $XUI_BIN"
  fi

  if command -v sqlite3 >/dev/null 2>&1 && [[ -f "$XUI_DB" ]]; then
    echo ""
    echo -e "${C_BOLD}--- [面板与订阅证书/端口绑定] ---${C_RESET}"
    sqlite3 "$XUI_DB" "SELECT key || ' = ' || value FROM settings WHERE key IN ('webPort','webBasePath','webCertFile','webKeyFile','subEnable','subPort','subPath','subDomain','subCertFile','subKeyFile');" 2>/dev/null || true
  fi

  if [[ -f "$NODES_FILE" ]]; then
    echo ""
    echo -e "${C_BOLD}--- [节点与订阅汇总 ($NODES_FILE)] ---${C_RESET}"
    cat "$NODES_FILE"
  fi

  echo ""
  echo -e "${C_BOLD}--- [最近 20 行 x-ui 日志] ---${C_RESET}"
  svc_logs x-ui 20
}

# ------------------------- 5. 修复 / 申请受信任 SSL 证书 -------------------------
ensure_acme_installed() {
  local target_domain="${1:-}" acct_email=""
  if [[ -n "$target_domain" && "$target_domain" == *.* && ! "$target_domain" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    acct_email="admin@${target_domain}"
  fi
  ensure_pkgs curl socat openssl cron tar ca-certificates
  if [[ ! -x "$ACME_BIN" ]]; then
    info "正在安装 acme.sh ..."
    local install_ok=0
    if [[ -n "$acct_email" ]]; then
      curl -fsSL --max-time 20 https://get.acme.sh | sh -s email="$acct_email" >/dev/null 2>&1 && install_ok=1
    else
      curl -fsSL --max-time 20 https://get.acme.sh | sh >/dev/null 2>&1 && install_ok=1
    fi
    if [[ "$install_ok" -ne 1 ]]; then
      warn "get.acme.sh 拉取失败，尝试从 GitHub/加速镜像兜底安装 acme.sh ..."
      local tmp_acme="/tmp/acme-install.$$.sh"
      if download_script_with_fallback "$tmp_acme" "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"; then
        if [[ -n "$acct_email" ]]; then
          sh "$tmp_acme" --install-online -m "$acct_email" >/dev/null 2>&1 || true
        else
          sh "$tmp_acme" --install-online >/dev/null 2>&1 || true
        fi
        rm -f "$tmp_acme"
      fi
    fi
  fi
  [[ -x "$ACME_BIN" ]] || { err "acme.sh 安装失败，请检查网络"; return 1; }

  # 自动修复历史遗留的无效注册邮箱（.localdomain / localhost / example.com 会导致 Let's Encrypt 报 400 invalidContact）
  local acct_conf="/root/.acme.sh/account.conf"
  local ca_dir="/root/.acme.sh/ca/acme-v02.api.letsencrypt.org/directory"
  if [[ -f "$acct_conf" ]] && grep -qE "ACCOUNT_EMAIL=.*(localhost|localdomain|example\.com|\.invalid|@local)" "$acct_conf" 2>/dev/null; then
    warn "检测到 acme.sh 账户配置了无效联系邮箱（会被 Let's Encrypt 拒绝），正在自动清理修复..."
    inplace_sed '/^ACCOUNT_EMAIL=/d' "$acct_conf"
    [[ -n "$acct_email" ]] && echo "ACCOUNT_EMAIL='${acct_email}'" >> "$acct_conf"
    if [[ -f "${ca_dir}/ca.conf" ]] && ( ! grep -q "ACCOUNT_URL=" "${ca_dir}/ca.conf" 2>/dev/null || grep -qE "localhost|localdomain|example\.com" "${ca_dir}/ca.conf" 2>/dev/null ); then
      rm -f "${ca_dir}/ca.conf" "${ca_dir}/account.json" 2>/dev/null || true
    fi
  fi

  "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
  if [[ -n "$acct_email" && ! -f "${ca_dir}/ca.conf" ]]; then
    "$ACME_BIN" --register-account -m "$acct_email" --server letsencrypt >/dev/null 2>&1 || true
  fi
}

action_fix_domain_cert() {
  echo ""
  local default_domain="" pub_ip domain="" mode="" cf_token=""
  [[ -f "$STATE_FILE" ]] && default_domain="$(grep -E '^DOMAIN=' "$STATE_FILE" | cut -d= -f2 | tr -d "'" || true)"
  [[ -z "$default_domain" ]] && default_domain="$(read_xui_db_setting "subDomain" || true)"

  read -rp "请输入要修复/申请证书的域名 [默认 ${default_domain:-必填}]: " domain
  domain="${domain:-$default_domain}"
  if [[ -z "$domain" ]]; then
    err "域名不能为空。"
    return 1
  fi

  pub_ip="$(get_public_ip)"
  local dns_ip=""
  dns_ip="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}' || true)"
  echo "  本机公网 IPv4 : ${pub_ip}"
  echo "  域名当前解析   : ${dns_ip:-未解析}"
  if [[ -n "$dns_ip" && "$pub_ip" =~ ^[0-9.]+$ && "$dns_ip" != "$pub_ip" ]]; then
    warn "域名解析 (${dns_ip}) 与本机 IP (${pub_ip}) 不一致！"
    warn "如果开启了 Cloudflare 橙云代理，HTTP-80 验证一定会失败，请选 Cloudflare DNS-01 或先改回灰云。"
  fi

  echo ""
  echo "请选择证书验证方式："
  echo "  1) HTTP-80 端口验证 (要求 80 端口空闲且域名已灰云直接解析到本机)"
  echo "  2) Cloudflare DNS-01 API 验证 (推荐，支持 NAT 机 / 不占用 80 端口 / 无惧代理)"
  read -rp "选择 [1/2]: " mode

  ensure_acme_installed "$domain" || return 1

  local cert_dir="/root/cert/${domain}"
  local fullchain="${cert_dir}/fullchain.pem"
  local privkey="${cert_dir}/privkey.pem"
  mkdir -p "$cert_dir"

  local issued=0
  if [[ "$mode" == "2" ]]; then
    if [[ -f "$STATE_FILE" ]]; then
      cf_token="$(grep -E '^CF_TOKEN=' "$STATE_FILE" | cut -d= -f2 | tr -d "'" || true)"
    fi
    if [[ -n "$cf_token" ]]; then
      read -rp "检测到已有 CF API Token，直接回车复用或粘贴新的: " input_tok
      cf_token="${input_tok:-$cf_token}"
    else
      read -rp "请输入 Cloudflare API Token (明码显示，Zone DNS Edit 权限): " cf_token
    fi
    cf_token="$(echo "$cf_token" | tr -d ' \r\n')"
    if [[ -z "$cf_token" ]]; then
      err "Cloudflare Token 不能为空。"
      return 1
    fi
    export CF_Token="$cf_token"
    info "正在通过 Cloudflare DNS-01 申请 ${domain} 证书..."
    if "$ACME_BIN" --issue --dns dns_cf -d "$domain" --keylength ec-256 --force; then
      issued=1
    fi
  else
    # 检查 80 端口是否被占用，若为常见 Web 服务支持临时暂停并于签发后自动恢复
    local paused_web=""
    if is_port_busy "tcp" 80; then
      warn "检测到 80 端口已被占用："
      ss -tlnp 2>/dev/null | grep -E ':80\b' || true
      local wsvc
      for wsvc in nginx caddy apache2 httpd; do
        if svc_is_active "$wsvc"; then
          if ask_yn "检测到 ${wsvc} 占用了 80 端口，是否临时停止 ${wsvc} 并在签发完成后自动重启恢复？" "Y"; then
            svc_stop "$wsvc" && paused_web="$wsvc"
          fi
          break
        fi
      done
      if [[ -z "$paused_web" ]] && is_port_busy "tcp" 80; then
        ask_yn "80 端口仍被占用，standalone 验证可能失败，仍要强行尝试吗？" "N" || return 1
      fi
    fi
    info "正在通过 HTTP-80 验证申请 ${domain} 证书..."
    if "$ACME_BIN" --issue -d "$domain" --standalone --keylength ec-256 --force; then
      issued=1
    fi
    if [[ -n "$paused_web" ]]; then
      svc_start "$paused_web" >/dev/null 2>&1 || warn "自动拉起 ${paused_web} 失败，请手动检查"
      info "已恢复 ${paused_web} 服务运行。"
    fi
  fi

  if [[ "$issued" -ne 1 ]]; then
    err "证书签发失败！请检查上方 acme.sh 日志（常见原因：DNS 未生效 / 80 端口被安全组拦截 / CF Token 权限不足）。"
    return 1
  fi

  local reload_cmd="x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || rc-service x-ui restart >/dev/null 2>&1 || true"
  "$ACME_BIN" --install-cert -d "$domain" --ecc \
    --fullchain-file "$fullchain" \
    --key-file "$privkey" \
    --reloadcmd "$reload_cmd" || \
  "$ACME_BIN" --install-cert -d "$domain" \
    --fullchain-file "$fullchain" \
    --key-file "$privkey" \
    --reloadcmd "$reload_cmd"

  if [[ ! -s "$fullchain" || ! -s "$privkey" ]]; then
    err "安装证书文件失败：$fullchain"
    return 1
  fi

  info "证书链检查："
  openssl x509 -in "$fullchain" -noout -subject -issuer -dates
  local chain_count
  chain_count="$(grep -c "BEGIN CERTIFICATE" "$fullchain" 2>/dev/null || echo 0)"
  echo "  包含证书层级数量: ${chain_count} (包含完整中间链时通常 >= 2)"

  if [[ -x "$XUI_BIN" ]]; then
    if ask_yn "是否立即将此证书绑定到 3X-UI 面板与订阅服务并重启？" "Y"; then
      "$XUI_BIN" cert -webCert "$fullchain" -webCertKey "$privkey" >/dev/null 2>&1 || true
      if [[ -f "$XUI_DB" ]]; then
        upsert_xui_db_setting "webCertFile" "$fullchain" || true
        upsert_xui_db_setting "webKeyFile" "$privkey" || true
        upsert_xui_db_setting "subCertFile" "$fullchain" || true
        upsert_xui_db_setting "subKeyFile" "$privkey" || true
        upsert_xui_db_setting "subDomain" "$domain" || true
      fi
      if [[ -f "$STATE_FILE" ]] && grep -q '^CERT_TRUSTED=' "$STATE_FILE"; then
        inplace_sed "s/^CERT_TRUSTED=.*/CERT_TRUSTED='1'/" "$STATE_FILE" 2>/dev/null || true
      fi
      svc_restart x-ui
      info "✅ 已同步更新面板与订阅证书并重启 x-ui 服务！"
    fi
  fi
}

# ------------------------- 6. 检查并续签全部证书 -------------------------
action_renew_all_certs() {
  echo ""
  if [[ ! -x "$ACME_BIN" ]]; then
    warn "未检测到 acme.sh，请先通过第 5 项签发过至少一张域名证书。"
    return 0
  fi
  echo -e "${C_BOLD}--- [当前受管 acme.sh 证书列表] ---${C_RESET}"
  "$ACME_BIN" --list || true
  echo ""
  if ask_yn "是否执行到期检查并续签所有证书？" "Y"; then
    local force_flag=""
    ask_yn "是否强制立即重签 (--force)？(仅当证书损坏时选 y)" "N" && force_flag="--force"
    "$ACME_BIN" --cron --home /root/.acme.sh $force_flag || true
    if svc_is_active x-ui; then
      svc_restart x-ui
      info "已触发 x-ui 重启加载最新证书。"
    fi
  fi
}

# ------------------------- 7. 在线诊断域名/端口 TLS 证书链 -------------------------
action_diagnose_tls() {
  echo ""
  ensure_pkgs openssl || return 1
  local def_host="" def_port="2096" host port output
  def_host="$(read_xui_db_setting "subDomain" || true)"
  [[ -z "$def_host" && -f "$STATE_FILE" ]] && def_host="$(grep -E '^SHARE_HOST=' "$STATE_FILE" | cut -d= -f2 | tr -d "'" || true)"
  port="$(read_xui_db_setting "subPort" || true)"
  def_port="${port:-2096}"

  read -rp "请输入待诊断域名 [默认 ${def_host:-无}]: " host
  host="${host:-$def_host}"
  read -rp "请输入端口 [默认 ${def_port}]: " port
  port="${port:-$def_port}"
  [[ -z "$host" ]] && { err "域名不能为空"; return 1; }

  info "正在连接 ${host}:${port} 检查实际返回的 TLS 握手证书链..."
  output="$(openssl s_client -connect "${host}:${port}" -servername "${host}" -showcerts </dev/null 2>&1 || true)"
  if ! echo "$output" | grep -q "BEGIN CERTIFICATE"; then
    err "无法从 ${host}:${port} 拿到 TLS 证书，请检查端口是否开放或是否为非 HTTPS 端口。"
    echo "$output" | tail -n 10
    return 1
  fi

  local depth verify_rc
  depth="$(echo "$output" | grep -c "BEGIN CERTIFICATE" || echo 0)"
  verify_rc="$(echo "$output" | awk -F': ' '/Verify return code:/{print $2; exit}')"
  echo "  证书链返回层级数: ${depth}"
  echo "  系统验证结果    : ${verify_rc:-未知}"
  echo "$output" | openssl x509 -noout -subject -issuer -dates -ext subjectAltName 2>/dev/null || true

  echo ""
  if echo "$verify_rc" | grep -q "self-signed\|self signed"; then
    err "诊断结论：当前是自签名证书！客户端会报错拒绝信任。请运行菜单第 5 项签发正规 CA 证书。"
  elif [[ "$depth" -lt 2 ]]; then
    warn "诊断结论：证书链仅含 1 张证书（缺少中间证书）。请确保服务配置使用 fullchain.pem 而不是 cert.pem！"
  elif echo "$verify_rc" | grep -q "^0 "; then
    info "✅ 诊断结论：证书链完整且受系统根证书信任。"
  else
    warn "诊断结论：校验未完全通过 (${verify_rc})，请核对上方 Subject/SAN 域名和到期时间。"
  fi
}

# ------------------------- 8. 3X-UI 常见问题一键诊断与修复 -------------------------
# 对接真实的 sqlite 数据库、证书与监听端口，集中处理订阅 404 (HWID)、自签证书、
# 订阅格式自动切换冲突、入站端口未监听及防火墙放行等高频故障。
helper_backup_xui_db() {
  [[ -f "$XUI_DB" ]] || { err "未找到数据库文件: ${XUI_DB}"; return 1; }
  local bk="/root/xui-db-auto-$(date +%Y%m%d-%H%M%S).db"
  cp -f "$XUI_DB" "$bk"
  chmod 600 "$bk"
  info "已自动备份数据库至: ${bk}"
}

# 解析 inbounds 表的启用端口与协议，返回 "id|port|protocol|remark" 列表
list_enabled_inbounds() {
  [[ -f "$XUI_DB" ]] || return 1
  sqlite3 -separator '|' "$XUI_DB" \
    "SELECT id, port, protocol, COALESCE(remark, '') FROM inbounds WHERE enable=1 ORDER BY id;" 2>/dev/null || true
}

# 本地回环实测指定 subId 订阅接口（按客户端 UA 请求，检查状态码与 X-Hwid-* 响应头）
probe_local_subscription() {
  local sub_id="${1:-}"
  [[ -n "$sub_id" ]] || return 0
  local sub_en sub_port sub_path sub_domain target_host headers status_line hwid_hdrs
  sub_en="$(read_xui_db_setting "subEnable" || true)"
  sub_port="$(read_xui_db_setting "subPort" || true)"
  sub_path="$(read_xui_db_setting "subPath" || true)"
  sub_domain="$(read_xui_db_setting "subDomain" || true)"
  [[ "$sub_en" == "true" ]] || { warn "  面板订阅服务未开启 (subEnable=${sub_en:-空})"; return 0; }
  sub_port="${sub_port:-2096}"
  sub_path="${sub_path:-/sub/}"
  [[ "$sub_path" == /* ]] || sub_path="/${sub_path}"
  [[ "$sub_path" == */ ]] || sub_path="${sub_path}/"
  target_host="${sub_domain:-127.0.0.1}"

  headers="$(curl -k -sS -I --max-time 5 -A "v2rayNG/1.9.0" \
    --resolve "${target_host}:${sub_port}:127.0.0.1" \
    "https://${target_host}:${sub_port}${sub_path}${sub_id}" 2>&1 || true)"
  status_line="$(echo "$headers" | head -n 1 | tr -d '\r')"
  echo "  本机回环订阅探针 (UA=v2rayNG/1.9.0): ${status_line:-无响应}"
  hwid_hdrs="$(echo "$headers" | grep -i "^x-hwid" | tr -d '\r' || true)"
  [[ -n "$hwid_hdrs" ]] && echo "$hwid_hdrs" | sed 's/^/    /'
}

# 全面只读体检：排查服务进程、证书文件与信任链、监听端口、HWID 限制与订阅设置
fix_sub_diagnostics() {
  [[ -f "$XUI_DB" ]] || { err "未找到数据库 ${XUI_DB}，请先安装 3x-ui"; return 1; }
  ensure_pkgs sqlite3 jq || return 1

  echo ""
  echo -e "${C_BOLD}=== 1) 服务与 Xray 内核状态 ===${C_RESET}"
  if svc_is_active x-ui; then
    info "x-ui 服务运行中"
  else
    err "x-ui 服务未运行！"
  fi
  if pgrep -f "xray-linux-|/usr/local/x-ui/bin/xray|bin/xray" >/dev/null 2>&1 || pgrep -x "xray" >/dev/null 2>&1; then
    info "xray 核心进程存活"
  else
    err "未检测到 xray 核心进程！所有代理节点将出现 actively refused（连接被拒）。"
  fi

  echo ""
  echo -e "${C_BOLD}=== 2) 证书文件与自签检查 ===${C_RESET}"
  local k f
  for k in webCertFile webKeyFile subCertFile subKeyFile; do
    f="$(read_xui_db_setting "$k" || true)"
    if [[ -z "$f" ]]; then
      warn "  ${k}: 未配置"
    elif [[ ! -s "$f" ]]; then
      err "  ${k}: 指向文件不存在或为空 -> ${f} (会导致服务启动失败！)"
    elif [[ "$k" == *CertFile ]]; then
      echo -e "  ${k}: ${f}  ->  $(inspect_cert_file "$f")"
    else
      info "  ${k}: ${f} (文件存在)"
    fi
  done

  echo ""
  echo -e "${C_BOLD}=== 3) 入站端口实际监听检查 ===${C_RESET}"
  local p_port s_port
  p_port="$(read_xui_setting "port" || true)"
  s_port="$(read_xui_db_setting "subPort" || true)"
  for p in "${p_port:-}" "${s_port:-}"; do
    [[ -z "$p" ]] && continue
    if is_port_busy "tcp" "$p"; then
      info "  TCP ${p} (面板/订阅) 监听正常"
    else
      err "  TCP ${p} 未监听！"
    fi
  done
  while IFS='|' read -r iid iport iproto iremark; do
    [[ -z "$iid" ]] && continue
    if is_port_busy "tcp" "$iport" || is_port_busy "udp" "$iport"; then
      info "  入站 #${iid} [${iproto}] ${iremark:-无备注} 端口 ${iport} 监听正常"
    else
      err "  入站 #${iid} [${iproto}] ${iremark:-无备注} 端口 ${iport} 未监听！(客户端将报 connection refused)"
    fi
  done < <(list_enabled_inbounds)

  echo ""
  echo -e "${C_BOLD}=== 4) 订阅异常原因检查 (HWID 限制 / 自动格式识别) ===${C_RESET}"
  local has_clients_tbl hwid_cnt=0 banned_cnt=0 sample_sub=""
  has_clients_tbl="$(sqlite3 "$XUI_DB" "SELECT name FROM sqlite_master WHERE type='table' AND name='clients';" 2>/dev/null || true)"
  if [[ -n "$has_clients_tbl" ]]; then
    hwid_cnt="$(sqlite3 "$XUI_DB" "SELECT COUNT(*) FROM clients WHERE limit_hwid > 0;" 2>/dev/null || echo 0)"
    if [[ "$hwid_cnt" -gt 0 ]]; then
      err "  发现 ${hwid_cnt} 条客户端记录开启了 HWID 限制 (limit_hwid > 0)！"
      warn "  原因说明：v2rayN / v2rayNG 不发 X-HWID 请求头，服务端会直接返回 404 (X-Hwid-Not-Supported) 导致不认订阅！"
      sqlite3 -separator ' | ' "$XUI_DB" "SELECT email, sub_id, limit_hwid FROM clients WHERE limit_hwid > 0 LIMIT 10;" 2>/dev/null | sed 's/^/    /'
    else
      info "  HWID 限制检查：全部客户端 limit_hwid=0，无拦截"
    fi
    sample_sub="$(sqlite3 "$XUI_DB" "SELECT sub_id FROM clients WHERE enable=1 AND sub_id!='' LIMIT 1;" 2>/dev/null || true)"
  fi

  local has_hwids_tbl
  has_hwids_tbl="$(sqlite3 "$XUI_DB" "SELECT name FROM sqlite_master WHERE type='table' AND name='client_hwids';" 2>/dev/null || true)"
  if [[ -n "$has_hwids_tbl" ]]; then
    banned_cnt="$(sqlite3 "$XUI_DB" "SELECT COUNT(*) FROM client_hwids WHERE blocked=1;" 2>/dev/null || echo 0)"
    [[ "$banned_cnt" -gt 0 ]] && warn "  发现 ${banned_cnt} 条被封禁设备记录 (client_hwids.blocked=1)"
  fi

  local sub_enc json_auto clash_auto
  sub_enc="$(read_xui_db_setting "subEncrypt" || true)"
  json_auto="$(read_xui_db_setting "subJsonAutoDetect" || true)"
  clash_auto="$(read_xui_db_setting "subClashAutoDetect" || true)"
  echo "  subEncrypt=${sub_enc:-默认(true)}  subJsonAutoDetect=${json_auto:-false}  subClashAutoDetect=${clash_auto:-false}"
  [[ "$json_auto" == "true" ]] && warn "  提示：subJsonAutoDetect=true 若配置了 UA 正则，可能使部分客户端收到 JSON 而非 Base64。"
  [[ -n "$sample_sub" ]] && probe_local_subscription "$sample_sub"

  echo ""
  echo -e "${C_BOLD}=== 5) 面板广告状态检查 ===${C_RESET}"
  if [[ -x "$XUI_BIN" ]] && grep -qaE "MHSanaei/sponsors|sponsors\.sanaei\.dev" "$XUI_BIN" 2>/dev/null; then
    warn "  检测到面板二进制中仍包含官方赞助商推广源（登录页及页首顶部将展示广告）。"
    warn "  可执行本菜单第 6 项一键去除。"
  else
    info "  面板二进制已去除赞助商广告源。"
  fi
}

# 安全等长替换二进制中的官方赞助商拉取 URL，屏蔽登录页与页首顶部广告（不影响 raw.githubusercontent.com）
patch_xui_ads_binary() {
  local mode="${1:-manual}"
  [[ -x "$XUI_BIN" ]] || { [[ "$mode" == "auto" ]] || err "未找到 ${XUI_BIN}"; return 1; }

  if ! grep -qaE "MHSanaei/sponsors|sponsors\.sanaei\.dev" "$XUI_BIN" 2>/dev/null; then
    if grep -qa "http://127.0.0.1:9/noads-" "$XUI_BIN" 2>/dev/null; then
      info "✅ 面板去广告已处于生效状态，无需重复处理。"
    else
      warn "未在 ${XUI_BIN} 中匹配到已知赞助商 URL（当前版本可能已无广告或使用了全新地址）。"
    fi
    return 0
  fi

  local orig_bak="${XUI_BIN}.orig.bak"
  local tmp_bin="${XUI_BIN}.patched.$$"
  if [[ ! -f "$orig_bak" ]]; then
    cp -f "$XUI_BIN" "$orig_bak"
    chmod 755 "$orig_bak"
  fi

  local patched_cnt=0
  if ! command -v python3 >/dev/null 2>&1 && ! command -v perl >/dev/null 2>&1; then
    ensure_pkgs python3 || { rm -f "$tmp_bin"; return 1; }
  fi

  if command -v python3 >/dev/null 2>&1; then
    patched_cnt="$(python3 - "$XUI_BIN" "$tmp_bin" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as f:
    data = f.read()

urls = [
    b"https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/sponsors.json",
    b"https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/logos/",
    b"https://sponsors.sanaei.dev/3X/sponsors.json",
    b"https://sponsors.sanaei.dev/3X/logos/",
]
count = 0
for old in urls:
    rep = (b"http://127.0.0.1:9/noads-" + b"0" * len(old))[:len(old)]
    assert len(old) == len(rep)
    n = data.count(old)
    if n:
        count += n
        data = data.replace(old, rep)

with open(dst, "wb") as f:
    f.write(data)
print(count)
PY
)"
  else
    patched_cnt="$(perl -e '
      use strict; use warnings;
      my ($src, $dst) = @ARGV;
      open my $in, "<:raw", $src or die $!;
      local $/; my $data = <$in>;
      close $in;
      my @urls = (
        "https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/sponsors.json",
        "https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/logos/",
        "https://sponsors.sanaei.dev/3X/sponsors.json",
        "https://sponsors.sanaei.dev/3X/logos/",
      );
      my $count = 0;
      for my $old (@urls) {
        my $len = length($old);
        my $rep = substr("http://127.0.0.1:9/noads-" . ("0" x $len), 0, $len);
        die "length mismatch" if length($rep) != $len;
        my $n = ($data =~ s/\Q$old\E/$rep/g);
        $count += $n if $n;
      }
      open my $out, ">:raw", $dst or die $!;
      print {$out} $data;
      close $out;
      print $count;
    ' "$XUI_BIN" "$tmp_bin")"
  fi

  chmod 755 "$tmp_bin"
  if [[ -z "$patched_cnt" || "$patched_cnt" -eq 0 ]]; then
    rm -f "$tmp_bin"
    warn "未替换任何广告地址。"
    return 0
  fi

  # 原子替换前试运行版本查询，确保等长修补未破坏可执行文件结构
  if ! "$tmp_bin" -v >/dev/null 2>&1; then
    rm -f "$tmp_bin"
    err "修补后二进制校验失败，已自动放弃修改并保持原文件不变！"
    return 1
  fi

  mv -f "$tmp_bin" "$XUI_BIN"
  if svc_is_active x-ui; then
    svc_restart x-ui
    sleep 2
  fi

  info "✅ 已屏蔽 ${patched_cnt} 处赞助商广告源并重启面板（原版备份: ${orig_bak}）。"
  # 本地回环验证 /sponsors 返回（失败或空列表即代表登录页与首页顶部广告不再显示）
  local p_port p_base p_scheme cert_f key_f sp_res
  p_port="$(read_xui_setting "port" || true)"
  p_base="$(read_xui_setting "webBasePath" || true)"
  [[ -z "$p_base" ]] && p_base="/"
  [[ "$p_base" == /* ]] || p_base="/${p_base}"
  [[ "$p_base" == */ ]] || p_base="${p_base}/"
  cert_f="$(read_xui_db_setting "webCertFile" || true)"
  key_f="$(read_xui_db_setting "webKeyFile" || true)"
  p_scheme="http"
  [[ -s "$cert_f" && -s "$key_f" ]] && p_scheme="https"
  if [[ -n "$p_port" ]]; then
    sp_res="$(curl -k -sS --max-time 4 "${p_scheme}://127.0.0.1:${p_port}${p_base}sponsors" 2>/dev/null || true)"
    if echo "$sp_res" | grep -q '"success":false'; then
      info "✅ 面板 /sponsors 接口实测已清空（登录页及页首顶部广告已隐藏，请 Ctrl+F5 强刷浏览器）。"
    fi
  fi
}

restore_xui_ads_binary() {
  local orig_bak="${XUI_BIN}.orig.bak"
  [[ -x "$orig_bak" ]] || { warn "未找到原版备份文件: ${orig_bak}"; return 1; }
  ask_yn "确认恢复原版 ${XUI_BIN}（将重新显示赞助商广告）？" "N" || return 0
  cp -f "$orig_bak" "${XUI_BIN}.restore.$$"
  chmod 755 "${XUI_BIN}.restore.$$"
  mv -f "${XUI_BIN}.restore.$$" "$XUI_BIN"
  svc_restart x-ui 2>/dev/null || true
  info "✅ 已恢复原版二进制文件。"
}

fix_panel_ads_menu() {
  echo ""
  echo "  1) 一键去除面板登录页与页首顶部广告（安全等长替换 + 保留原版备份）"
  echo "  2) 还原原版程序（从 /usr/local/x-ui/x-ui.orig.bak 恢复）"
  echo "  0) 返回"
  read -rp "选择 [0-2]: " ac
  case "$ac" in
    1) patch_xui_ads_binary "manual" ;;
    2) restore_xui_ads_binary ;;
    *) return 0 ;;
  esac
}

# 一键解除 HWID 限制（同步清理 clients 表与 inbounds.settings JSON）
fix_hwid_limit_zero() {
  [[ -f "$XUI_DB" ]] || { err "未找到数据库 ${XUI_DB}"; return 1; }
  ensure_pkgs sqlite3 jq || return 1

  local has_clients_tbl
  has_clients_tbl="$(sqlite3 "$XUI_DB" "SELECT name FROM sqlite_master WHERE type='table' AND name='clients';" 2>/dev/null || true)"
  [[ -n "$has_clients_tbl" ]] || { warn "当前数据库不含 clients 表，可能为旧版 3x-ui，无需清理 HWID。"; return 0; }

  echo ""
  echo "当前开启了 HWID 限制 (limit_hwid > 0) 的客户端："
  local list_out
  list_out="$(sqlite3 -separator ' | ' "$XUI_DB" "SELECT email, sub_id, limit_hwid FROM clients WHERE limit_hwid > 0;" 2>/dev/null || true)"
  if [[ -z "$list_out" ]]; then
    info "没有发现 limit_hwid > 0 的记录。"
  else
    echo "$list_out" | sed 's/^/  /'
  fi

  echo ""
  echo "  1) 一键将全部客户端的 HWID 限制归零 (推荐，兼容 v2rayN / v2rayNG)"
  echo "  2) 仅将指定 subId (订阅后缀) 的 HWID 限制归零"
  echo "  0) 返回"
  read -rp "选择: " hchoice
  local target_sub=""
  case "$hchoice" in
    1) ;;
    2)
      read -rp "请输入要解除限制的 subId (例如 fs4kdmmvu972hocu): " target_sub
      target_sub="$(echo "$target_sub" | tr -d ' \r\n')"
      [[ -n "$target_sub" ]] || { err "subId 不能为空"; return 1; }
      ;;
    *) return 0 ;;
  esac

  helper_backup_xui_db || return 1
  svc_stop x-ui 2>/dev/null || true

  if [[ -n "$target_sub" ]]; then
    local esc_sub="${target_sub//\'/\'\'}"
    sqlite3 "$XUI_DB" "UPDATE clients SET limit_hwid = 0 WHERE sub_id = '${esc_sub}';"
  else
    sqlite3 "$XUI_DB" "UPDATE clients SET limit_hwid = 0 WHERE limit_hwid != 0;"
  fi

  # 同步清理 inbounds.settings JSON 中冗余的 limitHwid 字段，防止 SyncInbound 时覆写回库
  local row_id row_settings new_settings esc_json
  while IFS='|' read -r row_id row_settings; do
    [[ -z "$row_id" || -z "$row_settings" ]] && continue
    echo "$row_settings" | jq -e '.clients' >/dev/null 2>&1 || continue
    if [[ -n "$target_sub" ]]; then
      new_settings="$(echo "$row_settings" | jq -c --arg sid "$target_sub" '
        .clients |= map(if (.subId // "") == $sid then (if has("limitHwid") then .limitHwid = 0 else . end) else . end)
      ' 2>/dev/null || true)"
    else
      new_settings="$(echo "$row_settings" | jq -c '
        .clients |= map(if has("limitHwid") then .limitHwid = 0 else . end)
      ' 2>/dev/null || true)"
    fi
    if [[ -n "$new_settings" && "$new_settings" != "$row_settings" ]]; then
      esc_json="${new_settings//\'/\'\'}"
      sqlite3 "$XUI_DB" "UPDATE inbounds SET settings='${esc_json}' WHERE id=${row_id};"
    fi
  done < <(sqlite3 -separator '|' "$XUI_DB" "SELECT id, settings FROM inbounds WHERE settings LIKE '%limitHwid%';" 2>/dev/null || true)

  local has_hwids_tbl banned_cnt=0
  has_hwids_tbl="$(sqlite3 "$XUI_DB" "SELECT name FROM sqlite_master WHERE type='table' AND name='client_hwids';" 2>/dev/null || true)"
  if [[ -n "$has_hwids_tbl" ]]; then
    banned_cnt="$(sqlite3 "$XUI_DB" "SELECT COUNT(*) FROM client_hwids;" 2>/dev/null || echo 0)"
    if [[ "$banned_cnt" -gt 0 ]] && ask_yn "检测到 ${banned_cnt} 条已登记/封禁的 HWID 设备记录，是否一并清空？" "Y"; then
      if [[ -n "$target_sub" ]]; then
        local esc_sub2="${target_sub//\'/\'\'}"
        sqlite3 "$XUI_DB" "DELETE FROM client_hwids WHERE sub_id = '${esc_sub2}';"
      else
        sqlite3 "$XUI_DB" "DELETE FROM client_hwids;"
      fi
    fi
  fi

  svc_start x-ui
  sleep 2
  info "✅ HWID 限制已归零并重启 x-ui！"
  local probe_id="${target_sub}"
  [[ -z "$probe_id" ]] && probe_id="$(sqlite3 "$XUI_DB" "SELECT sub_id FROM clients WHERE enable=1 AND sub_id!='' LIMIT 1;" 2>/dev/null || true)"
  [[ -n "$probe_id" ]] && probe_local_subscription "$probe_id"
}

# 恢复标准 Base64 订阅返回（防止误开 UA 自动识别导致 v2rayN/v2rayNG 不认）
fix_sub_standard_format() {
  [[ -f "$XUI_DB" ]] || { err "未找到数据库 ${XUI_DB}"; return 1; }
  ensure_pkgs sqlite3 || return 1
  helper_backup_xui_db || return 1
  upsert_xui_db_setting "subEnable" "true"
  upsert_xui_db_setting "subEncrypt" "true"
  upsert_xui_db_setting "subJsonAutoDetect" "false"
  upsert_xui_db_setting "subClashAutoDetect" "false"
  svc_restart x-ui
  sleep 2
  info "✅ 已启用标准订阅 (subEnable=true, subEncrypt=true) 并关闭 UA 自动劫持，已重启 x-ui。"
}

# 一键放行所有已启用入站端口 + 面板/订阅端口，并重启 x-ui 检查监听
fix_ports_and_restart() {
  [[ -f "$XUI_DB" ]] || { err "未找到数据库 ${XUI_DB}"; return 1; }
  ensure_pkgs sqlite3 || return 1

  local ports=() p_port s_port
  p_port="$(read_xui_setting "port" || true)"
  s_port="$(read_xui_db_setting "subPort" || true)"
  [[ -n "$p_port" ]] && ports+=("${p_port}/tcp")
  [[ -n "$s_port" ]] && ports+=("${s_port}/tcp")

  while IFS='|' read -r iid iport iproto _; do
    [[ -z "$iid" || -z "$iport" ]] && continue
    if [[ "$iproto" == "hysteria2" || "$iproto" == "tuic" || "$iproto" == "wireguard" ]]; then
      ports+=("${iport}/udp")
    else
      ports+=("${iport}/tcp")
      ports+=("${iport}/udp")
    fi
  done < <(list_enabled_inbounds)

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    for spec in "${ports[@]}"; do
      ufw allow "$spec" >/dev/null 2>&1 || true
    done
    info "UFW 已放行端口: ${ports[*]}"
  elif command -v firewall-cmd >/dev/null 2>&1 && svc_is_active firewalld; then
    for spec in "${ports[@]}"; do
      firewall-cmd --permanent --add-port="$spec" >/dev/null 2>&1 || true
    done
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "firewalld 已放行端口: ${ports[*]}"
  else
    warn "未启用 UFW / firewalld（如果节点仍拒连，请检查云厂商网页控制台安全组是否放行上述端口）"
  fi

  info "正在重启 x-ui 服务并核对端口监听..."
  svc_restart x-ui
  sleep 3
  if ! svc_is_active x-ui; then
    err "x-ui 启动失败！以下为最近 25 行错误日志："
    svc_logs x-ui 25
    return 1
  fi

  while IFS='|' read -r iid iport iproto iremark; do
    [[ -z "$iid" ]] && continue
    if is_port_busy "tcp" "$iport" || is_port_busy "udp" "$iport"; then
      info "  ✓ 入站 #${iid} [${iproto}] ${iremark:-无备注} (${iport}) 监听正常"
    else
      err "  ✗ 入站 #${iid} [${iproto}] ${iremark:-无备注} (${iport}) 仍未监听！请查看 x-ui 日志排查配置冲突"
    fi
  done < <(list_enabled_inbounds)
}

action_common_fixes() {
  echo ""
  echo -e "${C_BOLD}3X-UI 常见问题一键诊断与修复：${C_RESET}"
  echo "  1) 一键全面体检 (服务/Xray/证书/端口监听/HWID 拦截/本机订阅实测)"
  echo "  2) 修复 v2rayN / v2rayNG 不认订阅 & 404 (清空 HWID 设备限制归零)"
  echo "  3) 修复 2096 订阅页与面板自签证书无效 (签发正规 CA 证书)"
  echo "  4) 恢复标准 Base64 订阅返回 (关闭 UA 自动识别 JSON/Clash 冲突)"
  echo "  5) 修复节点端口拒连 / 未监听 (放行所有入站端口并重启 x-ui 核验)"
  echo "  6) 去除面板登录页与页首顶部广告 (屏蔽赞助商推广 / 支持还原)"
  echo "  0) 返回"
  read -rp "选择 [0-6]: " sub
  case "$sub" in
    1) fix_sub_diagnostics ;;
    2) fix_hwid_limit_zero ;;
    3) action_fix_domain_cert ;;
    4) fix_sub_standard_format ;;
    5) fix_ports_and_restart ;;
    6) fix_panel_ads_menu ;;
    *) return 0 ;;
  esac
}

# ------------------------- 9. 开放 API 接入总面板 (输出地址与 API 密钥) -------------------------
# 汇总当前面板连接参数（Scheme/Address/Port/BasePath），通过 x-ui 原生 CLI 签发或轮换
# 带独立名称和最小权限的 API Token，并支持本机回环鉴权验证与端口放行。
detect_panel_endpoint_info() {
  PANEL_PORT_VAL="$(read_xui_setting "port" || true)"
  PANEL_PORT_VAL="${PANEL_PORT_VAL:-2053}"

  PANEL_BASE_VAL="$(read_xui_setting "webBasePath" || true)"
  [[ -z "$PANEL_BASE_VAL" ]] && PANEL_BASE_VAL="/"
  [[ "$PANEL_BASE_VAL" == /* ]] || PANEL_BASE_VAL="/${PANEL_BASE_VAL}"
  [[ "$PANEL_BASE_VAL" == */ ]] || PANEL_BASE_VAL="${PANEL_BASE_VAL}/"

  local cert_f key_f listen_raw
  cert_f="$(read_xui_db_setting "webCertFile" || true)"
  key_f="$(read_xui_db_setting "webKeyFile" || true)"
  if [[ -s "$cert_f" && -s "$key_f" ]]; then
    PANEL_SCHEME_VAL="https"
  else
    PANEL_SCHEME_VAL="http"
  fi

  listen_raw="$("$XUI_BIN" setting -getListen 2>/dev/null || true)"
  PANEL_LISTEN_VAL="$(echo "$listen_raw" | awk -F'listenIP:' '{print $2}' | tr -d ' \r\n')"

  local pub_ip cert_cn sub_domain state_host
  pub_ip="$(get_public_ip)"
  sub_domain="$(read_xui_db_setting "subDomain" || true)"
  state_host=""
  [[ -f "$STATE_FILE" ]] && state_host="$(grep -E '^SHARE_HOST=' "$STATE_FILE" | cut -d= -f2 | tr -d "'" || true)"
  cert_cn=""
  if [[ -s "$cert_f" ]]; then
    cert_cn="$(openssl x509 -in "$cert_f" -noout -subject 2>/dev/null | sed -n 's/.*CN[ ]*=[ ]*\([^,/]*\).*/\1/p' | tr -d ' \r\n' || true)"
  fi

  PANEL_PUB_IP="$pub_ip"
  PANEL_CERT_FILE="$cert_f"
  if [[ -n "$cert_cn" && "$cert_cn" != "localhost" && ! "$cert_cn" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    PANEL_ADDR_VAL="$cert_cn"
  elif [[ -n "$sub_domain" ]]; then
    PANEL_ADDR_VAL="$sub_domain"
  elif [[ -n "$state_host" ]]; then
    PANEL_ADDR_VAL="$state_host"
  else
    PANEL_ADDR_VAL="$pub_ip"
  fi

  PANEL_FULL_URL="${PANEL_SCHEME_VAL}://${PANEL_ADDR_VAL}:${PANEL_PORT_VAL}${PANEL_BASE_VAL}"
}

print_central_panel_card() {
  local token_str="${1:-}" scope_str="${2:-}" name_str="${3:-}"
  echo ""
  echo -e "${C_CYAN}================ 总面板「添加远程节点」可直接复制 ================${C_RESET}"
  echo -e " 协议 (Scheme)   : ${C_BOLD}${PANEL_SCHEME_VAL}${C_RESET}"
  echo -e " 地址 (Address)  : ${C_BOLD}${PANEL_ADDR_VAL}${C_RESET}"
  [[ "$PANEL_ADDR_VAL" != "$PANEL_PUB_IP" && "$PANEL_PUB_IP" != "获取失败" ]] && \
  echo -e " 备选 IP 地址    : ${C_DIM}${PANEL_PUB_IP}${C_RESET}"
  echo -e " 端口 (Port)     : ${C_BOLD}${PANEL_PORT_VAL}${C_RESET}"
  echo -e " 基础路径 (Base) : ${C_BOLD}${PANEL_BASE_VAL}${C_RESET}"
  if [[ -n "$token_str" ]]; then
    echo -e " API 令牌(Token) : ${C_GREEN}${token_str}${C_RESET}"
    echo -e " 令牌名称 / 权限 : ${name_str} (${scope_str})"
  else
    echo -e " API 令牌(Token) : ${C_DIM}(未在此生成新明文，需选择 1 签发或轮换)${C_RESET}"
  fi
  echo -e " 完整面板地址    : ${C_BOLD}${PANEL_FULL_URL}${C_RESET}"
  echo -e "${C_CYAN}================================================================${C_RESET}"

  if [[ "$PANEL_SCHEME_VAL" == "http" ]]; then
    warn "当前面板未开启 HTTPS（总面板走公网直连建议先执行菜单第 5 项签发 SSL 证书）。"
  else
    local cert_status
    cert_status="$(inspect_cert_file "$PANEL_CERT_FILE")"
    echo -e " 面板证书状态    : ${cert_status}"
    if echo "$cert_status" | grep -q "自签"; then
      warn "面板当前是自签证书！若总面板校验 TLS 报错，建议执行菜单第 5 项签发正规证书。"
    fi
  fi
}

list_existing_api_tokens() {
  [[ -f "$XUI_DB" ]] || return 1
  ensure_pkgs sqlite3 || return 1
  local has_tbl
  has_tbl="$(sqlite3 "$XUI_DB" "SELECT name FROM sqlite_master WHERE type='table' AND name='api_tokens';" 2>/dev/null || true)"
  [[ -n "$has_tbl" ]] || { warn "当前版本数据库尚未包含 api_tokens 表，请先升级至新版 3x-ui。"; return 1; }

  local rows
  rows="$(sqlite3 -separator ' | ' "$XUI_DB" \
    "SELECT id, name, scope, CASE WHEN enabled=1 THEN '启用' ELSE '禁用' END FROM api_tokens ORDER BY id;" 2>/dev/null || true)"
  if [[ -z "$rows" ]]; then
    echo "  (暂无已保存的 API 令牌)"
  else
    echo "  ID | 名称 | 权限范围 | 状态"
    echo "$rows" | sed 's/^/  /'
  fi
}

issue_central_panel_token() {
  [[ -x "$XUI_BIN" ]] || { err "未找到 ${XUI_BIN}，请先安装 3x-ui"; return 1; }
  [[ -f "$XUI_DB" ]] || { err "未找到数据库 ${XUI_DB}"; return 1; }
  ensure_pkgs sqlite3 || return 1

  detect_panel_endpoint_info

  if [[ "$PANEL_LISTEN_VAL" == "127.0.0.1" || "$PANEL_LISTEN_VAL" == "::1" ]]; then
    warn "检测到面板当前仅监听本机地址 (${PANEL_LISTEN_VAL})，远程总面板将无法连接！"
    if ask_yn "是否改为监听全部网卡 (0.0.0.0) 并重启面板？" "Y"; then
      "$XUI_BIN" setting -listenIP "0.0.0.0"
      svc_restart x-ui
      sleep 2
      PANEL_LISTEN_VAL="0.0.0.0"
      info "已修改 listenIP 为 0.0.0.0。"
    fi
  fi

  local tname="" scope_choice="" tscope="node-sync"
  read -rp "请输入 API 令牌名称 [默认 central-panel]: " tname
  tname="${tname:-central-panel}"
  tname="$(echo "$tname" | tr -d '\r\n' | sed 's/^ *//;s/ *$//')"
  [[ -n "$tname" ]] || { err "令牌名称不能为空"; return 1; }

  echo ""
  echo "请选择 API 权限范围："
  echo "  1) node-sync  - 节点同步（推荐：接入总面板同步入站/客户/流量与 Xray 状态）"
  echo "  2) node-admin - 节点管理员（含节点同步 + 允许总面板远程升级本节点）"
  echo "  3) admin      - 完全管理员（开放面板全部 API 接口）"
  echo "  4) monitor    - 只读监控（仅查看状态与指标）"
  read -rp "选择 [默认 1]: " scope_choice
  case "${scope_choice:-1}" in
    1) tscope="node-sync" ;;
    2) tscope="node-admin" ;;
    3) tscope="admin" ;;
    4) tscope="monitor" ;;
    *) err "无效权限选项"; return 1 ;;
  esac

  local esc_name="${tname//\'/\'\'}" exists_cnt=0
  exists_cnt="$(sqlite3 "$XUI_DB" "SELECT COUNT(*) FROM api_tokens WHERE name='${esc_name}';" 2>/dev/null || echo 0)"
  if [[ "$exists_cnt" -gt 0 ]]; then
    warn "已存在名为 '${tname}' 的令牌（库中只保存哈希值，无法回显旧明文）。"
    ask_yn "继续将重建并覆盖 '${tname}'（原密钥会立即失效），是否继续？" "Y" || return 0
  fi

  local raw_out issued_token
  raw_out="$("$XUI_BIN" setting -getApiToken -tokenName "$tname" -tokenScope "$tscope" 2>&1 || true)"
  issued_token="$(echo "$raw_out" | awk -F'apiToken:[ ]*' '/apiToken:/{print $2; exit}' | tr -d ' \r\n')"
  if [[ -z "$issued_token" ]]; then
    err "生成 API 令牌失败，CLI 返回："
    echo "$raw_out"
    return 1
  fi

  # 自动检测并放行当前面板端口，保证总面板能够访问
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ufw allow "${PANEL_PORT_VAL}/tcp" >/dev/null 2>&1 || true
    info "UFW 已确保放行面板端口 TCP ${PANEL_PORT_VAL}"
  elif command -v firewall-cmd >/dev/null 2>&1 && svc_is_active firewalld; then
    firewall-cmd --permanent --add-port="${PANEL_PORT_VAL}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "firewalld 已确保放行面板端口 TCP ${PANEL_PORT_VAL}"
  fi

  svc_is_active x-ui || { svc_start x-ui; sleep 2; }

  # 本机回环实测 API Bearer 鉴权是否畅通
  local api_probe
  api_probe="$(curl -k -sS --max-time 5 -H "Authorization: Bearer ${issued_token}" \
    "${PANEL_SCHEME_VAL}://127.0.0.1:${PANEL_PORT_VAL}${PANEL_BASE_VAL}panel/api/server/status" 2>&1 || true)"
  if echo "$api_probe" | grep -q '"success":true'; then
    info "✅ 本机回环 API 鉴权测试通过 (Bearer Token 生效)"
  else
    warn "本机回环 API 探针未返回 success=true（若面板尚未重载可稍后手动测试），返回片段: $(echo "$api_probe" | head -c 160)"
  fi

  print_central_panel_card "$issued_token" "$tscope" "$tname"
  echo -e "${C_YELLOW}[重要]${C_RESET} 该 API 令牌仅在此次生成时完整展示一次，请立即复制到总面板保存！"
}

revoke_api_token_by_id() {
  [[ -f "$XUI_DB" ]] || { err "未找到数据库 ${XUI_DB}"; return 1; }
  echo ""
  list_existing_api_tokens || return 1
  read -rp "请输入要删除/吊销的令牌 ID (回车取消): " tid
  [[ -z "$tid" ]] && return 0
  [[ "$tid" =~ ^[0-9]+$ ]] || { err "ID 必须是数字"; return 1; }
  ask_yn "确认删除 ID=${tid} 的 API 令牌？使用该密钥的总面板会立即失联！" "N" || return 0
  sqlite3 "$XUI_DB" "DELETE FROM api_tokens WHERE id=${tid};"
  info "✅ 已吊销 ID=${tid} 的令牌。"
}

action_open_api() {
  [[ -x "$XUI_BIN" ]] || { err "未安装 x-ui"; return 1; }
  echo ""
  echo -e "${C_BOLD}现有 API 令牌列表：${C_RESET}"
  list_existing_api_tokens || true
  echo ""
  echo "  1) 开放 API 并生成密钥（输出可直接复制到总面板的地址 + API 令牌）"
  echo "  2) 仅查看总面板接入地址参数（不重新签发密钥）"
  echo "  3) 吊销 / 删除指定 ID 的 API 令牌"
  echo "  0) 返回"
  read -rp "选择 [0-3]: " sub
  case "$sub" in
    1) issue_central_panel_token ;;
    2)
      detect_panel_endpoint_info
      print_central_panel_card "" "" ""
      ;;
    3) revoke_api_token_by_id ;;
    *) return 0 ;;
  esac
}

# ------------------------- 10. 面板账号重置 & 数据库备份/还原 -------------------------
action_panel_tools() {
  echo ""
  echo "  1) 修改面板用户名 / 密码 / 关闭两步验证"
  echo "  2) 修改面板端口与访问路径前缀"
  echo "  3) 一键备份 3x-ui 数据库与状态 (/root/xui-backup-*.tar.gz)"
  echo "  4) 从备份恢复数据库"
  echo "  0) 返回"
  read -rp "选择: " sub
  case "$sub" in
    1)
      [[ -x "$XUI_BIN" ]] || { err "未安装 x-ui"; return 1; }
      read -rp "新用户名: " u
      read -rsp "新密码 (输入不可见): " p
      echo ""
      [[ -z "$u" || -z "$p" ]] && { err "用户名或密码不能为空"; return 1; }
      "$XUI_BIN" setting -username "$u" -password "$p" -resetTwoFactor
      svc_restart x-ui
      info "✅ 账号已重置并重启面板。"
      ;;
    2)
      [[ -x "$XUI_BIN" ]] || { err "未安装 x-ui"; return 1; }
      read -rp "新面板端口 (例如 2053): " np
      if [[ "$np" =~ ^[0-9]+$ ]]; then
        local cur_p
        cur_p="$(read_xui_setting "port" || true)"
        if [[ "$np" != "$cur_p" ]] && is_port_busy "tcp" "$np"; then
          local suggest_p
          suggest_p="$(find_next_free_port "tcp" "$((np + 1))")"
          warn "TCP ${np} 端口已被其他程序占用！附近空闲端口为: ${suggest_p}"
          if ask_yn "是否改用空闲端口 ${suggest_p}？" "Y"; then
            np="$suggest_p"
          else
            return 1
          fi
        fi
        "$XUI_BIN" setting -port "$np"
      fi
      read -rp "新访问路径前缀 (留空保持，例如 mypanel): " nb
      [[ -n "$nb" ]] && "$XUI_BIN" setting -webBasePath "$nb"
      svc_restart x-ui
      info "✅ 面板监听配置已更新，若开有防火墙请同步放行端口。"
      ;;
    3)
      [[ -d /etc/x-ui ]] || { err "未找到 /etc/x-ui"; return 1; }
      local bk="/root/xui-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
      tar -czf "$bk" -C / etc/x-ui $([[ -d /root/cert ]] && echo "root/cert") 2>/dev/null || tar -czf "$bk" -C / etc/x-ui
      chmod 600 "$bk"
      info "✅ 已打包备份至: ${bk}"
      ;;
    4)
      ls -1t /root/xui-backup-*.tar.gz 2>/dev/null || { warn "未找到 /root/xui-backup-*.tar.gz"; return 0; }
      read -rp "请输入要恢复的备份文件完整路径: " rf
      [[ -f "$rf" ]] || { err "文件不存在"; return 1; }
      ask_yn "确认覆盖当前 /etc/x-ui 并重启服务？" "N" || return 0
      svc_stop x-ui 2>/dev/null || true
      tar -xzf "$rf" -C /
      svc_start x-ui
      info "✅ 恢复完成。"
      ;;
    *) return 0 ;;
  esac
}

# ------------------------- 11. 开启 BBR 与网络调优 -------------------------
action_enable_bbr() {
  require_linux_vps || return 0
  echo ""
  local cur_cc
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")"
  info "当前拥塞控制算法: ${cur_cc:-未知}"

  # 检查内核是否支持 BBR (Linux 4.9+)
  local k_major k_minor
  k_major="$(uname -r | cut -d. -f1)"
  k_minor="$(uname -r | cut -d. -f2)"
  if [[ "$k_major" -lt 4 || ( "$k_major" -eq 4 && "$k_minor" -lt 9 ) ]]; then
    err "当前内核版本 $(uname -r) 低于 4.9，不支持原生 BBR，请先升级内核。"
    return 1
  fi

  cat > /etc/sysctl.d/99-vps-bbr.conf <<'EOF'
# 启用 TCP BBR 与 FQ 公平队列，并适度放宽并发队列限制
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.somaxconn = 8192
net.ipv4.tcp_fastopen = 3
EOF
  # 清理旧 sysctl.conf 重复行以免冲突
  if [[ -f /etc/sysctl.conf ]]; then
    inplace_sed '/net\.core\.default_qdisc/d;/net\.ipv4\.tcp_congestion_control/d' /etc/sysctl.conf
  fi
  sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-vps-bbr.conf

  if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" == "bbr" ]]; then
    info "✅ TCP BBR + FQ 已生效！"
  else
    warn "已写入配置，如未立即生效（或处于 LXC/OpenVZ/Alpine 容器共享宿主机内核）请视虚拟化类型而定。"
  fi
}

# ------------------------- 12. 虚拟内存 Swap 管理 -------------------------
action_manage_swap() {
  require_linux_vps || return 0
  echo ""
  free -h 2>/dev/null || free
  echo ""
  echo "  1) 创建 / 调整 Swap (如 1024MB / 2048MB)"
  echo "  2) 关闭并删除 /swapfile"
  echo "  0) 返回"
  read -rp "选择: " sub
  case "$sub" in
    1)
      local avail_mb suggest_mb
      avail_mb="$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
      suggest_mb=1024
      [[ "${avail_mb:-0}" -lt 1500 ]] && suggest_mb=256
      [[ "${avail_mb:-0}" -lt 450 ]] && { err "根分区仅剩 ${avail_mb}MB，请先用主菜单第 14 项清理磁盘后再创建 Swap！"; return 1; }
      read -rp "请输入期望 Swap 大小 (MB) [当前余量 ${avail_mb}MB，建议 ${suggest_mb}]: " size_mb
      size_mb="${size_mb:-$suggest_mb}"
      [[ "$size_mb" =~ ^[0-9]+$ && "$size_mb" -ge 128 ]] || { err "请输入 >= 128 的整数"; return 1; }
      if [[ $((avail_mb - size_mb)) -lt 300 ]]; then
        err "创建 ${size_mb}MB 后根分区余量将低于 300MB，已阻止以免爆盘！"
        return 1
      fi
      if swapon --show 2>/dev/null | grep -q '/swapfile'; then
        swapoff /swapfile || true
      fi
      rm -f /swapfile
      if command -v fallocate >/dev/null 2>&1; then
        fallocate -l "${size_mb}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="$size_mb"
      else
        dd if=/dev/zero of=/swapfile bs=1M count="$size_mb"
      fi
      if [[ $? -ne 0 ]] || ! chmod 600 /swapfile || ! mkswap /swapfile || ! swapon /swapfile; then
        rm -f /swapfile
        err "创建 Swap 失败，已清理半截文件。"
        return 1
      fi
      inplace_sed '\|/swapfile|d' /etc/fstab
      echo '/swapfile none swap sw 0 0' >> /etc/fstab
      sysctl -w vm.swappiness=20 >/dev/null 2>&1 || true
      info "✅ ${size_mb}MB Swap 已就绪："
      free -h 2>/dev/null || free
      ;;
    2)
      swapoff /swapfile 2>/dev/null || true
      rm -f /swapfile
      inplace_sed '\|/swapfile|d' /etc/fstab
      info "已关闭并移除 /swapfile。"
      ;;
    *) return 0 ;;
  esac
}

# ------------------------- 13. 端口排查、DNS 与防火墙 -------------------------
action_network_firewall() {
  echo ""
  echo "  1) 查看当前本机监听端口占用"
  echo "  2) 切换本机 DNS (1.1.1.1 / 8.8.8.8)"
  echo "  3) 防火墙查看与一键放行端口 (适配 UFW / Firewalld)"
  echo "  0) 返回"
  read -rp "选择: " sub
  case "$sub" in
    1)
      if [[ "$IS_MACOS" -eq 1 ]]; then
        lsof -nP -iTCP -sTCP:LISTEN -iUDP 2>/dev/null | head -n 60
      else
        ss -tulpn 2>/dev/null || netstat -tulpn 2>/dev/null || netstat -an
      fi
      ;;
    2)
      require_linux_vps || return 0
      ask_yn "将 /etc/resolv.conf 设为 1.1.1.1 与 8.8.8.8？" "N" || return 0
      printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
      info "✅ DNS 已更新。"
      ;;
    3)
      require_linux_vps || return 0
      read -rp "请输入需要放行的端口号 (如 2053 或 2096): " fport
      [[ "$fport" =~ ^[0-9]+$ ]] || { err "端口无效"; return 1; }
      if command -v ufw >/dev/null 2>&1; then
        ufw allow "${fport}/tcp"
        ufw allow "${fport}/udp"
        ufw status
      elif command -v firewall-cmd >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="${fport}/tcp"
        firewall-cmd --permanent --add-port="${fport}/udp"
        firewall-cmd --reload
        firewall-cmd --list-ports
      else
        warn "未检测到 ufw 或 firewalld，请确保云厂商安全组页面已放行 ${fport}。"
      fi
      ;;
    *) return 0 ;;
  esac
}

# ------------------------- 14. 系统更新与垃圾清理 -------------------------
action_cleanup_update() {
  echo ""
  local mgr
  mgr="$(detect_pkg_mgr)"
  echo "  1) 更新系统软件包 + 清理系统垃圾（缓存 & 日志瘦身）"
  echo "  2) 仅清理系统日志与软件缓存（不动软件包版本）"
  echo "  3) 磁盘爆满急救排查（列出大目录 Top15 + 深度安全瘦身）"
  echo "  0) 返回"
  read -rp "选择: " sub
  case "$sub" in
    1)
      case "$mgr" in
        apt) apt-get update && apt-get upgrade -y && apt-get autoremove -y && apt-get clean ;;
        dnf|yum) "$mgr" upgrade -y && "$mgr" autoremove -y && "$mgr" clean all ;;
        zypper) zypper refresh && zypper --non-interactive update -y && zypper clean --all ;;
        pacman) pacman -Syu --noconfirm && pacman -Sc --noconfirm ;;
        apk) apk update && apk upgrade && apk cache clean ;;
        brew) brew update && brew upgrade && brew cleanup ;;
        *) warn "未识别包管理器，跳过软件包更新" ;;
      esac
      journalctl --vacuum-size=50M 2>/dev/null || true
      info "✅ 更新与清理完成。"
      ;;
    2)
      case "$mgr" in
        apt) apt-get autoremove -y && apt-get clean ;;
        dnf|yum) "$mgr" clean all ;;
        zypper) zypper clean --all ;;
        pacman) pacman -Sc --noconfirm ;;
        apk) apk cache clean ;;
        brew) brew cleanup ;;
      esac
      journalctl --vacuum-size=50M 2>/dev/null || true
      rm -rf /tmp/*.tmp 2>/dev/null || true
      info "✅ 垃圾与日志清理完成。"
      ;;
    3)
      echo ""
      df -h /
      echo ""
      info "根分区空间占用 Top 15 目录："
      du -xh -d 2 / 2>/dev/null | sort -hr | head -n 15 || true
      echo ""
      if ask_yn "是否执行安全深度瘦身（清理包缓存 / apt lists / journal 日志压至 20M / /tmp 安装残留）？" "Y"; then
        case "$mgr" in
          apt) apt-get autoremove -y >/dev/null 2>&1 || true; apt-get clean >/dev/null 2>&1 || true; rm -rf /var/lib/apt/lists/* ;;
          dnf|yum) "$mgr" clean all >/dev/null 2>&1 || true ;;
          zypper) zypper clean --all >/dev/null 2>&1 || true ;;
          pacman) pacman -Sc --noconfirm >/dev/null 2>&1 || true ;;
          apk) rm -rf /var/cache/apk/* ;;
        esac
        journalctl --vacuum-size=20M 2>/dev/null || true
        rm -f /tmp/xui-*.sh /tmp/acme-*.sh /tmp/*.tar.gz 2>/dev/null || true
        info "✅ 瘦身完成，当前磁盘空间："
        df -h /
      fi
      ;;
    *) return 0 ;;
  esac
}

# ------------------------- 15. Fail2Ban & 系统常用基础工具 -------------------------
action_security_and_tools() {
  echo ""
  echo "  1) 安装并启用 Fail2Ban (保护 SSH 防暴力破解)"
  echo "  2) 同步系统时间为亚洲/上海时区并启用 NTP 校时 (防证书校验误判)"
  echo "  3) 修改 SSH 端口"
  echo "  4) 安装 Docker & Docker Compose"
  echo "  5) 更新 / 重装系统快捷命令 (输入 vps-3x 随时呼出本菜单)"
  echo "  0) 返回"
  read -rp "选择: " sub
  case "$sub" in
    1)
      require_linux_vps || return 0
      ensure_pkgs fail2ban || return 1
      cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 5

[sshd]
enabled = true
EOF
      svc_enable fail2ban || true
      svc_restart fail2ban || true
      fail2ban-client status sshd 2>/dev/null || true
      info "✅ Fail2Ban 已运行，SSH 连续 5 次输错自动封禁 1 小时。"
      ;;
    2)
      require_linux_vps || return 0
      if command -v timedatectl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        timedatectl set-timezone Asia/Shanghai || true
        timedatectl set-ntp true || true
        timedatectl
      else
        ensure_pkgs tzdata >/dev/null 2>&1 || true
        ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
        date
      fi
      info "✅ 时区与时间同步已更新。"
      ;;
    3)
      require_linux_vps || return 0
      read -rp "请输入新的 SSH 端口 (建议 10000-60000): " sport
      [[ "$sport" =~ ^[0-9]+$ && "$sport" -ge 22 && "$sport" -le 65535 ]] || { err "端口范围不合法"; return 1; }
      ask_yn "请确认云厂商安全组和防火墙已先放行 TCP ${sport}，再修改 SSH 端口？" "N" || return 0
      inplace_sed '/^#*Port /d' /etc/ssh/sshd_config
      echo "Port ${sport}" >> /etc/ssh/sshd_config
      svc_restart ssh 2>/dev/null || svc_restart sshd 2>/dev/null || true
      info "✅ SSH 端口已修改为 ${sport}。请另开新终端测试能连上后再关闭当前连接！"
      ;;
    4)
      require_linux_vps || return 0
      if command -v docker >/dev/null 2>&1; then
        info "Docker 已安装: $(docker --version)"
      else
        if [[ "$(detect_pkg_mgr)" == "apk" ]]; then
          ensure_pkgs docker docker-cli-compose
        else
          ensure_pkgs curl
          curl -fsSL https://get.docker.com | sh
        fi
        svc_enable docker || true
        svc_start docker || true
        info "✅ Docker 安装完成。"
      fi
      ;;
    5)
      install_self_shortcut 1
      ;;
    *) return 0 ;;
  esac
}

install_self_shortcut() {
  local force_online="${1:-0}"
  local target="/usr/local/bin/vps-3x"
  if [[ "${IS_MACOS:-0}" -eq 1 && -d /opt/homebrew/bin && ! -w /usr/local/bin ]]; then
    target="/opt/homebrew/bin/vps-3x"
  fi
  local self_real="" target_real=""
  self_real="$(readlink -f "$0" 2>/dev/null || echo "$0")"
  target_real="$(readlink -f "$target" 2>/dev/null || echo "$target")"

  # 已通过 /usr/local/bin/vps-3x 自身启动且非强制更新时，跳过重复写入
  if [[ "$force_online" -eq 0 && -x "$target" && "$self_real" == "$target_real" ]]; then
    return 0
  fi

  local tmp_file
  tmp_file="$(mktemp 2>/dev/null || echo "/tmp/vps-3x.tmp.$$")"
  if [[ "$force_online" -eq 0 && -f "$0" && "$0" != *"fd/"* && "$0" != "/dev/fd"* ]]; then
    cp -f "$0" "$tmp_file" 2>/dev/null || true
  else
    curl -fsSL --max-time 15 "${SELF_URL}?t=$(date +%s)" -o "$tmp_file" 2>/dev/null || true
  fi

  if [[ -s "$tmp_file" ]] && head -n 1 "$tmp_file" 2>/dev/null | grep -q '^#!'; then
    mkdir -p "$(dirname "$target")" 2>/dev/null || true
    mv -f "$tmp_file" "$target"
    chmod +x "$target"
    if [[ "$force_online" -eq 1 ]]; then
      info "✅ 快捷命令已安装/更新！以后输入 ${C_BOLD}vps-3x${C_RESET} 即可随时打开本菜单 (${target})。"
    fi
  else
    rm -f "$tmp_file"
    if [[ "$force_online" -eq 1 ]]; then
      warn "在线拉取最新版本失败，请稍后重试。"
    fi
  fi
}

# ------------------------- 主菜单循环 -------------------------
main_menu() {
  require_root
  ensure_pkgs curl ss pgrep openssl >/dev/null 2>&1 || true
  install_self_shortcut 0 >/dev/null 2>&1 || true
  while true; do
    print_banner
    echo -e " ${C_BOLD}1.${C_RESET} 安装 3x-ui (原版 / auto-deploy 全自动)"
    echo -e " ${C_BOLD}2.${C_RESET} 重启 3x-ui 面板与服务 (重载 Xray / 核验端口)"
    echo -e " ${C_BOLD}3.${C_RESET} 卸载 3x-ui"
    echo -e "${C_DIM}----------------------------------------------------------------${C_RESET}"
    echo -e " ${C_BOLD}4.${C_RESET} 查看面板信息、节点订阅汇总与最新日志"
    echo -e " ${C_BOLD}5.${C_RESET} 修复 / 签发单域名受信任 SSL 证书 (解决证书无效/自签)"
    echo -e " ${C_BOLD}6.${C_RESET} 检查并续签全部 acme.sh 证书"
    echo -e " ${C_BOLD}7.${C_RESET} 在线诊断指定域名/端口 TLS 证书链"
    echo -e " ${C_BOLD}8.${C_RESET} ${C_YELLOW}3X-UI 常见问题一键诊断与修复 (HWID 404 / 订阅失败 / 拒连 / 自签 / 去广告)${C_RESET}"
    echo -e " ${C_BOLD}9.${C_RESET} ${C_CYAN}开放 API 接入总面板 (签发 API 密钥 & 输出复制地址)${C_RESET}"
    echo -e " ${C_BOLD}10.${C_RESET} 面板账密/端口重置 & 数据库备份/还原"
    echo -e "${C_DIM}----------------------------------------------------------------${C_RESET}"
    echo -e " ${C_BOLD}11.${C_RESET} 开启 TCP BBR + FQ 加速"
    echo -e " ${C_BOLD}12.${C_RESET} 虚拟内存 Swap 一键管理"
    echo -e " ${C_BOLD}13.${C_RESET} 端口占用排查、DNS 切换与防火墙放行"
    echo -e " ${C_BOLD}14.${C_RESET} 系统软件包更新与垃圾清理"
    echo -e " ${C_BOLD}15.${C_RESET} 安全防爆破 (Fail2Ban) / 时区校时 / Docker / 快捷命令"
    echo -e "${C_DIM}----------------------------------------------------------------${C_RESET}"
    echo -e " ${C_BOLD}0.${C_RESET} 退出脚本"
    echo -e "${C_CYAN}================================================================${C_RESET}"

    local choice=""
    read -rp "请输入功能序号 [0-15]: " choice
    case "$choice" in
      1) action_install_xui; pause_menu ;;
      2) action_restart_xui; pause_menu ;;
      3) action_uninstall_xui; pause_menu ;;
      4) action_show_panel_info; pause_menu ;;
      5) action_fix_domain_cert; pause_menu ;;
      6) action_renew_all_certs; pause_menu ;;
      7) action_diagnose_tls; pause_menu ;;
      8) action_common_fixes; pause_menu ;;
      9) action_open_api; pause_menu ;;
      10) action_panel_tools; pause_menu ;;
      11) action_enable_bbr; pause_menu ;;
      12) action_manage_swap; pause_menu ;;
      13) action_network_firewall; pause_menu ;;
      14) action_cleanup_update; pause_menu ;;
      15) action_security_and_tools; pause_menu ;;
      0) echo "已退出。"; exit 0 ;;
      *) warn "无效选项: ${choice}"; sleep 1 ;;
    esac
  done
}

main_menu "$@"
