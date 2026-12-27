#!/usr/bin/env bash
# TUIC 一键安装 / 管理脚本（参考 teracoot/zuicity-install 的菜单风格）
# 服务端：Itsusinn/tuic（lt8864/tuic 为其 fork）tuic-server，TUIC v5 / QUIC
# 用法：bash install.sh
set -u

# ---------- 可调参数（环境变量可覆盖，便于测试/自定义） ----------
TUIC_REPO_PRIMARY="${TUIC_REPO_PRIMARY:-lt8864/tuic}"     # 优先下载源
TUIC_REPO_FALLBACK="${TUIC_REPO_FALLBACK:-Itsusinn/tuic}" # fork 无 release 时回退上游
BIN_DIR="${TUIC_BIN_DIR:-/usr/local/bin}"
ETC_DIR="${TUIC_ETC_DIR:-/etc/tuic}"
DATA_DIR="${TUIC_DATA_DIR:-/var/lib/tuic}"
CLIENT_DIR="${TUIC_CLIENT_DIR:-/root/tuic}"
SYSTEMD_DIR="${TUIC_SYSTEMD_DIR:-/etc/systemd/system}"
SERVICE="tuic-server"
SERVER_BIN="$BIN_DIR/tuic-server"
CLIENT_BIN="$BIN_DIR/tuic-client"
CONFIG="$ETC_DIR/server.toml"
STATE="$ETC_DIR/install.env"

GREEN='\033[32m'; RED='\033[31m'; YELLOW='\033[33m'; PLAIN='\033[0m'
green()  { echo -e "${GREEN}$*${PLAIN}"; }
red()    { echo -e "${RED}$*${PLAIN}"; }
yellow() { echo -e "${YELLOW}$*${PLAIN}"; }
die()    { red "错误：$*"; exit 1; }

# ---------- 基础检测 ----------
need_root() { [ "$(id -u)" = "0" ] || die "请用 root 运行（sudo bash install.sh）"; }

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   echo "x86_64-linux-musl" ;;
    aarch64|arm64)  echo "aarch64-linux-musl" ;;
    armv7l)         echo "armv7-linux-muslhf" ;;
    i686|i386)      echo "i686-linux-musl" ;;
    riscv64)        echo "riscv64gc-linux" ;;
    loongarch64)    echo "loongarch64-linux" ;;
    *) echo "" ;;
  esac
}

detect_os() {
  [ "$(uname -s)" = "Linux" ] || die "仅支持 Linux"
  if [ -r /etc/os-release ]; then . /etc/os-release; echo "${PRETTY_NAME:-$ID}"; else echo "Linux"; fi
}

downloader() { # $1=url $2=out
  if command -v curl >/dev/null 2>&1; then curl -fL --retry 3 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then wget -O "$2" "$1"
  else die "需要 curl 或 wget"; fi
}

gen_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid
  elif command -v uuidgen >/dev/null 2>&1; then uuidgen | tr 'A-Z' 'a-z'
  else python3 -c 'import uuid;print(uuid.uuid4())'; fi
}
gen_password() { head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_port() { echo $(( (RANDOM % 40000) + 20000 )); }

public_ip() {
  curl -fs4 --max-time 5 https://api.ipify.org 2>/dev/null \
    || curl -fs6 --max-time 5 https://api64.ipify.org 2>/dev/null \
    || hostname -I 2>/dev/null | awk '{print $1}'
}

# ---------- 下载 ----------
# 依次尝试 primary / fallback 仓库的 latest release；资产名 tuic-server-<arch>
download_binary() { # $1=server|client $2=arch $3=dest
  local kind="$1" arch="$2" dest="$3" repo url tmp
  mkdir -p "$(dirname "$dest")"
  tmp="$(mktemp)"
  for repo in "$TUIC_REPO_PRIMARY" "$TUIC_REPO_FALLBACK"; do
    url="https://github.com/$repo/releases/latest/download/tuic-$kind-$arch"
    yellow "下载 $url"
    if downloader "$url" "$tmp" && [ -s "$tmp" ]; then
      install -m 0755 "$tmp" "$dest"; rm -f "$tmp"; return 0
    fi
    yellow "该源不可用，尝试下一个…"
  done
  rm -f "$tmp"
  red "下载失败：$TUIC_REPO_PRIMARY 与 $TUIC_REPO_FALLBACK 均无可用预编译（tuic-$kind-$arch）。"
  red "lt8864/tuic 目前没有 releases，请先用同目录 .github/workflows/release.yml 在该仓库跑 CI 出包，"
  red "或源码编译：cargo build --release -p tuic-server -p tuic-client"
  return 1
}

# ---------- 配置生成 ----------
# $1=port $2=uuid $3=password $4=cert_mode(self|acme|file) $5=hostname $6=email $7=cert $8=key
write_server_config() {
  mkdir -p "$ETC_DIR" "$DATA_DIR"
  {
    echo 'log_level = "warn"'
    echo "server = \"[::]:$1\""
    echo "data_dir = \"$DATA_DIR\""
    echo 'udp_relay_ipv6 = true'
    echo
    echo '[tls]'
    case "$4" in
      self) echo 'self_sign = true'; echo "hostname = \"$5\"" ;;
      acme) echo 'auto_ssl = true'; echo "hostname = \"$5\""; echo "acme_email = \"$6\"" ;;
      file) echo "certificate = \"$7\""; echo "private_key = \"$8\""; echo "hostname = \"$5\"" ;;
    esac
    echo 'alpn = ["h3"]'
    echo
    echo '[quic.congestion_control]'
    echo 'controller = "bbr"'
    echo
    echo '[users]'
    echo "\"$2\" = \"$3\""
  } > "$CONFIG"
  chmod 600 "$CONFIG"
}

