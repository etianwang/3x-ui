# 3X-UI 全协议（VLESS-Reality / Hysteria2 / VMess / Trojan）+ 多落地分流完整教程

> 本教程基于新版 **3X-UI（Xray 26.x 内核）** 实战整理，**原生内置 Hysteria2 / TUIC / VLESS / VMess / Trojan**，**无需额外安装 sing-box**，一套面板统一管理后台、HTTPS 订阅页、多协议分享链接与固定 IP 自动故障转移落地。

---

## 一、 核心概念速览

| 面板菜单 | 通俗理解 | 单台 VPS 是否必配 |
| :--- | :--- | :--- |
| **入站（Inbound）** | 服务器的**入口**（端口 + 协议，如 TCP 443 跑 VLESS-Reality、UDP 443 跑 Hysteria2） | **必配** |
| **客户端（Client）** | **用户/账号**（独立统计流量、到期时间、专属订阅链接，可同时绑定多个入站） | **必配** |
| **出站（Outbound）** | 流量离开 VPS 后的**出口**（如对接固定 IP 的 SOCKS5 / HTTP 落地） | 接落地 IP 时**必配** |
| **路由（Routing）** | **服务端分流规则**（禁内网、DNS 直连防断网、禁 QUIC、禁 BT、指定落地） | **必配** |
| **面板设置 → 订阅** | 向手机/电脑下发 **HTTPS 订阅链接**与**客户端分流规则** | **必配** |
| **节点（Nodes）** | 多机架构下接入**其他远程 VPS** | 单机自用**不用管** |

---

## 二、 准备工作与域名解析

1. **海外 Linux VPS**：推荐 Ubuntu 22.04 / 24.04 或 Debian 12。
2. **防火墙 / 安全组放行端口**：
   - `80/tcp`（申请免费 SSL 证书验证用）
   - 面板端口（如 `2053/tcp`）
   - 订阅端口（默认 `2096/tcp`）
   - 节点端口：`443/tcp`（VLESS-Reality）、`443/udp`（Hysteria2）、`8443/tcp`（可选 VMess/Trojan）
3. **Cloudflare 域名解析（重要避坑）**：
   - 添加 `A` 记录，将你的域名（如 `sub.example.com`）指向 VPS 真实公网 IP。
   - **务必保持灰色云朵（仅 DNS / DNS only）**：
     - 灰云下客户端直连 VPS，**零额外延迟**，且能正常申请 Let's Encrypt 证书。
     - `VLESS + REALITY` 和 `Hysteria2` 均不支持套 Cloudflare 小黄云（只有 IP 被墙时，才用 `VMess/VLESS + WS + TLS` 切小黄云救急）。

---

## 三、 安装 3X-UI 与 512MB 小机防崩优化

### 1. 一键安装 3X-UI
SSH 登录 VPS 后执行：

```bash
bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
```

安装完成后记下面板端口、路径、账号密码。终端输入 `x-ui` 可随时呼出管理菜单，建议选择 **Enable BBR** 开启 BBR 加速。

### 2. 512MB 小内存 VPS 必做：增加 1GB Swap（防 OOM 断网）
512MB 小机日常办公带 10~20 人完全够用，但建议加 1GB Swap 防止重启或更新规则库时内存瞬间飙升导致进程被杀：

```bash
fallocate -l 1G /swapfile
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
```

---

## 四、 为域名申请免费 SSL 证书（必做）

有了域名证书后，**管理后台、2096 订阅页、Hysteria2、VMess-TLS、Trojan** 全部都能走正规 HTTPS，零证书报错。

1. SSH 登录 VPS，运行 `x-ui` 调出菜单。
2. 依次选择 **`20. SSL Certificate Management`** → **`1. Get SSL (Domain)`**。
3. 输入你的域名（如 `sub.example.com`），端口直接**回车**使用默认 `80` 端口。
4. 提示 `Would you like to modify --reloadcmd for ACME? (y/n):` 时输入 **`n`** 回车（默认 `x-ui restart`，到期会自动续期并重启面板）。
5. 提示是否设为面板证书时输入 **`y`** 回车。

