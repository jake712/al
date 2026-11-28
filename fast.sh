#!/bin/sh
# =========================================================================
# fast.sh - Hysteria2 NAT VPS 網絡一鍵優化腳本 (無端口跳躍版)
# 功能:
#   [1] BBR + FQ 內核優化
#   [2] 鏈路質量測試 (iperf3 + mtr + ping)
#   [3] 帶寬聲明計算器 (根據實測值給出 80-85% 建議)
#   [4] QUIC 參數優化 (寫入 config.yaml)
#   [5] 擴展 SNI 候選並自動優選
#   [6] 網卡硬件加速
#   [7] 系統句柄/limits 提升
#   [8] 定期重測清單
# 用法: fast.sh [all|1-8|test|bw|help]
# =========================================================================
set -e

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; PLAIN='\033[0m'
INFO_ENV=/etc/hysteria/info.env
HY_CONFIG=/etc/hysteria/config.yaml

[ "$(id -u)" = "0" ] || { echo -e "${RED}請用 root 運行${PLAIN}"; exit 1; }
[ -f "$INFO_ENV" ] || { echo -e "${RED}未找到 $INFO_ENV，請先部署 Hysteria2${PLAIN}"; exit 1; }
. "$INFO_ENV"

# ---------- 依賴 ----------
install_deps() {
  echo -e "${YELLOW}[*] 安裝依賴...${PLAIN}"
  apk update -q
  apk add --no-cache iperf3 mtr iputils-ping bc ethtool curl openssl jq >/dev/null 2>&1 || true
}

# ---------- [1] BBR + FQ ----------
sysctl_optimize() {
  echo -e "${YELLOW}[1/8] BBR + FQ 內核優化...${PLAIN}"
  modprobe tcp_bbr 2>/dev/null || echo -e "${YELLOW}提示: tcp_bbr 模組載入失敗 (LXC 可能受限，不影響)${PLAIN}"

  cat > /etc/sysctl.d/99-fast.conf <<'EOF'
# ===== BBR + FQ =====
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# ===== TCP 優化 =====
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 60
net.ipv4.tcp_keepalive_intvl = 10
net.ipv4.tcp_keepalive_probes = 6
# ===== 緩衝區 (兼顧 UDP/QUIC) =====
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.core.rmem_default = 67108864
net.core.wmem_default = 67108864
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.ipv4.udp_mem = 1048576 2097152 4194304
# ===== 隊列/端口 =====
net.core.netdev_max_backlog = 100000
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 1024 65535
EOF

  if sysctl -p /etc/sysctl.d/99-fast.conf >/dev/null 2>&1; then
    echo -e "${GREEN}✔ 內核參數已應用${PLAIN}"
  else
    echo -e "${YELLOW}⚠ 部分參數在 LXC 中受限，已寫入 /etc/sysctl.d/99-fast.conf (宿主機重啟後生效)${PLAIN}"
  fi
  echo -e "  當前 CC: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '未知')"
  echo -e "  當前 qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo '未知')"
}

# ---------- [2] 鏈路質量測試 ----------
link_test() {
  echo -e "${YELLOW}[2/8] 鏈路質量測試 (按 Ctrl+C 中斷)...${PLAIN}"
  echo -e "${CYAN}--- 1) ICMP Ping (10 次) ---${PLAIN}"
  ping -c 10 "$SERVER_IP" || true

  echo -e "\n${CYAN}--- 2) MTR 路由分析 (每跳 10 次) ---${PLAIN}"
  mtr -rwzc 10 "$SERVER_IP" || echo -e "${YELLOW}mtr 不可用，跳過${PLAIN}"

  echo -e "\n${CYAN}--- 3) iperf3 UDP 帶寬階梯測試 (需在服務器另開終端跑 'iperf3 -s') ---${PLAIN}"
  echo -e "提示: 服務器執行: ${GREEN}iperf3 -s -p 5201${PLAIN}"
  read -p "服務器 iperf3 已啟動? [y/N]: " ans
  if [ "$ans" = "y" ]; then
    for bw in 10 50 100 200 500; do
      echo -e "${CYAN}>>> 測試 ${bw}Mbps ...${PLAIN}"
      iperf3 -c "$SERVER_IP" -p 5201 -u -b "${bw}M" -t 5 -i 1 2>/dev/null | \
        grep -E "^\[|receiver|sender|%/lost|lost/" || \
        echo -e "${RED}連接失敗，確認服務器 5201/UDP 已放行${PLAIN}"
    done
  fi
  echo -e "${GREEN}✔ 測試完成。觀察: 丟包率在某帶寬後非線性飆升 → 那就是運營商 UDP 整形閾值${PLAIN}"
}

