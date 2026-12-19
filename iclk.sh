#!/usr/bin/env bash
# 自动修复 Windows 换行符 (仅对普通文件生效；bash <(curl ...) 方式运行时跳过)
if [ -f "$0" ] && grep -q $'\r' "$0" 2>/dev/null; then sed -i 's/\r$//' "$0"; exec bash "$0" "$@"; fi
# iclk 一键脚本
# 用法: bash iclk.sh            (菜单，首次运行后可直接输入 iclk)
#       bash iclk.sh ss2022 [install|show|name|restart|uninstall]
#       bash iclk.sh tools  [info|bbr|speed|media|time]
#       bash iclk.sh snell  [install|show|restart|uninstall]

BIN=/usr/local/bin/ssserver
CONF_DIR=/etc/shadowsocks-rust
CONF=$CONF_DIR/config.json
SVC=/etc/systemd/system/ss2022.service

red(){ echo -e "\033[31m$*\033[0m"; }
green(){ echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }

if [ "$(id -u)" != "0" ]; then red "请用 root 运行"; exit 1; fi

# ================= 通用 =================
install_deps(){
  local pkgs="curl openssl jq unzip"
  if command -v apt >/dev/null 2>&1; then
    apt update -y && apt install -y $pkgs xz-utils
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y $pkgs xz
  elif command -v yum >/dev/null 2>&1; then
    yum install -y epel-release >/dev/null 2>&1
    yum install -y $pkgs xz
  else
    red "不支持的系统"; return 1
  fi
  for c in curl openssl jq tar; do
    command -v $c >/dev/null 2>&1 || { red "依赖 $c 安装失败"; return 1; }
  done
}

get_ip(){
  local ip
  ip=$(curl -s4 --max-time 5 https://api.ipify.org)
  [ -z "$ip" ] && ip=$(curl -s6 --max-time 5 https://api64.ipify.org)
  echo "$ip"
}

port_in_use(){
  ss -tulnH 2>/dev/null | awk '{print $5}' | grep -qE "[:.]$1$"
}

# ================= SS2022 =================
ss_arch(){
  case "$(uname -m)" in
    x86_64|amd64) echo x86_64-unknown-linux-musl ;;
    aarch64|arm64) echo aarch64-unknown-linux-musl ;;
    *) return 1 ;;
  esac
}

ss_show(){
  [ -f "$CONF" ] || { red "SS2022 未安装"; return 1; }
  local PORT METHOD PASS IP HOST UI NAME ENC_NAME
  PORT=$(jq -r .server_port $CONF)
  METHOD=$(jq -r .method $CONF)
  PASS=$(jq -r .password $CONF)
  NAME=$(cat $CONF_DIR/name 2>/dev/null); [ -z "$NAME" ] && NAME=ss2022
  IP=$(get_ip)
  [[ "$IP" == *:* ]] && HOST="[$IP]" || HOST="$IP"
  UI=$(echo -n "${METHOD}:${PASS}" | base64 -w0)
  ENC_NAME=$(jq -rn --arg n "$NAME" '$n|@uri')
  echo
  green "===== SS2022 配置 ====="
  echo "名称:   $NAME"
  echo "地址:   $IP"
  echo "端口:   $PORT"
  echo "加密:   $METHOD"
  echo "密码:   $PASS"
  if systemctl is-active --quiet ss2022; then
    echo "状态:   $(green 运行中)"
  else
    echo "状态:   $(red 未运行)"
  fi
  echo
  green "分享链接:"
  echo "ss://${UI}@${HOST}:${PORT}#${ENC_NAME}"
  echo
  green "Clash (mihomo) 配置:"
  cat <<EOF
  - name: "$NAME"
    type: ss
    server: $IP
    port: $PORT
    cipher: $METHOD
    password: "$PASS"
    udp: true
EOF
  echo
  yellow "提示: 云服务器需在安全组放行 $PORT 的 TCP+UDP；客户端需用 mihomo 内核"
  echo
}

