#!/usr/bin/env bash
set -Eeuo pipefail

# ==============================================================================
# 3X-UI (Xray 26.x 原生四协议) 极致傻瓜式全自动部署脚本
# 特性:
#   - 纯 3X-UI 原生托管，无需额外安装 sing-box，省内存、统一订阅、统一统计流量
#   - 最多只问 3 个问题（NAT起始端口 / 域名 / 可选落地IP），其余全部全自动
#   - NAT 主机端口自动顺延: 面板(P) -> 订阅(P+1) -> VLESS(P+2) ->
#     VMess(P+3) -> Hysteria2(P+4/UDP) -> TUIC(P+5/UDP)
#   - 自动申请域名 SSL 证书 / IP 证书（失败自动无缝签发 ECC 证书兜底）
#   - 自动配置后台 HTTPS + 2096 订阅页 + 完整客户端分流规则 + 服务端防断网路由
# ==============================================================================

# 使用你 fork 的 3x-ui 仓库 install.sh 地址（不可达时自动回退官方原仓/镜像）& 默认根域名
INSTALL_SCRIPT_URL="${INSTALL_SCRIPT_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/install.sh}"
UPSTREAM_INSTALL_URL="${UPSTREAM_INSTALL_URL:-https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh}"
GH_MIRRORS=("https://ghfast.top" "https://gh-proxy.org")
BASE_DOMAIN="${BASE_DOMAIN:-cco.ccwu.cc}"
STATE_FILE="/etc/x-ui/auto-deploy.state"

# ------------------------- 辅助函数 -------------------------
log()  { echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }
trap 'echo -e "\033[1;31m[ERR ]\033[0m 脚本在第 ${LINENO} 行异常退出 (code=$?): ${BASH_COMMAND}" >&2' ERR

if [[ "$(uname -s)" == "Darwin" ]]; then
  err "auto-deploy.sh 仅用于 Linux VPS 服务端全自动部署（3X-UI 官方无 macOS 服务端）。本地测试或 TLS 诊断请运行 vps-menu.sh。"
fi

# 跨平台服务控制抽象（兼容 Linux systemd 与 Alpine OpenRC）
svc_is_active() {
  local s="$1"
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl is-active --quiet "$s" 2>/dev/null
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service "$s" status >/dev/null 2>&1
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet "$s" 2>/dev/null
  else
    pgrep -x "$s" >/dev/null 2>&1
  fi
}

svc_stop() {
  local s="$1"
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl stop "$s"
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service "$s" stop
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl stop "$s"
  fi
}

svc_restart() {
  local s="$1"
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl restart "$s"
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service "$s" restart
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl restart "$s"
  fi
}

# 跨发行版基础依赖兜底安装（保障 Minimal 系统下 curl / ss / jq / openssl / cronie 可用）
ensure_base_deps() {
  local need_install=0 cmd
  for cmd in curl jq openssl socat ss tar crontab uuidgen; do
    command -v "$cmd" >/dev/null 2>&1 || need_install=1
  done
  [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt ]] || need_install=1
  [[ "$need_install" -eq 0 ]] && return 0

  log "检测到最小化系统或缺少基础工具，正在自动补齐依赖..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl jq openssl uuid-runtime ca-certificates socat iproute2 procps cron tar gzip >/dev/null
    apt-get clean >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl jq openssl util-linux ca-certificates socat iproute procps-ng cronie tar gzip >/dev/null
    dnf clean all >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl jq openssl util-linux ca-certificates socat iproute procps-ng cronie tar gzip >/dev/null
    yum clean all >/dev/null 2>&1 || true
  elif command -v zypper >/dev/null 2>&1; then
    zypper refresh >/dev/null 2>&1 || true
    zypper --non-interactive install -y curl jq openssl util-linux ca-certificates socat iproute2 procps cron tar gzip >/dev/null
    zypper clean --all >/dev/null 2>&1 || true
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm --needed curl jq openssl util-linux ca-certificates socat iproute2 procps cronie tar gzip >/dev/null
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache bash curl jq openssl ca-certificates socat iproute2 procps dcron tar gzip tzdata flock >/dev/null
    apk add --no-cache util-linux-misc >/dev/null 2>&1 || true
  fi
}

# 多源拉取脚本（自建仓 -> 官方原仓 -> GitHub 镜像加速），校验确实为合法 shell 脚本
download_script_resilient() {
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
        log "已拉取安装源: ${url}"
        return 0
      fi
    fi
    warn "下载源不可用，切换下一备用源: ${url}"
  done
  return 1
}

# 探测可用 GitHub 加速镜像（仅直连 github.com 受阻时启用）
pick_gh_mirror_if_needed() {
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

# 端口监听占用检测与空闲端口自动顺延
is_port_busy() {
  local proto="${1:-tcp}" port="$2" flag="-tln"
  [[ "$proto" == "udp" ]] && flag="-uln"
  ss -H "$flag" 2>/dev/null | grep -qE "[:.]${port}\b"
}

next_free_port() {
  local proto="$1" desired="$2" reserved="${3:-}" p="$2" tries=0
  while [[ "$tries" -lt 200 ]]; do
    if ! is_port_busy "$proto" "$p" && [[ " ${reserved} " != *" ${p} "* ]]; then
      echo "$p"
      return 0
    fi
    p=$((p + 1))
    [[ "$p" -gt 65000 ]] && p=10000
    tries=$((tries + 1))
  done
  echo "$desired"
}

# 标准化国家代码（支持全球所有 2 位 ISO 3166-1 alpha-2 代码，并兼容 UK->GB 及常见 3 位码）
normalize_country_code() {
  local raw
  raw="$(printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]' | tr -cd 'A-Z')"
  case "${raw}" in
    UK|GBR) raw="GB" ;;
    USA) raw="US" ;;
    JPN) raw="JP" ;;
    HKG) raw="HK" ;;
    TWN) raw="TW" ;;
    SGP) raw="SG" ;;
    KOR) raw="KR" ;;
    DEU) raw="DE" ;;
    FRA) raw="FR" ;;
    NLD) raw="NL" ;;
    BRA) raw="BR" ;;
    CIV) raw="CI" ;;
    BRN) raw="BN" ;;
    ALB) raw="AL" ;;
    ARE) raw="AE" ;;
    TUR) raw="TR" ;;
    VNM) raw="VN" ;;
    THA) raw="TH" ;;
    IDN) raw="ID" ;;
    MYS) raw="MY" ;;
    PHL) raw="PH" ;;
    IND) raw="IN" ;;
    RUS) raw="RU" ;;
    UKR) raw="UA" ;;
    AUS) raw="AU" ;;
    CAN) raw="CA" ;;
    NGA) raw="NG" ;;
    ZAF) raw="ZA" ;;
    KEN) raw="KE" ;;
  esac
  if [[ "${raw}" =~ ^[A-Z]{2}$ && "${raw}" != "XX" && "${raw}" != "T1" && "${raw}" != "ZZ" ]]; then
    printf '%s' "${raw}"
  fi
}

# 将全球任意两位 ISO 国家/地区代码（如 US/JP/HK/CI/BN/AL）转换为对应国旗 Emoji
country_to_flag() {
  local cc
  cc="$(normalize_country_code "${1:-}")"
  [[ "${#cc}" -eq 2 ]] || return 0
  local c1="${cc:0:1}" c2="${cc:1:1}"
  local n1 n2 o1 o2
  n1="$(printf '%d' "'${c1}")"
  n2="$(printf '%d' "'${c2}")"
  o1="$(printf '%03o' "$((n1 + 101))")"
  o2="$(printf '%03o' "$((n2 + 101))")"
  printf "\\360\\237\\207\\${o1}\\360\\237\\207\\${o2}"
}

# 基于已确认的真实入站 IP 自动查询 GeoIP 两位国家代码（5 源接力，覆盖全球所有国家/地区）
detect_geoip_country() {
  local ip="${1:-}" cand="" body=""
  [[ -n "${ip}" && ! "${ip}" =~ [[:space:]/] ]] || return 0

  # 1. api.country.is
  body="$(curl -fsSL --connect-timeout 4 --max-time 5 "https://api.country.is/${ip}" 2>/dev/null || true)"
  cand="$(printf '%s' "${body}" | sed -n 's/.*"country"[[:space:]]*:[[:space:]]*"\([A-Za-z]\{2\}\)".*/\1/p' | head -n 1 || true)"
  cand="$(normalize_country_code "${cand}")"
  if [[ -n "${cand}" ]]; then printf '%s' "${cand}"; return 0; fi

  # 2. ip-api.com (纯文本 countryCode，非洲/中亚/小众国家覆盖率极佳)
  body="$(curl -fsSL --connect-timeout 4 --max-time 5 "http://ip-api.com/line/${ip}?fields=countryCode" 2>/dev/null | tr -d ' \r\n' || true)"
  if [[ "${body}" =~ ^[A-Za-z]{2}$ ]]; then
    cand="$(normalize_country_code "${body}")"
    if [[ -n "${cand}" ]]; then printf '%s' "${cand}"; return 0; fi
  fi

  # 3. ipwho.is (校验 success=true 避免错误页干扰)
  body="$(curl -fsSL --connect-timeout 4 --max-time 5 "https://ipwho.is/${ip}" 2>/dev/null || true)"
  if printf '%s' "${body}" | grep -qE '"success"[[:space:]]*:[[:space:]]*true'; then
    cand="$(printf '%s' "${body}" | sed -n 's/.*"country_code"[[:space:]]*:[[:space:]]*"\([A-Za-z]\{2\}\)".*/\1/p' | head -n 1 || true)"
    cand="$(normalize_country_code "${cand}")"
    if [[ -n "${cand}" ]]; then printf '%s' "${cand}"; return 0; fi
  fi

  # 4. ipapi.co
  body="$(curl -fsSL --connect-timeout 4 --max-time 5 "https://ipapi.co/${ip}/country/" 2>/dev/null | tr -d ' \r\n' || true)"
  if [[ "${body}" =~ ^[A-Za-z]{2}$ ]]; then
    cand="$(normalize_country_code "${body}")"
    if [[ -n "${cand}" ]]; then printf '%s' "${cand}"; return 0; fi
  fi

  # 5. ipinfo.io
  body="$(curl -fsSL --connect-timeout 4 --max-time 5 "https://ipinfo.io/${ip}/country" 2>/dev/null | tr -d ' \r\n' || true)"
  if [[ "${body}" =~ ^[A-Za-z]{2}$ ]]; then
    cand="$(normalize_country_code "${body}")"
    if [[ -n "${cand}" ]]; then printf '%s' "${cand}"; return 0; fi
  fi
}

# 对直链 URL fragment 做百分比编码，避免备注中的空格或国旗 Emoji 在复制时被截断
uri_encode() {
  local s="${1:-}"
  if command -v jq >/dev/null 2>&1; then
    jq -rn --arg v "$s" '$v|@uri'
  else
    printf '%s' "${s// /%20}"
  fi
}

# 在正式分配端口和拉取 IP 前先确保基础工具存在
ensure_base_deps || true

save_state() {
  mkdir -p /etc/x-ui
  local prev_umask
  prev_umask="$(umask)"
  umask 077
  {
    for _k in NAT_BASE_PORT IS_NAT PANEL_PORT SUB_PORT VLESS_PORT VMESS_PORT TROJAN_PORT HY2_PORT TUIC_PORT \
              SERVER_IP DOMAIN SHARE_HOST CF_TOKEN COUNTRY_CODE COUNTRY_FLAG HAS_LUODI SOCKS_ADDR SOCKS_PORT SOCKS_USER SOCKS_PASS \
              HTTP_ADDR HTTP_PORT HTTP_USER HTTP_PASS FALLBACK_TAG \
              PANEL_USER PANEL_PASS PANEL_PATH SUB_PATH VMESS_WS_PATH \
              HY2_PASS TUIC_PASS REALITY_DEST REALITY_SNI CLIENT_EMAIL \
              PRIVATE_KEY PUBLIC_KEY SHORT_ID CLIENT_UUID SUB_ID CERT_TRUSTED; do
      printf '%s=%q\n' "${_k}" "${!_k:-}"
    done
  } > "${STATE_FILE}"
  chmod 600 "${STATE_FILE}" 2>/dev/null || true
  umask "${prev_umask}"
}