# ---------- [3] 帶寬聲明計算器 ----------
bandwidth_calc() {
  echo -e "${YELLOW}[3/8] 帶寬聲明計算器${PLAIN}"
  read -p "請輸入實測下行帶寬 (Mbps, 如 300): " down_raw
  read -p "請輸入實測上行帶寬 (Mbps, 如 50): " up_raw
  case "$down_raw$up_raw" in ''|*[!0-9.]*) echo -e "${RED}請輸入數字${PLAIN}"; return 1;; esac

  DOWN_80=$(echo "$down_raw * 0.80" | bc | cut -d. -f1)
  DOWN_85=$(echo "$down_raw * 0.85" | bc | cut -d. -f1)
  UP_80=$(echo "$up_raw * 0.80" | bc | cut -d. -f1)
  UP_85=$(echo "$up_raw * 0.85" | bc | cut -d. -f1)

  echo ""
  echo -e "${GREEN}================ 建議聲明值 ================${PLAIN}"
  echo -e "  保守 (80%):  down=${CYAN}${DOWN_80} Mbps${PLAIN}  up=${CYAN}${UP_80} Mbps${PLAIN}"
  echo -e "  激進 (85%):  down=${CYAN}${DOWN_85} Mbps${PLAIN}  up=${CYAN}${UP_85} Mbps${PLAIN}"
  echo -e "${GREEN}============================================${PLAIN}"
  echo -e "${YELLOW}建議: 高丟包/共享網絡選 80%; 帶寬穩定選 85%${PLAIN}"

  read -p "是否寫入客戶端配置提示到 /etc/hysteria/bandwidth.txt? [y/N]: " w
  if [ "$w" = "y" ]; then
    cat > /etc/hysteria/bandwidth.txt <<EOF
# 客戶端帶寬聲明建議 ($(date '+%F'))
# 實測: down=${down_raw}Mbps up=${up_raw}Mbps
保守: down=${DOWN_80}Mbps up=${UP_80}Mbps
激進: down=${DOWN_85}Mbps up=${UP_85}Mbps
EOF
    echo -e "${GREEN}✔ 已保存到 /etc/hysteria/bandwidth.txt${PLAIN}"
  fi
}

# ---------- [4] QUIC 參數優化 ----------
quic_optimize() {
  echo -e "${YELLOW}[4/8] QUIC 參數優化...${PLAIN}"
  # 移除舊 quic 段避免重複
  sed -i '/^quic:/,/^$/d' "$HY_CONFIG" 2>/dev/null || true
  cat >> "$HY_CONFIG" <<'EOF'

quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
  maxIdleTimeout: 30s
  keepAlivePeriod: 10s
  disablePathMTUDiscovery: false
EOF
  rc-service hysteria2 restart 2>/dev/null && \
    echo -e "${GREEN}✔ QUIC 參數已寫入並重啟${PLAIN}" || \
    echo -e "${YELLOW}⚠ 已寫入 config.yaml，但重啟失敗，請手動 hys restart${PLAIN}"
}

# ---------- [5] 擴展 SNI 候選並優選 ----------
sni_expand() {
  echo -e "${YELLOW}[5/8] SNI 擴展優選...${PLAIN}"
  SNI_LIST="www.bing.com www.cloudflare.com www.apple.com www.amd.com pypi.org www.samsung.com www.sony.com www.oracle.com www.deb.debian.org www.amazon.com www.microsoft.com"
  BEST=""; BEST_T=999
  for d in $SNI_LIST; do
    t=$(curl -o /dev/null -s -w '%{time_connect}\n' --connect-timeout 2 -m 3 "https://$d" 2>/dev/null || echo 999)
    [ -z "$t" ] && t=999
    better=$(awk -v a="$t" -v b="$BEST_T" 'BEGIN{print (a>0 && a<b)?1:0}')
    if [ "$better" = "1" ]; then BEST_T=$t; BEST=$d; fi
  done
  [ -z "$BEST" ] && BEST="www.bing.com"
  echo -e "  最優 SNI: ${CYAN}${BEST}${PLAIN} (延遲 ${BEST_T}s)"

  # 更新 config.yaml masquerade
  sed -i "s|url: https://.*|url: https://${BEST}|" "$HY_CONFIG"
  # 重新簽證書
  openssl req -new -x509 -key /etc/hysteria/key.key -out /etc/hysteria/cert.crt \
    -subj "/CN=${BEST}" -days 3650 2>/dev/null
  NEW_PIN=$(openssl x509 -in /etc/hysteria/cert.crt -noout -fingerprint -sha256 | awk -F= '{gsub(":","",$2); print tolower($2)}')
  sed -i "s|^HY_SNI=.*|HY_SNI=${BEST}|" "$INFO_ENV"
  sed -i "s|^HY_PIN=.*|HY_PIN=${NEW_PIN}|" "$INFO_ENV"
  rc-service hysteria2 restart 2>/dev/null && \
    echo -e "${GREEN}✔ SNI/證書已更新並重啟${PLAIN}"
  hys info 2>/dev/null | head -5 || true
}