> **如何区分公钥和私钥（手动填写时务必对应）**：
> - **公钥（完整证书链）**：`/root/.acme.sh/你的域名_ecc/fullchain.cer`（或 `/root/cert/你的域名/fullchain.pem`）
> - **私钥（密钥）**：`/root/.acme.sh/你的域名_ecc/你的域名.key`（或 `/root/cert/你的域名/privkey.pem`）

---

## 五、 配置后台（HTTPS）与订阅页（2096）

浏览器打开 `https://你的域名:面板端口/面板路径` 登录 3X-UI：

### 1. 配置管理后台（面板设置 → 常规）
- 确认 **公钥路径** 与 **私钥路径** 已填入上一步生成的域名证书。
- 确认面板端口与安全根路径已设置，避免使用默认弱密码。

### 2. 配置订阅页（面板设置 → 订阅设置）
1. **「常规」标签页**：
   - 开启 **启用订阅**
   - **订阅监听端口**：`2096`
   - **订阅监听域名**：填你的域名（如 `sub.example.com`）
   - **订阅根路径**：保持默认随机路径即可
2. **「证书」标签页**：
   - 填入与后台相同的域名 **公钥路径** 和 **私钥路径**（使订阅升级为 `https://你的域名:2096/...`）。
3. **「信息」标签页**：
   - 开启 **显示信息（Show Info）**（节点名后自动显示 `📊剩余流量 | ⏳剩余天数`）。
4. **「Clash / Mihomo」相关设置**：
   - 开启 **Clash / Mihomo 订阅** 与 **自动识别 Clash/Mihomo 客户端**（同一条订阅链接：Clash 自动拉取 YAML，小火箭/Loon/v2rayN 自动拉取 Base64 节点列表）。
   - 开启 **启用路由**，在 **「全局路由规则」** 框中粘贴下方纯净版规则（**禁 QUIC + WhatsApp 代理 + 各大系统/软件/驱动/游戏更新直连 + iCloud/Google 代理 + 国内直连**）：

```text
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
```

5. 点击 **保存** 并 **重启面板**。

---

## 六、 配置多协议入站与分享链接

建议同时开启 **VLESS-Reality（电脑最稳防封）** + **Hysteria2（手机 5G 极速秒连）**，按需补充 **VMess + WS + TLS**（未来防 IP 被墙套 CDN 兜底）。

### 1. 入站一：`VLESS + Vision + REALITY`（TCP 443）
点左侧 **「入站」→「添加入站」**：
- **基础配置**：备注 `VLESS-Reality`，协议 `vless`，端口 `443`，**分享地址策略选 `自定义` → 填你的域名**，关闭「禁用 XTLS flow」。
- **协议**：解密/加密均保持 `none`。
- **传输**：保持 `RAW`（即 TCP），下方开关全关。
- **安全**：选 **`Reality`**，`显示(show)` 关闭，`uTLS` 选 `chrome`；点「扫描/查找目标」挑一个绿色 **可用（TLS 1.3 + h2）** 且延迟低的海外站填入目标和 SNI（只留 1 个主域名）；点 **「获取新证书」** 生成密钥；`Short IDs` **必须保留至少一个随机值（不可全部清空）**。
- **嗅探**：**开启**，勾选 `http`、`tls`、`quic`。

### 2. 入站二：`Hysteria2`（UDP 443，与 TCP 443 不冲突）
点 **「添加入站」**：
- **基础配置**：备注 `Hysteria2`，协议选 **`hysteria`**，端口 `443`（需放行 `443/udp`），**分享地址策略选 `自定义` → 填你的域名**。
- **安全**：选 **`TLS`**，SNI 填你的域名，`ALPN` 保持 `h3`，点击 **「从面板设置证书」** 自动填入域名公钥/私钥。
- **嗅探**：**开启**，勾选 `http`、`tls`、`quic`。