recover_legacy_state() {
  # 兼容旧版脚本已部署、尚未生成 auto-deploy.state 的机器，自动从系统与 nodes-info.txt 反推配置
  IS_NAT="${IS_NAT:-0}"
  NAT_BASE_PORT="${NAT_BASE_PORT:-}"
  PANEL_PORT="${PANEL_PORT:-2053}"
  SUB_PORT="${SUB_PORT:-2096}"
  VLESS_PORT="${VLESS_PORT:-443}"
  VMESS_PORT="${VMESS_PORT:-8443}"
  TROJAN_PORT="${TROJAN_PORT:-2083}"
  HY2_PORT="${HY2_PORT:-443}"
  TUIC_PORT="${TUIC_PORT:-8443}"
  PANEL_USER="${PANEL_USER:-admin}"
  CLIENT_EMAIL="${CLIENT_EMAIL:-admin}"
  REALITY_DEST="${REALITY_DEST:-www.apple.com:443}"
  REALITY_SNI="${REALITY_SNI:-www.apple.com}"
  HAS_LUODI="${HAS_LUODI:-0}"
  FALLBACK_TAG="${FALLBACK_TAG:-direct}"
  SOCKS_ADDR="${SOCKS_ADDR:-}" SOCKS_PORT="${SOCKS_PORT:-}" SOCKS_USER="${SOCKS_USER:-}" SOCKS_PASS="${SOCKS_PASS:-}"
  HTTP_ADDR="${HTTP_ADDR:-}"   HTTP_PORT="${HTTP_PORT:-}"   HTTP_USER="${HTTP_USER:-}"   HTTP_PASS="${HTTP_PASS:-}"
  CF_TOKEN="${CF_TOKEN:-}"

  if [[ -x /usr/local/x-ui/x-ui ]]; then
    local xshow="" spath="" sport=""
    xshow="$(/usr/local/x-ui/x-ui setting -show 2>/dev/null || true)"
    sport="$(echo "${xshow}" | awk '/^port:/{print $2}' | tr -d ' \r\n' || true)"
    spath="$(echo "${xshow}" | awk '/^webBasePath:/{print $2}' | tr -d '/ \r\n' || true)"
    if [[ "${sport}" =~ ^[0-9]+$ ]]; then PANEL_PORT="${sport}"; fi
    if [[ -n "${spath}" ]]; then PANEL_PATH="${spath}"; fi
  fi

  if [[ -f /root/nodes-info.txt ]]; then
    local url_line="" sub_line="" vless_line="" hy2_line="" tuic_line="" tmp_val=""
    url_line="$(grep -m1 '地址 :' /root/nodes-info.txt | awk -F'地址 : ' '{print $2}' | tr -d ' \r\n' || true)"
    if [[ -n "${url_line}" ]]; then
      local hostport="${url_line#https://}"; hostport="${hostport#http://}"; hostport="${hostport%%/*}"
      SHARE_HOST="${hostport%:*}"
      if [[ "${hostport}" == *:* ]]; then PANEL_PORT="${hostport##*:}"; fi
      local ppath="${url_line#https://*/}"; ppath="${ppath#http://*/}"; ppath="${ppath%/}"
      if [[ -n "${ppath}" ]]; then PANEL_PATH="${ppath}"; fi
    fi
    tmp_val="$(grep -m1 '账号 :' /root/nodes-info.txt | awk -F'账号 : ' '{print $2}' | tr -d ' \r\n' || true)"
    if [[ -n "${tmp_val}" ]]; then PANEL_USER="${tmp_val}"; fi
    tmp_val="$(grep -m1 '密码 :' /root/nodes-info.txt | awk -F'密码 : ' '{print $2}' | tr -d ' \r\n' || true)"
    if [[ -n "${tmp_val}" ]]; then PANEL_PASS="${tmp_val}"; fi

    sub_line="$(grep -m1 -E '^\s*https?://[^ ]+:[0-9]+/[^/]+/[^/]+$' /root/nodes-info.txt | tr -d ' \r\n' || true)"
    if [[ -n "${sub_line}" ]]; then
      local rest="${sub_line#https://}"; rest="${rest#http://}"
      local hp="${rest%%/*}"
      if [[ "${hp}" == *:* ]]; then SUB_PORT="${hp##*:}"; fi
      local sp="${rest#*/}"
      SUB_ID="${sp##*/}"
      SUB_PATH="/${sp%/*}/"
    fi

    vless_line="$(grep -m1 '^vless://' /root/nodes-info.txt | tr -d ' \r\n' || true)"
    if [[ -n "${vless_line}" ]]; then
      CLIENT_UUID="$(echo "${vless_line}" | sed -n 's|^vless://\([^@]*\)@.*|\1|p' || true)"
      tmp_val="$(echo "${vless_line}" | sed -n 's|^vless://[^@]*@[^:]*:\([0-9]*\).*|\1|p' || true)"
      if [[ "${tmp_val}" =~ ^[0-9]+$ ]]; then VLESS_PORT="${tmp_val}"; fi
      PUBLIC_KEY="$(echo "${vless_line}" | sed -n 's|.*[?&]pbk=\([^&#]*\).*|\1|p' || true)"
      SHORT_ID="$(echo "${vless_line}" | sed -n 's|.*[?&]sid=\([^&#]*\).*|\1|p' || true)"
    fi
    tmp_val="$(grep -m1 'VMess + WS + TLS (TCP ' /root/nodes-info.txt | sed -n 's/.*TCP \([0-9]*\).*/\1/p' || true)"
    if [[ "${tmp_val}" =~ ^[0-9]+$ ]]; then VMESS_PORT="${tmp_val}"; fi
    hy2_line="$(grep -m1 '^hysteria2://' /root/nodes-info.txt | tr -d ' \r\n' || true)"
    if [[ -n "${hy2_line}" ]]; then
      HY2_PASS="$(echo "${hy2_line}" | sed -n 's|^hysteria2://\([^@]*\)@.*|\1|p' || true)"
      tmp_val="$(echo "${hy2_line}" | sed -n 's|^hysteria2://[^@]*@[^:]*:\([0-9]*\).*|\1|p' || true)"
      if [[ "${tmp_val}" =~ ^[0-9]+$ ]]; then HY2_PORT="${tmp_val}"; fi
    fi
    tuic_line="$(grep -m1 '^tuic://' /root/nodes-info.txt | tr -d ' \r\n' || true)"
    if [[ -n "${tuic_line}" ]]; then
      TUIC_PASS="$(echo "${tuic_line}" | sed -n 's|^tuic://[^:]*:\([^@]*\)@.*|\1|p' || true)"
      tmp_val="$(echo "${tuic_line}" | sed -n 's|^tuic://[^:]*:[^@]*@[^:]*:\([0-9]*\).*|\1|p' || true)"
      if [[ "${tmp_val}" =~ ^[0-9]+$ ]]; then TUIC_PORT="${tmp_val}"; fi
    fi
  fi

  if [[ -z "${SHARE_HOST:-}" && -d /root/cert ]]; then
    local first_cert_dir=""
    first_cert_dir="$(find /root/cert -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
    if [[ -n "${first_cert_dir}" ]]; then SHARE_HOST="$(basename "${first_cert_dir}")"; fi
  fi
  if [[ -z "${SERVER_IP:-}" ]]; then
    SERVER_IP="$(curl -s4 --max-time 5 https://api.ipify.org 2>/dev/null || curl -s4 --max-time 5 https://ifconfig.me 2>/dev/null || true)"
  fi
  if [[ -n "${SHARE_HOST:-}" && ! "${SHARE_HOST}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    DOMAIN="${SHARE_HOST}"
  else
    DOMAIN="${DOMAIN:-}"
    SHARE_HOST="${SHARE_HOST:-${SERVER_IP}}"
  fi
  if [[ -z "${PANEL_PASS:-}" ]]; then PANEL_PASS="$(openssl rand -base64 12 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 14 || echo "Admin123456")"; fi
  if [[ -z "${PANEL_PATH:-}" ]]; then PANEL_PATH="$(openssl rand -hex 6 2>/dev/null || echo "p$(date +%s)")"; fi
  if [[ -z "${SUB_PATH:-}" ]]; then SUB_PATH="/$(openssl rand -hex 8 2>/dev/null || echo "s$(date +%s)")/"; fi
  if [[ -z "${VMESS_WS_PATH:-}" ]]; then VMESS_WS_PATH="/$(openssl rand -hex 6 2>/dev/null || echo "ws")"; fi
  if [[ -z "${HY2_PASS:-}" ]]; then HY2_PASS="$(openssl rand -base64 16 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 16)"; fi
  if [[ -z "${TUIC_PASS:-}" ]]; then TUIC_PASS="$(openssl rand -base64 16 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 16)"; fi
  return 0
}

ask() {
  local prompt="$1" default="$2" var_name="$3" input=""
  if [[ -n "${default}" ]]; then
    read -rp "${prompt} [默认: ${default}]: " input </dev/tty
    printf -v "${var_name}" '%s' "${input:-${default}}"
  else
    read -rp "${prompt}: " input </dev/tty
    printf -v "${var_name}" '%s' "${input}"
  fi
}

ask_yn() {
  local prompt="$1" default="$2" ans=""
  local hint="[y/N]"
  [[ "${default}" == "y" ]] && hint="[Y/n]"
  read -rp "${prompt} ${hint}: " ans </dev/tty
  ans="${ans:-${default}}"
  [[ "${ans}" =~ ^[Yy]$ ]]
}

[[ $EUID -eq 0 ]] || err "请使用 root 权限运行此脚本 (sudo bash auto-deploy.sh)"

# ========================= 启动检测：干净系统 vs 已有部署 =========================
clear 2>/dev/null || true
echo -e "\033[1;35m"
echo "=============================================================="
echo "   3X-UI 原生四协议 (VLESS/VMess/Hy2/TUIC) 傻瓜式一键部署"
echo "=============================================================="
echo -e "\033[0m"

REPAIR_MODE=0
HAS_EXISTING=0
if [[ -f "${STATE_FILE}" || -f /root/nodes-info.txt ]] || command -v x-ui >/dev/null 2>&1; then
  HAS_EXISTING=1
fi

if [[ "${HAS_EXISTING}" -eq 1 ]]; then
  echo -e "\033[1;33m检测到当前机器已存在 3X-UI 部署记录！\033[0m"
  [[ -f "${STATE_FILE}" ]] && echo "  - 已发现配置快照: ${STATE_FILE}"
  command -v x-ui >/dev/null 2>&1 && echo "  - 3X-UI 已安装 (运行状态: $(svc_is_active x-ui && echo active || echo inactive))"
  [[ -f /root/nodes-info.txt ]] && echo "  - 已发现汇总记录: /root/nodes-info.txt"
  echo ""
  echo "  1) 仅检查并自动补齐缺失项 (推荐，无需重新输入参数，保留已有规则)"
  echo "  2) 全部重新配置并重装覆盖"
  echo ""
  ask "请选择操作 (1 或 2)" "1" DEPLOY_CHOICE
  if [[ "${DEPLOY_CHOICE}" == "1" ]]; then
    REPAIR_MODE=1
    if [[ -f "${STATE_FILE}" ]]; then
      # shellcheck disable=SC1090
      source "${STATE_FILE}"
      log "已从 ${STATE_FILE} 载入历史配置，开始自动检查并补齐缺失项..."
    else
      recover_legacy_state
      log "已从现有系统自动反推配置 (${SHARE_HOST:-unknown})，开始检查并补齐缺失项..."
    fi
    echo ""
    echo "------------------- 当前已载入配置预览 -------------------"
    echo "  当前入站 IP           : ${SERVER_IP:-未检测}"
    echo "  域名 / 主机           : ${SHARE_HOST:-未检测}"
    echo "  3X-UI 后台面板 (TCP)  : ${PANEL_PORT} (/${PANEL_PATH})"
    echo "  订阅服务端口 (TCP)    : ${SUB_PORT}"
    echo "  五协议端口            : VLESS=${VLESS_PORT} / VMess=${VMESS_PORT} / Trojan=${TROJAN_PORT:-2083} / Hy2=${HY2_PORT} / TUIC=${TUIC_PORT}"
    echo "----------------------------------------------------------"
  fi
fi

if [[ "${REPAIR_MODE}" -eq 0 ]]; then
echo "纯 3X-UI 原生托管（无需 sing-box），最多只问 5 个问题！"
echo ""

# 问题 1: 是否为 NAT 主机
ask "1) 若为 NAT 主机请输入起始端口(如 55056)，独立IP机直接回车" "" NAT_BASE_PORT
if [[ -n "${NAT_BASE_PORT}" ]]; then
  [[ "${NAT_BASE_PORT}" =~ ^[0-9]+$ ]] || err "起始端口必须是数字"
  IS_NAT=1
  PANEL_PORT=$((NAT_BASE_PORT))
  SUB_PORT=$((NAT_BASE_PORT + 1))
  VLESS_PORT=$((NAT_BASE_PORT + 2))
  VMESS_PORT=$((NAT_BASE_PORT + 3))
  HY2_PORT=$((NAT_BASE_PORT + 4))
  TUIC_PORT=$((NAT_BASE_PORT + 5))
  TROJAN_PORT=$((NAT_BASE_PORT + 6))
else
  IS_NAT=0
  _used_tcp=""
  _used_udp=""
  _p=""
  _p="$(next_free_port tcp 2053 "$_used_tcp")"; [[ "$_p" != "2053" ]] && warn "TCP 2053 已被占用，面板端口自动切换为 ${_p}"; PANEL_PORT="$_p"; _used_tcp="${_used_tcp} $_p"
  _p="$(next_free_port tcp 2096 "$_used_tcp")"; [[ "$_p" != "2096" ]] && warn "TCP 2096 已被占用，订阅端口自动切换为 ${_p}"; SUB_PORT="$_p"; _used_tcp="${_used_tcp} $_p"
  _p="$(next_free_port tcp 443 "$_used_tcp")";  [[ "$_p" != "443" ]]  && warn "TCP 443 已被占用，VLESS 端口自动切换为 ${_p}"; VLESS_PORT="$_p"; _used_tcp="${_used_tcp} $_p"
  _p="$(next_free_port tcp 8443 "$_used_tcp")"; [[ "$_p" != "8443" ]] && warn "TCP 8443 已被占用，VMess 端口自动切换为 ${_p}"; VMESS_PORT="$_p"; _used_tcp="${_used_tcp} $_p"
  _p="$(next_free_port tcp 2083 "$_used_tcp")"; [[ "$_p" != "2083" ]] && warn "TCP 2083 已被占用，Trojan 端口自动切换为 ${_p}"; TROJAN_PORT="$_p"; _used_tcp="${_used_tcp} $_p"
  _p="$(next_free_port udp 443 "$_used_udp")";  [[ "$_p" != "443" ]]  && warn "UDP 443 已被占用，Hysteria2 端口自动切换为 ${_p}"; HY2_PORT="$_p"; _used_udp="${_used_udp} $_p"
  _p="$(next_free_port udp 8443 "$_used_udp")"; [[ "$_p" != "8443" ]] && warn "UDP 8443 已被占用，TUIC 端口自动切换为 ${_p}"; TUIC_PORT="$_p"; _used_udp="${_used_udp} $_p"
fi

# 问题 2: 确认当前机器入站 IP（优先物理网卡公网 IP，防 WARP / 代理出口 IP 误写入 Cloudflare DNS）
_is_public_ipv4() {
  local ip="${1:-}"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o1 o2
  IFS='.' read -r o1 o2 _ _ <<< "$ip"
  [[ "$o1" -eq 10 || "$o1" -eq 127 || "$o1" -eq 0 ]] && return 1
  [[ "$o1" -eq 172 && "$o2" -ge 16 && "$o2" -le 31 ]] && return 1
  [[ "$o1" -eq 192 && "$o2" -eq 168 ]] && return 1
  [[ "$o1" -eq 100 && "$o2" -ge 64 && "$o2" -le 127 ]] && return 1
  [[ "$o1" -eq 169 && "$o2" -eq 254 ]] && return 1
  return 0
}
_is_cf_warp_ip() {
  local ip="${1:-}"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o1 o2
  IFS='.' read -r o1 o2 _ _ <<< "$ip"
  [[ "$o1" -eq 104 && "$o2" -ge 16 && "$o2" -le 31 ]] && return 0
  [[ "$o1" -eq 172 && "$o2" -ge 64 && "$o2" -le 71 ]] && return 0
  return 1
}

NIC_PUB_IP=""
while read -r _iface _cidr; do
  _cand="${_cidr%%/*}"
  if _is_public_ipv4 "$_cand"; then
    NIC_PUB_IP="$_cand"
    break
  fi
done < <(ip -4 -o addr show scope global 2>/dev/null | awk '$2 !~ /^(lo|wg|warp|tun|tap|docker|br-|veth|tailscale)/ {print $2, $4}' || true)

EGRESS_IP="$(curl -s4 --max-time 4 https://api.ipify.org 2>/dev/null || curl -s4 --max-time 4 https://ifconfig.me/ip 2>/dev/null || curl -s4 --max-time 4 https://ipv4.icanhazip.com 2>/dev/null || true)"
SSH_LOCAL_IP="$(echo "${SSH_CONNECTION:-}" | awk '{print $3}' 2>/dev/null || true)"
_is_public_ipv4 "${SSH_LOCAL_IP}" || SSH_LOCAL_IP=""

DETECTED_IP="${NIC_PUB_IP:-${SSH_LOCAL_IP:-${EGRESS_IP}}}"
if [[ -n "${EGRESS_IP}" ]] && _is_cf_warp_ip "${EGRESS_IP}"; then
  warn "检测到外网出口 IP (${EGRESS_IP}) 为 Cloudflare WARP/CDN 地址！"
  if [[ -n "${NIC_PUB_IP:-${SSH_LOCAL_IP:-}}" ]]; then
    warn "已自动忽略 WARP 出口 IP，改用本机真实公网网卡 IP: ${DETECTED_IP}"
  else
    warn "如本机处于内网 NAT 后，请务必手动输入你 SSH 连接该 VPS 的真实公网 IP，切勿使用 ${EGRESS_IP}！"
    DETECTED_IP=""
  fi
elif [[ -n "${NIC_PUB_IP}" && -n "${EGRESS_IP}" && "${NIC_PUB_IP}" != "${EGRESS_IP}" ]]; then
  warn "检测到网卡公网 IP (${NIC_PUB_IP}) 与出口 IP (${EGRESS_IP}) 不同，默认采用网卡 IP 作为入站地址。"
fi

ask "2) 当前机器入站 IP (若与出口IP不同请手动输入，相同直接回车)" "${DETECTED_IP}" SERVER_IP
[[ -n "${SERVER_IP}" ]] || err "未获取到入站 IP，请手动输入"

# 问题 3: 域名（只需输子域名前缀，如 lax -> lax.cco.ccwu.cc；留空则自动签 IP 证书）
ask "3) 请输入子域名前缀(如 lax -> lax.${BASE_DOMAIN}，也支持完整域名；留空走IP)" "" DOMAIN_INPUT
DOMAIN=""
if [[ -n "${DOMAIN_INPUT}" ]]; then
  if [[ "${DOMAIN_INPUT}" == *.* ]]; then
    DOMAIN="${DOMAIN_INPUT}"
  else
    DOMAIN="${DOMAIN_INPUT}.${BASE_DOMAIN}"
  fi
  log "已自动拼接完整域名: ${DOMAIN}"
fi

# 若填写了域名，可选输入 Cloudflare API Token (明文显示，方便确认粘贴成功)
CF_TOKEN="${CF_TOKEN:-}"
if [[ -n "${DOMAIN}" ]]; then
  if [[ -n "${CF_TOKEN}" ]]; then
    log "已通过环境变量检测到 CF_TOKEN，将自动配置 Cloudflare 灰云解析与正规 SSL 证书"
  else
    ask "   Cloudflare API Token (明文显示，自动加灰云解析+签证书；留空跳过)" "" CF_TOKEN
  fi
fi

# 问题 4: 是否对接固定 IP 落地
HAS_LUODI=0
SOCKS_ADDR="" SOCKS_PORT="" SOCKS_USER="" SOCKS_PASS=""
HTTP_ADDR=""  HTTP_PORT=""  HTTP_USER=""  HTTP_PASS=""
FALLBACK_TAG="direct"

if ask_yn "4) 是否需要对接固定 IP 落地出站 (SOCKS5 / HTTP)?" "n"; then
  if ask_yn "   添加 SOCKS5 落地?" "y"; then
    ask "   SOCKS5 地址" "" SOCKS_ADDR
    ask "   SOCKS5 端口" "1080" SOCKS_PORT
    ask "   SOCKS5 用户名(无密码直接回车)" "" SOCKS_USER
    [[ -n "${SOCKS_USER}" ]] && ask "   SOCKS5 密码" "" SOCKS_PASS
    [[ -n "${SOCKS_ADDR}" && -n "${SOCKS_PORT}" ]] && HAS_LUODI=1
  fi
  if ask_yn "   再添加 HTTP 落地 (自动 Least ping 故障转移)?" "n"; then
    ask "   HTTP 地址" "${SOCKS_ADDR}" HTTP_ADDR
    ask "   HTTP 端口" "8080" HTTP_PORT
    ask "   HTTP 用户名(无密码直接回车)" "${SOCKS_USER}" HTTP_USER
    [[ -n "${HTTP_USER}" ]] && ask "   HTTP 密码" "${SOCKS_PASS}" HTTP_PASS
    [[ -n "${HTTP_ADDR}" && -n "${HTTP_PORT}" ]] && HAS_LUODI=1
  fi
  if [[ "${HAS_LUODI}" -eq 1 ]]; then
    ask_yn "   落地全挂时切回 VPS 本机不断网? (选 n 则断网防泄露IP)" "y" \
      && FALLBACK_TAG="direct" || FALLBACK_TAG="blocked"
  fi
fi

# 问题 5: 自定义节点国家（支持全球所有 2 位 ISO 国家/地区代码；留空则默认按真实入站 IP 自动通过 GeoIP 获取）
_preset_cc="$(normalize_country_code "${COUNTRY_CODE:-}")"
if [[ -n "${_preset_cc}" ]]; then
  _geo_cc="${_preset_cc}"
else
  log "正在通过 GeoIP 自动识别服务器 (${SERVER_IP}) 所在国家..."
  _geo_cc="$(detect_geoip_country "${SERVER_IP}" || true)"
fi
_geo_flag="$(country_to_flag "${_geo_cc}" || true)"
if [[ -n "${_geo_cc}" && -n "${_geo_flag}" ]]; then
  ask "5) 自定义节点国家代码 (全球2位ISO码如 US/JP/CI/BN/AL；直接回车使用 GeoIP 自动识别: ${_geo_flag} ${_geo_cc})" "${_geo_cc}" _cc_input
else
  ask "5) 自定义节点国家代码 (全球2位ISO码如 US/JP/CI/BN/AL；GeoIP 暂未识别，留空使用 🌐)" "" _cc_input
fi
_cc_raw="$(printf '%s' "${_cc_input:-}" | tr '[:lower:]' '[:upper:]' | tr -cd 'A-Z')"
if [[ "${_cc_raw}" == "AUTO" || ( -n "${_geo_cc}" && -z "${_cc_input// /}" ) ]]; then
  _cc_norm="${_geo_cc}"
else
  _cc_norm="$(normalize_country_code "${_cc_input:-}")"
fi
if [[ -n "${_cc_norm}" ]]; then
  COUNTRY_CODE="${_cc_norm}"
  COUNTRY_FLAG="$(country_to_flag "${COUNTRY_CODE}" || true)"
else
  COUNTRY_CODE=""
  COUNTRY_FLAG="🌐"
fi
unset _preset_cc _geo_cc _geo_flag _cc_input _cc_raw _cc_norm

# 自动生成全部随机凭据
PANEL_USER="admin"
PANEL_PASS="$(openssl rand -base64 12 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 14 || date +%s | sha256sum | head -c 14)"
PANEL_PATH="$(openssl rand -hex 6 2>/dev/null || echo "p$(date +%s)")"
SUB_PATH="/$(openssl rand -hex 8 2>/dev/null || echo "s$(date +%s)")/"
VMESS_WS_PATH="/$(openssl rand -hex 6 2>/dev/null || echo "ws")"
HY2_PASS="$(openssl rand -base64 16 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 16)"
TUIC_PASS="$(openssl rand -base64 16 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c 16)"
REALITY_DEST="www.apple.com:443"
REALITY_SNI="www.apple.com"
CLIENT_EMAIL="admin"

_node_type_label="非AI直出 (-NSFC)"
[[ "${HAS_LUODI}" -eq 1 ]] && _node_type_label="AI链式落地"

echo ""
echo "------------------- 自动端口分配预览 -------------------"
echo "  当前入站 IP           : ${SERVER_IP}"
echo "  节点国家 / 类型       : ${COUNTRY_FLAG} ${COUNTRY_CODE:-AUTO} | ${_node_type_label}"
echo "  3X-UI 后台面板 (TCP)  : ${PANEL_PORT}"
echo "  订阅服务端口 (TCP)    : ${SUB_PORT}"
echo "  VLESS-Reality (TCP)   : ${VLESS_PORT}"
echo "  VMess-WS-TLS (TCP)    : ${VMESS_PORT}"
echo "  Trojan-TLS (TCP)      : ${TROJAN_PORT}"
echo "  Hysteria2 (UDP)       : ${HY2_PORT}"
echo "  TUIC v5 (UDP)         : ${TUIC_PORT}"
echo "  域名 / 证书模式       : ${DOMAIN:-自动公网IP证书}"
echo "--------------------------------------------------------"
unset _node_type_label
ask_yn "确认开始全自动部署?" "y" || exit 0
fi

# 修复模式或旧 state 补齐节点国家与国旗（避免顶层使用 local）
if [[ -z "${COUNTRY_FLAG:-}" ]]; then
  if [[ -n "${COUNTRY_CODE:-}" ]]; then
    COUNTRY_CODE="$(normalize_country_code "${COUNTRY_CODE}")"
    COUNTRY_FLAG="$(country_to_flag "${COUNTRY_CODE}" || true)"
  elif [[ -n "${SERVER_IP:-}" ]]; then
    _repair_cc="$(detect_geoip_country "${SERVER_IP}" || true)"
    if [[ -n "${_repair_cc}" ]]; then
      COUNTRY_CODE="${_repair_cc}"
      COUNTRY_FLAG="$(country_to_flag "${COUNTRY_CODE}" || true)"
    fi
    unset _repair_cc
  fi
  COUNTRY_FLAG="${COUNTRY_FLAG:-🌐}"
fi

# ========================= 1. 基础环境与优化 =========================
log "1/7 校验基础依赖、按磁盘余量配置 Swap、开启 BBR 与放行防火墙..."
ensure_base_deps || true

if [[ $(swapon --show 2>/dev/null | wc -l) -eq 0 ]]; then
  _avail_mb="$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
  _swap_mb=0
  if [[ "${_avail_mb:-0}" -ge 3000 ]]; then
    _swap_mb=1024
  elif [[ "${_avail_mb:-0}" -ge 1800 ]]; then
    _swap_mb=512
  elif [[ "${_avail_mb:-0}" -ge 900 ]]; then
    _swap_mb=256
  fi
  if [[ "${_swap_mb}" -gt 0 ]]; then
    log "根分区剩余 ${_avail_mb}MB，安全创建 ${_swap_mb}MB Swap..."
    if (fallocate -l "${_swap_mb}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="${_swap_mb}" status=none) \
      && chmod 600 /swapfile && mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile >/dev/null 2>&1; then
      grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    else
      rm -f /swapfile 2>/dev/null || true
      warn "创建 Swap 失败，已自动清理残余文件并继续安装"
    fi
  else
    warn "根分区仅剩 ${_avail_mb:-?}MB（< 900MB），自动跳过创建 Swap 以免占满磁盘！"
  fi
fi

if ! sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
  printf "net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n" >> /etc/sysctl.conf
  sysctl -p >/dev/null 2>&1 || true
fi

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  for p in "${PANEL_PORT}/tcp" "${SUB_PORT}/tcp" "${VLESS_PORT}/tcp" "${VMESS_PORT}/tcp" "${TROJAN_PORT}/tcp" "${HY2_PORT}/udp" "${TUIC_PORT}/udp" "80/tcp"; do
    ufw allow "${p}" >/dev/null 2>&1 || true
  done
elif command -v firewall-cmd >/dev/null 2>&1 && svc_is_active firewalld; then
  for p in "${PANEL_PORT}/tcp" "${SUB_PORT}/tcp" "${VLESS_PORT}/tcp" "${VMESS_PORT}/tcp" "${TROJAN_PORT}/tcp" "${HY2_PORT}/udp" "${TUIC_PORT}/udp" "80/tcp"; do
    firewall-cmd --permanent --add-port="${p}" >/dev/null 2>&1 || true
  done
  firewall-cmd --reload >/dev/null 2>&1 || true
fi

# 兼容 Rocky / RHEL / Oracle 等镜像：即使 ufw/firewalld 未启用，iptables 也可能默认带 REJECT icmp-host-prohibited
if command -v iptables >/dev/null 2>&1; then
  if iptables -S INPUT 2>/dev/null | grep -qE "(-j (REJECT|DROP)|-P INPUT DROP)"; then
    for tp in "${PANEL_PORT}" "${SUB_PORT}" "${VLESS_PORT}" "${VMESS_PORT}" "${TROJAN_PORT}" 80; do
      iptables -C INPUT -p tcp --dport "${tp}" -j ACCEPT >/dev/null 2>&1 || \
        iptables -I INPUT -p tcp --dport "${tp}" -j ACCEPT >/dev/null 2>&1 || true
    done
    for up in "${HY2_PORT}" "${TUIC_PORT}"; do
      iptables -C INPUT -p udp --dport "${up}" -j ACCEPT >/dev/null 2>&1 || \
        iptables -I INPUT -p udp --dport "${up}" -j ACCEPT >/dev/null 2>&1 || true
    done
    if command -v netfilter-persistent >/dev/null 2>&1; then
      netfilter-persistent save >/dev/null 2>&1 || true
    elif [[ -d /etc/sysconfig ]] && command -v iptables-save >/dev/null 2>&1; then
      iptables-save > /etc/sysconfig/iptables 2>/dev/null || true
    fi
    log "检测到 iptables 拦截规则，已自动前置放行全部面板与五协议端口"
  fi
fi

SHARE_HOST="${DOMAIN:-${SERVER_IP}}"

# ========================= 1.5 Cloudflare 自动添加/更新灰云 DNS =========================
if [[ "${REPAIR_MODE}" -eq 0 && -n "${DOMAIN}" && -n "${CF_TOKEN}" ]]; then
  log "正在通过 Cloudflare API 自动配置灰云 A 记录: ${DOMAIN} -> ${SERVER_IP} ..."
  CF_ZONE_ID=""
  TRY_ZONE="${DOMAIN}"
  while [[ "${TRY_ZONE}" == *.* ]]; do
    ZRES="$(curl -s --max-time 10 -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
      "https://api.cloudflare.com/client/v4/zones?name=${TRY_ZONE}")"
    CF_ZONE_ID="$(echo "${ZRES}" | jq -r '.result[0].id // empty' 2>/dev/null || true)"
    [[ -n "${CF_ZONE_ID}" ]] && break
    TRY_ZONE="${TRY_ZONE#*.}"
  done

  if [[ -n "${CF_ZONE_ID}" ]]; then
    REC_RES="$(curl -s --max-time 10 -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
      "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records?type=A&name=${DOMAIN}")"
    REC_ID="$(echo "${REC_RES}" | jq -r '.result[0].id // empty' 2>/dev/null || true)"
    DNS_BODY="$(jq -nc --arg name "${DOMAIN}" --arg ip "${SERVER_IP}" '{type:"A",name:$name,content:$ip,ttl:1,proxied:false}')"

    if [[ -n "${REC_ID}" ]]; then
      UP_RES="$(curl -s --max-time 10 -X PUT -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
        -d "${DNS_BODY}" "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records/${REC_ID}")"
    else
      UP_RES="$(curl -s --max-time 10 -X POST -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json" \
        -d "${DNS_BODY}" "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records")"
    fi

    if echo "${UP_RES}" | jq -e '.success == true' >/dev/null 2>&1; then
      log "Cloudflare 灰云解析成功: ${DOMAIN} -> ${SERVER_IP}"
      sleep 3
    else
      warn "Cloudflare 解析写入失败，请检查 Token 权限: $(echo "${UP_RES}" | jq -c '.errors // .')"
    fi
  else
    warn "未在 Cloudflare 找到 ${DOMAIN} 对应的根域名 Zone，请检查 Token 权限或域名拼写"
  fi