# ---------- [6] 網卡硬件加速 ----------
nic_optimize() {
  echo -e "${YELLOW}[6/8] 網卡硬件加速...${PLAIN}"
  NIC=$(ip route 2>/dev/null | awk '/default/{print $5; exit}')
  [ -z "$NIC" ] && NIC=eth0
  echo -e "  檢測網卡: ${CYAN}${NIC}${PLAIN}"
  ethtool -K "$NIC" gro on gso on tso on sg on 2>/dev/null && \
    echo -e "${GREEN}✔ GRO/GSO/TSO/SG 已開啟${PLAIN}" || \
    echo -e "${YELLOW}⚠ ethtool 調整受限 (LXC 常見)，已跳過${PLAIN}"
  ip link set dev "$NIC" txqueuelen 10000 2>/dev/null && \
    echo -e "${GREEN}✔ txqueuelen=10000${PLAIN}" || true
}

# ---------- [7] 系統句柄 ----------
limits_optimize() {
  echo -e "${YELLOW}[7/8] 系統句柄/limits...${PLAIN}"
  echo "* soft nofile 1048576" > /etc/security/limits.conf
  echo "* hard nofile 1048576" >> /etc/security/limits.conf
  grep -q "fs.file-max" /etc/sysctl.d/99-fast.conf 2>/dev/null || \
    echo "fs.file-max = 2097152" >> /etc/sysctl.d/99-fast.conf
  sysctl -p /etc/sysctl.d/99-fast.conf >/dev/null 2>&1 || true
  echo -e "${GREEN}✔ limits.conf + fs.file-max 已設置${PLAIN}"
}

# ---------- [8] 定期測試提示 ----------
schedule_hint() {
  echo -e "${YELLOW}[8/8] 定期重測建議${PLAIN}"
  cat > /etc/hysteria/RETEST.md <<'EOF'
# 每週重測清單
1. fast.sh test      → 鏈路質量
2. fast.sh bw        → 重新計算帶寬聲明
3. hys info          → 確認分享鏈接仍有效
4. 觀察 hys status / /var/log/hysteria.log
5. 如丟包率變化 > 5%: 調整帶寬聲明
EOF
  echo -e "  清單已保存: /etc/hysteria/RETEST.md"
  echo -e "  可加入 cron (示例，每週日 03:00 測速):"
  echo -e "  ${CYAN}0 3 * * 0 /usr/local/bin/fast.sh bw >> /var/log/fast-bw.log 2>&1${PLAIN}"
}

# ---------- 主入口 ----------
case "${1:-help}" in
  1|sysctl) sysctl_optimize ;;
  2|test)   install_deps; link_test ;;
  3|bw)     install_deps; bandwidth_calc ;;
  4|quic)   quic_optimize ;;
  5|sni)    install_deps; sni_expand ;;
  6|nic)    nic_optimize ;;
  7|limits) limits_optimize ;;
  8|hint)   schedule_hint ;;
  all)
    echo -e "${GREEN}===== 一鍵全量優化開始 =====${PLAIN}"
    install_deps
    sysctl_optimize
    nic_optimize
    limits_optimize
    quic_optimize
    sni_expand
    schedule_hint
    echo -e "${YELLOW}以下 2 項需交互/服務器配合，請單獨執行:${PLAIN}"
    echo -e "  ${CYAN}fast.sh test${PLAIN}   # 鏈路質量測試"
    echo -e "  ${CYAN}fast.sh bw${PLAIN}     # 帶寬聲明計算"
    echo -e "${GREEN}===== 完成，建議 hys restart =====${PLAIN}"
    hys restart 2>/dev/null || rc-service hysteria2 restart
    ;;
  help|-h|--help|*)
    cat <<'EOF'
用法: fast.sh <命令>
  all      一鍵執行非交互項
  1|sysctl BBR+FQ 內核優化
  2|test   鏈路質量測試 (ping/mtr/iperf3)
  3|bw     帶寬聲明計算器 (80/85%)
  4|quic   QUIC 參數優化
  5|sni    SNI 擴展優選
  6|nic    網卡硬件加速
  7|limits 系統句柄提升
  8|hint   生成定期重測清單
  help     本幫助
EOF
    ;;
esac
