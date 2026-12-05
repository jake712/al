#!/bin/sh
# =========================================================================
# Hysteria 2 (Gecko) x4 实例 + AnyTLS Alpine 部署脚本
# (NAT VPS 专用 / 无需 iptables / 4 连续端口 + 4 条链接)
#
# 端口设计:
# - 随机选取起始端口 N (默认池 40000-40096, 保证 N+4 不越界)
# - Hysteria2 : N, N+1, N+2, N+3 (4 个连续 UDP 端口, 4 个独立实例)
# - AnyTLS : N+4 (TCP, 与 hy2 完全错开)
# - 生成 4 条 hy2 链接 (每端口一条) + 1 条 anytls 链接
# - 客户端可把 4 条 hy2 链接做成自动故障转移分组 = 等效端口跳跃
#
# NAT VPS 面板只需一一对应转发:
# N/UDP, N+1/UDP, N+2/UDP, N+3/UDP, (N+4)/TCP
#
# hys 管理命令:
# hys setall <起始端口> 一键更换 hy2(N..N+3) + anytls(N+4) 端口 (30000-59996) 并输出全部新链接
# hys set hy2 <起始端口> 4 个连续端口整体迁移 (N..N+3, anytls 顺延为 N+4)
# hys set anytls <port> 单独改 anytls 端口
# hys setip <IP|域名> 修正分享链接地址
# hys newpass / newobfs / info / start / stop / restart / status
# =========================================================================
set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; PLAIN='\033[0m'

# ===== 全局公共函数 (修复: 第7步输出链接需要 format_host, 原版只定义在 hys 内) =====
format_host() {
    case "$1" in
    *:*) echo "[$1]" ;;
    *) echo "$1" ;;
    esac
}

CUSTOM_HY_BASE=""
CUSTOM_ATLS_PORT=""
CUSTOM_IP=""

while getopts "p:t:i:h" opt; do
    case $opt in
    p) CUSTOM_HY_BASE=$OPTARG ;;
    t) CUSTOM_ATLS_PORT=$OPTARG ;;
    i) CUSTOM_IP=$OPTARG ;;
    h)
        echo "用法: $0 [选项]"
        echo " -p <起始端口> 自定义 Hysteria2 起始端口 N (占用 N..N+3, 可选)"
        echo " -t <端口> 自定义 AnyTLS (TCP) 端口 (可选, 默认 N+4)"
        echo " -i <IP|域名> 手动指定服务器地址 (推荐! 填服务商面板的入站 IP)"
        echo " 也可用环境变量: FORCE_SERVER_IP=<IP> $0"
        echo " -h 显示本帮助"
        echo "注: NAT VPS 需转发 N..N+3 (UDP) 与 anytls 端口 (TCP)"
        exit 0
        ;;
    esac
done

if [ "$(id -u)" != "0" ]; then
    echo -e "${RED}错误: 请使用 root 权限运行此脚本！${PLAIN}"
    exit 1
fi

echo -e "${GREEN}=== 开始部署 Hysteria 2 x4 (Gecko) + AnyTLS (NAT VPS / 无 iptables) ===${PLAIN}"

# ===== [1/7] 基础环境与依赖 =====
echo -e "${YELLOW}[1/7] 检查并配置系统环境...${PLAIN}"
if ! grep -q "nameserver" /etc/resolv.conf 2>/dev/null; then
    printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
fi
if ! command -v apk >/dev/null 2>&1; then
    echo -e "${RED}错误: 未检测到 apk 包管理器，本脚本仅支持 Alpine Linux${PLAIN}"
    exit 1
fi
apk update -q
apk add --no-cache curl openssl ca-certificates unzip openrc

# ===== [2/7] 端口分配: 4 连续 hy2 端口 + anytls = N+4 =====
echo -e "${YELLOW}[2/7] 正在初始化端口与安全密钥...${PLAIN}"
# ---- 端口池: 起始端口 N 的可选范围 (保证 N+4 也在池内) ----
# ⚠ NAT VPS 请改成服务商实际可转发的端口段
PORT_POOL_START=40000
PORT_POOL_END=40096
# ------------------------
rand_num() {
    R_RN=$(head -c 4 /dev/urandom 2>/dev/null | cksum | awk '{print $1}')
    case "$R_RN" in
    ''|*[!0-9]*) R_RN=0 ;;
    esac
    echo "$R_RN"
}
validate_port() {
    case "$1" in
    ''|*[!0-9]*) echo -e "${RED}错误: 端口必须是纯数字${PLAIN}"; return 1 ;;
    esac
    return 0
}
check_base_range() {
    if [ "$1" -lt "$PORT_POOL_START" ] || [ "$1" -gt $((PORT_POOL_END - 4)) ]; then
        echo -e "${RED}错误: 起始端口 $1 越界, 需在 ${PORT_POOL_START}-$((PORT_POOL_END - 4)) 之间 (保证 N..N+4 都在池内)${PLAIN}"
        return 1
    fi
    return 0
}

# --- Hysteria2 起始端口 N ---
if [ -n "$CUSTOM_HY_BASE" ]; then
    validate_port "$CUSTOM_HY_BASE" || exit 1
    check_base_range "$CUSTOM_HY_BASE" || exit 1
    HY_BASE=$CUSTOM_HY_BASE
    echo -e "${CYAN}✔ Hysteria2 使用指定起始端口: ${HY_BASE}${PLAIN}"