ss_install(){
  install_deps || return 1
  local ARCH VER TMP m METHOD KLEN PORT NAME PASS OLD_PORT LISTEN
  ARCH=$(ss_arch) || { red "不支持的架构: $(uname -m)"; return 1; }

  VER=$(curl -s --max-time 15 https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest | jq -r .tag_name 2>/dev/null)
  if [ -z "$VER" ] || [ "$VER" = "null" ]; then red "获取版本失败，请检查服务器能否访问 GitHub"; return 1; fi
  green "下载 shadowsocks-rust $VER ($ARCH)"
  TMP=$(mktemp -d)
  if ! curl -fL --max-time 120 -o $TMP/ss.tar.xz \
      "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${VER}/shadowsocks-${VER}.${ARCH}.tar.xz"; then
    red "下载失败"; rm -rf $TMP; return 1
  fi
  if ! tar -xJf $TMP/ss.tar.xz -C $TMP ssserver; then red "解压失败"; rm -rf $TMP; return 1; fi
  systemctl stop ss2022 2>/dev/null
  install -m 755 $TMP/ssserver $BIN
  rm -rf $TMP
  $BIN --version >/dev/null 2>&1 || { red "ssserver 无法运行"; return 1; }

  echo
  echo "选择加密方式:"
  echo " 1) 2022-blake3-aes-128-gcm (默认)"
  echo " 2) 2022-blake3-aes-256-gcm"
  echo " 3) 2022-blake3-chacha20-poly1305"
  read -rp "输入 [1-3]: " m
  case "$m" in
    2) METHOD=2022-blake3-aes-256-gcm; KLEN=32 ;;
    3) METHOD=2022-blake3-chacha20-poly1305; KLEN=32 ;;
    *) METHOD=2022-blake3-aes-128-gcm; KLEN=16 ;;
  esac

  [ -f "$CONF" ] && OLD_PORT=$(jq -r .server_port $CONF 2>/dev/null)
  while true; do
    read -rp "端口 (回车随机): " PORT
    [ -z "$PORT" ] && PORT=$(shuf -i 20000-60000 -n 1)
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
      red "端口无效，请输入 1-65535"; continue
    fi
    if [ "$PORT" != "$OLD_PORT" ] && port_in_use "$PORT"; then
      red "端口 $PORT 已被占用，请换一个"; continue
    fi
    break
  done

  read -rp "节点名称 (回车默认 ss2022): " NAME
  [ -z "$NAME" ] && NAME=ss2022
  PASS=$(openssl rand -base64 $KLEN)

  # 有 IPv6 就双栈监听，否则只监听 IPv4
  if [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != "1" ]; then
    LISTEN="::"
  else
    LISTEN="0.0.0.0"
  fi

  mkdir -p $CONF_DIR
  echo "$NAME" > $CONF_DIR/name
  jq -n --arg s "$LISTEN" --argjson p "$PORT" --arg m "$METHOD" --arg pw "$PASS" \
    '{server:$s, server_port:$p, method:$m, password:$pw, mode:"tcp_and_udp", fast_open:true}' > $CONF

  cat > $SVC <<EOF
[Unit]
Description=Shadowsocks 2022 Server
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$BIN -c $CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=51200

[Install]
WantedBy=multi-user.target
EOF

  # 开启 BBR
  if ! grep -q "tcp_congestion_control=bbr" /etc/sysctl.conf 2>/dev/null; then
    echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
    echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
    sysctl -p >/dev/null 2>&1
  fi

  # 时间同步 (SS2022 要求时间误差 < 30 秒)
  timedatectl set-ntp true >/dev/null 2>&1

  # 防火墙
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q active; then
    ufw allow $PORT >/dev/null 2>&1
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port=$PORT/tcp >/dev/null 2>&1
    firewall-cmd --permanent --add-port=$PORT/udp >/dev/null 2>&1
    firewall-cmd --reload >/dev/null 2>&1
  fi

  systemctl daemon-reload
  systemctl enable ss2022 >/dev/null 2>&1
  systemctl reset-failed ss2022 2>/dev/null
  systemctl restart ss2022
  sleep 2
  if systemctl is-active --quiet ss2022; then
    green "安装成功并已启动"
    ss_show
  else
    red "启动失败，日志如下:"
    journalctl -u ss2022 --no-pager -n 15
    return 1
  fi
}

