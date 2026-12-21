#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 3X-UI + Sing-box 极致傻瓜式全自动部署脚本
# 特性:
#   - 最多只问 3 个问题（NAT起始端口 / 域名 / 可选落地IP），其余全部全自动
#   - 支持 NAT 主机端口自动顺延: 面板(P) -> 订阅(P+1) -> VLESS(P+2) ->
#     VMess(P+3) -> Hysteria2(P+4/UDP) -> TUIC(P+5/UDP)
#   - 四协议全开: VLESS-Vision-REALITY + VMess + Hysteria2 + TUIC v5
#   - 自动申请域名 SSL 证书 / 纯 IP 证书（失败自动无缝签发 ECC IP 证书兜底）
#   - 自动配置 1GB Swap + BBR + 防火墙 + 禁 QUIC + 完整大流量直连分流规则
# ==============================================================================

# 使用你 fork 的 3x-ui 仓库 install.sh 地址
INSTALL_SCRIPT_URL="${INSTALL_SCRIPT_URL:-https://raw.githubusercontent.com/etianwang/3x-ui/main/install.sh}"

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
echo "   3X-UI + 四协议(VLESS/VMess/Hy2/TUIC) 傻瓜式全自动部署"
echo "=============================================================="
echo -e "\033[0m只需回答最多 3 个问题，其余端口、密钥、证书、分流全部自动完成！"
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

# 问题 2: 域名（留空则自动签 IP 证书）
ask "2) 请输入绑定域名(Cloudflare 灰云)，无域名直接回车(自动签IP证书)" "" DOMAIN

# 问题 3: 是否对接固定 IP 落地
HAS_LUODI=0
SOCKS_ADDR="" SOCKS_PORT="" SOCKS_USER="" SOCKS_PASS=""
HTTP_ADDR=""  HTTP_PORT=""  HTTP_USER=""  HTTP_PASS=""
FALLBACK_TAG="direct"

if ask_yn "3) 是否需要对接固定 IP 落地出站 (SOCKS5 / HTTP)?" "n"; then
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
REALITY_DEST="www.microsoft.com:443"
REALITY_SNI="www.microsoft.com"
CLIENT_EMAIL="user1"

echo ""
echo "------------------- 自动端口分配预览 -------------------"
echo "  面板端口 (TCP)        : ${PANEL_PORT}"
echo "  订阅端口 (TCP)        : ${SUB_PORT}"
echo "  VLESS-Reality (TCP)   : ${VLESS_PORT}"
echo "  VMess-WS-TLS (TCP)    : ${VMESS_PORT}"
echo "  Hysteria2 (UDP)       : ${HY2_PORT}"
echo "  TUIC v5 (UDP)         : ${TUIC_PORT}"
echo "  域名 / 证书模式       : ${DOMAIN:-自动公网IP证书}"
echo "--------------------------------------------------------"
ask_yn "确认开始全自动部署?" "y" || exit 0

# ========================= 1. 基础环境与优化 =========================
log "1/8 安装依赖、配置 1GB Swap、开启 BBR..."
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl jq openssl uuid-runtime ca-certificates socat tar gzip >/dev/null
elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
  (dnf install -y -q curl jq openssl util-linux ca-certificates socat tar gzip || yum install -y -q curl jq openssl util-linux ca-certificates socat tar gzip) >/dev/null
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

SERVER_IP="$(curl -s4 --max-time 6 https://api.ipify.org || curl -s4 --max-time 6 https://ifconfig.me)"
SHARE_HOST="${DOMAIN:-${SERVER_IP}}"

# ========================= 2. 自动申请域名 / IP 证书 =========================
log "2/8 自动申请 SSL 证书 (${SHARE_HOST})..."
CERT_DIR="/root/cert/${SHARE_HOST}"
CERT_FILE="${CERT_DIR}/fullchain.pem"
KEY_FILE="${CERT_DIR}/privkey.pem"
mkdir -p "${CERT_DIR}"

