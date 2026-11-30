#!/bin/sh
# =========================================================================
# Xray VLESS+WebSocket Alpine 一键部署脚本 (优选IP批量节点版)
# 用途: IPv4被墙时借 Cloudflare CDN 接收入站 (NAT VPS / LXC 适用)
# 架构: 客户端 -> CF(:443, 优选IP入口) -> 本机VLESS+WS -> 出网
#
# 选项:
#   -p <端口>   Xray 监听端口 (默认 2053; NAT VPS 建议用转发范围内端口)
#   -u <UUID>   自定义 UUID (默认自动生成)
#   -w <路径>   自定义 WS 路径 (默认随机)
#   -d <域名>   你的 CF 域名 (填了会生成完整分享链接)
#
# 管理命令:
#   xctl info     查看配置 + 输出全部节点链接 (域名版 + 优选IP批量版)
#   xctl setips   交互式/批量更新优选 IP 列表
#   xctl setport|setpath|setdomain|newuuid|start|stop|restart|status|log
# =========================================================================

set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; PLAIN='\033[0m'
CPORT=""; CUUID=""; CPATH=""; CDOMAIN=""

while getopts "p:u:w:d:h" opt; do
  case $opt in
    p) CPORT=$OPTARG ;;
    u) CUUID=$OPTARG ;;
    w) CPATH=$OPTARG ;;
    d) CDOMAIN=$OPTARG ;;
    h) echo "用法: $0 [-p 端口] [-u UUID] [-w WS路径] [-d 你的CF域名]"; exit 0 ;;
    *) echo "未知选项"; exit 1 ;;
  esac
done

[ "$(id -u)" = "0" ] || { echo -e "${RED}请用 root 运行${PLAIN}"; exit 1; }
command -v apk >/dev/null 2>&1 || { echo -e "${RED}仅支持 Alpine Linux${PLAIN}"; exit 1; }

echo -e "${GREEN}=== Xray VLESS+WS 部署开始 (Alpine / NAT VPS / CF CDN) ===${PLAIN}"

# ===== [1/6] 依赖 =====
echo -e "${YELLOW}[1/6] 安装依赖...${PLAIN}"
if ! grep -q "nameserver" /etc/resolv.conf 2>/dev/null; then
  printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
fi
apk update -q
apk add --no-cache curl unzip openrc

# ===== [2/6] 参数生成 =====
echo -e "${YELLOW}[2/6] 生成端口 / UUID / WS路径...${PLAIN}"
VPORT="${CPORT:-2053}"
UUID="${CUUID:-$(cat /proc/sys/kernel/random/uuid)}"
WSPATH="${CPATH:-/$(head -c 8 /dev/urandom | cksum | awk '{print $1}')}"
case "$WSPATH" in */) WSPATH="${WSPATH%/}" ;; esac
echo -e "${CYAN}✔ 端口: ${VPORT} (TCP) | UUID: ${UUID} | WS路径: ${WSPATH}${PLAIN}"

# ===== [3/6] 下载 Xray-core =====
echo -e "${YELLOW}[3/6] 下载 Xray-core...${PLAIN}"
ARCH=$(uname -m); case "$ARCH" in aarch64|arm64) XA="arm64-v8a" ;; *) XA="64" ;; esac
XURL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XA}.zip"
rm -rf /tmp/xrayzip /tmp/xraybin
mkdir -p /tmp/xraybin /usr/local/bin /etc/xray /var/log
DL_OK=0
for u in "$XURL" "https://ghfast.top/$XURL" "https://gh-proxy.com/$XURL"; do
  if curl -fsSL --max-time 90 -o /tmp/xrayzip "$u"; then DL_OK=1; break; fi
done
[ "$DL_OK" = "1" ] && [ -s /tmp/xrayzip ] || { echo -e "${RED}Xray 下载失败${PLAIN}"; exit 1; }
unzip -qo /tmp/xrayzip -d /tmp/xraybin
[ -s /tmp/xraybin/xray ] || { echo -e "${RED}解压失败, 未找到 xray 二进制${PLAIN}"; exit 1; }
mv /tmp/xraybin/xray /usr/local/bin/xray
chmod 755 /usr/local/bin/xray
rm -rf /tmp/xrayzip /tmp/xraybin
echo -e "${CYAN}✔ Xray 已安装: $(/usr/local/bin/xray version | head -n1)${PLAIN}"

# ===== [3.5/6] 常见 CF 入口 IP 备选池 =====
# 注: 这些是通用示例 IP, 最有效的是用 CloudflareSpeedTest 在手机同网络测出的结果替换
echo -e "${YELLOW}[3.5/6] 初始化优选 IP 列表 (可稍后用 xctl setips 更新)...${PLAIN}"
if [ ! -s /etc/xray/cdn_ips.txt ]; then
cat > /etc/xray/cdn_ips.txt <<'EOF'
104.16.43.2
104.16.160.3
104.17.147.22
104.18.32.115
104.19.95.1
172.64.32.5
172.67.68.167
162.159.135.7
162.159.152.4
141.101.115.1
190.93.246.1
108.162.236.1
EOF
fi
chmod 600 /etc/xray/cdn_ips.txt

