#!/bin/sh
# =========================================================================
# Xray VLESS+WebSocket Alpine 部署脚本 (CF CDN 回源专用)
# 用途: IPv4 被墙后, 借 Cloudflare CDN 接收入站
# 架构: 客户端 -> CF(443) -> 本机VLESS+WS -> 出网
# =========================================================================
set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; PLAIN='\033[0m'
CUSTOM_PORT=""; CUSTOM_UUID=""; CUSTOM_PATH=""; CUSTOM_DOMAIN=""

while getopts "p:u:w:d:h" opt; do
  case $opt in
    p) CUSTOM_PORT=$OPTARG ;;
    u) CUSTOM_UUID=$OPTARG ;;
    w) CUSTOM_PATH=$OPTARG ;;
    d) CUSTOM_DOMAIN=$OPTARG ;;   # 你的CF域名(仅用于显示)
    h) echo "用法: $0 [-p 端口] [-u UUID] [-w WS路径] [-d 域名]"
       echo "默认端口 2053 (CF 支持的HTTPS回源端口), 可选: 2053 2083 2087 2096 8443"
       exit 0 ;;
  esac
done

[ "$(id -u)" = "0" ] || { echo "请用 root 运行"; exit 1; }
command -v apk >/dev/null 2>&1 || { echo "仅支持 Alpine"; exit 1; }

apk update -q
apk add --no-cache curl unzip openrc

# ===== 端口 / UUID / 路径 =====
VPORT="${CUSTOM_PORT:-2053}"
UUID="${CUSTOM_UUID:-$(cat /proc/sys/kernel/random/uuid)}"
WSPATH="${CUSTOM_PATH:-/$(head -c 8 /dev/urandom | cksum | awk '{print $1}')}"
WSPATH="${WSPATH%/}"

ARCH=$(uname -m); case "$ARCH" in aarch64|arm64) XA="arm64-v8a";; *) XA="64";; esac

# ===== 下载 Xray =====
XURL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XA}.zip"
rm -rf /tmp/xrayzip /tmp/xraybin
mkdir -p /tmp/xraybin /usr/local/bin /etc/xray /var/log
for u in "$XURL" "https://ghfast.top/$XURL"; do
  curl -fsSL --max-time 60 -o /tmp/xrayzip "$u" && break
done
[ -s /tmp/xrayzip ] || { echo "Xray 下载失败"; exit 1; }
unzip -qo /tmp/xrayzip -d /tmp/xraybin
mv /tmp/xraybin/xray /usr/local/bin/xray && chmod 755 /usr/local/bin/xray

# ===== VLESS+WS 配置 (无TLS, TLS由CF终结) =====
cat > /etc/xray/config.json <<EOF
{
  "log": { "loglevel": "warning", "access": "/var/log/xray-access.log", "error": "/var/log/xray-error.log" },
  "inbounds": [{
    "port": ${VPORT},
    "listen": "0.0.0.0",
    "protocol": "vless",
    "settings": { "clients": [{ "id": "${UUID}", "level": 0 }], "decryption": "none" },
    "streamSettings": {
      "network": "ws",
      "wsSettings": { "path": "${WSPATH}" }
    }
  }],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
chmod 600 /etc/xray/config.json

# ===== info.env =====
cat > /etc/xray/info.env <<EOF
VPORT=${VPORT}
UUID=${UUID}
WSPATH=${WSPATH}
DOMAIN=${CUSTOM_DOMAIN:-YOUR_CF_DOMAIN}
EOF

# ===== OpenRC 服务单元 =====
cat > /etc/init.d/xray <<'EOF'
#!/sbin/openrc-run
name="xray"
description="Xray VLESS+WS server"
command="/usr/local/bin/xray"
command_args="run -c /etc/xray/config.json"
command_background="yes"
pidfile="/run/xray.pid"
output_log="/var/log/xray.log"
error_log="/var/log/xray.log"
depend() { need net use dns; }
EOF
chmod +x /etc/init.d/xray

# ===== hys 风格管理命令: xctl =====
cat > /usr/local/bin/xctl <<'XEOF'
#!/bin/sh
INFO=/etc/xray/info.env
[ "$(id -u)" = "0" ] || { echo "请用 root"; exit 1; }
[ -f "$INFO" ] || { echo "请先运行部署脚本"; exit 1; }
. "$INFO"
case "$1" in
  info)
    echo "=============================="
    echo " 端口    : ${VPORT} (TCP)"
    echo " UUID    : ${UUID}"
    echo " WS路径  : ${WSPATH}"
    echo " 域名    : ${DOMAIN}"
    echo "=============================="
    echo "[VLESS+WS 链接 (填你的CF域名)]"
    echo "vless://${UUID}@${DOMAIN}:${VPORT}?encryption=none&security=tls&sni=${DOMAIN}&type=ws&host=${DOMAIN}&path=${Wspath}${WSPATH}#vless-cdn"
    echo "注意: 客户端端口可填 443 (CF入口), 也可填 ${VPORT} 直连回源测试"
    ;;
  setport)
    sed -i "s/\"port\": ${VPORT}/\"port\": $2/" /etc/xray/config.json
    sed -i "s/^VPORT=.*/VPORT=$2/" "$INFO"; . "$INFO"
    rc-service xray restart; echo "✔ 端口已改为 $2"
    ;;
  newuuid)
    NU=$(cat /proc/sys/kernel/random/uuid)
    sed -i "s/\"id\": \"${UUID}\"/\"id\": \"${NU}\"/" /etc/xray/config.json
    sed -i "s/^UUID=.*/UUID=${NU}/" "$INFO"; . "$INFO"
    rc-service xray restart; echo "✔ UUID 已更新"; xctl info
    ;;
  start|stop|restart|status) rc-service xray "$1" ;;
  *) echo "用法: xctl info|setport <port>|newuuid|start|stop|restart|status" ;;
esac
XEOF
chmod 755 /usr/local/bin/xctl

# ===== 启动 =====
rc-update add xray default
rc-service xray stop 2>/dev/null || true
rc-service xray start
sleep 2
rc-service xray status || true

echo ""
echo "=============================="
echo "🎉 VLESS+WS 部署完成！"
echo " 监听 : 0.0.0.0:${VPORT} (TCP)"
echo " UUID : ${UUID}"
echo " WS路径: ${WSPATH}"
echo "=============================="
echo "[下一步 - Cloudflare 设置]"
echo " 1. 域名 AAAA 记录 -> 2001:470:1f12:465::354 , 开橙色云"
echo " 2. CF SSL/TLS 模式: 完全 (Full)"
echo " 3. 客户端连接: 域名:443, VLESS, WS, path=${WSPATH}, TLS开启, SNI=域名"
echo "[管理] xctl info / setport / newuuid / restart"
echo "=============================="