else
    RN=$(rand_num)
    SPAN=$((PORT_POOL_END - 4 - PORT_POOL_START + 1))
    HY_BASE=$(( (RN % SPAN) + PORT_POOL_START ))
    echo -e "${CYAN}✔ Hysteria2 已自动分配起始端口: ${HY_BASE}${PLAIN}"
fi
HY_PORT0=$HY_BASE
HY_PORT1=$((HY_BASE + 1))
HY_PORT2=$((HY_BASE + 2))
HY_PORT3=$((HY_BASE + 3))
HY_PORTS="${HY_PORT0} ${HY_PORT1} ${HY_PORT2} ${HY_PORT3}"

# --- AnyTLS 端口: 默认 N+4, 可用 -t 覆盖 (不得落入 hy2 的 4 端口) ---
if [ -n "$CUSTOM_ATLS_PORT" ]; then
    validate_port "$CUSTOM_ATLS_PORT" || exit 1
    for HP in $HY_PORTS; do
        if [ "$CUSTOM_ATLS_PORT" = "$HP" ]; then
            echo -e "${RED}错误: AnyTLS 端口 ${CUSTOM_ATLS_PORT} 与 Hysteria2 端口冲突${PLAIN}"
            exit 1
        fi
    done
    ATLS_PORT=$CUSTOM_ATLS_PORT
else
    ATLS_PORT=$((HY_BASE + 4))
fi
echo -e "${GREEN}✔ 端口确认:${PLAIN}"
echo -e " Hysteria2 (UDP x4): ${CYAN}${HY_PORT0} ${HY_PORT1} ${HY_PORT2} ${HY_PORT3}${PLAIN}"
echo -e " AnyTLS (TCP) : ${CYAN}${ATLS_PORT}${PLAIN}"
echo -e "${YELLOW}提醒: 请在 NAT 服务商面板转发以上 5 个端口 (hy2 为 UDP, anytls 为 TCP)${PLAIN}"

HY_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
HY_OBFS_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
ATLS_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)

ARCH=$(uname -m)
case "$ARCH" in
x86_64|amd64) ARCH_STR="amd64" ;;
aarch64|arm64) ARCH_STR="arm64" ;;
*) ARCH_STR="amd64" ;;
esac
mkdir -p /etc/hysteria /usr/local/bin /var/log
chmod 700 /etc/hysteria

# ===== [3/7] 下载核心组件 =====
echo -e "${YELLOW}[3/7] 下载核心组件...${PLAIN}"
HY_URL="https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${ARCH_STR}"
rm -f /tmp/hysteria
for url in "$HY_URL" "https://ghfast.top/$HY_URL"; do
    curl -fsSL --max-time 30 -o /tmp/hysteria "$url" && break
done
[ ! -s /tmp/hysteria ] && { echo -e "${RED}错误: Hysteria 2 下载失败${PLAIN}"; exit 1; }
mv /tmp/hysteria /usr/local/bin/hysteria
chmod 755 /usr/local/bin/hysteria

ATLS_API_URL="https://api.github.com/repos/anytls/anytls-go/releases/latest"
ATLS_ZIP_URL=$(curl -s --max-time 10 "$ATLS_API_URL" \
    | grep "browser_download_url.*linux_${ARCH_STR}\.zip" | cut -d '"' -f 4 | head -n 1)
INSTALL_ATLS=0
if [ -n "$ATLS_ZIP_URL" ]; then
    rm -f /tmp/anytls.zip
    for url in "$ATLS_ZIP_URL" "https://ghfast.top/$ATLS_ZIP_URL"; do
        if curl -fsSL --max-time 30 -o /tmp/anytls.zip "$url"; then break; fi
    done
    if [ -s /tmp/anytls.zip ]; then
        unzip -qo /tmp/anytls.zip -d /tmp/
        ATLS_BIN=$(find /tmp -maxdepth 1 -type f \( -name "anytls-server" -o -name "anytls" \) | head -n 1)
        if [ -n "$ATLS_BIN" ] && [ -s "$ATLS_BIN" ]; then
            INSTALL_ATLS=1
            mv "$ATLS_BIN" /usr/local/bin/anytls-server
            chmod 755 /usr/local/bin/anytls-server
        fi
    fi
fi
if [ "$INSTALL_ATLS" != "1" ]; then
    echo -e "${YELLOW}提示: AnyTLS 核心未能成功下载，将仅部署 Hysteria 2 x4${PLAIN}"
fi

# ===== [4/7] 内核 UDP 缓冲区调优 =====
echo -e "${YELLOW}[4/7] 调整内核 UDP 缓冲区参数...${PLAIN}"
cat > /etc/sysctl.d/99-hysteria.conf <<'EOF'
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.udp_mem=1048576 2097152 4194304
EOF
sysctl -p /etc/sysctl.d/99-hysteria.conf 2>/dev/null || \
    echo -e "${YELLOW}提示: 内核参数应用失败 (NAT/LXC 容器内常见), 已写入配置文件${PLAIN}"