fi

# ========================= 2. 自动申请域名 / IP 证书 =========================
log "2/7 检查 / 申请 SSL 证书 (${SHARE_HOST})..."
CERT_DIR="/root/cert/${SHARE_HOST}"
CERT_FILE="${CERT_DIR}/fullchain.pem"
KEY_FILE="${CERT_DIR}/privkey.pem"
mkdir -p "${CERT_DIR}"

CERT_TRUSTED=0
if [[ "${REPAIR_MODE}" -eq 1 && -s "${CERT_FILE}" && -s "${KEY_FILE}" ]]; then
  if openssl x509 -in "${CERT_FILE}" -noout -issuer 2>/dev/null | grep -qiE "Let's Encrypt|ZeroSSL|Google Trust|DigiCert|Sectigo|R[0-9]+|E[0-9]+"; then
    CERT_TRUSTED=1
  fi
  log "  ✓ 检测到已有 SSL 证书，跳过重新签发: ${CERT_FILE} (信任CA=${CERT_TRUSTED})"
else
if [[ ! -f /root/.acme.sh/acme.sh ]]; then
  _acme_ok=0
  if [[ -n "${DOMAIN}" ]]; then
    curl -fsSL --max-time 20 https://get.acme.sh | sh -s email="admin@${DOMAIN}" >/dev/null 2>&1 && _acme_ok=1 || true
  else
    curl -fsSL --max-time 20 https://get.acme.sh | sh >/dev/null 2>&1 && _acme_ok=1 || true
  fi
  if [[ "$_acme_ok" -ne 1 ]]; then
    warn "get.acme.sh 拉取失败，改从 GitHub/加速镜像安装 acme.sh..."
    _tmp_acme="/tmp/acme-inst.$$.sh"
    if download_script_resilient "$_tmp_acme" "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"; then
      if [[ -n "${DOMAIN}" ]]; then
        sh "$_tmp_acme" --install-online -m "admin@${DOMAIN}" >/dev/null 2>&1 || true
      else
        sh "$_tmp_acme" --install-online >/dev/null 2>&1 || true
      fi
      rm -f "$_tmp_acme"
    fi
  fi