# ===== [4/6] 配置文件 (VLESS+WS, 无TLS, TLS由CF终结) =====
echo -e "${YELLOW}[4/6] 写入配置...${PLAIN}"
cat > /etc/xray/config.json <<EOF
{
  "log": { "loglevel": "warning", "access": "/var/log/xray-access.log", "error": "/var/log/xray-error.log" },
  "inbounds": [
    {
      "port": ${VPORT},
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": { "clients": [ { "id": "${UUID}", "level": 0 } ], "decryption": "none" },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "${WSPATH}" }
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
chmod 600 /etc/xray/config.json

cat > /etc/xray/info.env <<EOF
VPORT=${VPORT}
UUID=${UUID}
WSPATH=${WSPATH}
DOMAIN=${CDOMAIN:-YOUR_CF_DOMAIN}
EOF
chmod 600 /etc/xray/info.env

# ===== [5/6] OpenRC 服务单元 + 管理命令 =====
echo -e "${YELLOW}[5/6] 写入服务单元与管理命令...${PLAIN}"
cat > /etc/init.d/xray <<'SEOF'
#!/sbin/openrc-run
name="xray"
description="Xray VLESS+WS server"
command="/usr/local/bin/xray"
command_args="run -c /etc/xray/config.json"
command_background="yes"
pidfile="/run/xray.pid"
output_log="/var/log/xray.log"
error_log="/var/log/xray.log"
depend() { need net; }
SEOF
sed -i 's/\r$//' /etc/init.d/xray
chmod +x /etc/init.d/xray

cat > /usr/local/bin/xctl <<'XEOF'
#!/bin/sh
INFO=/etc/xray/info.env
CONF=/etc/xray/config.json
IPLIST=/etc/xray/cdn_ips.txt
GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; PLAIN='\033[0m'
[ "$(id -u)" = "0" ] || { echo "请用 root"; exit 1; }
[ -f "$INFO" ] || { echo "请先运行部署脚本"; exit 1; }
. "$INFO"

make_link() {  # $1=入口IP或域名  $2=节点名
  echo "vless://${UUID}@$1:443?encryption=none&security=tls&sni=${DOMAIN}&fp=chrome&type=ws&host=${DOMAIN}&path=${WSPATH}#$2"
}

print_links() {
  echo ""
  echo -e "${GREEN}=== 当前配置 ===${PLAIN}"
  echo -e " 端口   : ${CYAN}${VPORT}${PLAIN} (TCP, CF Origin Rules 目标端口)"
  echo -e " UUID   : ${CYAN}${UUID}${PLAIN}"
  echo -e " WS路径 : ${CYAN}${WSPATH}${PLAIN}"
  echo -e " 域名   : ${CYAN}${DOMAIN}${PLAIN}"
  if [ "$DOMAIN" = "YOUR_CF_DOMAIN" ]; then
    echo -e "${YELLOW} ⚠ 尚未设置域名, 用 xctl setdomain <域名> 补填${PLAIN}"
  fi
  echo ""

  # [0] 域名版: 跟随 CNAME 优选池自动切换 (推荐)
  if [ "$DOMAIN" != "YOUR_CF_DOMAIN" ]; then
    echo -e "${YELLOW}[0] 域名版 (跟随 DNS/CNAME 优选池, 自动更新, 推荐)${PLAIN}"
    echo -e "${CYAN}$(make_link "$DOMAIN" "CDN-域名版")${PLAIN}"
    echo ""
  fi

  # [1..N] 优选 IP 批量版
  if [ -s "$IPLIST" ]; then
    N=$(grep -c . "$IPLIST")
    echo -e "${YELLOW}[优选 IP 批量节点] 共 ${N} 条 (导入手机实测延迟, 留最快的)${PLAIN}"
    i=1
    while read -r ip; do
      [ -z "$ip" ] && continue
      case "$ip" in \#*) continue ;; esac
      echo -e "${CYAN}$(make_link "$ip" "CDN-${i}-${ip}")${PLAIN}"
      i=$((i+1))
    done < "$IPLIST"
  else
    echo -e "${YELLOW}⚠ 未找到 ${IPLIST}, 用 xctl setips 添加优选 IP${PLAIN}"
  fi

  echo ""
  echo -e "${YELLOW}提示: 所有节点 SNI/Host 均为 ${DOMAIN}, 仅入口不同; CF 按域名回源, 任选最快的使用${PLAIN}"
  echo -e "${YELLOW}提示: 用 xctl setips 更新优选 IP (CFST 实测结果最准)${PLAIN}"
  echo ""
}

case "$1" in
  info) print_links ;;
  setips)
    if [ -n "$2" ]; then
      # 单个追加: xctl setips 1.2.3.4
      echo "$2" >> "$IPLIST"
      echo -e "${GREEN}✔ 已追加 $2, 当前列表:${PLAIN}"; cat "$IPLIST"
    else
      # 交互式: 每行一个 IP, Ctrl+D 结束
      echo "粘贴优选 IP (每行一个, 结束按 Ctrl+D):"
      cat >> "$IPLIST"
      echo -e "${GREEN}✔ 已保存, 当前列表 (${N:=0}$(grep -c . "$IPLIST") 条):${PLAIN}"
      cat "$IPLIST"
    fi
    print_links ;;
  setport)
    [ -n "$2" ] || { echo "用法: xctl setport <端口>"; exit 1; }
    case "$2" in ''|*[!0-9]*) echo "端口必须是纯数字"; exit 1 ;; esac
    sed -i "s/\"port\": ${VPORT}/\"port\": $2/" "$CONF"
    sed -i "s/^VPORT=.*/VPORT=$2/" "$INFO"; . "$INFO"
    rc-service xray restart
    echo -e "${GREEN}✔ 端口已改为 $2, 记得同步修改 CF Origin Rules 的目标端口${PLAIN}"
    print_links ;;
  setpath)
    [ -n "$2" ] || { echo "用法: xctl setpath /xxxx"; exit 1; }
    sed -i "s|\"path\": \"${WSPATH}\"|\"path\": \"$2\"|" "$CONF"
    sed -i "s|^WSPATH=.*|WSPATH=$2|" "$INFO"; . "$INFO"
    rc-service xray restart
    echo -e "${GREEN}✔ WS路径已更新${PLAIN}"; print_links ;;
  setdomain)
    [ -n "$2" ] || { echo "用法: xctl setdomain <域名>"; exit 1; }
    case "$2" in *[!0-9a-zA-Z.-]*) echo "域名含非法字符"; exit 1 ;; esac
    sed -i "s/^DOMAIN=.*/DOMAIN=$2/" "$INFO"; . "$INFO"
    echo -e "${GREEN}✔ 域名已更新${PLAIN}"; print_links ;;
  newuuid)
    NU=$(cat /proc/sys/kernel/random/uuid)
    sed -i "s/\"id\": \"${UUID}\"/\"id\": \"${NU}\"/" "$CONF"
    sed -i "s/^UUID=.*/UUID=${NU}/" "$INFO"; . "$INFO"
    rc-service xray restart
    echo -e "${GREEN}✔ UUID 已更新 (所有节点链接随之变化)${PLAIN}"; print_links ;;
  start|stop|restart|status) rc-service xray "$1" ;;
  log) tail -n 50 /var/log/xray.log ;;
  *) echo "用法: xctl info|setips <IP>|setport <端口>|setpath /xx|setdomain <域名>|newuuid|start|stop|restart|status|log" ;;