# ===== [5/7] 优选 SNI + 证书 + 生成 4 份 hy2 配置 =====
echo -e "${YELLOW}[5/7] 智能优选 SNI 并生成证书与配置 (x4 实例)...${PLAIN}"
SNI_CANDIDATES="www.amd.com www.apple.com pypi.org www.samsung.com www.sony.com www.oracle.com www.deb.debian.org"
OPTIMIZED_SNI="www.bing.com"
LOWEST_LATENCY=9999
for domain in $SNI_CANDIDATES; do
    latency=$(curl -o /dev/null -s -w '%{time_connect}\n' --connect-timeout 2 -m 3 "https://$domain" 2>/dev/null || echo "999")
    is_better=$(awk -v l="$latency" -v min="$LOWEST_LATENCY" 'BEGIN {if (l > 0 && l < min) print 1; else print 0}')
    if [ "$is_better" = "1" ]; then
        LOWEST_LATENCY=$latency
        OPTIMIZED_SNI=$domain
    fi
done

rm -f /etc/hysteria/key.key /etc/hysteria/cert.crt
openssl ecparam -name prime256v1 -genkey -noout -out /etc/hysteria/key.key 2>/dev/null
openssl req -new -x509 -key /etc/hysteria/key.key -out /etc/hysteria/cert.crt \
    -subj "/CN=${OPTIMIZED_SNI}" -days 3650 2>/dev/null
chmod 600 /etc/hysteria/key.key
PIN_SHA256=$(openssl x509 -in /etc/hysteria/cert.crt -noout -fingerprint -sha256 \
    | awk -F= '{gsub(":","",$2); print tolower($2)}')

# 4 个实例共用同一证书/密码/SNI, 仅 listen 端口不同
gen_hy_config() {
    PORT_GC=$1
    cat > /etc/hysteria/config-${PORT_GC}.yaml <<EOF
listen: :${PORT_GC}

auth:
  type: password
  password: ${HY_PASS}

obfs:
  type: gecko
  gecko:
    password: ${HY_OBFS_PASS}

masquerade:
  type: proxy
  proxy:
    url: https://${OPTIMIZED_SNI}
    rewriteHost: true

tls:
  cert: /etc/hysteria/cert.crt
  key: /etc/hysteria/key.key
EOF
}
gen_hy_config "$HY_PORT0"
gen_hy_config "$HY_PORT1"
gen_hy_config "$HY_PORT2"
gen_hy_config "$HY_PORT3"

# ===== [6/7] info.env + OpenRC 服务单元 (x4) + hys 管理命令 =====
echo -e "${YELLOW}[6/7] 写入配置数据库与服务单元...${PLAIN}"
SERVER_IP="$CUSTOM_IP"
IP_SOURCE="manual"
if [ -z "$SERVER_IP" ] && [ -n "$FORCE_SERVER_IP" ]; then
    SERVER_IP="$FORCE_SERVER_IP"
    IP_SOURCE="env"
fi
if [ -z "$SERVER_IP" ]; then
    IP_SOURCE="auto"
    DETECTED_IP=$(curl -4s --max-time 4 api.ipify.org 2>/dev/null || true)
    [ -z "$DETECTED_IP" ] && DETECTED_IP=$(curl -4s --max-time 4 ifconfig.me 2>/dev/null || true)
    [ -z "$DETECTED_IP" ] && DETECTED_IP=$(curl -6s --max-time 4 api64.ipify.org 2>/dev/null || true)
    SERVER_IP="${DETECTED_IP:-YOUR_SERVER_IP}"
fi
gen_remark() {
    HOST_GR="$1"
    case "$HOST_GR" in
    \[*\]) HOST_GR="${HOST_GR#\[}"; HOST_GR="${HOST_GR%\]}" ;;
    esac
    case "$HOST_GR" in
    *:*) LAST_GROUP_GR=$(printf '%s' "$HOST_GR" | awk -F: '{for(i=NF;i>=1;i--) if($i!="") {print $i; exit}}') ;;
    *) LAST_GROUP_GR=$(printf '%s' "$HOST_GR" | awk -F. '{print $NF}') ;;
    esac
    LEN_GR=$(printf '%s' "$LAST_GROUP_GR" | wc -c)
    LEN_GR=$((LEN_GR - 1))
    case "$LEN_GR" in
    0) TAIL_GR="00" ;;
    1) TAIL_GR="0$(printf '%s' "$LAST_GROUP_GR" | cut -c1 | tr 'a-f' 'A-F')" ;;
    *) TAIL_GR=$(printf '%s' "$LAST_GROUP_GR" | rev | cut -c1-2 | rev | tr 'a-f' 'A-F') ;;
    esac
    CC_GR=$(curl -s --max-time 5 "http://ip-api.com/line/${HOST_GR}?fields=countryCode" 2>/dev/null | tr -d '\n\r ')
    case "$CC_GR" in
    [A-Za-z][A-Za-z]) CC_GR=$(printf '%s' "$CC_GR" | tr 'a-z' 'A-Z') ;;
    *) CC_GR="NA" ;;
    esac
    echo "${CC_GR}-${TAIL_GR}"
}
REMARK=$(gen_remark "$SERVER_IP")
echo -e "${CYAN}✔ 节点链接名: hy2-<1-4>-${REMARK} / atls-${REMARK}${PLAIN}"
echo ""
echo -e "${YELLOW}═══════════ IP 确认提示 (NAT VPS 必读) ═══════════${PLAIN}"
echo -e " 当前使用的地址 : ${CYAN}${SERVER_IP}${PLAIN}"
case "$IP_SOURCE" in
manual) echo -e " 来源 : 手动指定 (-i 参数)" ;;
env) echo -e " 来源 : 环境变量 FORCE_SERVER_IP" ;;
*)
    echo -e " 来源 : ${RED}自动检测 (出站 IP)${PLAIN}"
    echo -e " ${YELLOW}⚠ NAT VPS 客户端连接的是【面板入站 IP】, 不符时用 hys setip 修正${PLAIN}"
    ;;