CERT_TRUSTED=0
if [[ "${IS_NAT}" -eq 0 ]]; then
  # 独立 IP 机尝试用 acme.sh (Let's Encrypt) 申请标准域名/IP证书
  if [[ ! -f /root/.acme.sh/acme.sh ]]; then
    curl -s https://get.acme.sh | sh -s email="admin@${DOMAIN:-example.com}" >/dev/null 2>&1 || true
  fi
  /root/.acme.sh/acme.sh --set-default-ca --server letsencrypt >/dev/null 2>&1 || true

  if [[ -n "${DOMAIN}" ]]; then
    if /root/.acme.sh/acme.sh --issue -d "${DOMAIN}" --standalone --force >/dev/null 2>&1; then
      /root/.acme.sh/acme.sh --install-cert -d "${DOMAIN}" \
        --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
        --reloadcmd "systemctl restart x-ui sing-box 2>/dev/null || true" >/dev/null 2>&1
      CERT_TRUSTED=1
      log "域名 Let's Encrypt 证书申请成功！"
    fi
  else
    # 尝试 Let's Encrypt 短期 IP 证书 (支持 --certificate-profile shortlived)
    if /root/.acme.sh/acme.sh --issue -d "${SERVER_IP}" --standalone --certificate-profile shortlived --force >/dev/null 2>&1; then
      /root/.acme.sh/acme.sh --install-cert -d "${SERVER_IP}" \
        --fullchain-file "${CERT_FILE}" --key-file "${KEY_FILE}" \
        --reloadcmd "systemctl restart x-ui sing-box 2>/dev/null || true" >/dev/null 2>&1
      CERT_TRUSTED=1
      log "公网 IP 免费 CA 证书申请成功！"
    fi
  fi
fi

# 若为 NAT 机(无80端口)或公网 CA 申请失败，自动签发 10 年期 ECC 证书(同时包含域名与IP SAN)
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
log "3/8 安装 3X-UI..."
if ! command -v x-ui >/dev/null 2>&1; then
  printf "n\n" | bash <(curl -Ls "${INSTALL_SCRIPT_URL}") || true
fi
command -v x-ui >/dev/null 2>&1 || err "3X-UI 安装失败"

/usr/local/x-ui/x-ui setting \
  -username "${PANEL_USER}" -password "${PANEL_PASS}" \
  -port "${PANEL_PORT}" -webBasePath "${PANEL_PATH}" >/dev/null 2>&1 || true
systemctl restart x-ui
sleep 3

# ========================= 4. 生成 Reality 密钥与 UUID =========================
log "4/8 生成 Reality 密钥对与用户 UUID..."
XRAY_BIN="$(find /usr/local/x-ui/bin -maxdepth 1 -type f -name 'xray-linux-*' | head -n 1)"
[[ -x "${XRAY_BIN}" ]] || err "未找到 Xray 可执行文件"

KEY_OUT="$("${XRAY_BIN}" x25519)"
PRIVATE_KEY="$(echo "${KEY_OUT}" | awk -F': ' '/Private[Kk]ey|Private key/{print $2}' | tr -d ' \r\n')"
PUBLIC_KEY="$(echo "${KEY_OUT}"  | awk -F': ' '/Public key|Password/{print $2}' | tr -d ' \r\n')"
SHORT_ID="$(openssl rand -hex 8)"
CLIENT_UUID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
SUB_ID="$(openssl rand -hex 8)"

# ========================= 5. 3X-UI API 注入 VLESS + VMess + 路由 + 订阅 =========================
log "5/8 通过 3X-UI API 创建 VLESS-Reality 与 VMess 入站..."
BASE_URL="http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"
COOKIE_JAR="$(mktemp)"
trap 'rm -f "${COOKIE_JAR}"' EXIT

LOGIN_RES="$(curl -s -c "${COOKIE_JAR}" -X POST "${BASE_URL}/login" -d "username=${PANEL_USER}&password=${PANEL_PASS}")"
echo "${LOGIN_RES}" | jq -e '.success == true' >/dev/null 2>&1 || err "面板 API 登录失败: ${LOGIN_RES}"

SNIFFING_JSON='{"enabled":true,"destOverride":["http","tls","quic","fakedns"],"metadataOnly":false,"routeOnly":false}'

# 5.1 VLESS + Vision + REALITY 入站
VLESS_SETTINGS="$(jq -nc --arg uuid "${CLIENT_UUID}" --arg email "${CLIENT_EMAIL}" --arg subId "${SUB_ID}" \
  '{clients:[{id:$uuid,flow:"xtls-rprx-vision",email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:$subId,reset:0}],decryption:"none",fallbacks:[]}')"
VLESS_STREAM="$(jq -nc --arg dest "${REALITY_DEST}" --arg sni "${REALITY_SNI}" --arg priv "${PRIVATE_KEY}" --arg pub "${PUBLIC_KEY}" --arg sid "${SHORT_ID}" \
  '{network:"tcp",security:"reality",externalProxy:[],realitySettings:{show:false,xver:0,dest:$dest,serverNames:[$sni],privateKey:$priv,minClientVer:"",maxClientVer:"",maxTimediff:0,shortIds:[$sid],settings:{publicKey:$pub,fingerprint:"chrome",serverName:"",spiderX:"/"}},tcpSettings:{acceptProxyProtocol:false,header:{type:"none"}}}')"

