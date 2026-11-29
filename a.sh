#!/bin/ash
# Alpine Cloudflare Tunnel — 已登入版（選單選隧道，免打字）
set -e

echo "=== 📦 檢查 / 安裝 Cloudflared ==="
if command -v cloudflared >/dev/null 2>&1; then
    echo "✅ 已安裝: $(cloudflared --version)"
else
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64)  CF_ARCH="amd64" ;;
        aarch64) CF_ARCH="arm64" ;;
        armv7l|armv6l) CF_ARCH="arm" ;;
        *) echo "❌ 不支援的架構: $ARCH"; exit 1 ;;
    esac
    echo "🔍 偵測架構: $ARCH → $CF_ARCH"
    wget "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" -O /usr/bin/cloudflared
    chmod +x /usr/bin/cloudflared
fi

echo ""
echo "=== 🔐 檢查登入狀態 ==="
if [ -f /root/.cloudflared/cert.pem ]; then
    echo "✅ 已登入（找到 cert.pem），跳過登入步驟"
else
    echo "⚠️ 尚未登入，開始授權..."
    /usr/bin/cloudflared tunnel login
fi

echo ""
echo "=== 📋 選擇隧道 ==="
# 列出現有隧道（跳過表頭）
cloudflared tunnel list 2>/dev/null | tail -n +2 > /tmp/tunnel_list.txt

echo "現有隧道："
i=1
while read -r ID NAME CREATED CONNS; do
    echo "  $i) $NAME  ($ID)"
    eval "T_ID_$i=$ID; T_NAME_$i=$NAME"
    i=$((i+1))
done < /tmp/tunnel_list.txt
NEW_OPT=$i
echo "  $NEW_OPT) ➕ 建立新隧道"

read -p "請選擇 [1-$NEW_OPT]: " CHOICE

if [ "$CHOICE" = "$NEW_OPT" ]; then
    read -p "新隧道名稱: " TUNNEL_NAME
    /usr/bin/cloudflared tunnel create "$TUNNEL_NAME"
    TUNNEL_ID=$(cloudflared tunnel list | grep "$TUNNEL_NAME" | awk '{print $1}')
else
    eval "TUNNEL_ID=\$T_ID_$CHOICE"
    eval "TUNNEL_NAME=\$T_NAME_$CHOICE"
fi
echo "✅ 使用隧道: $TUNNEL_NAME ($TUNNEL_ID)"

echo ""
echo "=== 📝 服務設定 ==="
read -p "要綁定的域名 (例如 jake712.kdns.fr): " DOMAIN
while [[ ! "$DOMAIN" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; do
    echo "❌ 格式錯誤，重新輸入"
    read -p "域名: " DOMAIN
done

read -p "本地服務埠 (預設: 80): " LOCAL_PORT
LOCAL_PORT=${LOCAL_PORT:-80}

echo ""
echo "=== 🌐 建立 DNS 記錄 ==="
/usr/bin/cloudflared tunnel route dns "$TUNNEL_NAME" "$DOMAIN" || echo "⚠️ DNS 已存在或失敗，請確認"

echo ""
echo "=== 📝 寫入設定檔 ==="
cat > /root/.cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: /root/.cloudflared/$TUNNEL_ID.json

ingress:
  - hostname: $DOMAIN
    service: http://localhost:$LOCAL_PORT
  - service: http_status:404
EOF
cat /root/.cloudflared/config.yml

echo ""
echo "=== ⚙️ 建立 OpenRC 服務 ==="
cat > /etc/init.d/cloudflared << EOF
#!/sbin/openrc-run

name="cloudflared"
description="Cloudflare Tunnel daemon"
command="/usr/bin/cloudflared"
command_args="tunnel run $TUNNEL_NAME --config /root/.cloudflared/config.yml"
command_background="yes"
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.log"

depend() {
    need net
    after net
}
EOF
chmod +x /etc/init.d/cloudflared
touch /var/log/cloudflared.log

echo ""
echo "=== 🚀 啟動服務 ==="
rc-service cloudflared restart 2>/dev/null || rc-service cloudflared start
rc-update add cloudflared default
rc-service cloudflared status

echo ""
echo "======================================"
echo "✅ 完成！"
echo "   隧道: $TUNNEL_NAME ($TUNNEL_ID)"
echo "   網址: https://$DOMAIN → localhost:$LOCAL_PORT"
echo "======================================"