esac
echo -e "${YELLOW}══════════════════════════════════════════════════${PLAIN}"
echo ""

cat > /etc/hysteria/info.env <<EOF
HY_BASE=${HY_BASE}
HY_PORTS="${HY_PORTS}"
ATLS_PORT=${ATLS_PORT}
HY_PASS=${HY_PASS}
HY_OBFS_PASS=${HY_OBFS_PASS}
ATLS_PASS=${ATLS_PASS}
HY_SNI=${OPTIMIZED_SNI}
HY_PIN=${PIN_SHA256}
SERVER_IP=${SERVER_IP}
REMARK=${REMARK}
EOF
chmod 600 /etc/hysteria/info.env

# Hysteria2 x4 服务单元 (hysteria2-1 .. hysteria2-4)
IDX=1
for HP in $HY_PORTS; do
    cat > /etc/init.d/hysteria2-${IDX} <<EOF
#!/sbin/openrc-run
name="hysteria2-${IDX}"
description="Hysteria2 QUIC proxy server (instance ${IDX}, port ${HP})"
command="/usr/local/bin/hysteria"
command_args="server -c /etc/hysteria/config-${HP}.yaml"
command_background="yes"
pidfile="/run/hysteria2-${IDX}.pid"
output_log="/var/log/hysteria-${HP}.log"
error_log="/var/log/hysteria-${HP}.log"
depend() {
    need net
    use dns
}
EOF
    chmod +x /etc/init.d/hysteria2-${IDX}
    IDX=$((IDX + 1))
done

if [ "$INSTALL_ATLS" = "1" ]; then
    cat > /etc/init.d/anytls <<EOF
#!/sbin/openrc-run
. /etc/hysteria/info.env
name="anytls"
description="AnyTLS TLS proxy server"
command="/usr/local/bin/anytls-server"
command_args="-l :${ATLS_PORT} -p ${ATLS_PASS}"
command_background="yes"
pidfile="/run/anytls.pid"
output_log="/var/log/anytls.log"
error_log="/var/log/anytls.log"
depend() {
    need net
    use dns
}
EOF
    chmod +x /etc/init.d/anytls
fi

# 安装 hys 管理命令 (含新增 setall 一键换端口功能)
cat > /usr/local/bin/hys <<'HYSEOF'
#!/bin/sh
# =========================================================================
# hys - Hysteria2 x4 + AnyTLS 一站式管理命令 (NAT VPS / 无 iptables)
# hys setall <起始端口> 一键更换 hy2(N..N+3)+anytls(N+4) 端口 (30000-59996) 并输出新链接
# hys set hy2 <起始端口> 4 个连续端口整体迁移 (N..N+3, anytls 顺延 N+4)
# hys set anytls <port> 单独改 AnyTLS (TCP) 端口
# hys setip <IP|域名> 修正分享链接中的服务器地址
# hys newpass / newobfs / info / start / stop / restart / status
# =========================================================================
INFO_ENV=/etc/hysteria/info.env
GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; PLAIN='\033[0m'

format_host() {
    case "$1" in
    *:*) echo "[$1]" ;;
    *) echo "$1" ;;
    esac
}

if [ "$(id -u)" != "0" ]; then
    echo "错误: 请使用 root 权限运行 hys"
    exit 1
fi

if [ ! -f "$INFO_ENV" ]; then
    echo "错误: 未找到 $INFO_ENV，请先运行部署脚本"
    exit 1
fi

. "$INFO_ENV"
HY_PORTS="${HY_PORTS:-$HY_BASE}"

gen_remark() {
    HOST_GR="$1"
    case "$HOST_GR" in
    \[*\]) HOST_GR="${HOST_GR#\[}"; HOST_GR="${HOST_GR%\]}" ;;
    esac
    case "$HOST_GR" in
    *:*) LAST_GROUP_GR=$(printf '%s' "$HOST_GR" | awk -F: '{for(i=NF;i>=1;i--) if($i!="") {print $i; exit}}') ;;
    *) LAST_GROUP_GR=$(printf '%s' "$HOST_GR" | awk -F. '{print $NF}') ;;
    esac
    LEN_GR=$(printf '%s' "$LAST_GROUP_GR" | wc -c)
    LEN_GR=$((LEN_GR - 1))
    case "$LEN_GR" in
    0) TAIL_GR="00" ;;
    1) TAIL_GR="0$(printf '%s' "$LAST_GROUP_GR" | cut -c1 | tr 'a-f' 'A-F')" ;;
    *) TAIL_GR=$(printf '%s' "$LAST_GROUP_GR" | rev | cut -c1-2 | rev | tr 'a-f' 'A-F') ;;
    esac
    CC_GR=$(curl -s --max-time 5 "http://ip-api.com/line/${HOST_GR}?fields=countryCode" 2>/dev/null | tr -d '\n\r ')
    case "$CC_GR" in
    [A-Za-z][A-Za-z]) CC_GR=$(printf '%s' "$CC_GR" | tr 'a-z' 'A-Z') ;;
    *) CC_GR="NA" ;;
    esac
    echo "${CC_GR}-${TAIL_GR}"
}

validate_port() {
    case "$1" in
    ''|*[!0-9]*) echo -e "${RED}错误: 端口必须是纯数字${PLAIN}"; return 1 ;;
    esac
    return 0
}