ADD_VLESS="$(curl -s -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/api/inbounds/add" -H "Content-Type: application/json" \
  -d "$(jq -nc --argjson port "${VLESS_PORT}" --arg s "${VLESS_SETTINGS}" --arg st "${VLESS_STREAM}" --arg sn "${SNIFFING_JSON}" \
    '{up:0,down:0,total:0,remark:"VLESS-Reality",enable:true,expiryTime:0,listen:"",port:$port,protocol:"vless",settings:$s,streamSettings:$st,sniffing:$sn}')")"
VLESS_TAG="$(echo "${ADD_VLESS}" | jq -r '.obj.tag // empty' 2>/dev/null || true)"
[[ -z "${VLESS_TAG}" ]] && VLESS_TAG="inbound-${VLESS_PORT}"

# 5.2 VMess + WS + TLS 入站
VMESS_SETTINGS="$(jq -nc --arg uuid "${CLIENT_UUID}" --arg email "${CLIENT_EMAIL}-vmess" --arg subId "${SUB_ID}" \
  '{clients:[{id:$uuid,email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:$subId,reset:0}]}')"
VMESS_STREAM="$(jq -nc --arg path "${VMESS_WS_PATH}" --arg host "${SHARE_HOST}" --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" \
  '{network:"ws",security:"tls",externalProxy:[],tlsSettings:{serverName:$host,minVersion:"1.2",maxVersion:"1.3",cipherSuites:"",rejectUnknownSni:false,certificates:[{certificateFile:$cert,keyFile:$key,ocspStapling:3600}],alpn:["http/1.1"],settings:{allowInsecure:true,fingerprint:"chrome"}},wsSettings:{acceptProxyProtocol:false,path:$path,host:$host,headers:{}}}')"

ADD_VMESS="$(curl -s -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/api/inbounds/add" -H "Content-Type: application/json" \
  -d "$(jq -nc --argjson port "${VMESS_PORT}" --arg s "${VMESS_SETTINGS}" --arg st "${VMESS_STREAM}" --arg sn "${SNIFFING_JSON}" \
    '{up:0,down:0,total:0,remark:"VMess-WS-TLS",enable:true,expiryTime:0,listen:"",port:$port,protocol:"vmess",settings:$s,streamSettings:$st,sniffing:$sn}')")"
VMESS_TAG="$(echo "${ADD_VMESS}" | jq -r '.obj.tag // empty' 2>/dev/null || true)"
[[ -z "${VMESS_TAG}" ]] && VMESS_TAG="inbound-${VMESS_PORT}"

# 5.3 更新面板订阅、HTTPS证书、服务端路由(禁QUIC + 多落地负载均衡)
log "6/8 写入 3X-UI 订阅、证书与服务端路由/落地配置..."
ALL_SETTINGS="$(curl -s -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/setting/all")"
CUR_OBJ="$(echo "${ALL_SETTINGS}" | jq '.obj')"
XRAY_TPL="$(echo "${CUR_OBJ}" | jq -r '.xrayTemplateConfig')"

XRAY_TPL="$(echo "${XRAY_TPL}" | jq '
  .routing.rules = [
    {type:"field", inboundTag:["api"], outboundTag:"api"},
    {type:"field", ip:["geoip:private"], outboundTag:"blocked"},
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
    --arg t1 "${VLESS_TAG}" --arg t2 "${VMESS_TAG}" \
    '
    .observatory = {subjectSelector:$sel, probeURL:"https://www.gstatic.com/generate_204", probeInterval:"1m", enableConcurrency:true}
    | .routing.balancers = [{tag:"luodi-auto", selector:$sel, fallbackTag:$fb, strategy:{type:"leastPing"}}]
    | .routing.rules += [{type:"field", inboundTag:[$t1, $t2], balancerTag:"luodi-auto"}]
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

curl -s -b "${COOKIE_JAR}" -X POST "${BASE_URL}/panel/setting/update" \
  -H "Content-Type: application/json" -d "${UPDATED_OBJ}" >/dev/null
systemctl restart x-ui

# ========================= 6. 部署 Sing-box (Hysteria2 + TUIC v5) =========================
log "7/8 部署轻量级 sing-box 服务 (承载 Hysteria2 + TUIC v5)..."
ARCH="$(uname -m)"
case "${ARCH}" in
  x86_64|amd64) SB_ARCH="amd64" ;;
  aarch64|arm64) SB_ARCH="arm64" ;;
  *) err "不支持的 CPU 架构: ${ARCH}" ;;