ss_rename(){
  [ -f "$CONF" ] || { red "SS2022 未安装"; return 1; }
  local N="$1"
  [ -z "$N" ] && read -rp "新节点名称: " N
  [ -z "$N" ] && { red "名称不能为空"; return 1; }
  echo "$N" > $CONF_DIR/name
  green "已改名为: $N"
  ss_show
}

ss_restart(){
  systemctl reset-failed ss2022 2>/dev/null
  systemctl restart ss2022 && sleep 1
  systemctl is-active --quiet ss2022 && green "已重启" || red "重启失败: journalctl -u ss2022 -e"
}

ss_uninstall(){
  read -rp "确定卸载 SS2022? [y/N]: " y
  [[ "$y" =~ ^[yY]$ ]] || return 0
  systemctl disable --now ss2022 2>/dev/null
  rm -f $SVC $BIN; rm -rf $CONF_DIR
  systemctl daemon-reload
  green "已卸载"
}

ss_menu(){
  while true; do
    echo
    green "======== SS2022 ========"
    echo " 1) 安装 / 重装"
    echo " 2) 查看配置和链接"
    echo " 3) 修改节点名称"
    echo " 4) 重启服务"
    echo " 5) 卸载"
    echo " 0) 返回"
    read -rp "请选择: " c
    case "$c" in
      1) ss_install ;;
      2) ss_show ;;
      3) ss_rename ;;
      4) ss_restart ;;
      5) ss_uninstall ;;
      0) return ;;
      *) red "无效选项" ;;
    esac
  done
}

# ================= 系统工具 =================
sys_info(){
  echo
  green "===== 系统信息 ====="
  echo "系统:     $(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")"
  echo "内核:     $(uname -r)"
  echo "架构:     $(uname -m)"
  echo "CPU:      $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//') x $(nproc)"
  echo "内存:     $(free -h | awk '/Mem:/{print $3" / "$2}')"
  echo "硬盘:     $(df -h / | awk 'NR==2{print $3" / "$2" ("$5")"}')"
  echo "运行时间: $(uptime -p 2>/dev/null)"
  echo "IPv4:     $(curl -s4 --max-time 5 https://api.ipify.org || echo 无)"
  echo "IPv6:     $(curl -s6 --max-time 5 https://api64.ipify.org || echo 无)"
  echo "拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  echo "时间:     $(date '+%F %T %Z')"
  echo
}

bbr_status(){
  local cc qd
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  echo "当前拥塞控制: $cc"
  echo "当前队列算法: $qd"
  echo "可用算法:     $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)"
  [ "$cc" = "bbr" ] && green "BBR 已开启" || yellow "BBR 未开启"
}

bbr_enable(){
  local kv
  kv=$(uname -r | awk -F. '{print $1*100+$2}')
  if [ "$kv" -lt 409 ]; then red "内核 $(uname -r) 低于 4.9，不支持 BBR，请先升级内核"; return 1; fi
  modprobe tcp_bbr 2>/dev/null
  sed -i '/net.core.default_qdisc/d;/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf
  echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
  echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
  sysctl -p >/dev/null 2>&1
  bbr_status
}

speed_test(){
  echo
  echo " 1) Speedtest 官方测速 (Ookla)"
  echo " 2) bench.sh 综合测试 (系统+IO+多节点测速)"
  echo " 3) 三网回程测速 (国内节点)"
  read -rp "请选择: " c
  case "$c" in
    1)
      if ! command -v speedtest >/dev/null 2>&1; then
        local a; case "$(uname -m)" in x86_64) a=x86_64;; aarch64) a=aarch64;; *) red "不支持的架构"; return 1;; esac
        curl -fsSL "https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-${a}.tgz" | tar -xz -C /usr/local/bin speedtest \
          || { red "下载 speedtest 失败"; return 1; }
      fi
      speedtest --accept-license --accept-gdpr ;;
    2) curl -Lso- bench.sh | bash ;;
    3) bash <(curl -sL https://raw.githubusercontent.com/i-abc/Speedtest/main/speedtest.sh) ;;
    *) red "无效选项" ;;
  esac
}

media_check(){
  echo
  echo " 1) 流媒体解锁检测 (Netflix/Disney+/YouTube/ChatGPT 等)"
  echo " 2) IP 质量检测 (风险值/IP 类型/解锁)"
  read -rp "请选择: " c
  case "$c" in
    1) bash <(curl -L -s check.unlock.media) ;;
    2) bash <(curl -sL IP.Check.Place) ;;
    *) red "无效选项" ;;
  esac
}