print_links() {
    HOST_F=$(format_host "$SERVER_IP")
    echo ""
    echo -e "${GREEN}=== 当前配置 ===${PLAIN}"
    echo -e " 服务器地址 : ${CYAN}${SERVER_IP}${PLAIN}"
    IDX_PL=1
    for HP in $HY_PORTS; do
        echo -e " Hy2 端口 ${IDX_PL} : ${CYAN}${HP}${PLAIN} (UDP)"
        IDX_PL=$((IDX_PL + 1))
    done
    echo -e " AnyTLS 端口 : ${CYAN}${ATLS_PORT}${PLAIN} (TCP)"
    echo -e " 伪装 SNI : ${CYAN}${HY_SNI}${PLAIN}"
    echo -e " Hy2 认证 : ${CYAN}${HY_PASS}${PLAIN}"
    echo -e " Hy2 obfs : ${CYAN}gecko / ${HY_OBFS_PASS}${PLAIN}"
    echo -e " Hy2 pin : ${CYAN}${HY_PIN}${PLAIN}"
    echo -e " AnyTLS 密码 : ${CYAN}${ATLS_PASS}${PLAIN}"
    echo ""
    echo -e "${YELLOW}[Hysteria2 链接 x4]${PLAIN}"
    IDX_PL=1
    for HP in $HY_PORTS; do
        HNAME="hy2${IDX_PL}-${REMARK}"
        echo -e "${CYAN}hy2://${HY_PASS}@${HOST_F}:${HP}?pinSHA256=${HY_PIN}&sni=${HY_SNI}&obfs=gecko&obfs-password=${HY_OBFS_PASS}#${HNAME}${PLAIN}"
        IDX_PL=$((IDX_PL + 1))
    done
    if [ -f /etc/init.d/anytls ]; then
        echo ""
        echo -e "${YELLOW}[AnyTLS 链接]${PLAIN}"
        echo -e "${CYAN}anytls://${ATLS_PASS}@${HOST_F}:${ATLS_PORT}?sni=${HY_SNI}&insecure=1#atls-${REMARK}${PLAIN}"
    fi
    echo ""
    echo -e "${YELLOW}提示: 4 条 hy2 链接可导入客户端做成故障转移分组 (等效端口跳跃)${PLAIN}"
    echo -e "${YELLOW} 若地址与面板入站 IP 不符, 执行 hys setip <面板IP> 修正${PLAIN}"
    echo ""
}

# 重建 4 份 hy2 配置文件
regen_hy_configs() {
    for HP in $HY_PORTS; do
        cat > /etc/hysteria/config-${HP}.yaml <<EOF
listen: :${HP}

auth:
  type: password
  password: ${HY_PASS}

obfs:
  type: gecko
  gecko:
    password: ${HY_OBFS_PASS}

masquerade:
  type: proxy
  proxy:
    url: https://${HY_SNI}
    rewriteHost: true

tls:
  cert: /etc/hysteria/cert.crt
  key: /etc/hysteria/key.key
EOF
    done
}

# ===== 新增: 一键更换 hy2 + anytls 全部端口 =====
do_set_all() {
    NEW_BASE=$1
    # 范围检查: 30000-59996 (保证 N+4 不超过 60000)
    if [ "$NEW_BASE" -lt 30000 ] || [ "$NEW_BASE" -gt 59996 ]; then
        echo -e "${RED}错误: 起始端口需在 30000-59996 之间 (N..N+4 都要在 30000-60000 内)${PLAIN}"
        return 1
    fi
    NEW_PORTS="${NEW_BASE} $((NEW_BASE+1)) $((NEW_BASE+2)) $((NEW_BASE+3))"
    NEW_ATLS=$((NEW_BASE + 4))
    # 新端口占用检查 (尽力而为, 无 netstat 则跳过)
    if command -v netstat >/dev/null 2>&1; then
        for P in $NEW_PORTS $NEW_ATLS; do
            if netstat -tlnup 2>/dev/null | grep -q ":${P} "; then
                echo -e "${RED}错误: 端口 ${P} 已被其他进程占用${PLAIN}"
                return 1
            fi
        done
    fi

    OLD_PORTS="$HY_PORTS"
    OLD_ATLS="$ATLS_PORT"

    echo -e "${YELLOW}正在停止全部服务...${PLAIN}"
    for i in 1 2 3 4; do rc-service hysteria2-${i} stop 2>/dev/null; done
    [ -f /etc/init.d/anytls ] && rc-service anytls stop 2>/dev/null
    sleep 1

    # 更新 info.env
    sed -i "s|^HY_BASE=.*|HY_BASE=${NEW_BASE}|" "$INFO_ENV"
    sed -i "s|^HY_PORTS=.*|HY_PORTS=\"${NEW_PORTS}\"|" "$INFO_ENV"
    sed -i "s|^ATLS_PORT=.*|ATLS_PORT=${NEW_ATLS}|" "$INFO_ENV"
    . "$INFO_ENV"

    # 重建 4 份 hy2 配置文件
    regen_hy_configs

    # 重建 4 个 hy2 服务单元 (端口写死在单元文件里, 必须重写)
    IDX=1
    for HP in $HY_PORTS; do
        cat > /etc/init.d/hysteria2-${IDX} <<EOF
#!/sbin/openrc-run
name="hysteria2-${IDX}"
description="Hysteria2 QUIC proxy server (instance ${IDX}, port ${HP})"
command="/usr/local/bin/hysteria"
command_args="server -c /etc/hysteria/config-${HP}.yaml"
command_background="yes"
pidfile="/run/hysteria2-${IDX}.pid"
output_log="/var/log/hysteria-${HP}.log"
error_log="/var/log/hysteria-${HP}.log"
depend() {
    need net
    use dns
}
EOF
        chmod +x /etc/init.d/hysteria2-${IDX}
        IDX=$((IDX + 1))
    done

    # 重建 anytls 服务单元 (端口同样写死在单元文件里)
    if [ -f /etc/init.d/anytls ]; then
        cat > /etc/init.d/anytls <<EOF
#!/sbin/openrc-run
. /etc/hysteria/info.env
name="anytls"
description="AnyTLS TLS proxy server"
command="/usr/local/bin/anytls-server"
command_args="-l :${ATLS_PORT} -p ${ATLS_PASS}"
command_background="yes"
pidfile="/run/anytls.pid"
output_log="/var/log/anytls.log"
error_log="/var/log/anytls.log"
depend() {
    need net
    use dns
}
EOF
        chmod +x /etc/init.d/anytls
    fi

    # 清理不再使用的旧端口配置文件
    for OP in $OLD_PORTS; do
        case " $HY_PORTS " in
        *" $OP "*) ;;
        *) rm -f /etc/hysteria/config-${OP}.yaml ;;
        esac
    done

    echo -e "${YELLOW}正在启动全部服务...${PLAIN}"
    for i in 1 2 3 4; do rc-service hysteria2-${i} restart >/dev/null 2>&1; done
    [ -f /etc/init.d/anytls ] && rc-service anytls restart >/dev/null 2>&1
    sleep 1

    echo -e "${GREEN}✔ 端口已一键更换完成:${PLAIN}"
    echo -e " Hysteria2 (UDP x4) : ${CYAN}${HY_PORTS}${PLAIN}"
    echo -e " AnyTLS (TCP) : ${CYAN}${ATLS_PORT}${PLAIN}"
    echo -e "${YELLOW}提醒: 请在服务商面板同步转发以上 5 个端口 (旧端口 ${OLD_PORTS} ${OLD_ATLS} 可删除转发)${PLAIN}"
    print_links
}
# ===== 新增结束 =====

