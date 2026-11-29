#!/bin/sh
# =========================================================================
# Hysteria 2 (Gecko) + AnyTLS Alpine 部署腳本 (NAT VPS 專用 + 域名證書完全版)
# 適用: Alpine Linux 3.20+ (OpenRC)
#
# 用法:
#   sh install.sh -d example.com                          # HTTP-01 (需 80 端口映射)
#   sh install.sh -d example.com -w cf                    # DNS-01 (Cloudflare, 需 CF_Token)
#   CF_Token=xxxx sh install.sh -d example.com -w cf      # 環境變量方式傳 Token
#   sh install.sh -d example.com -e admin@example.com     # 指定 Let's Encrypt 註冊郵箱
#
# 其他參數 (可選):
#   -p <端口>   自定義 Hysteria2 (UDP) 端口
#   -t <端口>   自定義 AnyTLS (TCP) 端口
#   -i <IP|域名> 手動指定服務器地址 (默認使用 -d 的域名)
#   -w <提供商>  DNS 提供商 (僅支持 cf=Cloudflare, 其余請自行用 acme.sh)
#   -h          顯示幫助
# =========================================================================
set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; PLAIN='\033[0m'

CUSTOM_DOMAIN="" ; CUSTOM_HY_PORT="" ; CUSTOM_ATLS_PORT="" ; CUSTOM_IP="" ; DNS_MODE="" ; ACME_EMAIL=""

while getopts "d:p:t:i:w:e:h" opt; do
  case $opt in
    d) CUSTOM_DOMAIN=$OPTARG ;;
    p) CUSTOM_HY_PORT=$OPTARG ;;
    t) CUSTOM_ATLS_PORT=$OPTARG ;;
    i) CUSTOM_IP=$OPTARG ;;
    w) DNS_MODE=$OPTARG ;;
    e) ACME_EMAIL=$OPTARG ;;
    h) echo "用法: $0 -d <域名> [選項]"
       echo "  -d <域名>     域名 (必填, 證書與 SNI 均使用此域名)"
       echo "  -p <端口>     Hysteria2 (UDP) 端口, 不填自動分配"
       echo "  -t <端口>     AnyTLS (TCP) 端口, 不填自動分配"
       echo "  -i <IP|域名>  分享鏈接服務器地址 (默認用 -d 域名)"
       echo "  -w cf         使用 Cloudflare DNS-01 驗證 (需 CF_Token 環境變量)"
       echo "                不指定 -w 則用 HTTP-01 (需 80 端口可從公網訪問)"
       echo "  -e <郵箱>     Let's Encrypt 註冊郵箱 (可選)"
       exit 0 ;;
  esac
done

if [ "$(id -u)" != "0" ]; then echo -e "${RED}錯誤: 請使用 root 運行${PLAIN}"; exit 1; fi
if [ -z "$CUSTOM_DOMAIN" ]; then
  echo -e "${RED}錯誤: 必須用 -d 指定域名${PLAIN}"; exit 1
fi
DOMAIN="$CUSTOM_DOMAIN"
echo -e "${GREEN}=== 開始部署 Hysteria2 + AnyTLS (域名證書版) ===${PLAIN}"
echo -e "${CYAN}域名: ${DOMAIN}${PLAIN}"

# ===== [1/7] 基礎環境 =====
echo -e "${YELLOW}[1/7] 配置系統環境...${PLAIN}"
if ! grep -q "dns.podman" /etc/resolv.conf 2>/dev/null; then
  [ ! -s /etc/resolv.conf ] && printf "nameserver 1.1.1.1\n" > /etc/resolv.conf
fi
command -v apk >/dev/null 2>&1 || { echo -e "${RED}僅支持 Alpine Linux${PLAIN}"; exit 1; }
apk update -q
apk add --no-cache curl openssl ca-certificates unzip socat cronie