time_sync(){
  green "===== 时间同步 ====="
  # 1. 安装 systemd-timesyncd
  if ! systemctl list-unit-files 2>/dev/null | grep -q '^systemd-timesyncd'; then
    if command -v apt >/dev/null 2>&1; then
      apt update -y >/dev/null 2>&1; apt install -y systemd-timesyncd
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y systemd-timesyncd 2>/dev/null || dnf install -y chrony
    elif command -v yum >/dev/null 2>&1; then
      yum install -y chrony
    fi
  fi

  if systemctl list-unit-files 2>/dev/null | grep -q '^systemd-timesyncd'; then
    # 2. 写入 NTP 服务器 (国内优先阿里云/腾讯云)
    systemctl disable --now chronyd chrony ntp ntpd >/dev/null 2>&1
    mkdir -p /etc/systemd
    cat > /etc/systemd/timesyncd.conf <<EOF
[Time]
NTP=ntp.aliyun.com ntp.tencent.com
FallbackNTP=0.debian.pool.ntp.org 1.debian.pool.ntp.org time.cloudflare.com
EOF
    # 3. 启动并启用
    systemctl unmask systemd-timesyncd >/dev/null 2>&1
    systemctl enable systemd-timesyncd >/dev/null 2>&1
    systemctl restart systemd-timesyncd
  elif command -v chronyd >/dev/null 2>&1; then
    # 没有 timesyncd 的系统 (CentOS 等) 用 chrony
    local cf=/etc/chrony.conf; [ -f /etc/chrony/chrony.conf ] && cf=/etc/chrony/chrony.conf
    sed -i '/^server /d;/^pool /d' $cf
    sed -i '1i server ntp.aliyun.com iburst\nserver ntp.tencent.com iburst\npool pool.ntp.org iburst' $cf
    systemctl enable chronyd >/dev/null 2>&1
    systemctl restart chronyd
    chronyc -a makestep >/dev/null 2>&1
  else
    red "未能安装时间同步服务"; return 1
  fi
  timedatectl set-ntp true >/dev/null 2>&1

  # 4. 是否改时区
  read -rp "是否把时区设为 Asia/Shanghai? [y/N]: " tz
  [[ "$tz" =~ ^[yY]$ ]] && timedatectl set-timezone Asia/Shanghai

  # 5. 验证 (最多等 15 秒)
  local i
  for i in $(seq 1 15); do
    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] && break
    sleep 1
  done
  echo
  timedatectl status | grep -E "Local time|Time zone|synchronized|NTP service"
  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
    green "时间同步成功"
  else
    yellow "暂未显示同步，可能需要等一会儿；若一直是 no，检查服务器是否放行 UDP 123 出站"
  fi
}

tools_menu(){
  while true; do
    echo
    green "======== 系统工具 ========"
    echo " 1) 系统信息"
    echo " 2) 查看 BBR 状态"
    echo " 3) 开启 BBR"
    echo " 4) 网络测速"
    echo " 5) 流媒体 / IP 质量检测"
    echo " 6) 同步服务器时间"
    echo " 0) 返回"
    read -rp "请选择: " c
    case "$c" in
      1) sys_info ;;
      2) bbr_status ;;
      3) bbr_enable ;;
      4) speed_test ;;
      5) media_check ;;
      6) time_sync ;;
      0) return ;;
      *) red "无效选项" ;;
    esac
  done
}