do_set_hy2() {
    NEW_BASE=$1
    if [ "$NEW_BASE" = "$HY_BASE" ]; then
        echo "Hysteria2 起始端口已是 ${NEW_BASE}，无需修改"
        return 0
    fi
    # 冲突检查: N..N+4 不得覆盖当前 anytls
    for OFF in 0 1 2 3 4; do
        if [ "$((NEW_BASE + OFF))" = "$ATLS_PORT" ]; then
            echo -e "${RED}错误: 新端口段 ${NEW_BASE}-$((NEW_BASE+4)) 与 AnyTLS 端口 ${ATLS_PORT} 冲突${PLAIN}"
            echo "提示: 先用 hys set anytls <port> 挪走 anytls, 或换一个起始端口"
            return 1
        fi
    done
    OLD_PORTS="$HY_PORTS"
    for i in 1 2 3 4; do rc-service hysteria2-${i} stop 2>/dev/null; done
    NEW_PORTS="${NEW_BASE} $((NEW_BASE+1)) $((NEW_BASE+2)) $((NEW_BASE+3))"
    sed -i "s|^HY_BASE=.*|HY_BASE=${NEW_BASE}|" "$INFO_ENV"
    sed -i "s|^HY_PORTS=.*|HY_PORTS=\"${NEW_PORTS}\"|" "$INFO_ENV"
    . "$INFO_ENV"
    regen_hy_configs
    for OP in $OLD_PORTS; do
        case " $HY_PORTS " in
        *" $OP "*) ;;
        *) rm -f /etc/hysteria/config-${OP}.yaml ;;
        esac
    done
    for i in 1 2 3 4; do rc-service hysteria2-${i} restart >/dev/null 2>&1; done
    echo -e "${GREEN}✔ Hysteria2 端口已整体迁移为: ${HY_PORTS}${PLAIN}"
    echo -e "${YELLOW}提醒: 请在服务商面板同步转发新端口 ${HY_PORTS} (UDP)${PLAIN}"
    print_links
}

do_set_anytls() {
    NEW_PORT=$1
    if [ ! -f /etc/init.d/anytls ]; then
        echo -e "${RED}错误: AnyTLS 未安装，无法修改其端口${PLAIN}"
        return 1
    fi
    if [ "$NEW_PORT" = "$ATLS_PORT" ]; then
        echo "AnyTLS 端口已是 ${NEW_PORT}，无需修改"
        return 0
    fi
    for HP in $HY_PORTS; do
        if [ "$NEW_PORT" = "$HP" ]; then
            echo -e "${RED}错误: 端口 ${NEW_PORT} 与 Hysteria2 冲突${PLAIN}"
            return 1
        fi
    done
    sed -i "s|^ATLS_PORT=.*|ATLS_PORT=${NEW_PORT}|" "$INFO_ENV"
    rc-service anytls restart >/dev/null 2>&1
    . "$INFO_ENV"
    echo -e "${GREEN}✔ AnyTLS 端口已更新为 ${ATLS_PORT} (TCP)${PLAIN}"
    echo -e "${YELLOW}提醒: 请在服务商面板同步转发 ${ATLS_PORT}/TCP${PLAIN}"
    print_links
}