# ===== [2/7] 端口分配 =====
echo -e "${YELLOW}[2/7] 端口與密碼初始化...${PLAIN}"
PORT_POOL_START=40000 ; PORT_POOL_END=60000
rand_port() {
  R=$(head -c 4 /dev/urandom 2>/dev/null | cksum | awk '{print $1}')
  case "$R" in ''|*[!0-9]*) R=0 ;; esac
  echo $(( (R % (PORT_POOL_END - PORT_POOL_START + 1)) + PORT_POOL_START ))
}
gen_distinct_port() {
  EX=$1 ; TRY=0
  while [ $TRY -lt 100 ]; do
    P=$(rand_port)
    [ -z "$EX" ] || [ "$P" != "$EX" ] && { echo "$P"; return 0; }
    TRY=$((TRY+1))
  done
  return 1
}
validate_port() { case "$1" in ''|*[!0-9]*) echo -e "${RED}端口必須為純數字${PLAIN}"; return 1 ;; esac; return 0; }

if [ -n "$CUSTOM_HY_PORT" ]; then validate_port "$CUSTOM_HY_PORT" || exit 1; HY_PORT=$CUSTOM_HY_PORT
else HY_PORT=$(gen_distinct_port "") || { echo -e "${RED}端口分配失敗${PLAIN}"; exit 1; }; fi
if [ -n "$CUSTOM_ATLS_PORT" ]; then
  validate_port "$CUSTOM_ATLS_PORT" || exit 1
  [ "$CUSTOM_ATLS_PORT" = "$HY_PORT" ] && { echo -e "${RED}兩協議端口不得相同${PLAIN}"; exit 1; }
  ATLS_PORT=$CUSTOM_ATLS_PORT
else ATLS_PORT=$(gen_distinct_port "$HY_PORT") || { echo -e "${RED}端口分配失敗${PLAIN}"; exit 1; }; fi
echo -e "${CYAN}✔ hy2=${HY_PORT}/UDP, anytls=${ATLS_PORT}/TCP${PLAIN}"
echo -e "${YELLOW}提醒: 確認端口已在 NAT 轉發規則中放行 (hy2 需 UDP)${PLAIN}"

HY_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
HY_OBFS_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
ATLS_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)

ARCH=$(uname -m)
case "$ARCH" in x86_64|amd64) ARCH_STR="amd64" ;; aarch64|arm64) ARCH_STR="arm64" ;; *) ARCH_STR="amd64" ;; esac
mkdir -p /etc/hysteria /usr/local/bin /var/log && chmod 700 /etc/hysteria

# ===== [3/7] 下載核心 =====
echo -e "${YELLOW}[3/7] 下載核心組件...${PLAIN}"
HY_URL="https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${ARCH_STR}"
rm -f /tmp/hysteria
for url in "$HY_URL" "https://ghfast.top/$HY_URL"; do
  curl -fsSL --max-time 30 -o /tmp/hysteria "$url" && break
done
[ ! -s /tmp/hysteria ] && { echo -e "${RED}Hysteria2 下載失敗${PLAIN}"; exit 1; }
mv /tmp/hysteria /usr/local/bin/hysteria && chmod 755 /usr/local/bin/hysteria

ATLS_ZIP_URL=$(curl -s --max-time 10 "https://api.github.com/repos/anytls/anytls-go/releases/latest" \
  | grep "browser_download_url.*linux_${ARCH_STR}\.zip" | cut -d '"' -f 4 | head -n 1)
INSTALL_ATLS=0
if [ -n "$ATLS_ZIP_URL" ]; then
  rm -f /tmp/anytls.zip
  for url in "$ATLS_ZIP_URL" "https://ghfast.top/$ATLS_ZIP_URL"; do
    curl -fsSL --max-time 30 -o /tmp/anytls.zip "$url" && break
  done
  if [ -s /tmp/anytls.zip ]; then
    unzip -qo /tmp/anytls.zip -d /tmp/
    ATLS_BIN=$(find /tmp -maxdepth 1 -type f \( -name "anytls-server" -o -name "anytls" \) | head -n 1)
    if [ -n "$ATLS_BIN" ] && [ -s "$ATLS_BIN" ]; then
      INSTALL_ATLS=1 ; mv "$ATLS_BIN" /usr/local/bin/anytls-server && chmod 755 /usr/local/bin/anytls-server
    fi
  fi