fi
if [[ -f /root/.acme.sh/account.conf ]] && grep -qE "ACCOUNT_EMAIL=.*(localhost|localdomain|example\.com|\.invalid|@local)" /root/.acme.sh/account.conf 2>/dev/null; then
  sed -i '/^ACCOUNT_EMAIL=/d' /root/.acme.sh/account.conf
  [[ -n "${DOMAIN}" ]] && echo "ACCOUNT_EMAIL='admin@${DOMAIN}'" >> /root/.acme.sh/account.conf
  _ca_dir="/root/.acme.sh/ca/acme-v02.api.letsencrypt.org/directory"
  if [[ -f "${_ca_dir}/ca.conf" ]] && ! grep -q "ACCOUNT_URL=" "${_ca_dir}/ca.conf" 2>/dev/null; then
    rm -f "${_ca_dir}/ca.conf" "${_ca_dir}/account.json" 2>/dev/null || true
  fi
fi
/root/.acme.sh/acme.sh --set-default-ca --server letsencrypt >/dev/null 2>&1 || true

# 优先: 有域名 + CF_TOKEN 时走 Cloudflare DNS-01 验证 (不依赖 80 端口，NAT 机也能拿正规证书!)
if [[ -n "${DOMAIN}" && -n "${CF_TOKEN}" ]]; then
  export CF_Token="${CF_TOKEN}"
  if /root/.acme.sh/acme.sh --issue --dns dns_cf -d "${DOMAIN}" --force >/dev/null 2>&1; then
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" \
      --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
      --reloadcmd "x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || rc-service x-ui restart >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
    [[ -s "${CERT_FILE}" && -s "${KEY_FILE}" ]] && CERT_TRUSTED=1 && log "域名 Let's Encrypt 证书申请成功 (Cloudflare DNS-01): ${CERT_FILE}"
  fi