esac
XEOF
sed -i 's/\r$//' /usr/local/bin/xctl
chmod 755 /usr/local/bin/xctl

# ===== [6/6] 启动 =====
echo -e "${YELLOW}[6/6] 启动服务...${PLAIN}"
rc-update add xray default
rc-service xray stop 2>/dev/null || true
rc-service xray start
sleep 2
rc-service xray status || true

# 监听验证
if ss -tln 2>/dev/null | grep -q ":${VPORT} " || netstat -tln 2>/dev/null | grep -q ":${VPORT} "; then
  echo -e "${GREEN}✔ 端口 ${VPORT}/TCP 监听正常${PLAIN}"
else
  echo -e "${RED}⚠ 未检测到 ${VPORT} 监听, 查看日志: xctl log${PLAIN}"
fi

echo -e "\n${GREEN}========================================================${PLAIN}"
echo -e "${GREEN}🎉 VLESS+WS 部署完成！${PLAIN}"
echo -e " 端口   : ${VPORT}/TCP"
echo -e " UUID   : ${UUID}"
echo -e " WS路径 : ${WSPATH}"
echo -e " 管理   : xctl info / setips / setport / setpath / setdomain / restart / log"
echo -e "${GREEN}========================================================${PLAIN}"
echo -e "${YELLOW}[Cloudflare 设置清单]${PLAIN}"
echo -e "  1. DNS: AAAA 记录 -> 2001:470:1f12:465::354 , 开小黄云(已代理)"
echo -e "  2. SSL/TLS: 加密模式 = 完全 (Full)"
echo -e "  3. 规则 > Origin Rules > 新建规则:"
echo -e "     匹配: 主机名 = 你的域名"
echo -e "     目标端口改写为: ${VPORT}"
echo -e "  4. NAT 面板: 转发 外部${VPORT}/TCP -> 容器${VPORT}/TCP (同端口最省事)"
echo -e "  5. 客户端: 连 域名:443, VLESS+WS+TLS, path=${WSPATH}"
echo -e "${YELLOW}[优选 IP 说明]${PLAIN}"
echo -e "  · 内置 12 个通用 CF 入口 IP 示例, 可直接用但非最优"
echo -e "  · 最佳做法: 在手机同网络跑 CloudflareSpeedTest (./cfst -dd),"
echo -e "    把测出的 top IP 追加: xctl setips <IP>, 再 xctl info 重新复制链接"
echo -e "  · 或域名版走 CNAME 优选池 (如 cf.cname.vvhan.com) 自动跟随"
echo -e "${YELLOW}[别忘了] 先 warp o 关掉 WARP 全局再测试!${PLAIN}"
echo -e "${GREEN}========================================================${PLAIN}"
xctl info