fi
[ "$INSTALL_ATLS" != "1" ] && echo -e "${YELLOW}提示: AnyTLS 下載失敗, 僅部署 Hysteria2${PLAIN}"

# ===== [4/7] 內核 UDP 緩衝區 =====
echo -e "${YELLOW}[4/7] 內核 UDP 緩衝區調優...${PLAIN}"
cat > /etc/sysctl.d/99-hysteria.conf <<'EOF'
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.udp_mem=1048576 2097152 4194304
EOF
sysctl -p /etc/sysctl.d/99-hysteria.conf 2>/dev/null || \
  echo -e "${YELLOW}提示: 容器內可能受限, 參數已寫入配置文件${PLAIN}"

# ===== [5/7] acme.sh 簽發域名證書 =====
echo -e "${YELLOW}[5/7] 使用 acme.sh 簽發 ${DOMAIN} 證書...${PLAIN}"
curl https://get.acme.sh | sh -s email=${ACME_EMAIL:-admin@${DOMAIN}} >/dev/null 2>&1 \
  || { echo -e "${RED}acme.sh 安裝失敗${PLAIN}"; exit 1; }
ACME="$HOME/.acme.sh/acme.sh"
CERT_DIR=/etc/hysteria

rc-service hysteria2 stop >/dev/null 2>&1 || true   # 避免端口衝突

if [ "$DNS_MODE" = "cf" ]; then
  # ---- Cloudflare DNS-01 (NAT VPS 推薦) ----
  [ -z "$CF_Token" ] && [ -z "$CF_Key" ] && {
    echo -e "${RED}錯誤: 請以 CF_Token=<Cloudflare API Token> 環境變量提供憑據${PLAIN}"; exit 1; }
  export CF_Token CF_Account_ID CF_Zone_ID
  $ACME --issue --dns dns_cf -d "$DOMAIN" --keylength ec-256 \
    --install-cert "$DOMAIN" --ecc \
    --cert-file "$CERT_DIR/cert.crt" --key-file "$CERT_DIR/key.key" \
    --fullchain-file "$CERT_DIR/cert.crt" \
    --reloadcmd "rc-service hysteria2 restart; [ -f /etc/init.d/anytls ] && rc-service anytls restart" \
    || { echo -e "${RED}證書簽發失敗${PLAIN}"; exit 1; }
else
  # ---- HTTP-01 (需 80 端口可從公網訪問; NAT 需映射 80) ----
  socat TCP-LISTEN:80,fork,reuseaddr SYSTEM:"echo HTTP/1.1 200 OK';sleep 5" >/dev/null 2>&1 &
  SOCAT_PID=$!
  sleep 1
  $ACME --issue -d "$DOMAIN" --standalone --keylength ec-256 ${ACME_EMAIL:+--accountemail "$ACME_EMAIL"} \
    --install-cert "$DOMAIN" \
    --cert-file "$CERT_DIR/cert.crt" --key-file "$CERT_DIR/key.key" \
    --fullchain-file "$CERT_DIR/cert.crt" \
    --reloadcmd "rc-service hysteria2 restart; [ -f /etc/init.d/anytls ] && rc-service anytls restart" \
    || { kill $SOCAT_PID 2>/dev/null; echo -e "${RED}HTTP-01 簽發失敗 (NAT VPS 請確認 80 端口已映射, 或改用 -w cf)${PLAIN}"; exit 1; }
  kill $SOCAT_PID 2>/dev/null || true
fi
chmod 600 "$CERT_DIR/key.key"
echo -e "${CYAN}✔ 證書已安裝至 ${CERT_DIR}/cert.crt 與 key.key (自動續期已配置)${PLAIN}"

HY_SNI="$DOMAIN"   # SNI 直接使用域名
cat > "$CERT_DIR/config.yaml" <<EOF
listen: :${HY_PORT}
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
    url: https://www.bing.com
    rewriteHost: true
tls:
  cert: ${CERT_DIR}/cert.crt
  key: ${CERT_DIR}/key.key
EOF