fi

# 其次: 独立 IP 机走 80 端口 standalone 验证（先检测 80 端口是否已被占用以免白等超时）
if [[ "${CERT_TRUSTED}" -eq 0 && "${IS_NAT}" -eq 0 ]]; then
  if is_port_busy tcp 80; then
    warn "80 端口已被其他服务占用，跳过 HTTP-80 验证并走自签 ECC 证书兜底。"
  elif [[ -n "${DOMAIN}" ]]; then
    if /root/.acme.sh/acme.sh --issue -d "${DOMAIN}" --standalone --force >/dev/null 2>&1; then
      /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" \
        --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
        --reloadcmd "x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || rc-service x-ui restart >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
      [[ -s "${CERT_FILE}" && -s "${KEY_FILE}" ]] && CERT_TRUSTED=1 && log "域名 Let's Encrypt 证书申请成功 (HTTP-80): ${CERT_FILE}"
    fi
  else
    if /root/.acme.sh/acme.sh --issue -d "${SERVER_IP}" --standalone --certificate-profile shortlived --force >/dev/null 2>&1; then
      /root/.acme.sh/acme.sh --install-cert -d "${SERVER_IP}" \
        --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
        --reloadcmd "x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || rc-service x-ui restart >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
      [[ -s "${CERT_FILE}" && -s "${KEY_FILE}" ]] && CERT_TRUSTED=1 && log "公网 IP 免费 CA 证书申请成功: ${CERT_FILE}"
    fi
  fi
fi

if [[ "${CERT_TRUSTED}" -eq 0 ]]; then
  warn "公网 80 端口验证不可用(如 NAT 机或未解析完成)，自动签发 10 年期 ECC 证书兜底..."
  SAN_VAL="IP:${SERVER_IP}"
  [[ -n "${DOMAIN}" ]] && SAN_VAL="DNS:${DOMAIN},IP:${SERVER_IP}"
  openssl ecparam -name prime256v1 -genkey -noout -out "${KEY_FILE}" >/dev/null 2>&1
  openssl req -new -x509 -days 3650 -key "${KEY_FILE}" -out "${CERT_FILE}" \
    -subj "/CN=${SHARE_HOST}" \
    -addext "subjectAltName=${SAN_VAL}" >/dev/null 2>&1
  log "已生成自签名 ECC 证书 (${SAN_VAL})"
fi
fi

INSECURE_FLAG=1
[[ "${CERT_TRUSTED}" -eq 1 ]] && INSECURE_FLAG=0

# ========================= 3. 安装与初始化 3X-UI =========================
# 安全去除官方预编译二进制中的赞助商广告源（等长字节替换，保留原版备份）
strip_xui_panel_ads() {
  local bin="/usr/local/x-ui/x-ui"
  [[ -x "${bin}" ]] || return 0
  if ! grep -qaE "MHSanaei/sponsors|sponsors\.sanaei\.dev" "${bin}" 2>/dev/null; then
    return 0
  fi

  local bak="${bin}.orig.bak"
  local tmp="${bin}.patched.$$"
  [[ -f "${bak}" ]] || { cp -f "${bin}" "${bak}" && chmod 755 "${bak}"; }

  local patched=0
  if command -v python3 >/dev/null 2>&1; then
    patched="$(python3 - "${bin}" "${tmp}" <<'PY' || true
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
cnt = 0
for old in urls:
    rep = (b"http://127.0.0.1:9/noads-" + b"0" * len(old))[:len(old)]
    if len(old) == len(rep) and old in data:
        cnt += data.count(old)
        data = data.replace(old, rep)
with open(dst, "wb") as f:
    f.write(data)
print(cnt)
PY
)"
  elif command -v perl >/dev/null 2>&1; then
    patched="$(perl -e '
      use strict; use warnings;
      my ($src, $dst) = @ARGV;
      open my $in, "<:raw", $src or exit 1;
      local $/; my $data = <$in>;
      close $in;
      my @urls = (
        "https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/sponsors.json",
        "https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/logos/",
        "https://sponsors.sanaei.dev/3X/sponsors.json",
        "https://sponsors.sanaei.dev/3X/logos/",
      );
      my $cnt = 0;
      for my $old (@urls) {
        my $len = length($old);
        my $rep = substr("http://127.0.0.1:9/noads-" . ("0" x $len), 0, $len);
        my $n = ($data =~ s/\Q$old\E/$rep/g);
        $cnt += $n if $n;
      }
      open my $out, ">:raw", $dst or exit 1;
      print {$out} $data;
      close $out;
      print $cnt;
    ' "${bin}" "${tmp}" 2>/dev/null || echo 0)"
  else
    warn "未检测到 python3 或 perl，跳过自动去广告"
    return 0
  fi

  if [[ -n "${patched}" && "${patched}" -gt 0 && -f "${tmp}" ]]; then
    chmod 755 "${tmp}"
    if "${tmp}" -v >/dev/null 2>&1; then
      mv -f "${tmp}" "${bin}"
      log "已自动去除面板登录页与页首顶部广告 (${patched} 处，原版已备份至 ${bak})"
      return 0
    fi
  fi
  rm -f "${tmp}" 2>/dev/null || true
}

log "3/7 检查 / 安装 3X-UI..."
if ! command -v x-ui >/dev/null 2>&1; then
  _tmp_inst="/tmp/xui-install.$$.sh"
  download_script_resilient "$_tmp_inst" "${INSTALL_SCRIPT_URL}" "${UPSTREAM_INSTALL_URL}" || err "所有 3X-UI 安装脚本源均不可达"
  _gh_mir="$(pick_gh_mirror_if_needed)"
  if [[ -n "${_gh_mir}" ]]; then
    warn "直连 github.com 受限，已自动切换加速镜像完成面板下载: ${_gh_mir}"
    sed -i "s|https://github.com/MHSanaei/3x-ui|${_gh_mir}/https://github.com/MHSanaei/3x-ui|g; s|https://raw.githubusercontent.com/MHSanaei/3x-ui|${_gh_mir}/https://raw.githubusercontent.com/MHSanaei/3x-ui|g" "$_tmp_inst"
  fi
  XUI_NONINTERACTIVE=1 bash "$_tmp_inst" || true
  rm -f "$_tmp_inst"
fi
command -v x-ui >/dev/null 2>&1 || err "3X-UI 安装失败"
strip_xui_panel_ads || true

if [[ "${REPAIR_MODE}" -eq 1 ]]; then
  # 补齐模式：不覆盖已有账号密码与路径，仅获取 CLI Admin API Token
  SETTING_OUT="$(/usr/local/x-ui/x-ui setting -getApiToken -tokenName "auto-deploy" -tokenScope "admin" 2>&1 || true)"
  API_TOKEN="$(echo "${SETTING_OUT}" | awk -F': ' '/^apiToken:/{print $2}' | tail -n 1 | tr -d ' \r\n')"
  if [[ -z "${API_TOKEN}" && -f /etc/x-ui/install-result.env ]]; then
    API_TOKEN="$( (source /etc/x-ui/install-result.env && printf '%s' "${XUI_API_TOKEN:-}") 2>/dev/null || true )"
  fi
  svc_restart x-ui || true
  sleep 2
else
  # 全装模式：先停止服务再写配置并签发 CLI Admin API Token（避免 SQLite 锁竞争，适配 3X-UI v3.12+）
  svc_stop x-ui >/dev/null 2>&1 || true
  SETTING_OUT="$(/usr/local/x-ui/x-ui setting \
    -username "${PANEL_USER}" -password "${PANEL_PASS}" \
    -port "${PANEL_PORT}" -webBasePath "${PANEL_PATH}" \
    -resetTwoFactor -getApiToken -tokenName "auto-deploy" -tokenScope "admin" 2>&1 || true)"
  API_TOKEN="$(echo "${SETTING_OUT}" | awk -F': ' '/^apiToken:/{print $2}' | tail -n 1 | tr -d ' \r\n')"
  if [[ -z "${API_TOKEN}" && -f /etc/x-ui/install-result.env ]]; then
    API_TOKEN="$( (source /etc/x-ui/install-result.env && printf '%s' "${XUI_API_TOKEN:-}") 2>/dev/null || true )"
  fi
  svc_restart x-ui || true
  sleep 2
fi

# ========================= 4. 生成 Reality 密钥与 UUID =========================
log "4/7 检查 / 生成 Reality 密钥对与用户凭据..."
XRAY_BIN="$(find /usr/local/x-ui/bin -maxdepth 1 -type f -name 'xray-linux-*' | head -n 1)"
[[ -x "${XRAY_BIN}" ]] || err "未找到 Xray 可执行文件"

if [[ "${REPAIR_MODE}" -eq 0 || -z "${PRIVATE_KEY:-}" || -z "${PUBLIC_KEY:-}" ]]; then
  KEY_OUT="$("${XRAY_BIN}" x25519)"
  PRIVATE_KEY="$(echo "${KEY_OUT}" | awk -F': ' '/Private[Kk]ey|Private key/{print $2}' | tr -d ' \r\n')"
  PUBLIC_KEY="$(echo "${KEY_OUT}"  | awk -F': ' '/Public key|Password/{print $2}' | tr -d ' \r\n')"
fi
# 多级兜底生成标准小写 UUID v4（依次尝试 uuidgen / 内核 proc / xray uuid / python3 / openssl）
gen_uuid() {
  local out=""
  if command -v uuidgen >/dev/null 2>&1; then
    out="$(uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  fi
  if [[ -z "$out" && -r /proc/sys/kernel/random/uuid ]]; then
    out="$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  fi
  if [[ -z "$out" && -n "${XRAY_BIN:-}" && -x "${XRAY_BIN}" ]]; then
    out="$("${XRAY_BIN}" uuid 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  fi
  if [[ -z "$out" ]] && command -v python3 >/dev/null 2>&1; then
    out="$(python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null || true)"
  fi
  if [[ -z "$out" ]]; then
    local h
    h="$(openssl rand -hex 16 2>/dev/null || date +%s%N | sha256sum | head -c 32)"
    out="${h:0:8}-${h:8:4}-4${h:13:3}-8${h:17:3}-${h:20:12}"
  fi
  echo "$out"
}

if [[ "${REPAIR_MODE}" -eq 0 || -z "${SHORT_ID:-}" ]]; then SHORT_ID="$(openssl rand -hex 8)"; fi
if [[ "${REPAIR_MODE}" -eq 0 || -z "${CLIENT_UUID:-}" ]]; then CLIENT_UUID="$(gen_uuid)"; fi
if [[ "${REPAIR_MODE}" -eq 0 || -z "${SUB_ID:-}" ]]; then SUB_ID="$(openssl rand -hex 8)"; fi

