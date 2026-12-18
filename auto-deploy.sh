#!/usr/bin/env bash
set -euo pipefail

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

# 使用你 fork 的 3x-ui 仓库 install.sh 地址 & 默认根域名
INSTALL_SCRIPT_URL="${INSTALL_SCRIPT_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/install.sh}"
BASE_DOMAIN="${BASE_DOMAIN:-cco.ccwu.cc}"

# ------------------------- 辅助函数 -------------------------
log()  { echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m $*" >&2; exit 1; }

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

# ========================= 极简 3 问向导 =========================
clear 2>/dev/null || true
echo -e "\033[1;35m"
echo "=============================================================="
echo "   3X-UI 原生四协议 (VLESS/VMess/Hy2/TUIC) 傻瓜式一键部署"
echo "=============================================================="
echo -e "\033[0m纯 3X-UI 原生托管（无需 sing-box），最多只问 3 个问题！"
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
else
  IS_NAT=0
  PANEL_PORT=2053
  SUB_PORT=2096
  VLESS_PORT=443
  VMESS_PORT=8443
  HY2_PORT=443     # UDP 443，与 VLESS TCP 443 互不冲突
  TUIC_PORT=8443   # UDP 8443，与 VMess TCP 8443 互不冲突
fi

# 问题 2: 确认当前机器入站 IP（兼容随机出口 IP / NAT 入口 IP 不同的机器）
DETECTED_IP="$(curl -s4 --max-time 5 https://api.ipify.org 2>/dev/null || curl -s4 --max-time 5 https://ifconfig.me 2>/dev/null || true)"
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
CLIENT_EMAIL="user1"

echo ""
echo "------------------- 自动端口分配预览 -------------------"
echo "  当前入站 IP           : ${SERVER_IP}"
echo "  3X-UI 后台面板 (TCP)  : ${PANEL_PORT}"
echo "  订阅服务端口 (TCP)    : ${SUB_PORT}"
echo "  VLESS-Reality (TCP)   : ${VLESS_PORT}"
echo "  VMess-WS-TLS (TCP)    : ${VMESS_PORT}"
echo "  Hysteria2 (UDP)       : ${HY2_PORT}"
echo "  TUIC v5 (UDP)         : ${TUIC_PORT}"
echo "  域名 / 证书模式       : ${DOMAIN:-自动公网IP证书}"
echo "--------------------------------------------------------"
ask_yn "确认开始全自动部署?" "y" || exit 0

# ========================= 1. 基础环境与优化 =========================
log "1/7 安装依赖、配置 1GB Swap、开启 BBR 与放行防火墙..."
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl jq openssl uuid-runtime ca-certificates socat >/dev/null
elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
  (dnf install -y -q curl jq openssl util-linux ca-certificates socat || yum install -y -q curl jq openssl util-linux ca-certificates socat) >/dev/null
fi

if [[ $(swapon --show | wc -l) -eq 0 ]]; then
  fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
  chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

if ! sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
  printf "net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n" >> /etc/sysctl.conf
  sysctl -p >/dev/null 2>&1 || true
fi

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  for p in "${PANEL_PORT}/tcp" "${SUB_PORT}/tcp" "${VLESS_PORT}/tcp" "${VMESS_PORT}/tcp" "${HY2_PORT}/udp" "${TUIC_PORT}/udp" "80/tcp"; do
    ufw allow "${p}" >/dev/null 2>&1 || true
  done
fi

SHARE_HOST="${DOMAIN:-${SERVER_IP}}"

# ========================= 1.5 Cloudflare 自动添加/更新灰云 DNS =========================
if [[ -n "${DOMAIN}" && -n "${CF_TOKEN}" ]]; then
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
log "2/7 自动申请 SSL 证书 (${SHARE_HOST})..."
CERT_DIR="/root/cert/${SHARE_HOST}"
CERT_FILE="${CERT_DIR}/fullchain.pem"
KEY_FILE="${CERT_DIR}/privkey.pem"
mkdir -p "${CERT_DIR}"

CERT_TRUSTED=0
if [[ ! -f /root/.acme.sh/acme.sh ]]; then
  curl -s https://get.acme.sh | sh -s email="admin@${DOMAIN:-example.com}" >/dev/null 2>&1 || true
fi
/root/.acme.sh/acme.sh --set-default-ca --server letsencrypt >/dev/null 2>&1 || true

# 优先: 有域名 + CF_TOKEN 时走 Cloudflare DNS-01 验证 (不依赖 80 端口，NAT 机也能拿正规证书!)
if [[ -n "${DOMAIN}" && -n "${CF_TOKEN}" ]]; then
  export CF_Token="${CF_TOKEN}"
  if /root/.acme.sh/acme.sh --issue --dns dns_cf -d "${DOMAIN}" --force >/dev/null 2>&1; then
    /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" \
      --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
      --reloadcmd "x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
    [[ -s "${CERT_FILE}" && -s "${KEY_FILE}" ]] && CERT_TRUSTED=1 && log "域名 Let's Encrypt 证书申请成功 (Cloudflare DNS-01): ${CERT_FILE}"
  fi
fi

# 其次: 独立 IP 机走 80 端口 standalone 验证
if [[ "${CERT_TRUSTED}" -eq 0 && "${IS_NAT}" -eq 0 ]]; then
  if [[ -n "${DOMAIN}" ]]; then
    if /root/.acme.sh/acme.sh --issue -d "${DOMAIN}" --standalone --force >/dev/null 2>&1; then
      /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" \
        --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
        --reloadcmd "x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
      [[ -s "${CERT_FILE}" && -s "${KEY_FILE}" ]] && CERT_TRUSTED=1 && log "域名 Let's Encrypt 证书申请成功 (HTTP-80): ${CERT_FILE}"
    fi
  else
    if /root/.acme.sh/acme.sh --issue -d "${SERVER_IP}" --standalone --certificate-profile shortlived --force >/dev/null 2>&1; then
      /root/.acme.sh/acme.sh --install-cert -d "${SERVER_IP}" \
        --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
        --reloadcmd "x-ui restart >/dev/null 2>&1 || systemctl restart x-ui >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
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

INSECURE_FLAG=1
[[ "${CERT_TRUSTED}" -eq 1 ]] && INSECURE_FLAG=0

# ========================= 3. 安装与初始化 3X-UI =========================
log "3/7 安装 3X-UI..."
if ! command -v x-ui >/dev/null 2>&1; then
  yes n | head -n 10 | bash <(curl -Ls "${INSTALL_SCRIPT_URL}") || true
fi
command -v x-ui >/dev/null 2>&1 || err "3X-UI 安装失败"

/usr/local/x-ui/x-ui setting \
  -username "${PANEL_USER}" -password "${PANEL_PASS}" \
  -port "${PANEL_PORT}" -webBasePath "${PANEL_PATH}" >/dev/null 2>&1 || true
systemctl restart x-ui
sleep 3

# ========================= 4. 生成 Reality 密钥与 UUID =========================
log "4/7 生成 Reality 密钥对与用户凭据..."
XRAY_BIN="$(find /usr/local/x-ui/bin -maxdepth 1 -type f -name 'xray-linux-*' | head -n 1)"
[[ -x "${XRAY_BIN}" ]] || err "未找到 Xray 可执行文件"

KEY_OUT="$("${XRAY_BIN}" x25519)"
PRIVATE_KEY="$(echo "${KEY_OUT}" | awk -F': ' '/Private[Kk]ey|Private key/{print $2}' | tr -d ' \r\n')"
PUBLIC_KEY="$(echo "${KEY_OUT}"  | awk -F': ' '/Public key|Password/{print $2}' | tr -d ' \r\n')"
SHORT_ID="$(openssl rand -hex 8)"
CLIENT_UUID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SUB_ID="$(openssl rand -hex 8)"

# ========================= 5. 3X-UI API 原生创建四协议入站 =========================
log "5/7 通过 3X-UI 原生 API 创建四协议入站 (VLESS / VMess / Hysteria2 / TUIC)..."
COOKIE_JAR="$(mktemp)"
trap 'rm -f "${COOKIE_JAR}"' EXIT

BASE_URL=""
LOGIN_RES=""
for TRY_SCHEME in http https; do
  TRY_URL="${TRY_SCHEME}://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"
  RES="$(curl -sk --max-time 8 -c "${COOKIE_JAR}" -X POST "${TRY_URL}/login" -d "username=${PANEL_USER}&password=${PANEL_PASS}" 2>/dev/null || true)"
  if echo "${RES}" | jq -e '.success == true' >/dev/null 2>&1; then
    BASE_URL="${TRY_URL}"
    LOGIN_RES="${RES}"
    break
  fi
done
[[ -n "${BASE_URL}" ]] || err "面板 API 登录失败 (已尝试 http/https): ${LOGIN_RES}"

SNIFFING_JSON='{"enabled":true,"destOverride":["http","tls","quic","fakedns"],"metadataOnly":false,"routeOnly":false}'
ALL_INBOUND_TAGS='[]'

add_inbound() {
  local name="$1" payload="$2" fallback_tag="$3"
  local res tag
  res="$(curl -sk -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/api/inbounds/add" \
    -H "Content-Type: application/json" -d "${payload}")"
  if echo "${res}" | jq -e '.success == true' >/dev/null 2>&1; then
    tag="$(echo "${res}" | jq -r '.obj.tag // empty' 2>/dev/null || true)"
    [[ -z "${tag}" ]] && tag="${fallback_tag}"
    ALL_INBOUND_TAGS="$(echo "${ALL_INBOUND_TAGS}" | jq --arg t "${tag}" '. + [$t]')"
    log "  ✓ 已创建入站: ${name} (Tag: ${tag})"
  else
    warn "  ✗ 创建 ${name} 返回异常: ${res}"
  fi
}