# ===== [6/7] info.env + OpenRC 服務 + hys 管理命令 =====
echo -e "${YELLOW}[6/7] 寫入配置與服務單元...${PLAIN}"
# 服務器地址優先級: -i > -d 域名
SERVER_IP="${CUSTOM_IP:-$DOMAIN}"
IP_SOURCE=$([ -n "$CUSTOM_IP" ] && echo "manual" || echo "domain")

# 節點鏈接名: 協議-國家-域名/IP末2字符
gen_remark() {
  HOST_GR="$1"
  case "$HOST_GR" in \[*\]) HOST_GR="${HOST_GR#\[}"; HOST_GR="${HOST_GR%\]}" ;; esac
  case "$HOST_GR" in
    *:*) LAST=$(printf '%s' "$HOST_GR" | awk -F: '{for(i=NF;i>=1;i--) if($i!=""){print $i;exit}}') ;;
    *)   LAST=$(printf '%s' "$HOST_GR" | awk -F. '{print $NF}') ;;
  esac
  LEN=$(printf '%s' "$LAST" | wc -c); LEN=$((LEN-1))
  case "$LEN" in
    0) TAIL="00" ;;
    1) TAIL="0$(printf '%s' "$LAST" | cut -c1 | tr 'a-f' 'A-F')" ;;
    *) TAIL=$(printf '%s' "$LAST" | rev | cut -c1-2 | rev | tr 'a-f' 'A-F') ;;
  esac
  CC=$(curl -s --max-time 5 "http://ip-api.com/line/${HOST_GR}?fields=countryCode" 2>/dev/null | tr -d '\n\r ')
  case "$CC" in [A-Za-z][A-Za-z]) CC=$(printf '%s' "$CC" | tr 'a-z' 'A-Z') ;; *) CC="NA" ;; esac
  echo "${CC}-${TAIL}"
}
REMARK=$(gen_remark "$SERVER_IP")

cat > /etc/hysteria/info.env <<EOF
DOMAIN=${DOMAIN}
HY_PORT=${HY_PORT}
ATLS_PORT=${ATLS_PORT}
HY_PASS=${HY_PASS}
HY_OBFS_PASS=${HY_OBFS_PASS}
ATLS_PASS=${ATLS_PASS}
HY_SNI=${HY_SNI}
SERVER_IP=${SERVER_IP}
REMARK=${REMARK}
EOF
chmod 600 /etc/hysteria/info.env

cat > /etc/init.d/hysteria2 <<'EOF'
#!/sbin/openrc-run
name="hysteria2"
description="Hysteria2 QUIC proxy server"
command="/usr/local/bin/hysteria"
command_args="server -c /etc/hysteria/config.yaml"
command_background="yes"
pidfile="/run/hysteria2.pid"
output_log="/var/log/hysteria.log"
error_log="/var/log/hysteria.log"
depend() { need net; use dns; }
EOF
chmod +x /etc/init.d/hysteria2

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
depend() { need net; use dns; }
EOF
chmod +x /etc/init.d/anytls
fi

cat > /usr/local/bin/hys <<'HYSEOF'
#!/bin/sh
# hys - 域名證書版管理命令
INFO_ENV=/etc/hysteria/info.env
HY_CONFIG=/etc/hysteria/config.yaml
GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; PLAIN='\033[0m'
[ "$(id -u)" = "0" ] || { echo "請使用 root"; exit 1; }
[ -f "$INFO_ENV" ] || { echo "未找到 info.env"; exit 1; }
. "$INFO_ENV"

format_host() { case "$1" in *:*) echo "[$1]" ;; *) echo "$1" ;; esac; }