# ================= 快捷命令 =================
SHORTCUT=/usr/local/bin/iclk
# 改成你自己存放脚本的地址 (GitHub raw 链接)
SCRIPT_URL="https://raw.githubusercontent.com/aprclk/iclk/main/iclk.sh"
install_shortcut(){
  local src
  src=$(readlink -f "$0" 2>/dev/null)
  if [ -f "$src" ] && [ "$src" != "$SHORTCUT" ]; then
    # 本地文件运行：复制自己
    if ! cmp -s "$src" "$SHORTCUT" 2>/dev/null; then
      sed 's/\r$//' "$src" > "$SHORTCUT" && chmod +x "$SHORTCUT"
      green "已安装快捷命令：以后直接输入 iclk 即可打开菜单"
    fi
  elif [ ! -f "$src" ]; then
    # 在线运行 (bash <(curl ...))：从网上下载一份
    if curl -fsSL --max-time 15 "$SCRIPT_URL" -o /tmp/iclk.tmp; then
      sed 's/\r$//' /tmp/iclk.tmp > "$SHORTCUT" && chmod +x "$SHORTCUT"
      rm -f /tmp/iclk.tmp
      green "已安装快捷命令：以后直接输入 iclk 即可打开菜单"
    fi
  fi
}
update_script(){
  green "正在从网上更新脚本..."
  if curl -fsSL --max-time 15 "$SCRIPT_URL" -o /tmp/iclk.tmp && grep -q "iclk 一键脚本" /tmp/iclk.tmp; then
    sed 's/\r$//' /tmp/iclk.tmp > "$SHORTCUT" && chmod +x "$SHORTCUT"
    rm -f /tmp/iclk.tmp
    green "更新完成，重新打开菜单"
    exec "$SHORTCUT"
  else
    red "更新失败，请检查 SCRIPT_URL 或网络"
  fi
}
remove_shortcut(){
  rm -f "$SHORTCUT"
  green "已删除快捷命令 iclk"
}

# ================= Snell =================
SNELL_VER=v5.0.1
SNELL_BIN=/usr/local/bin/snell-server
SNELL_DIR=/etc/snell
SNELL_CONF=$SNELL_DIR/snell-server.conf
SNELL_SVC=/etc/systemd/system/snell.service

snell_arch(){
  case "$(uname -m)" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo aarch64 ;;
    i686|i386) echo i386 ;;
    *) return 1 ;;
  esac
}

snell_show(){
  [ -f "$SNELL_CONF" ] || { red "Snell 未安装"; return 1; }
  local PORT PSK IP NAME
  PORT=$(grep -E '^listen' $SNELL_CONF | sed -E 's/.*:([0-9]+).*/\1/')
  PSK=$(grep -E '^psk' $SNELL_CONF | sed -E 's/^psk *= *//')
  NAME=$(cat $SNELL_DIR/name 2>/dev/null); [ -z "$NAME" ] && NAME=snell
  IP=$(get_ip)
  echo
  green "===== Snell 配置 ====="
  echo "名称:   $NAME"
  echo "地址:   $IP"
  echo "端口:   $PORT"
  echo "PSK:    $PSK"
  echo "版本:   $SNELL_VER"
  if systemctl is-active --quiet snell; then
    echo "状态:   $(green 运行中)"
  else
    echo "状态:   $(red 未运行)"
  fi
  echo
  green "Surge 配置 (加到 [Proxy] 下面):"
  echo "$NAME = snell, $IP, $PORT, psk=$PSK, version=5"
  echo
  yellow "提示: 云服务器需在安全组放行 $PORT 的 TCP+UDP；Snell 目前主要在 Surge 中使用"
  echo
}