# ========================= 5. 3X-UI API 原生创建四协议入站 =========================
log "5/7 通过 3X-UI 原生 API 创建四协议入站 (VLESS / VMess / Hysteria2 / TUIC)..."
COOKIE_JAR="$(mktemp)"
trap 'rm -f "${COOKIE_JAR}"' EXIT

BASE_URL=""
AUTH_MODE=""
CSRF_TOKEN=""
LOGIN_RES=""

# 兼容 3X-UI v3.12+ (Bearer API Token 优先 + CSRF Token Session 登录兜底)，最多重试等待 15 秒
for _attempt in {1..15}; do
  for TRY_SCHEME in http https; do
    TRY_URL="${TRY_SCHEME}://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"

    # 方式 A: Bearer API Token 直连（免 CSRF、免登录限流）
    if [[ -n "${API_TOKEN}" ]]; then
      PROBE_RES="$(curl -sk --max-time 5 -H "Authorization: Bearer ${API_TOKEN}" "${TRY_URL}/panel/api/inbounds/list" 2>/dev/null || true)"
      if echo "${PROBE_RES}" | jq -e '.success == true' >/dev/null 2>&1; then
        BASE_URL="${TRY_URL}"
        AUTH_MODE="token"
        break 2
      fi
    fi

    # 方式 B: 先取 /csrf-token 再带 X-CSRF-Token POST /login（兼容启用 CSRF 的 Session 模式及旧版）
    CSRF_RES="$(curl -sk --max-time 5 -c "${COOKIE_JAR}" -b "${COOKIE_JAR}" "${TRY_URL}/csrf-token" 2>/dev/null || true)"
    TRY_CSRF="$(echo "${CSRF_RES}" | jq -r '.obj // empty' 2>/dev/null || true)"
    if [[ -n "${TRY_CSRF}" ]]; then
      RES="$(curl -sk --max-time 8 -c "${COOKIE_JAR}" -b "${COOKIE_JAR}" -H "X-CSRF-Token: ${TRY_CSRF}" \
        -X POST "${TRY_URL}/login" --data-urlencode "username=${PANEL_USER}" --data-urlencode "password=${PANEL_PASS}" 2>/dev/null || true)"
    else
      RES="$(curl -sk --max-time 8 -c "${COOKIE_JAR}" -b "${COOKIE_JAR}" \
        -X POST "${TRY_URL}/login" --data-urlencode "username=${PANEL_USER}" --data-urlencode "password=${PANEL_PASS}" 2>/dev/null || true)"
    fi
    [[ -n "${RES}" ]] && LOGIN_RES="${RES}"
    if echo "${RES}" | jq -e '.success == true' >/dev/null 2>&1; then
      BASE_URL="${TRY_URL}"
      AUTH_MODE="session"
      # 登录后 Session 刷新会轮换 CSRF Token，重新获取最新 Token 供后续写接口使用
      CSRF_RES2="$(curl -sk --max-time 5 -c "${COOKIE_JAR}" -b "${COOKIE_JAR}" "${BASE_URL}/csrf-token" 2>/dev/null || true)"
      CSRF_TOKEN="$(echo "${CSRF_RES2}" | jq -r '.obj // empty' 2>/dev/null || echo "${TRY_CSRF}")"
      break 2
    fi
  done
  sleep 1
done
[[ -n "${BASE_URL}" ]] || err "面板 API 鉴权失败 (已尝试 http/https 与 API Token/CSRF): ${LOGIN_RES}"

panel_api() {
  local method="$1" path="$2"
  shift 2
  if [[ "${AUTH_MODE}" == "token" ]]; then
    curl -sk --max-time 15 -X "${method}" -H "Authorization: Bearer ${API_TOKEN}" "$@" "${BASE_URL}${path}"
  elif [[ -n "${CSRF_TOKEN}" ]]; then
    curl -sk --max-time 15 -b "${COOKIE_JAR}" -c "${COOKIE_JAR}" -X "${method}" -H "X-CSRF-Token: ${CSRF_TOKEN}" "$@" "${BASE_URL}${path}"
  else
    curl -sk --max-time 15 -b "${COOKIE_JAR}" -c "${COOKIE_JAR}" -X "${method}" "$@" "${BASE_URL}${path}"
  fi
}

# 获取现有入站列表：全装模式清理同端口旧入站；补齐模式保留已有入站，仅补建缺失入站
EXISTING_INBOUNDS="$(panel_api GET "/panel/api/inbounds/list" 2>/dev/null || true)"
cleanup_existing_inbound() {
  local proto="$1" port="$2" old_ids id
  old_ids="$(echo "${EXISTING_INBOUNDS}" | jq -r --arg pr "${proto}" --argjson po "${port}" \
    '.obj[]? | select(.protocol == $pr and .port == $po) | .id' 2>/dev/null || true)"
  for id in ${old_ids}; do
    panel_api POST "/panel/api/inbounds/del/${id}" >/dev/null 2>&1 || true
  done
}
# 补齐旧 state 中可能缺失的 TROJAN_PORT，并按域名 A 记录前缀生成入站名称前缀
if [[ -z "${TROJAN_PORT:-}" ]]; then
  if [[ "${IS_NAT:-0}" -eq 1 && -n "${NAT_BASE_PORT:-}" ]]; then
    TROJAN_PORT=$((NAT_BASE_PORT + 6))
  else
    TROJAN_PORT=2083
  fi
fi
FLAG_PREFIX=""
if [[ -n "${COUNTRY_FLAG:-}" ]]; then
  FLAG_PREFIX="${COUNTRY_FLAG} "
fi
NODE_PREFIX=""
if [[ -n "${DOMAIN:-}" ]]; then
  NODE_PREFIX="${DOMAIN%%.*}-"
fi
# 带链式落地 IP 为 AI 节点；无落地 IP 为非 AI 节点，按客户端规则统一追加 -NSFC 后缀
AI_SUFFIX="-NSFC"
if [[ "${HAS_LUODI:-0}" -eq 1 ]]; then
  AI_SUFFIX=""
fi
REMARK_VLESS="${FLAG_PREFIX}${NODE_PREFIX}vless+reality+tls${AI_SUFFIX}"
REMARK_VMESS="${FLAG_PREFIX}${NODE_PREFIX}vmess+ws+tls${AI_SUFFIX}"
REMARK_TROJAN="${FLAG_PREFIX}${NODE_PREFIX}trojan+tls${AI_SUFFIX}"
REMARK_HY2="${FLAG_PREFIX}${NODE_PREFIX}hysteria2${AI_SUFFIX}"
REMARK_TUIC="${FLAG_PREFIX}${NODE_PREFIX}tuic-v5${AI_SUFFIX}"

if [[ "${REPAIR_MODE}" -eq 0 ]]; then
  cleanup_existing_inbound "vless"    "${VLESS_PORT}"
  cleanup_existing_inbound "vmess"    "${VMESS_PORT}"
  cleanup_existing_inbound "trojan"   "${TROJAN_PORT}"
  cleanup_existing_inbound "hysteria" "${HY2_PORT}"
  cleanup_existing_inbound "tuic"     "${TUIC_PORT}"
fi

SNIFFING_JSON='{"enabled":true,"destOverride":["http","tls","quic","fakedns"],"metadataOnly":false,"routeOnly":false}'
ALL_INBOUND_TAGS='[]'
ALL_INBOUND_IDS='[]'
NEED_RESTART=0

ensure_inbound() {
  local proto="$1" name="$2" payload="$3" fallback_tag="$4"
  local exist_id exist_tag res tag id
  if [[ "${REPAIR_MODE}" -eq 1 ]]; then
    exist_id="$(echo "${EXISTING_INBOUNDS}" | jq -r --arg pr "${proto}" '.obj[]? | select(.protocol == $pr) | .id' 2>/dev/null | head -n 1 || true)"
    if [[ "${exist_id}" =~ ^[0-9]+$ ]]; then
      exist_tag="$(echo "${EXISTING_INBOUNDS}" | jq -r --argjson id "${exist_id}" '.obj[]? | select(.id == $id) | .tag // empty' 2>/dev/null | head -n 1 || true)"
      [[ -z "${exist_tag}" ]] && exist_tag="${fallback_tag}"
      ALL_INBOUND_TAGS="$(echo "${ALL_INBOUND_TAGS}" | jq --arg t "${exist_tag}" '. + [$t]')"
      ALL_INBOUND_IDS="$(echo "${ALL_INBOUND_IDS}" | jq --argjson id "${exist_id}" '. + [$id]')"
      log "  ✓ 已存在入站: ${name} (ID: ${exist_id}, Tag: ${exist_tag})，跳过"
      return 0
    fi
  fi
  res="$(panel_api POST "/panel/api/inbounds/add" -H "Content-Type: application/json" -d "${payload}")"
  if echo "${res}" | jq -e '.success == true' >/dev/null 2>&1; then
    tag="$(echo "${res}" | jq -r '.obj.tag // empty' 2>/dev/null || true)"
    id="$(echo "${res}" | jq -r '.obj.id // empty' 2>/dev/null || true)"
    [[ -z "${tag}" ]] && tag="${fallback_tag}"
    ALL_INBOUND_TAGS="$(echo "${ALL_INBOUND_TAGS}" | jq --arg t "${tag}" '. + [$t]')"
    [[ "${id}" =~ ^[0-9]+$ ]] && ALL_INBOUND_IDS="$(echo "${ALL_INBOUND_IDS}" | jq --argjson id "${id}" '. + [$id]')"
    NEED_RESTART=1
    log "  ✓ 已创建入站: ${name} (ID: ${id:-?}, Tag: ${tag})"
  else
    warn "  ✗ 创建 ${name} 返回异常: ${res}"
  fi
}

# 5.1 VLESS + Vision + REALITY (TCP)
VLESS_SETTINGS='{"clients":[],"decryption":"none","fallbacks":[]}'
VLESS_STREAM="$(jq -nc --arg dest "${REALITY_DEST}" --arg sni "${REALITY_SNI}" --arg priv "${PRIVATE_KEY}" --arg pub "${PUBLIC_KEY}" --arg sid "${SHORT_ID}" \
  '{network:"tcp",security:"reality",externalProxy:[],realitySettings:{show:false,xver:0,dest:$dest,target:$dest,serverNames:[$sni],privateKey:$priv,minClientVer:"",maxClientVer:"",maxTimediff:0,shortIds:[$sid],settings:{publicKey:$pub,fingerprint:"chrome",serverName:"",spiderX:"/"}},tcpSettings:{acceptProxyProtocol:false,header:{type:"none"}}}')"