gen_remark() {
  H="$1"
  case "$H" in \[*\]) H="${H#\[}"; H="${H%\]}" ;; esac
  case "$H" in
    *:*) L=$(printf '%s' "$H" | awk -F: '{for(i=NF;i>=1;i--) if($i!=""){print $i;exit}}') ;;
    *)   L=$(printf '%s' "$H" | awk -F. '{print $NF}') ;;
  esac
  LEN=$(printf '%s' "$L" | wc -c); LEN=$((LEN-1))
  case "$LEN" in
    0) T="00" ;;
    1) T="0$(printf '%s' "$L" | cut -c1 | tr 'a-f' 'A-F')" ;;
    *) T=$(printf '%s' "$L" | rev | cut -c1-2 | rev | tr 'a-f' 'A-F') ;;
  esac
  CC=$(curl -s --max-time 5 "http://ip-api.com/line/${H}?fields=countryCode" 2>/dev/null | tr -d '\n\r ')
  case "$CC" in [A-Za-z][A-Za-z]) CC=$(printf '%s' "$CC" | tr 'a-z' 'A-Z') ;; *) CC="NA" ;; esac
  echo "${CC}-${T}"
}

print_help() {
  cat <<'HEOF'
用法: hys <子命令> [參數]
  set hy2 <port>      修改 Hysteria2 (UDP) 端口
  set anytls <port>   修改 AnyTLS (TCP) 端口
  setip <IP|域名>     修改分享鏈接地址 (自動重算鏈接名)
  newpass             重新生成 Hysteria2 認證密碼
  newobfs             重新生成 Hysteria2 混淆密碼
  newatlspass         重新生成 AnyTLS 密碼
  renewcert           手動續期證書 (一般 acme.sh 自動完成)
  info                顯示配置與分享鏈接 (含全部密碼)
  start|stop|restart|status
  help
注: 證書為可信 CA 簽發, 鏈接無需 pinSHA256 / insecure
HEOF
}

validate_port() { case "$1" in ''|*[!0-9]*) echo "端口須為純數字"; return 1 ;; esac; return 0; }

print_links() {
  HOST_F=$(format_host "$SERVER_IP")
  echo ""
  echo -e "${GREEN}=== 當前配置 (域名: ${DOMAIN}) ===${PLAIN}"
  echo -e " 服務器地址  : ${CYAN}${SERVER_IP}${PLAIN}"
  echo -e " Hy2 端口    : ${CYAN}${HY_PORT}${PLAIN} (UDP)"
  echo -e " AnyTLS 端口 : ${CYAN}${ATLS_PORT}${PLAIN} (TCP)"
  echo -e " SNI         : ${CYAN}${HY_SNI}${PLAIN}"
  echo -e " Hy2 認證密碼: ${CYAN}${HY_PASS}${PLAIN}"
  echo -e " Hy2 混淆密碼: ${CYAN}${HY_OBFS_PASS}${PLAIN}"
  echo -e " AnyTLS 密碼 : ${CYAN}${ATLS_PASS}${PLAIN}"
  echo -e " 節點鏈接名  : ${CYAN}hy2-${REMARK} / atls-${REMARK}${PLAIN}"
  echo ""
  echo -e "${YELLOW}[Hysteria2 鏈接]${PLAIN}"
  echo -e "${CYAN}hy2://${HY_PASS}@${HOST_F}:${HY_PORT}?sni=${HY_SNI}&obfs=gecko&obfs-password=${HY_OBFS_PASS}#hy2-${REMARK}${PLAIN}"
  echo ""
  echo -e "${YELLOW}[AnyTLS 鏈接]${PLAIN}"
  echo -e "${CYAN}anytls://${ATLS_PASS}@${HOST_F}:${ATLS_PORT}?sni=${HY_SNI}#atls-${REMARK}${PLAIN}"
  echo ""
}