cmd_set() {
    if [ $# -ne 2 ]; then
        echo -e "${RED}错误: 参数不足${PLAIN}"
        echo "用法: hys set <hy2|anytls> <port>"
        return 1
    fi
    case "$1" in
    hy2) validate_port "$2" && do_set_hy2 "$2" ;;
    anytls) validate_port "$2" && do_set_anytls "$2" ;;
    *) echo -e "${RED}错误: 未知目标 '$1'，可用值: hy2 / anytls${PLAIN}"; return 1 ;;
    esac
}

cmd_setip() {
    NEW_IP=$1
    if [ -z "$NEW_IP" ]; then
        echo "用法: hys setip <IP 或域名>"
        return 1
    fi
    case "$NEW_IP" in
    \[*\]) NEW_IP="${NEW_IP#\[}"; NEW_IP="${NEW_IP%\]}" ;;
    esac
    case "$NEW_IP" in
    *[!0-9a-zA-Z.:_-]*) echo -e "${RED}错误: 地址包含非法字符${PLAIN}"; return 1 ;;
    esac
    if [ "$NEW_IP" = "$SERVER_IP" ]; then
        echo "服务器地址已是 ${NEW_IP}，无需修改"
        return 0
    fi
    NEW_REMARK=$(gen_remark "$NEW_IP")
    sed -i "s|^SERVER_IP=.*|SERVER_IP=${NEW_IP}|" "$INFO_ENV"
    sed -i "s|^REMARK=.*|REMARK=${NEW_REMARK}|" "$INFO_ENV"
    . "$INFO_ENV"
    echo -e "${GREEN}✔ 服务器地址已更新为 ${NEW_IP}${PLAIN}"
    print_links
}

cmd_newpass() {
    NEW_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
    sed -i "s|^HY_PASS=.*|HY_PASS=${NEW_PASS}|" "$INFO_ENV"
    . "$INFO_ENV"
    regen_hy_configs
    for i in 1 2 3 4; do rc-service hysteria2-${i} restart >/dev/null 2>&1; done
    echo -e "${GREEN}✔ Hysteria2 认证密码已更新 (4 个实例同步)${PLAIN}"
    print_links
}

cmd_newobfs() {
    NEW_OBFS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
    sed -i "s|^HY_OBFS_PASS=.*|HY_OBFS_PASS=${NEW_OBFS}|" "$INFO_ENV"
    . "$INFO_ENV"
    regen_hy_configs
    for i in 1 2 3 4; do rc-service hysteria2-${i} restart >/dev/null 2>&1; done
    echo -e "${GREEN}✔ Hysteria2 混淆密码已更新 (4 个实例同步)${PLAIN}"
    print_links
}

cmd_start() {
    for i in 1 2 3 4; do rc-service hysteria2-${i} start; done
    [ -f /etc/init.d/anytls ] && rc-service anytls start
}

cmd_stop() {
    for i in 1 2 3 4; do rc-service hysteria2-${i} stop 2>/dev/null; done
    [ -f /etc/init.d/anytls ] && rc-service anytls stop 2>/dev/null
}

cmd_restart() {
    for i in 1 2 3 4; do rc-service hysteria2-${i} restart; done
    [ -f /etc/init.d/anytls ] && rc-service anytls restart
}

cmd_status() {
    for i in 1 2 3 4; do rc-service hysteria2-${i} status; done
    [ -f /etc/init.d/anytls ] && rc-service anytls status
}

print_help() {
    cat <<'HEOF'
用法: hys <子命令> [参数]
 setall <起始端口> 一键更换全部端口: hy2=N..N+3(UDP) + anytls=N+4(TCP), 范围 30000-59996
 set hy2 <起始端口> 4 个连续端口整体迁移 (N..N+3, 面板转发需同步)
 set anytls <port> 单独改 AnyTLS (TCP) 端口
 setip <IP|域名> 修正分享链接中的服务器地址 (NAT VPS 填面板入站 IP)
 newpass 重新生成 Hysteria2 认证密码 (4 实例同步)
 newobfs 重新生成 Hysteria2 混淆密码 (4 实例同步)
 info 显示当前配置与 4 条 hy2 链接 + 1 条 anytls 链接
 start / stop / restart / status
 help 显示本帮助

提示: 4 条 hy2 链接导入客户端后可做成自动故障转移分组, 等效端口跳跃
HEOF
}

case "$1" in
setall)
    if [ -z "$2" ]; then
        echo "用法: hys setall <起始端口> (30000-59996)"
        exit 1
    fi
    validate_port "$2" && do_set_all "$2"
    ;;
set) shift; cmd_set "$@" ;;
setip) cmd_setip "$2" ;;
newpass) cmd_newpass ;;
newobfs) cmd_newobfs ;;
info) print_links ;;
start) cmd_start ;;
stop) cmd_stop ;;
restart) cmd_restart ;;
status) cmd_status ;;
help|-h|--help|"") print_help ;;
*) echo "未知子命令: $1"; print_help; exit 1 ;;
esac
HYSEOF
chmod 755 /usr/local/bin/hys

# ===== [7/7] 启动服务并输出结果 =====
echo -e "${YELLOW}[7/7] 启动服务 (4 个 hy2 实例)...${PLAIN}"
# 清理旧进程/旧实例
for OP in $(ls /etc/hysteria/config-*.yaml 2>/dev/null | sed 's/.*config-\([0-9]*\)\.yaml/\1/' | sort -u); do
    case " $HY_PORTS " in
    *" $OP "*) ;;
    *) pkill -f "config-${OP}.yaml" 2>/dev/null || true ;;
    esac