### 3. 入站三（可选兜底）：`VMess + WS + TLS`（TCP 8443）
- **基础配置**：协议 `vmess`，端口 `8443`，分享地址填你的域名。
- **传输**：选 `WebSocket (ws)`，路径填随机路径如 `/ws`。
- **安全**：选 **`TLS`**，SNI 填你的域名，点 **「从面板设置证书」**。
- **嗅探**：**开启**。

### 4. 创建客户端并获取分享链接
点左侧 **「客户端」→「添加客户端」**：
- 填写用户名（建议公司每人一个独立账号），**同时勾选上面建好的全部入站**，流控选 `xtls-rprx-vision`，点保存。
- 在客户端列表中点击操作图标，即可一键复制：
  - **统一 HTTPS 订阅链接**：`https://你的域名:2096/<订阅路径>/<订阅ID>`（包含该用户绑定的所有协议节点，推荐优先使用）
  - **单节点分享链接 / 二维码**：适合单独扫码导入。

---

## 七、 配置固定 IP 多落地（SOCKS5 + HTTP 自动故障转移）与服务端路由

### 1. 添加两个同前缀「出站」
点左侧 **「出站」→「添加出站」**（示例前缀 `luodi-`）：
- **SOCKS5**：协议 `socks`，标签 `luodi-socks`，填落地 IP、端口、账密。
- **HTTP**：协议 `http`，标签 `luodi-http`，填落地 IP、端口、账密。

> 若落地不通，先在 VPS 终端测试白名单与连通性：
> `curl -x socks5h://账号:密码@落地IP:端口 https://ipinfo.io`

### 2. 添加 `Least ping` 负载均衡
在 **「路由」** 中点 **`+ 负载均衡`**：
- **标签**：`luodi-auto`
- **策略**：**`Least ping`**（自动测速，谁通且延迟低走谁）
- **选择器**：选 `luodi-socks` 和 `luodi-http`
- **备用负载均衡器**：日常不断网选 **`direct`**；严格防泄露 VPS IP 选 **`blocked`**。

### 3. 配置服务端「路由规则」（顺序极其关键！）
进入 **「路由」→「路由规则」**，务必严格按以下**从上到下**顺序排列并点 **保存**：

| 顺序 | 匹配条件 | 目标出站 / 负载均衡 | 作用 |
| :---: | :--- | :--- | :--- |
| **1** | 入站：`TAG api` | 出站：`api` | 面板流量统计（不可删/不可下移） |
| **2** | 目的地址：`geoip:private` | 出站：`blocked` | 屏蔽访问 VPS 内网 |
| **3** | 网络：`udp`，**端口：`53`**（⚠️源端口留空） | 出站：`direct` | **防手机断网关键规则**：DNS 查询由 VPS 直出解析，避免落入不支持 UDP 的 HTTP/SOCKS5 落地 |
| **4** | 网络：`udp`，**端口：`443`**（⚠️源端口留空） | 出站：`blocked` | 服务端禁 QUIC，强制 WhatsApp 等回落 TCP |
| **5** | 协议：`bittorrent` | 出站：`blocked` | 屏蔽 BT 下载，防 VPS 版权封机 |
| **6** | 入站：勾选你的 **VLESS / Hysteria2 / VMess** 入站 | 负载均衡：`luodi-auto` | 放行所有代理流量走固定 IP 落地（**必须排最后**） |

---

## 八、 上线验收清单

- [ ] 后台可通过 `https://你的域名:面板端口/面板路径` 无证书警告访问
- [ ] 订阅链接 `https://你的域名:2096/...` 可在电脑 Clash、iPhone 小火箭 / Loon Lite 正常拉取全部节点
- [ ] 连上节点后访问 `https://ipinfo.io`，确认显示为**固定落地 IP**
- [ ] 电脑与手机访问 Google、WhatsApp 均顺畅，国内网站与大文件更新走直连
- [ ] 512MB VPS 已完成 1GB Swap 扩容，Xray 日志级别恢复为 `warning` 且 Reality `show` 已关闭