do_set_hy2() {
  P=$1
  [ "$P" = "$HY_PORT" ] && { echo "端口未變"; return 0; }
  [ "$P" = "$ATLS_PORT" ] && { echo -e "${RED}與 AnyTLS 端口衝突${PLAIN}"; return 1; }
  sed -i "s|^listen:.*|listen: :${P}|" "$HY_CONFIG"
  sed -i "s|^HY_PORT=.*|HY_PORT=${P}|" "$INFO_ENV"
  rc-service hysteria2 restart >/dev/null 2>&1; . "$INFO_ENV"
  echo -e "${GREEN}✔ Hy2 端口 → ${P}${PLAIN}"; print_links
}
do_set_anytls() {
  [ ! -f /etc/init.d/anytls ] && { echo -e "${RED}AnyTLS 未安裝${PLAIN}"; return 1; }
  P=$1
  [ "$P" = "$ATLS_PORT" ] && { echo "端口未變"; return 0; }
  [ "$P" = "$HY_PORT" ] && { echo -e "${RED}與 Hy2 端口衝突${PLAIN}"; return 1; }
  sed -i "s|^ATLS_PORT=.*|ATLS_PORT=${P}|" "$INFO_ENV"
  sed -i "s|^-l :.*-p|-l :${P} -p|" /etc/init.d/anytls
  rc-service anytls restart >/dev/null 2>&1; . "$INFO_ENV"
  echo -e "${GREEN}✔ AnyTLS 端口 → ${P}${PLAIN}"; print_links
}
cmd_setip() {
  N=$1
  [ -z "$N" ] && { echo "用法: hys setip <IP|域名>"; return 1; }
  case "$N" in \[*\]) N="${N#\[}"; N="${N%\]}" ;; esac
  case "$N" in *[!0-9a-zA-Z.:_-]*) echo -e "${RED}非法字符${PLAIN}"; return 1 ;; esac
  [ "$N" = "$SERVER_IP" ] && { echo "地址未變"; return 0; }
  NR=$(gen_remark "$N")
  sed -i "s|^SERVER_IP=.*|SERVER_IP=${N}|" "$INFO_ENV"
  sed -i "s|^REMARK=.*|REMARK=${NR}|" "$INFO_ENV"
  . "$INFO_ENV"
  echo -e "${GREEN}✔ 地址 → ${N}${PLAIN}"; print_links
}
cmd_newpass() {
  NP=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
  sed -i "s|^HY_PASS=.*|HY_PASS=${NP}|" "$INFO_ENV"
  sed -i "s|^  password: .*|  password: ${NP}|" "$HY_CONFIG"
  rc-service hysteria2 restart >/dev/null 2>&1; . "$INFO_ENV"
  echo -e "${GREEN}✔ Hy2 密碼已更新${PLAIN}"; print_links
}
cmd_newobfs() {
  NO=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
  sed -i "s|^HY_OBFS_PASS=.*|HY_OBFS_PASS=${NO}|" "$INFO_ENV"
  sed -i "s|^    password: .*|    password: ${NO}|" "$HY_CONFIG"
  rc-service hysteria2 restart >/dev/null 2>&1; . "$INFO_ENV"
  echo -e "${GREEN}✔ Hy2 混淆密碼已更新${PLAIN}"; print_links
}
cmd_newatlspass() {
  [ ! -f /etc/init.d/anytls ] && { echo -e "${RED}AnyTLS 未安裝${PLAIN}"; return 1; }
  NA=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
  sed -i "s|^ATLS_PASS=.*|ATLS_PASS=${NA}|" "$INFO_ENV"
  sed -i "s|-p [0-9a-zA-Z]*|-p ${NA}|" /etc/init.d/anytls
  rc-service anytls restart >/dev/null 2>&1; . "$INFO_ENV"
  echo -e "${GREEN}✔ AnyTLS 密碼已更新${PLAIN}"; print_links
}
cmd_renewcert() {
  ACME="$HOME/.acme.sh/acme.sh"
  "$ACME" --renew -d "$DOMAIN" --ecc --install-cert "$DOMAIN" \
    --cert-file /etc/hysteria/cert.crt --key-file /etc/hysteria/key.key \
    --fullchain-file /etc/hysteria/cert.crt \
    --reloadcmd "rc-service hysteria2 restart; [ -f /etc/init.d/anytls ] && rc-service anytls restart"
  echo -e "${GREEN}✔ 證書續期完成${PLAIN}"
}
case "$1" in
  set) shift
       case "$1" in
         hy2) validate_port "$2" && do_set_hy2 "$2" ;;
         anytls) validate_port "$2" && do_set_anytls "$2" ;;
         *) echo "用法: hys set <hy2|anytls> <port>" ;;
       esac ;;
  setip) cmd_setip "$2" ;;
  newpass) cmd_newpass ;;
  newobfs) cmd_newobfs ;;
  newatlspass) cmd_newatlspass ;;
  renewcert) cmd_renewcert ;;
  info) print_links ;;
  start) rc-service hysteria2 start; [ -f /etc/init.d/anytls ] && rc-service anytls start ;;
  stop) rc-service hysteria2 stop 2>/dev/null; [ -f /etc/init.d/anytls ] && rc-service anytls stop 2>/dev/null ;;
  restart) rc-service hysteria2 restart; [ -f /etc/init.d/anytls ] && rc-service anytls restart ;;
  status) rc-service hysteria2 status; [ -f /etc/init.d/anytls ] && rc-service anytls status ;;
  help|-h|--help|"") print_help ;;
  *) echo "未知命令: $1"; print_help; exit 1 ;;