# 5.1 VLESS + Vision + REALITY (TCP)
VLESS_SETTINGS="$(jq -nc --arg uuid "${CLIENT_UUID}" --arg email "${CLIENT_EMAIL}" --arg subId "${SUB_ID}" \
  '{clients:[{id:$uuid,flow:"xtls-rprx-vision",email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:$subId,reset:0}],decryption:"none",fallbacks:[]}')"
VLESS_STREAM="$(jq -nc --arg dest "${REALITY_DEST}" --arg sni "${REALITY_SNI}" --arg priv "${PRIVATE_KEY}" --arg pub "${PUBLIC_KEY}" --arg sid "${SHORT_ID}" \
  '{network:"tcp",security:"reality",externalProxy:[],realitySettings:{show:false,xver:0,dest:$dest,target:$dest,serverNames:[$sni],privateKey:$priv,minClientVer:"",maxClientVer:"",maxTimediff:0,shortIds:[$sid],settings:{publicKey:$pub,fingerprint:"chrome",serverName:"",spiderX:"/"}},tcpSettings:{acceptProxyProtocol:false,header:{type:"none"}}}')"
add_inbound "VLESS-Reality" "$(jq -nc --argjson port "${VLESS_PORT}" --arg s "${VLESS_SETTINGS}" --arg st "${VLESS_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:"VLESS-Reality",enable:true,expiryTime:0,listen:"",port:$port,protocol:"vless",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${VLESS_PORT}"

# 5.2 VMess + WS + TLS (TCP)
VMESS_SETTINGS="$(jq -nc --arg uuid "${CLIENT_UUID}" --arg email "${CLIENT_EMAIL}-vmess" --arg subId "${SUB_ID}" \
  '{clients:[{id:$uuid,email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:$subId,reset:0}]}')"
VMESS_STREAM="$(jq -nc --arg path "${VMESS_WS_PATH}" --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"ws",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["http/1.1"],settings:{allowInsecure:($insec==1),fingerprint:"chrome"}},wsSettings:{acceptProxyProtocol:false,path:$path,host:$host,headers:{}}}')"
add_inbound "VMess-WS-TLS" "$(jq -nc --argjson port "${VMESS_PORT}" --arg s "${VMESS_SETTINGS}" --arg st "${VMESS_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:"VMess-WS-TLS",enable:true,expiryTime:0,listen:"",port:$port,protocol:"vmess",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${VMESS_PORT}"

# 5.3 Hysteria2 (UDP, 3X-UI / Xray 26.x 原生协议)
HY2_SETTINGS="$(jq -nc --arg pw "${HY2_PASS}" --arg email "${CLIENT_EMAIL}-hy2" --arg subId "${SUB_ID}" \
  '{clients:[{auth:$pw,password:$pw,email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:$subId,reset:0}]}')"
HY2_STREAM="$(jq -nc --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"hysteria",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["h3"],settings:{allowInsecure:($insec==1)}}}')"
add_inbound "Hysteria2" "$(jq -nc --argjson port "${HY2_PORT}" --arg s "${HY2_SETTINGS}" --arg st "${HY2_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:"Hysteria2",enable:true,expiryTime:0,listen:"",port:$port,protocol:"hysteria",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${HY2_PORT}"

# 5.4 TUIC v5 (UDP, 3X-UI / Xray 26.x 原生协议)
TUIC_SETTINGS="$(jq -nc --arg uuid "${CLIENT_UUID}" --arg pw "${TUIC_PASS}" --arg email "${CLIENT_EMAIL}-tuic" --arg subId "${SUB_ID}" \
  '{clients:[{id:$uuid,password:$pw,email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:$subId,reset:0}]}')"
TUIC_STREAM="$(jq -nc --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" --argjson insec "${INSECURE_FLAG}" \
  '{network:"tuic",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["h3"],settings:{allowInsecure:($insec==1)}}}')"
add_inbound "TUIC-v5" "$(jq -nc --argjson port "${TUIC_PORT}" --arg s "${TUIC_SETTINGS}" --arg st "${TUIC_STREAM}" --arg sn "${SNIFFING_JSON}" \
  '{up:0,down:0,total:0,remark:"TUIC-v5",enable:true,expiryTime:0,listen:"",port:$port,protocol:"tuic",settings:$s,streamSettings:$st,sniffing:$sn}')" "inbound-${TUIC_PORT}"

# ========================= 6. 配置后台 HTTPS + 订阅页 + 路由/落地 =========================
log "6/7 配置后台 HTTPS、2096 订阅页、客户端分流规则与服务端防断网路由..."
ALL_SETTINGS="$(curl -sk -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/setting/all")"
CUR_OBJ="$(echo "${ALL_SETTINGS}" | jq '.obj')"
XRAY_TPL="$(echo "${CUR_OBJ}" | jq -r '.xrayTemplateConfig')"

# 服务端路由严格顺序: api -> geoip:private -> UDP 53(direct防手机断网) -> UDP 443(blocked禁QUIC) -> bittorrent(blocked)
XRAY_TPL="$(echo "${XRAY_TPL}" | jq '
  .routing.rules = [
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

UPDATED_OBJ="$(echo "${CUR_OBJ}" | jq \
  --argjson subPort "${SUB_PORT}" --arg subPath "${SUB_PATH}" --arg subDomain "${DOMAIN}" \
  --arg xrayTpl "${XRAY_TPL}" --arg rules "${CLIENT_RULES}" \
  --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" \
  '
  .subEnable = true | .subPort = $subPort | .subPath = $subPath
  | .subDomain = $subDomain | .subShowInfo = true | .subUpdates = 12
  | .webCertFile = $cert | .webKeyFile = $key
  | .subCertFile = $cert | .subKeyFile = $key
  | .xrayTemplateConfig = $xrayTpl
  | (if has("subClashEnable") then .subClashEnable = true else . end)
  | (if has("subClashRules") then .subClashRules = $rules else . end)
  ')"

curl -sk -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/setting/update" \
  -H "Content-Type: application/json" -d "${UPDATED_OBJ}" >/dev/null
systemctl restart x-ui
sleep 3

# ========================= 7. 服务与端口自检 + 输出汇总 =========================
log "7/7 执行服务状态与端口监听自检，并保存汇总至 /root/nodes-info.txt ..."

check_svc() {
  if systemctl is-active --quiet "$1"; then
    echo -e "  \033[1;32m✓\033[0m 服务 $1 运行正常"
  else
    echo -e "  \033[1;31m✗\033[0m 服务 $1 未运行！请执行 journalctl -u $1 -n 30 排查"
  fi
}

check_port() {
  local proto="$1" port="$2" name="$3"
  local flag="-tln"
  [[ "${proto}" == "udp" ]] && flag="-uln"
  if ss "${flag}" 2>/dev/null | grep -qE "[:.]${port}\b"; then
    echo -e "  \033[1;32m✓\033[0m ${name} (${proto^^} ${port}) 监听正常"
  else
    echo -e "  \033[1;31m✗\033[0m ${name} (${proto^^} ${port}) 未检测到监听"
  fi
}

echo ""
echo "---------------------- 部署自检报告 ----------------------"
check_svc "x-ui"
check_port "tcp" "${PANEL_PORT}" "3X-UI 后台面板"
check_port "tcp" "${SUB_PORT}"   "订阅服务"
check_port "tcp" "${VLESS_PORT}" "VLESS-Reality"
check_port "tcp" "${VMESS_PORT}" "VMess-WS-TLS"
check_port "udp" "${HY2_PORT}"   "Hysteria2"
check_port "udp" "${TUIC_PORT}"  "TUIC v5"
echo "----------------------------------------------------------"

VLESS_LINK="vless://${CLIENT_UUID}@${SHARE_HOST}:${VLESS_PORT}?type=tcp&security=reality&pbk=${PUBLIC_KEY}&fp=chrome&sni=${REALITY_SNI}&sid=${SHORT_ID}&spx=%2F&flow=xtls-rprx-vision#VLESS-Reality"
VMESS_B64="$(jq -nc --arg add "${SHARE_HOST}" --arg port "${VMESS_PORT}" --arg id "${CLIENT_UUID}" --arg path "${VMESS_WS_PATH}" --arg host "${SHARE_HOST}" \
  '{v:"2",ps:"VMess-WS-TLS",add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$host,path:$path,tls:"tls",sni:$host,allowInsecure:true}' | base64 -w 0)"
VMESS_LINK="vmess://${VMESS_B64}"
HY2_LINK="hysteria2://${HY2_PASS}@${SHARE_HOST}:${HY2_PORT}?sni=${SHARE_HOST}&insecure=${INSECURE_FLAG}#Hysteria2"
TUIC_LINK="tuic://${CLIENT_UUID}:${TUIC_PASS}@${SHARE_HOST}:${TUIC_PORT}?congestion_control=bbr&alpn=h3&sni=${SHARE_HOST}&allow_insecure=${INSECURE_FLAG}#TUIC-v5"

cat > /root/nodes-info.txt <<EOF
==================================================================
  部署完成！(已保存至 /root/nodes-info.txt，随时可 cat 查看)
==================================================================
[3X-UI 后台管理面板 (HTTPS)]
  地址 : https://${SHARE_HOST}:${PANEL_PORT}/${PANEL_PATH}
  账号 : ${PANEL_USER}
  密码 : ${PANEL_PASS}
  证书 : ${CERT_FILE} (信任CA=${CERT_TRUSTED})

[统一 HTTPS 订阅链接 (含四协议 + 完整分流规则)]
  https://${SHARE_HOST}:${SUB_PORT}${SUB_PATH}${SUB_ID}

[四协议单节点直链]
1) VLESS + Vision + REALITY (TCP ${VLESS_PORT}):
${VLESS_LINK}

2) VMess + WS + TLS (TCP ${VMESS_PORT}):
${VMESS_LINK}

3) Hysteria2 (UDP ${HY2_PORT}):
${HY2_LINK}

4) TUIC v5 (UDP ${TUIC_PORT}):
${TUIC_LINK}
==================================================================
EOF

cat /root/nodes-info.txt