snell_install(){
  install_deps || return 1
  local ARCH URL TMP PORT NAME PSK OLD_PORT
  ARCH=$(snell_arch) || { red "不支持的架构: $(uname -m)"; return 1; }
  URL="https://dl.nssurge.com/snell/snell-server-${SNELL_VER}-linux-${ARCH}.zip"
  green "下载 Snell ${SNELL_VER} ($ARCH)"
  TMP=$(mktemp -d)
  if ! curl -fL --max-time 120 -o $TMP/snell.zip "$URL"; then red "下载失败"; rm -rf $TMP; return 1; fi
  if ! unzip -o -q $TMP/snell.zip -d $TMP; then red "解压失败"; rm -rf $TMP; return 1; fi
  systemctl stop snell 2>/dev/null
  install -m 755 $TMP/snell-server $SNELL_BIN
  rm -rf $TMP
  $SNELL_BIN --version >/dev/null 2>&1 || true

  [ -f "$SNELL_CONF" ] && OLD_PORT=$(grep -E '^listen' $SNELL_CONF | sed -E 's/.*:([0-9]+).*/\1/')
  while true; do
    read -rp "端口 (回车随机): " PORT
    [ -z "$PORT" ] && PORT=$(shuf -i 20000-60000 -n 1)
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
      red "端口无效，请输入 1-65535"; continue
    fi
    if [ "$PORT" != "$OLD_PORT" ] && port_in_use "$PORT"; then
      red "端口 $PORT 已被占用，请换一个"; continue
    fi
    break
  done
  read -rp "节点名称 (回车默认 snell): " NAME
  [ -z "$NAME" ] && NAME=snell
  PSK=$(openssl rand -hex 16)

  mkdir -p $SNELL_DIR
  echo "$NAME" > $SNELL_DIR/name
  cat > $SNELL_CONF <<EOF
[snell-server]
listen = 0.0.0.0:$PORT
psk = $PSK
ipv6 = false
EOF

  cat > $SNELL_SVC <<EOF
[Unit]
Description=Snell Server
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$SNELL_BIN -c $SNELL_CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=51200

[Install]
WantedBy=multi-user.target
EOF

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q active; then
    ufw allow $PORT >/dev/null 2>&1
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port=$PORT/tcp >/dev/null 2>&1
    firewall-cmd --permanent --add-port=$PORT/udp >/dev/null 2>&1
    firewall-cmd --reload >/dev/null 2>&1
  fi

  systemctl daemon-reload
  systemctl enable snell >/dev/null 2>&1
  systemctl reset-failed snell 2>/dev/null
  systemctl restart snell
  sleep 2
  if systemctl is-active --quiet snell; then
    green "Snell 安装成功并已启动"
    snell_show
  else
    red "启动失败，日志如下:"
    journalctl -u snell --no-pager -n 15
    return 1
  fi
}

snell_restart(){
  systemctl reset-failed snell 2>/dev/null
  systemctl restart snell && sleep 1
  systemctl is-active --quiet snell && green "已重启" || red "重启失败: journalctl -u snell -e"
}

snell_uninstall(){
  read -rp "确定卸载 Snell? [y/N]: " y
  [[ "$y" =~ ^[yY]$ ]] || return 0
  systemctl disable --now snell 2>/dev/null
  rm -f $SNELL_SVC $SNELL_BIN; rm -rf $SNELL_DIR
  systemctl daemon-reload
  green "已卸载 Snell"
}

snell_menu(){
  while true; do
    echo
    green "======== Snell ========"
    echo " 1) 安装 / 重装"
    echo " 2) 查看配置和链接"
    echo " 3) 重启服务"
    echo " 4) 卸载"
    echo " 0) 返回"
    read -rp "请选择: " c
    case "$c" in
      1) snell_install ;;
      2) snell_show ;;
      3) snell_restart ;;
      4) snell_uninstall ;;
      0) return ;;
      *) red "无效选项" ;;
    esac
  done
}

# ================= 主菜单 =================
main_menu(){
  while true; do
    echo
    green "========== iclk 一键脚本 =========="
    echo " 1) SS2022"
    echo " 2) 系统工具 (BBR/测速/流媒体检测)"
    echo " 3) Snell"
    echo " 8) 更新脚本"
    echo " 9) 删除快捷命令 iclk"
    echo " 0) 退出"
    read -rp "请选择: " c
    case "$c" in
      1) ss_menu ;;
      2) tools_menu ;;
      3) snell_menu ;;
      8) update_script ;;
      9) remove_shortcut ;;
      0) exit 0 ;;
      *) red "无效选项" ;;
    esac
  done
}

install_shortcut

case "$1" in
  ss2022|ss)
    case "$2" in
      install) ss_install ;;
      show) ss_show ;;
      name) ss_rename "$3" ;;
      restart) ss_restart ;;
      uninstall) ss_uninstall ;;
      *) ss_menu ;;
    esac ;;
  snell)
    case "$2" in
      install) snell_install ;;
      show) snell_show ;;
      restart) snell_restart ;;
      uninstall) snell_uninstall ;;
      *) snell_menu ;;
    esac ;;
  tools|tool)
    case "$2" in
      info) sys_info ;;
      bbr) bbr_enable ;;
      speed) speed_test ;;
      media) media_check ;;
      time) time_sync ;;
      *) tools_menu ;;
    esac ;;
  update) update_script ;;
  *) main_menu ;;
esac