esac

if [[ ! -x /usr/local/bin/sing-box ]]; then
  SB_VER="$(curl -s https://api.github.com/repos/SagerNet/sing-box/releases/latest | jq -r '.tag_name' | sed 's/^v//')"
  [[ -n "${SB_VER}" && "${SB_VER}" != "null" ]] || SB_VER="1.11.4"
  SB_URL="https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-linux-${SB_ARCH}.tar.gz"
  TMP_SB="$(mktemp -d)"
  curl -sL "${SB_URL}" -o "${TMP_SB}/sb.tar.gz"
  tar -xzf "${TMP_SB}/sb.tar.gz" -C "${TMP_SB}"
  install -m 755 "${TMP_SB}/sing-box-${SB_VER}-linux-${SB_ARCH}/sing-box" /usr/local/bin/sing-box
  rm -rf "${TMP_SB}"
fi

mkdir -p /etc/sing-box
SB_OUTBOUNDS='[{"type":"direct","tag":"direct"}]'
SB_FINAL="direct"

if [[ -n "${SOCKS_ADDR}" && -n "${SOCKS_PORT}" ]]; then
  SB_OUTBOUNDS="$(echo "${SB_OUTBOUNDS}" | jq \
    --arg a "${SOCKS_ADDR}" --argjson p "${SOCKS_PORT}" --arg u "${SOCKS_USER}" --arg pw "${SOCKS_PASS}" \
    '. + [if $u != "" then {type:"socks",tag:"luodi-socks",server:$a,server_port:$p,username:$u,password:$pw} else {type:"socks",tag:"luodi-socks",server:$a,server_port:$p} end]')"
  SB_FINAL="luodi-socks"
elif [[ -n "${HTTP_ADDR}" && -n "${HTTP_PORT}" ]]; then
  SB_OUTBOUNDS="$(echo "${SB_OUTBOUNDS}" | jq \
    --arg a "${HTTP_ADDR}" --argjson p "${HTTP_PORT}" --arg u "${HTTP_USER}" --arg pw "${HTTP_PASS}" \
    '. + [if $u != "" then {type:"http",tag:"luodi-http",server:$a,server_port:$p,username:$u,password:$pw} else {type:"http",tag:"luodi-http",server:$a,server_port:$p} end]')"
  SB_FINAL="luodi-http"
fi

jq -n \
  --argjson hy2Port "${HY2_PORT}" --arg hy2Pass "${HY2_PASS}" \
  --argjson tuicPort "${TUIC_PORT}" --arg uuid "${CLIENT_UUID}" --arg tuicPass "${TUIC_PASS}" \
  --arg cert "${CERT_FILE}" --arg key "${KEY_FILE}" \
  --argjson outbounds "${SB_OUTBOUNDS}" --arg final "${SB_FINAL}" \
  '{
    log: { level: "warn" },
    inbounds: [
      {
        type: "hysteria2",
        tag: "hy2-in",
        listen: "::",
        listen_port: $hy2Port,
        users: [{ password: $hy2Pass }],
        tls: { enabled: true, certificate_path: $cert, key_path: $key }
      },
      {
        type: "tuic",
        tag: "tuic-in",
        listen: "::",
        listen_port: $tuicPort,
        users: [{ uuid: $uuid, password: $tuicPass }],
        congestion_control: "bbr",
        tls: { enabled: true, alpn: ["h3"], certificate_path: $cert, key_path: $key }
      }
    ],
    outbounds: $outbounds,
    route: { final: $final }
  }' > /etc/sing-box/config.json

cat > /etc/systemd/system/sing-box.service <<'EOF'
[Unit]
Description=sing-box service (Hysteria2 & TUIC)
After=network.target

[Service]
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now sing-box >/dev/null 2>&1

# ========================= 7. 生成四协议链接并保存汇总 =========================
log "8/8 生成部署汇总并保存至 /root/nodes-info.txt ..."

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
[3X-UI 管理面板]
  地址 : https://${SHARE_HOST}:${PANEL_PORT}/${PANEL_PATH}
  账号 : ${PANEL_USER}
  密码 : ${PANEL_PASS}
  证书 : ${CERT_FILE} (信任CA=${CERT_TRUSTED})

[3X-UI 订阅链接 (含 VLESS-Reality + VMess + 完整分流规则)]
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