esac
HYSEOF
chmod 755 /usr/local/bin/hys

# ===== [7/7] 啟動 =====
echo -e "${YELLOW}[7/7] 啟動服務...${PLAIN}"
pkill -f "^/usr/local/bin/hysteria server" 2>/dev/null || true
[ "$INSTALL_ATLS" = "1" ] && pkill -f "^/usr/local/bin/anytls-server" 2>/dev/null || true
sleep 1
rc-update add hysteria2 default
rc-service hysteria2 start
[ "$INSTALL_ATLS" = "1" ] && { rc-update add anytls default; rc-service anytls start; }
sleep 2
rc-service hysteria2 status || true
[ "$INSTALL_ATLS" = "1" ] && rc-service anytls status || true

# 設置 acme.sh 自動續期計劃任務 (acme.sh 安裝時自帶 cron, 此處確保 cronie 運行)
rc-update add cronie default 2>/dev/null || true
rc-service cronie start 2>/dev/null || true

HOST_F=$SERVER_IP
echo -e "\n${GREEN}================================================================${PLAIN}"
echo -e "${GREEN}🎉 域名證書版部署成功!${PLAIN}"
echo -e "${GREEN}================================================================${PLAIN}"
echo -e " 🌐 域名        : ${CYAN}${DOMAIN}${PLAIN}"
echo -e " 📍 鏈接地址    : ${CYAN}${SERVER_IP}${PLAIN} (可 hys setip 修改)"
echo -e " 🔢 Hy2 端口    : ${CYAN}${HY_PORT}${PLAIN} (UDP) | AnyTLS: ${CYAN}${ATLS_PORT}${PLAIN} (TCP)"
echo -e " 🔐 密碼見下方鏈接 / hys info 可隨時查看${PLAIN}"
echo -e "----------------------------------------------------------------"
echo -e "${YELLOW}[Hysteria 2 鏈接]${PLAIN}"
echo -e "${CYAN}hy2://${HY_PASS}@${HOST_F}:${HY_PORT}?sni=${DOMAIN}&obfs=gecko&obfs-password=${HY_OBFS_PASS}#hy2-${REMARK}${PLAIN}"
[ "$INSTALL_ATLS" = "1" ] && {
  echo -e "\n${YELLOW}[AnyTLS 鏈接]${PLAIN}"
  echo -e "${CYAN}anytls://${ATLS_PASS}@${HOST_F}:${ATLS_PORT}?sni=${DOMAIN}#atls-${REMARK}${PLAIN}"
}
echo -e "${GREEN}================================================================${PLAIN}"
echo -e "${YELLOW}[NAT VPS 檢查清單]${PLAIN}"
echo -e " 1. 轉發規則放行 ${HY_PORT}/UDP 與 ${ATLS_PORT}/TCP"
echo -e " 2. 域名 DNS A/AAAA 記錄指向面板入站 IP"
echo -e " 3. HTTP-01 需 80 端口映射 (建議改用 -w cf DNS-01 免開 80)"
echo -e " 4. 證書由 acme.sh 自動續期 (cronie 已啟動), 手動續期: hys renewcert"
echo -e "${YELLOW}[管理命令]${PLAIN}"
echo -e " hys info / set / setip / newpass / newobfs / newatlspass / renewcert / restart / status"
echo -e "${GREEN}================================================================${PLAIN}"