ensure_inbound "vless" "${REMARK_VLESS}" "$(jq -nc --arg r "${REMARK_VLESS}" --argjson port "${VLESS_PORT}" --arg s "${VLESS_SETTINGS}" --arg st "${VLESS_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:$r,enable:true,expiryTime:0,listen:"",port:$port,protocol:"vless",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${VLESS_PORT}"

# 5.2 VMess + WS + TLS (TCP)
VMESS_SETTINGS='{"clients":[]}'
VMESS_STREAM="$(jq -nc --arg path "${VMESS_WS_PATH}" --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"ws",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["http/1.1"],settings:{allowInsecure:($insec==1),fingerprint:"chrome"}},wsSettings:{acceptProxyProtocol:false,path:$path,host:$host,headers:{}}}')"
ensure_inbound "vmess" "${REMARK_VMESS}" "$(jq -nc --arg r "${REMARK_VMESS}" --argjson port "${VMESS_PORT}" --arg s "${VMESS_SETTINGS}" --arg st "${VMESS_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:$r,enable:true,expiryTime:0,listen:"",port:$port,protocol:"vmess",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${VMESS_PORT}"

# 5.3 Trojan + TLS (TCP)
TROJAN_SETTINGS='{"clients":[],"fallbacks":[]}'
TROJAN_STREAM="$(jq -nc --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"tcp",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["h2","http/1.1"],settings:{allowInsecure:($insec==1),fingerprint:"chrome"}},tcpSettings:{acceptProxyProtocol:false,header:{type:"none"}}}')"
ensure_inbound "trojan" "${REMARK_TROJAN}" "$(jq -nc --arg r "${REMARK_TROJAN}" --argjson port "${TROJAN_PORT}" --arg s "${TROJAN_SETTINGS}" --arg st "${TROJAN_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:$r,enable:true,expiryTime:0,listen:"",port:$port,protocol:"trojan",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${TROJAN_PORT}"

# 5.4 Hysteria2 (UDP, 3X-UI v3 / Xray 26.x 原生协议，显式指定 version:2)
HY2_SETTINGS='{"version":2,"clients":[]}'
HY2_STREAM="$(jq -nc --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"hysteria",security:"tls",externalProxy:[],hysteriaSettings:{version:2},tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["h3"],settings:{allowInsecure:($insec==1)}}}')"
ensure_inbound "hysteria" "${REMARK_HY2}" "$(jq -nc --arg r "${REMARK_HY2}" --argjson port "${HY2_PORT}" --arg s "${HY2_SETTINGS}" --arg st "${HY2_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:$r,enable:true,expiryTime:0,listen:"",port:$port,protocol:"hysteria",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${HY2_PORT}"

# 5.5 TUIC v5 (UDP, 3X-UI v3 内置原生 QUIC 引擎: settings 需携带 certificate / private_key / sni)
TUIC_SETTINGS="$(jq -nc --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --arg host "${SHARE_HOST}" \
  '{certificate:$cert,private_key:$key,congestion_control:"bbr",alpn:["h3"],udp_relay_mode:"native",zero_rtt_handshake:true,sni:$host,clients:[]}')"
TUIC_STREAM="$(jq -nc --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"tuic",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["h3"],settings:{allowInsecure:($insec==1)}}}')"
ensure_inbound "tuic" "${REMARK_TUIC}" "$(jq -nc --arg r "${REMARK_TUIC}" --argjson port "${TUIC_PORT}" --arg s "${TUIC_SETTINGS}" --arg st "${TUIC_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:$r,enable:true,expiryTime:0,listen:"",port:$port,protocol:"tuic",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${TUIC_PORT}"

# 5.6 检查 / 创建唯一默认客户端 admin（无期限、无流量上限，同时关联全部 5 个入站）
ADMIN_EXIST=0
if [[ "${REPAIR_MODE}" -eq 1 ]]; then
  ADMIN_CHECK="$(panel_api GET "/panel/api/clients/get/${CLIENT_EMAIL}" 2>/dev/null || true)"
  if echo "${ADMIN_CHECK}" | jq -e '.success == true and .obj != null' >/dev/null 2>&1; then
    ADMIN_EXIST=1
    ATTACH_RES="$(panel_api POST "/panel/api/clients/${CLIENT_EMAIL}/attach" -H "Content-Type: application/json" \
      -d "$(jq -nc --argjson ids "${ALL_INBOUND_IDS}" '{inboundIds:$ids}')" 2>/dev/null || true)"
    NEED_RESTART=1
    log "  ✓ 已存在客户端 ${CLIENT_EMAIL}，已确认并补齐全部 5 个入站关联"
  fi
fi

if [[ "${ADMIN_EXIST}" -eq 0 ]]; then
  [[ "${REPAIR_MODE}" -eq 0 ]] && panel_api POST "/panel/api/clients/del/${CLIENT_EMAIL}" >/dev/null 2>&1 || true
  CLIENT_PAYLOAD="$(jq -nc \
    --arg email "${CLIENT_EMAIL}" --arg uuid "${CLIENT_UUID}" \
    --arg hy2pw "${HY2_PASS}" --arg tuicpw "${TUIC_PASS}" --arg subId "${SUB_ID}" \
    --argjson ids "${ALL_INBOUND_IDS}" \
    '{
      client: {
        email: $email,
        id: $uuid,
        password: $tuicpw,
        auth: $hy2pw,
        flow: "xtls-rprx-vision",
        subId: $subId,
        enable: true,
        limitIp: 0,
        totalGB: 0,
        expiryTime: 0,
        tgId: 0,
        reset: 0
      },
      inboundIds: $ids
    }')"
  CLIENT_RES="$(panel_api POST "/panel/api/clients/add" -H "Content-Type: application/json" -d "${CLIENT_PAYLOAD}")"
  if echo "${CLIENT_RES}" | jq -e '.success == true' >/dev/null 2>&1; then
    NEED_RESTART=1
    log "  ✓ 已创建唯一默认客户端: ${CLIENT_EMAIL} (无期限/无流量上限，已关联全部 4 个入站)"
  else
    warn "  ✗ 创建默认客户端 ${CLIENT_EMAIL} 返回异常: ${CLIENT_RES}"
  fi
fi

# ========================= 6. 配置后台 HTTPS + 订阅页 + 路由/落地 =========================
log "6/7 检查 / 配置后台 HTTPS、订阅页、客户端分流规则与服务端防断网路由..."
SETTING_API_PREFIX="/panel/api/setting"
ALL_SETTINGS="$(panel_api POST "/panel/api/setting/all" 2>/dev/null || true)"
if ! echo "${ALL_SETTINGS}" | jq -e '.success == true' >/dev/null 2>&1; then
  SETTING_API_PREFIX="/panel/setting"
  ALL_SETTINGS="$(panel_api POST "/panel/setting/all" 2>/dev/null || true)"
fi
CUR_OBJ="$(echo "${ALL_SETTINGS}" | jq '.obj')"

SKIP_PANEL_UPDATE=0
if [[ "${REPAIR_MODE}" -eq 1 ]]; then
  CUR_SUB_EN="$(echo "${CUR_OBJ}" | jq -r '.subEnable // false')"
  CUR_CERT_F="$(echo "${CUR_OBJ}" | jq -r '.webCertFile // empty')"
  if [[ "${CUR_SUB_EN}" == "true" && -n "${CUR_CERT_F}" ]]; then
    SKIP_PANEL_UPDATE=1
    log "  ✓ 面板 HTTPS、订阅与 Xray 路由已配置，补齐模式保持不动（防止覆盖手动分流规则）"
  fi
fi

if [[ "${SKIP_PANEL_UPDATE}" -eq 0 ]]; then

# 3X-UI v3.12+ 将 Xray 模板拆分至 /panel/api/xray/，优先从新接口读取，兼容旧版 xrayTemplateConfig
XRAY_API_MODE="v3"
XRAY_RES="$(panel_api POST "/panel/api/xray/" 2>/dev/null || true)"
if echo "${XRAY_RES}" | jq -e '.success == true' >/dev/null 2>&1; then
  XRAY_TPL="$(echo "${XRAY_RES}" | jq -r '.obj' | jq -c '.xraySetting')"
else
  XRAY_API_MODE="legacy"
  XRAY_TPL="$(echo "${CUR_OBJ}" | jq -r '.xrayTemplateConfig // empty')"
fi
if [[ -z "${XRAY_TPL}" || "${XRAY_TPL}" == "null" ]]; then
  DEF_XRAY="$(panel_api GET "/panel/api/xray/getDefaultJsonConfig" 2>/dev/null || true)"
  XRAY_TPL="$(echo "${DEF_XRAY}" | jq -r '.obj // empty')"
fi

# 服务端路由严格顺序: api -> geoip:private -> UDP 53(direct防手机断网) -> UDP 443(blocked禁QUIC) -> bittorrent(blocked)
XRAY_TPL="$(echo "${XRAY_TPL}" | jq '
  .outbounds = ((.outbounds // []) | map(select(.tag != "luodi-socks" and .tag != "luodi-http")))
  | .routing.balancers = []
  | .routing.rules = [
    {type:"field", inboundTag:["api"], outboundTag:"api"},
    {type:"field", ip:["geoip:private"], outboundTag:"blocked"},
    {type:"field", network:"udp", port:"53", outboundTag:"direct"},
    {type:"field", network:"udp", port:"443", outboundTag:"blocked"},
    {type:"field", protocol:["bittorrent"], outboundTag:"blocked"}
  ]
')"

BALANCER_SELECTORS='[]'
if [[ -n "${SOCKS_ADDR}" && -n "${SOCKS_PORT}" ]]; then
  BALANCER_SELECTORS="$(echo "${BALANCER_SELECTORS}" | jq '. + ["luodi-socks"]')"
  SOCKS_SRV="$(jq -nc --arg a "${SOCKS_ADDR}" --argjson p "${SOCKS_PORT}" --arg u "${SOCKS_USER}" --arg pw "${SOCKS_PASS}" \
    'if $u != "" then {address:$a, port:$p, users:[{user:$u, pass:$pw}]} else {address:$a, port:$p} end')"
  XRAY_TPL="$(echo "${XRAY_TPL}" | jq --argjson srv "${SOCKS_SRV}" '.outbounds += [{tag:"luodi-socks", protocol:"socks", settings:{servers:[$srv]}}]')"
fi
if [[ -n "${HTTP_ADDR}" && -n "${HTTP_PORT}" ]]; then
  BALANCER_SELECTORS="$(echo "${BALANCER_SELECTORS}" | jq '. + ["luodi-http"]')"
  HTTP_SRV="$(jq -nc --arg a "${HTTP_ADDR}" --argjson p "${HTTP_PORT}" --arg u "${HTTP_USER}" --arg pw "${HTTP_PASS}" \
    'if $u != "" then {address:$a, port:$p, users:[{user:$u, pass:$pw}]} else {address:$a, port:$p} end')"
  XRAY_TPL="$(echo "${XRAY_TPL}" | jq --argjson srv "${HTTP_SRV}" '.outbounds += [{tag:"luodi-http", protocol:"http", settings:{servers:[$srv]}}]')"
fi

if [[ "${HAS_LUODI}" -eq 1 ]]; then
  XRAY_TPL="$(echo "${XRAY_TPL}" | jq \
    --argjson sel "${BALANCER_SELECTORS}" --arg fb "${FALLBACK_TAG}" \
    --argjson inTags "${ALL_INBOUND_TAGS}" \
    '
    .observatory = {subjectSelector:$sel, probeURL:"https://www.gstatic.com/generate_204", probeInterval:"1m", enableConcurrency:true}
    | .routing.balancers = [{tag:"luodi-auto", selector:$sel, fallbackTag:$fb, strategy:{type:"leastPing"}}]
    | .routing.rules += [{type:"field", inboundTag:$inTags, balancerTag:"luodi-auto"}]
    ')"
fi

CLIENT_RULES="$(cat <<'EOF'
AND,((NETWORK,UDP),(DST-PORT,443)),REJECT
DOMAIN-SUFFIX,whatsapp.com,PROXY
DOMAIN-SUFFIX,whatsapp.net,PROXY
DOMAIN-SUFFIX,wa.me,PROXY
DOMAIN-SUFFIX,mesu.apple.com,DIRECT
DOMAIN-SUFFIX,updates.cdn-apple.com,DIRECT
DOMAIN-SUFFIX,updates-http.cdn-apple.com,DIRECT
DOMAIN-SUFFIX,swcdn.apple.com,DIRECT
DOMAIN-SUFFIX,appldnld.apple.com,DIRECT
DOMAIN-SUFFIX,gdmf.apple.com,DIRECT
DOMAIN-SUFFIX,oscdn.apple.com,DIRECT
DOMAIN-SUFFIX,apps.apple.com,DIRECT
DOMAIN-SUFFIX,itunes.apple.com,DIRECT
DOMAIN-SUFFIX,mzstatic.com,DIRECT
DOMAIN-SUFFIX,appstore.com,DIRECT
DOMAIN-SUFFIX,windowsupdate.com,DIRECT
DOMAIN-SUFFIX,update.microsoft.com,DIRECT
DOMAIN-SUFFIX,delivery.mp.microsoft.com,DIRECT
DOMAIN-SUFFIX,download.microsoft.com,DIRECT
DOMAIN-SUFFIX,officecdn.microsoft.com,DIRECT
DOMAIN-SUFFIX,officecdnmac.microsoft.com,DIRECT
DOMAIN-SUFFIX,msftconnecttest.com,DIRECT
DOMAIN-SUFFIX,download.nvidia.com,DIRECT
DOMAIN-SUFFIX,drivers.amd.com,DIRECT
DOMAIN-SUFFIX,downloadmirror.intel.com,DIRECT
DOMAIN-SUFFIX,download.oracle.com,DIRECT
DOMAIN-SUFFIX,javadl.oracle.com,DIRECT
DOMAIN-SUFFIX,sdlc-esd.oracle.com,DIRECT
DOMAIN-SUFFIX,cdn.mysql.com,DIRECT
DOMAIN-SUFFIX,dev.mysql.com,DIRECT
DOMAIN-SUFFIX,python.org,DIRECT
DOMAIN-SUFFIX,pypi.org,DIRECT
DOMAIN-SUFFIX,files.pythonhosted.org,DIRECT
DOMAIN-SUFFIX,repo.anaconda.com,DIRECT
DOMAIN-SUFFIX,efulfillment.autodesk.com,DIRECT
DOMAIN-SUFFIX,up.autodesk.com,DIRECT
DOMAIN-SUFFIX,download.autodesk.com,DIRECT
DOMAIN-SUFFIX,dds.autodesk.com,DIRECT
DOMAIN-SUFFIX,ccmdl.adobe.com,DIRECT
DOMAIN-SUFFIX,ccmdls.adobe.com,DIRECT
DOMAIN-SUFFIX,armmf.adobe.com,DIRECT
DOMAIN-SUFFIX,ardownload2.adobe.com,DIRECT
DOMAIN-SUFFIX,ardownload3.adobe.com,DIRECT
DOMAIN-SUFFIX,update.code.visualstudio.com,DIRECT
DOMAIN-SUFFIX,vscode.download.prss.microsoft.com,DIRECT
DOMAIN-SUFFIX,download.jetbrains.com,DIRECT
DOMAIN-SUFFIX,download-cdn.jetbrains.com,DIRECT
DOMAIN-SUFFIX,steamcontent.com,DIRECT
DOMAIN-SUFFIX,download.epicgames.com,DIRECT
DOMAIN-SUFFIX,fastly-download.epicgames.com,DIRECT
DOMAIN-SUFFIX,dl.playstation.net,DIRECT
DOMAIN-SUFFIX,assets1.xboxlive.com,DIRECT
DOMAIN-SUFFIX,assets2.xboxlive.com,DIRECT
DOMAIN-SUFFIX,xvcf1.xboxlive.com,DIRECT
DOMAIN-SUFFIX,xvcf2.xboxlive.com,DIRECT
DOMAIN-SUFFIX,d4c.nintendo.net,DIRECT
DOMAIN-SUFFIX,icloud.com,PROXY
DOMAIN-SUFFIX,icloud-content.com,PROXY
DOMAIN-SUFFIX,icloud.com.cn,PROXY
DOMAIN-SUFFIX,apple-cloudkit.com,PROXY
GEOSITE,google,PROXY
DOMAIN-SUFFIX,googleapis.com,PROXY
DOMAIN-SUFFIX,gstatic.com,PROXY
DOMAIN-SUFFIX,googlevideo.com,PROXY
DOMAIN-SUFFIX,youtube.com,PROXY
DOMAIN-SUFFIX,youtu.be,PROXY
GEOSITE,private,DIRECT
GEOIP,private,DIRECT
GEOSITE,cn,DIRECT
GEOIP,cn,DIRECT
EOF
)"

IPV4_OVERRIDE=""
[[ "${SERVER_IP}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && IPV4_OVERRIDE="${SERVER_IP}"

UPDATED_OBJ="$(echo "${CUR_OBJ}" | jq \
  --argjson subPort "${SUB_PORT}" --arg subPath "${SUB_PATH}" --arg subDomain "${SHARE_HOST}" \
  --arg xrayTpl "${XRAY_TPL}" --arg rules "${CLIENT_RULES}" \
  --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --arg ipv4 "${IPV4_OVERRIDE}" \
  '
  .subEnable = true | .subPort = $subPort | .subPath = $subPath
  | .subDomain = $subDomain | .subUpdates = 12
  | .webCertFile = $cert | .webKeyFile = $key
  | .subCertFile = $cert | .subKeyFile = $key
  | (if has("subJsonEnable") then .subJsonEnable = true else . end)
  | (if has("subInfoNodeEnable") then .subInfoNodeEnable = true else . end)
  | (if has("subShowInfo") then .subShowInfo = true else . end)
  | (if has("subClashEnable") then .subClashEnable = true else . end)
  | (if has("subClashEnableRouting") then .subClashEnableRouting = true else . end)
  | (if has("subClashRules") then .subClashRules = $rules else . end)
  | (if (has("publicIpv4Override") and $ipv4 != "") then .publicIpv4Override = $ipv4 else . end)
  | (if has("xrayTemplateConfig") then .xrayTemplateConfig = $xrayTpl else . end)
  ')"

SET_RES="$(panel_api POST "${SETTING_API_PREFIX}/update" -H "Content-Type: application/json" -d "${UPDATED_OBJ}")"
if ! echo "${SET_RES}" | jq -e '.success == true' >/dev/null 2>&1; then
  warn "面板设置更新返回异常: ${SET_RES}"
fi

if [[ "${XRAY_API_MODE}" == "v3" && -n "${XRAY_TPL}" ]]; then
  XRAY_UP_RES="$(panel_api POST "/panel/api/xray/update" --data-urlencode "xraySetting=${XRAY_TPL}")"
  if ! echo "${XRAY_UP_RES}" | jq -e '.success == true' >/dev/null 2>&1; then
    warn "Xray 路由模板更新返回异常: ${XRAY_UP_RES}"
  fi
fi
NEED_RESTART=1
fi

if [[ "${NEED_RESTART}" -eq 1 ]]; then
  svc_restart x-ui || true
  sleep 4
fi

save_state

# ========================= 7. 服务与端口自检 + 输出汇总 =========================
log "7/7 执行服务状态与端口监听自检，并保存汇总至 /root/nodes-info.txt ..."

check_svc() {
  if svc_is_active "$1"; then
    echo -e "  \033[1;32m✓\033[0m 服务 $1 运行正常"
  else
    echo -e "  \033[1;31m✗\033[0m 服务 $1 未运行！请查看 journalctl -u $1 或 /var/log/messages 排查"
  fi
}

check_port() {
  local proto="$1" port="$2" name="$3"
  local flag="-tln" _try
  [[ "${proto}" == "udp" ]] && flag="-uln"
  for _try in 1 2 3; do
    if ss "${flag}" 2>/dev/null | grep -qE "[:.]${port}\b"; then
      echo -e "  \033[1;32m✓\033[0m ${name} (${proto^^} ${port}) 监听正常"
      return 0
    fi
    sleep 1
  done
  echo -e "  \033[1;31m✗\033[0m ${name} (${proto^^} ${port}) 未检测到监听"
}

echo ""
echo "---------------------- 部署自检报告 ----------------------"
check_svc "x-ui"
check_port "tcp" "${PANEL_PORT}" "3X-UI 后台面板"
check_port "tcp" "${SUB_PORT}"   "订阅服务"
check_port "tcp" "${VLESS_PORT}"  "${REMARK_VLESS}"
check_port "tcp" "${VMESS_PORT}"  "${REMARK_VMESS}"
check_port "tcp" "${TROJAN_PORT}" "${REMARK_TROJAN}"
check_port "udp" "${HY2_PORT}"    "${REMARK_HY2}"
check_port "udp" "${TUIC_PORT}"   "${REMARK_TUIC}"
echo "----------------------------------------------------------"

VLESS_LINK="vless://${CLIENT_UUID}@${SHARE_HOST}:${VLESS_PORT}?type=tcp&security=reality&pbk=${PUBLIC_KEY}&fp=chrome&sni=${REALITY_SNI}&sid=${SHORT_ID}&spx=%2F&flow=xtls-rprx-vision#$(uri_encode "${REMARK_VLESS}")"
VMESS_B64="$(jq -nc --arg ps "${REMARK_VMESS}" --arg add "${SHARE_HOST}" --arg port "${VMESS_PORT}" --arg id "${CLIENT_UUID}" --arg path "${VMESS_WS_PATH}" --arg host "${SHARE_HOST}" \
  '{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$host,path:$path,tls:"tls",sni:$host,allowInsecure:true}' | (base64 -w 0 2>/dev/null || base64 | tr -d '\r\n'))"
VMESS_LINK="vmess://${VMESS_B64}"
TROJAN_LINK="trojan://${TUIC_PASS}@${SHARE_HOST}:${TROJAN_PORT}?type=tcp&security=tls&sni=${SHARE_HOST}&fp=chrome&allowInsecure=${INSECURE_FLAG}#$(uri_encode "${REMARK_TROJAN}")"
HY2_LINK="hysteria2://${HY2_PASS}@${SHARE_HOST}:${HY2_PORT}?sni=${SHARE_HOST}&insecure=${INSECURE_FLAG}#$(uri_encode "${REMARK_HY2}")"
TUIC_LINK="tuic://${CLIENT_UUID}:${TUIC_PASS}@${SHARE_HOST}:${TUIC_PORT}?congestion_control=bbr&alpn=h3&sni=${SHARE_HOST}&allow_insecure=${INSECURE_FLAG}#$(uri_encode "${REMARK_TUIC}")"

cat > /root/nodes-info.txt <<EOF
==================================================================
  部署完成！(已保存至 /root/nodes-info.txt，随时可 cat 查看)
==================================================================
[3X-UI 后台管理面板 (HTTPS)]
  地址 : https://${SHARE_HOST}:${PANEL_PORT}/${PANEL_PATH}
  账号 : ${PANEL_USER}
  密码 : ${PANEL_PASS}
  证书 : ${CERT_FILE} (信任CA=${CERT_TRUSTED})

[统一 HTTPS 订阅链接 (含五协议 + 完整分流规则)]
  https://${SHARE_HOST}:${SUB_PORT}${SUB_PATH}${SUB_ID}

[五协议单节点直链]
1) ${REMARK_VLESS} (TCP ${VLESS_PORT}):
${VLESS_LINK}

2) ${REMARK_VMESS} (TCP ${VMESS_PORT}):
${VMESS_LINK}

3) ${REMARK_TROJAN} (TCP ${TROJAN_PORT}):
${TROJAN_LINK}

4) ${REMARK_HY2} (UDP ${HY2_PORT}):
${HY2_LINK}

5) ${REMARK_TUIC} (UDP ${TUIC_PORT}):
${TUIC_LINK}
==================================================================
EOF

cat /root/nodes-info.txt

# 顺手安装/更新本地运维工具箱快捷命令: vps-3x
VPS_MENU_URL="${VPS_MENU_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/vps-menu.sh}"
VPS_MENU_TMP="$(mktemp 2>/dev/null || echo "/tmp/vps-3x.tmp.$$")"
if curl -fsSL --max-time 15 "${VPS_MENU_URL}?t=$(date +%s)" -o "${VPS_MENU_TMP}" 2>/dev/null \
  && [[ -s "${VPS_MENU_TMP}" ]] && head -n 1 "${VPS_MENU_TMP}" 2>/dev/null | grep -q '^#!'; then
  mv -f "${VPS_MENU_TMP}" /usr/local/bin/vps-3x
  chmod +x /usr/local/bin/vps-3x
  log "已自动安装/更新本地运维菜单快捷命令: 直接输入 vps-3x 即可随时打开！"
else
  rm -f "${VPS_MENU_TMP}"
fi