done
pkill -f "^/usr/local/bin/hysteria server" 2>/dev/null || true
[ "$INSTALL_ATLS" = "1" ] && pkill -f "^/usr/local/bin/anytls-server -l" 2>/dev/null || true
for i in 1 2 3 4; do rc-service hysteria2-${i} stop 2>/dev/null || true; done
[ "$INSTALL_ATLS" = "1" ] && rc-service anytls stop 2>/dev/null || true
sleep 1
IDX=1
for HP in $HY_PORTS; do
    rc-update add hysteria2-${IDX} default
    rc-service hysteria2-${IDX} start || true
    IDX=$((IDX + 1))
done
if [ "$INSTALL_ATLS" = "1" ]; then
    rc-update add anytls default
    rc-service anytls start || true
fi
sleep 2
hys status || true
HOST_F=$(format_host "$SERVER_IP")

echo -e "\n${GREEN}================================================================${PLAIN}"
echo -e "${GREEN}🎉 部署成功！(4 连续 hy2 端口 + 4 条链接 + anytls = N+4)${PLAIN}"
echo -e "${GREEN}================================================================${PLAIN}"
echo -e " 📍 服务器地址 : ${CYAN}${SERVER_IP}${PLAIN}"
echo -e " 🔢 Hy2 端口 x4: ${CYAN}${HY_PORT0} ${HY_PORT1} ${HY_PORT2} ${HY_PORT3}${PLAIN} (UDP)"
echo -e " 🔢 AnyTLS 端口: ${CYAN}${ATLS_PORT}${PLAIN} (TCP)"
echo -e " 🌐 伪装 SNI : ${CYAN}${OPTIMIZED_SNI}${PLAIN}"
echo -e " 🔐 Hy2 指纹 : ${CYAN}${PIN_SHA256}${PLAIN}"
echo -e "----------------------------------------------------------------"
echo -e " [1] Hysteria 2 x4 (Gecko)"
echo -e " - 认证密码 : ${CYAN}${HY_PASS}${PLAIN}"
echo -e " - 混淆密码 : ${CYAN}${HY_OBFS_PASS}${PLAIN}"
if [ "$INSTALL_ATLS" = "1" ]; then
    echo -e " [2] AnyTLS"
    echo -e " - 认证密码 : ${CYAN}${ATLS_PASS}${PLAIN}"
fi
echo -e "----------------------------------------------------------------"
echo -e "${YELLOW}[Hysteria 2 直连链接 x4]${PLAIN}"
IDX=1
for HP in $HY_PORTS; do
    HNAME="hy2${IDX}-${REMARK}"
    echo -e "${CYAN}hy2://${HY_PASS}@${HOST_F}:${HP}?pinSHA256=${PIN_SHA256}&sni=${OPTIMIZED_SNI}&obfs=gecko&obfs-password=${HY_OBFS_PASS}#${HNAME}${PLAIN}"
    IDX=$((IDX + 1))
done
if [ "$INSTALL_ATLS" = "1" ]; then
    echo -e "\n${YELLOW}[AnyTLS 直连链接]${PLAIN}"
    echo -e "${CYAN}anytls://${ATLS_PASS}@${HOST_F}:${ATLS_PORT}?sni=${OPTIMIZED_SNI}&insecure=1#atls-${REMARK}${PLAIN}"
fi
echo -e "${GREEN}================================================================${PLAIN}"
echo -e "${RED}[⚠⚠⚠ 需要在服务商面板开放的端口清单]${PLAIN}"
echo -e " Hysteria2 (UDP) : ${CYAN}${HY_PORT0}, ${HY_PORT1}, ${HY_PORT2}, ${HY_PORT3}${PLAIN} (4 个端口, 每个 UDP 转发)"
echo -e " AnyTLS (TCP) : ${CYAN}${ATLS_PORT}${PLAIN}"
if [ "$INSTALL_ATLS" != "1" ]; then
    echo -e " (AnyTLS 未安装成功, TCP 端口暂不需要)"
fi
echo -e "${GREEN}================================================================${PLAIN}"
echo -e "${YELLOW}[NAT VPS 检查清单]${PLAIN}"
echo -e " 1. 确认链接中的地址是服务商面板的入站 IP (不符则: hys setip <面板IP>)"
echo -e " 2. 确认面板已转发 ${HY_PORTS} (UDP) 与 ${ATLS_PORT} (TCP)"
echo -e " 3. 不需要 iptables! 服务端 4 个实例直接监听 4 个端口"
echo -e " 4. 端口不在转发范围时: hys setall <新起始端口> 一键更换全部端口并输出新链接"
echo -e " 5. 客户端把 4 条 hy2 链接做成故障转移分组 = 等效端口跳跃"
echo -e "${YELLOW}[后续管理命令]${PLAIN}"
echo -e " hys setall <起始端口> # 一键更换 hy2(N..N+3)+anytls(N+4) 端口 (30000-59996) 并输出新链接"
echo -e " hys set hy2 <起始端口> # 4 连续端口整体迁移 (N..N+3)"
echo -e " hys set anytls <端口> # 单独改 anytls 端口"
echo -e " hys setip <IP> # 修正链接地址 (自动重算链接名)"
echo -e " hys info / status # 配置与链接 / 状态"
echo -e "${GREEN}================================================================${PLAIN}"
