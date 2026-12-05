5-12-26 更新 新版本代碼一鍵生成HY2 4倨端口 + ANYTLS , hys setall 可一鍵更改端口

Alpine 一鍵安裝Hysteria 2 + AnyTls 不用過腦子單手有滑鼠就行

** 需在服務商打開後台 TCP/UDP

** 需在KARING 設定 -> TLS -> 跳過證書

![KARING](https://i.urusai.cc/QfFf8.gif)

```
bash <(wget -qO- -o- https://raw.githubusercontent.com/jake712/al/main/al.sh)
```

```
#新版本代碼
bash <(wget -qO- -o- https://raw.githubusercontent.com/jake712/al/main/hys.sh)
```

後台設定

hys set hy2 <端口>     # 只改 Hysteria2 (UDP) 端口"

hys set anytls <端口>  # 只改 AnyTLS (TCP) 端口"

hys info               # 查看当前配置与分享链接"

hys restart / status   # 重启 / 状态"

hys setip your.domain.com

hys setall 起始端口     * 重設端口

Ip6 使用版

```
bash <(wget -qO- -o- https://raw.githubusercontent.com/jake712/al/main/ip6.sh)
```