# $1=host $2=port $3=uuid $4=password $5=sni $6=insecure(0/1)
write_client_files() {
  mkdir -p "$CLIENT_DIR"
  cat > "$CLIENT_DIR/client.toml" <<EOF
log_level = "warn"

[relay]
server = "$1:$2"
uuid = "$3"
password = "$4"
udp_relay_mode = "quic"
congestion_control = "bbr"
alpn = ["h3"]
sni = "$5"
EOF
  [ "$6" = "1" ] && echo 'skip_cert_verify = true' >> "$CLIENT_DIR/client.toml"
  local extra=""
  [ "$6" = "1" ] && extra="&allow_insecure=1"
  echo "tuic://$3:$4@$1:$2?congestion_control=bbr&udp_relay_mode=quic&alpn=h3&sni=$5$extra#tuic" \
    > "$CLIENT_DIR/url.txt"
  chmod 600 "$CLIENT_DIR/client.toml" "$CLIENT_DIR/url.txt"
}

write_systemd() {
  mkdir -p "$SYSTEMD_DIR"
  cat > "$SYSTEMD_DIR/$SERVICE.service" <<EOF
[Unit]
Description=TUIC Server (QUIC proxy)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$SERVER_BIN --config $CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

firewall_hint() { # $1=port
  yellow "防火墙：TUIC 走 UDP，请放行 UDP $1（云厂商安全组也要放行）。"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi active; then
    read -r -p "检测到 ufw，是否放行 $1/udp？[y/N] " a
    [ "$a" = "y" ] || [ "$a" = "Y" ] && ufw allow "$1/udp"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    read -r -p "检测到 firewalld，是否放行 $1/udp？[y/N] " a
    if [ "$a" = "y" ] || [ "$a" = "Y" ]; then
      firewall-cmd --permanent --add-port="$1/udp" && firewall-cmd --reload
    fi
  else
    echo "  iptables 示例：iptables -I INPUT -p udp --dport $1 -j ACCEPT"
  fi
}

save_state() { # port uuid password host sni insecure
  mkdir -p "$ETC_DIR"
  cat > "$STATE" <<EOF
PORT=$1
UUID=$2
PASSWORD=$3
HOST=$4
SNI=$5
INSECURE=$6
EOF
  chmod 600 "$STATE"
}
load_state() { [ -r "$STATE" ] && . "$STATE"; }

# ---------- 安装 ----------
install_tuic() {
  need_root
  local arch; arch="$(detect_arch)"
  [ -n "$arch" ] || die "不支持的架构：$(uname -m)"
  green "系统：$(detect_os)  架构资产：$arch"

  local port uuid password host sni insecure=0 cert_mode=self email="" cert="" key=""
  read -r -p "端口 [回车随机]：" port; port="${port:-$(rand_port)}"
  case "$port" in *[!0-9]*|'') die "端口不合法";; esac
  uuid="$(gen_uuid)"
  read -r -p "密码 [回车随机]：" password; password="${password:-$(gen_password)}"
  host="$(public_ip)"; read -r -p "服务器地址/IP [$host]：" h; host="${h:-$host}"

  echo "证书方式：1) 自签（默认，客户端需 allow_insecure） 2) ACME 自动（需域名解析到本机） 3) 已有证书文件"
  read -r -p "请选择 [1]：" c
  case "${c:-1}" in
    2) cert_mode=acme
       read -r -p "域名：" sni; [ -n "$sni" ] || die "ACME 需要域名"
       read -r -p "ACME 邮箱：" email; host="$sni" ;;
    3) cert_mode=file
       read -r -p "证书文件路径：" cert; read -r -p "私钥文件路径：" key
       [ -r "$cert" ] && [ -r "$key" ] || die "证书/私钥不可读"
       read -r -p "SNI/域名：" sni; sni="${sni:-$host}" ;;
    *) cert_mode=self; insecure=1
       read -r -p "SNI [bing.com]：" sni; sni="${sni:-bing.com}" ;;
  esac

  mkdir -p "$BIN_DIR"
  download_binary server "$arch" "$SERVER_BIN" || exit 1
  download_binary client "$arch" "$CLIENT_BIN" || yellow "客户端下载失败（不影响服务端）"
  "$SERVER_BIN" --version || true

  write_server_config "$port" "$uuid" "$password" "$cert_mode" "$sni" "$email" "$cert" "$key"
  write_client_files "$host" "$port" "$uuid" "$password" "$sni" "$insecure"
  save_state "$port" "$uuid" "$password" "$host" "$sni" "$insecure"
  write_systemd
  systemctl enable --now "$SERVICE" || die "服务启动失败，看 journalctl -u $SERVICE -e"
  firewall_hint "$port"
  green "安装完成。状态：$(systemctl is-active "$SERVICE")"
  show_info
}

