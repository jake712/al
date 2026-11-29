#!/bin/ash
# Alpine Linux Cloudflare Tunnel 互動式安裝腳本（自動架構偵測）
set -e

echo "=== 📦 下載並安裝 Cloudflared ==="

# ---- 自動偵測系統架構 ----
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  CF_ARCH="amd64" ;;
    aarch64) CF_ARCH="arm64" ;;
    armv7l|armv6l|armhf) CF_ARCH="arm" ;;
    *)
        echo "❌ 不支援的架構: $ARCH"
        exit 1
        ;;
esac
echo "🔍 偵測到系統架構: $ARCH → 使用 cloudflared-linux-$CF_ARCH"

wget "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" -O /usr/bin/cloudflared
chmod +x /usr/bin/cloudflared
/usr/bin/cloudflared --version && echo "✅ 安裝成功"

echo ""
echo "=== 🔐 登入 Cloudflare ==="
echo "請複製以下連結到本機瀏覽器開啟並授權域名..."
/usr/bin/cloudflared tunnel login

echo ""
echo "=== 📝 互動式設定 ==="

# 1. 隧道名稱
read -p "請輸入隧道名稱 (預設: my-tunnel): " TUNNEL_NAME
TUNNEL_NAME=${TUNNEL_NAME:-my-tunnel}

# 2. 域名
read -p "請輸入要綁定的域名 (例如 app.example.com): " DOMAIN
while [[ ! "$DOMAIN" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; do
    echo "❌ 域名格式錯誤，請重新輸入"
    read -p "請輸入域名: " DOMAIN
done

# 3. 本地埠
read -p "請輸入本地服務埠 (預設: 8080): " LOCAL_PORT
LOCAL_PORT=${LOCAL_PORT:-8080}
while ! echo "$LOCAL_PORT" | grep -qE '^[0-9]+$' || [ "$LOCAL_PORT" -lt 1 ] || [ "$LOCAL_PORT" -gt 65535 ]; do
    echo "❌ 埠號必須是 1-65535 的數字"
    read -p "請重新輸入埠號: " LOCAL_PORT
done

# 4. 兜底狀態碼
read -p "兜底回傳狀態碼 (預設: 404): " FALLBACK
FALLBACK=${FALLBACK:-404}

echo ""
echo "=== 🔧 建立隧道: $TUNNEL_NAME ==="
/usr/bin/cloudflared tunnel create "$TUNNEL_NAME"

# 自動抓取 Tunnel ID
TUNNEL_ID=$(ls /root/.cloudflared/*.json 2>/dev/null | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)
if [ -z "$TUNNEL_ID" ]; then
    echo "❌ 無法自動取得 Tunnel ID，請手動輸入："
    read -p "Tunnel UUID: " TUNNEL_ID
fi
echo "✅ Tunnel ID: $TUNNEL_ID"

# 自動建立 DNS 記錄
echo "=== 🌐 建立 DNS 記錄: $DOMAIN ==="
/usr/bin/cloudflared tunnel route dns "$TUNNEL_NAME" "$DOMAIN"

echo ""
echo "=== 📝 寫入設定檔 ==="
mkdir -p /etc/cloudflared

cat > /etc/cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: /root/.cloudflared/$TUNNEL_ID.json

ingress:
  - hostname: $DOMAIN
    service: http://localhost:$LOCAL_PORT
  - service: http_status:$FALLBACK
EOF

cat /etc/cloudflared/config.yml

echo ""
echo "=== ⚙️ 建立 OpenRC 服務 ==="
cat > /etc/init.d/cloudflared << 'EOF'
#!/sbin/openrc-run

name="cloudflared"
description="Cloudflare Tunnel daemon"
command="/usr/bin/cloudflared"
command_args="tunnel --config /etc/cloudflared/config.yml run"
pidfile="/run/${RC_SVCNAME}.pid"
command_background="yes"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.log"

depend() {
    need net
    use logger
}
EOF

chmod +x /etc/init.d/cloudflared
touch /var/log/cloudflared.log

echo ""
echo "=== 🚀 啟動服務 ==="
rc-service cloudflared start
rc-update add cloudflared default
rc-service cloudflared status

echo ""
echo "======================================"
echo "✅ 部署完成！設定摘要："
echo "   系統架構 : $ARCH ($CF_ARCH)"
echo "   隧道名稱 : $TUNNEL_NAME"
echo "   Tunnel ID: $TUNNEL_ID"
echo "   綁定域名 : https://$DOMAIN"
echo "   本地服務 : http://localhost:$LOCAL_PORT"
echo "======================================"
echo "   日誌: tail -f /var/log/cloudflared.log"
cat > /etc/init.d/cloudflared << 'EOF'
#!/sbin/openrc-run

name="cloudflared"
description="Cloudflare Tunnel daemon"
command="/usr/local/bin/cloudflared"
command_args="tunnel run my-app-tunnel --config /root/.cloudflared/config.yml"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.log"

depend() {
    need net
    after net
}
EOF
sed -i 's|/usr/local/bin/cloudflared|/usr/bin/cloudflared|' /etc/init.d/cloudflared
chmod +x /etc/init.d/cloudflared
touch /var/log/cloudflared.log
rc-service cloudflared start