show_info() {
  load_state || { yellow "尚未安装"; return; }
  echo "地址：$HOST  端口：$PORT/udp  UUID：$UUID  密码：$PASSWORD  SNI：$SNI"
  echo "分享链接：$(cat "$CLIENT_DIR/url.txt" 2>/dev/null)"
  echo "客户端配置：$CLIENT_DIR/client.toml   服务端配置：$CONFIG"
}

update_tuic() {
  need_root; local arch; arch="$(detect_arch)"; [ -n "$arch" ] || die "不支持的架构"
  download_binary server "$arch" "$SERVER_BIN.new" || exit 1
  mv "$SERVER_BIN.new" "$SERVER_BIN"
  download_binary client "$arch" "$CLIENT_BIN" || true
  systemctl restart "$SERVICE" && green "已更新并重启：$("$SERVER_BIN" --version 2>/dev/null)"
}

uninstall_tuic() {
  need_root
  read -r -p "确认卸载 tuic-server？配置将备份到 /root/tuic-backup-<时间> [y/N] " a
  [ "$a" = "y" ] || [ "$a" = "Y" ] || return
  local bak="/root/tuic-backup-$(date +%Y%m%d%H%M%S)"; mkdir -p "$bak"
  cp -a "$ETC_DIR" "$CLIENT_DIR" "$bak/" 2>/dev/null || true
  systemctl disable --now "$SERVICE" 2>/dev/null || true
  rm -f "$SYSTEMD_DIR/$SERVICE.service" "$SERVER_BIN" "$CLIENT_BIN"
  systemctl daemon-reload
  green "已卸载，备份在 $bak（$ETC_DIR 与 $DATA_DIR 未删，确认无用后手动清理）"
}

service_ctl() {
  echo "1) 启动  2) 停止  3) 重启  4) 状态  5) 日志"
  read -r -p "请选择：" c
  case "$c" in
    1) systemctl start "$SERVICE" ;;
    2) systemctl stop "$SERVICE" ;;
    3) systemctl restart "$SERVICE" ;;
    4) systemctl status "$SERVICE" --no-pager ;;
    5) journalctl -u "$SERVICE" -e --no-pager -n 100 ;;
  esac
}

menu() {
  echo "=============================="
  echo "  TUIC 一键安装 / 管理"
  if [ -x "$SERVER_BIN" ]; then
    echo "  已安装：$("$SERVER_BIN" --version 2>/dev/null || echo unknown)  服务：$(systemctl is-active "$SERVICE" 2>/dev/null || echo unknown)"
  else echo "  未安装"; fi
  echo "=============================="
  echo " 1) 安装 / 重装"
  echo " 2) 卸载（先备份）"
  echo " 3) 启动 / 停止 / 重启 / 状态 / 日志"
  echo " 4) 查看配置与分享链接"
  echo " 5) 更新到最新版"
  echo " 0) 退出"
  read -r -p "请选择 [0-5]：" c
  case "$c" in
    1) install_tuic ;; 2) uninstall_tuic ;; 3) service_ctl ;;
    4) show_info ;; 5) update_tuic ;; 0) exit 0 ;;
    *) yellow "无效选择" ;;
  esac
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  while true; do menu; echo; done
fi
