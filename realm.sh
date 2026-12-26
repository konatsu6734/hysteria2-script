#!/bin/sh
# Realm 一键安装/配置脚本（Alpine Linux + OpenRC）
# 功能：
#   - 自动安装依赖
#   - 自动下载匹配架构的 Realm musl 二进制
#   - 逐项询问配置，输入为空会重新询问
#   - 生成 /etc/realm/config.toml 和 OpenRC 服务
# 用法：sh realm.sh

set -u

info() { printf '[信息] %s\n' "$*" >&2; }
warn() { printf '[警告] %s\n' "$*" >&2; }
die()  { printf '[错误] %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
    die "请以 root 用户运行此脚本。"
fi

if [ ! -f /etc/alpine-release ] || ! command -v apk >/dev/null 2>&1; then
    die "此脚本仅适用于 Alpine Linux。"
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64) REALM_TARGET="x86_64-unknown-linux-musl" ;;
    aarch64) REALM_TARGET="aarch64-unknown-linux-musl" ;;
    armv7l|armv8l) REALM_TARGET="armv7-unknown-linux-musleabihf" ;;
    armv6l) REALM_TARGET="arm-unknown-linux-musleabihf" ;;
    *) die "不支持的架构: $ARCH（可从 Realm Releases 手动下载对应的 linux-musl 包）" ;;
esac

info "检测到系统架构: $ARCH"
info "正在安装依赖: curl ca-certificates openrc tar"
if ! apk add --no-cache curl ca-certificates openrc tar; then
    die "依赖安装失败，请检查网络或 apk 源。"
fi

INPUT_VALUE=""

# 询问非空内容，输入为空会一直重新询问
prompt_value() {
    local prompt="$1"
    while :; do
        printf '%s' "$prompt" >&2
        if ! read -r INPUT_VALUE; then
            printf '\n' >&2
            die "读取输入失败，脚本退出。"
        fi
        if [ -n "$INPUT_VALUE" ]; then
            return 0
        fi
        printf '输入不能为空，请重新输入。\n' >&2
    done
}

is_valid_port() {
    case "$1" in
        ''|0*|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 5 ] || return 1
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

is_valid_host() {
    case "$1" in
        ''|*[!A-Za-z0-9.:_-]*) return 1 ;;
        *:*)
            # 允许 IPv6（至少两个冒号），拒绝形如 IP:端口 的输入
            case "$1" in
                *:*:*) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        *) return 0 ;;
    esac
}

printf '\n' >&2
printf '请选择转发模式:\n' >&2
printf '  1) 仅 UDP（Hysteria2 / QUIC 使用，推荐）\n' >&2
printf '  2) UDP + TCP\n' >&2
while :; do
    prompt_value "请输入 1 或 2: "
    case "$INPUT_VALUE" in
        1)
            NO_TCP="true"
            MODE_TEXT="仅 UDP"
            break
            ;;
        2)
            NO_TCP="false"
            MODE_TEXT="UDP + TCP"
            break
            ;;
        *)
            printf '无效选择，请输入 1 或 2。\n' >&2
            ;;
    esac
done

while :; do
    prompt_value "请输入中转机 Realm 监听端口 (例如 33377): "
    LISTEN_PORT="$INPUT_VALUE"
    is_valid_port "$LISTEN_PORT" && break
    printf '端口必须是 1-65535 的数字，请重新输入。\n' >&2
done

while :; do
    prompt_value "请输入落地服务器 IP 或域名（不要带端口）: "
    REMOTE_HOST="$INPUT_VALUE"
    is_valid_host "$REMOTE_HOST" && break
    printf '地址格式不正确（不能包含空格、斜杠等），请重新输入。\n' >&2
done

while :; do
    prompt_value "请输入落地服务器端口 (例如 34567): "
    REMOTE_PORT="$INPUT_VALUE"
    is_valid_port "$REMOTE_PORT" && break
    printf '端口必须是 1-65535 的数字，请重新输入。\n' >&2
done

case "$REMOTE_HOST" in
    *:*) REMOTE_TARGET="[${REMOTE_HOST}]:${REMOTE_PORT}" ;;
    *) REMOTE_TARGET="${REMOTE_HOST}:${REMOTE_PORT}" ;;
esac

printf '\n' >&2
printf '配置摘要:\n' >&2
printf '  转发模式 : %s\n' "$MODE_TEXT" >&2
printf '  监听地址 : 0.0.0.0:%s\n' "$LISTEN_PORT" >&2
printf '  落地目标 : %s\n' "$REMOTE_TARGET" >&2

WORKDIR="$(mktemp -d)" || die "无法创建临时目录。"
trap 'rm -rf "$WORKDIR"' EXIT

REALM_URL="https://github.com/zhboner/realm/releases/latest/download/realm-${REALM_TARGET}.tar.gz"
info "正在下载 Realm: $REALM_URL"
if ! curl -fL --retry 3 --connect-timeout 15 "$REALM_URL" -o "$WORKDIR/realm.tar.gz"; then
    die "Realm 下载失败，请检查网络，或到 https://github.com/zhboner/realm/releases 手动下载 ${REALM_TARGET}.tar.gz。"
fi

if ! tar -xzf "$WORKDIR/realm.tar.gz" -C "$WORKDIR"; then
    die "解压 Realm 压缩包失败。"
fi

REALM_BIN="$(find "$WORKDIR" -type f -name realm | head -n 1)"
[ -n "$REALM_BIN" ] || die "压缩包中未找到 realm 二进制。"

mkdir -p /usr/local/bin
rm -f /usr/local/bin/realm.new
cp "$REALM_BIN" /usr/local/bin/realm.new || die "复制 realm 到 /usr/local/bin 失败。"
chmod 0755 /usr/local/bin/realm.new
mv -f /usr/local/bin/realm.new /usr/local/bin/realm || die "替换 realm 二进制失败。"
if ! /usr/local/bin/realm -v; then
    die "Realm 二进制无法运行，请确认下载的 musl 包与系统架构匹配。"
fi

mkdir -p /etc/realm
BACKUP_DIR="/etc/realm/backup-$(date +%Y%m%d%H%M%S)"
if [ -f /etc/realm/config.toml ] || [ -f /etc/init.d/realm ]; then
    mkdir -p "$BACKUP_DIR"
    if [ -f /etc/realm/config.toml ]; then
        cp /etc/realm/config.toml "$BACKUP_DIR/config.toml"
    fi
    if [ -f /etc/init.d/realm ]; then
        cp /etc/init.d/realm "$BACKUP_DIR/realm.init"
    fi
    info "已备份旧配置到: $BACKUP_DIR"
fi

cat > /etc/realm/config.toml <<EOF
[log]
level = "info"
output = "stdout"

[network]
no_tcp = $NO_TCP
use_udp = true

[[endpoints]]
listen = "0.0.0.0:$LISTEN_PORT"
remote = "$REMOTE_TARGET"
EOF
chmod 0644 /etc/realm/config.toml

cat > /etc/init.d/realm <<'EOF'
#!/sbin/openrc-run
name="realm"
description="Realm port relay"
command="/usr/local/bin/realm"
command_args="-c /etc/realm/config.toml"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/realm.log"
error_log="/var/log/realm.err"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath -f "$output_log" -m 0644
    checkpath -f "$error_log" -m 0644
}
EOF
chmod 0755 /etc/init.d/realm

rc-update add realm default >/dev/null 2>&1 || warn "rc-update add realm default 未成功，请手动检查。"

if rc-service realm status >/dev/null 2>&1; then
    if ! rc-service realm restart; then
        die "Realm 重启失败，请检查 /var/log/realm.err 和 /var/log/realm.log。"
    fi
else
    if ! rc-service realm start; then
        die "Realm 启动失败，请检查 /var/log/realm.err 和 /var/log/realm.log。"
    fi
fi

sleep 1
if ! rc-service realm status >/dev/null 2>&1; then
    printf 'Realm 启动后状态异常，请检查：\n' >&2
    printf '  /var/log/realm.err\n' >&2
    printf '  /var/log/realm.log\n' >&2
    printf '  /etc/realm/config.toml\n' >&2
    exit 1
fi

printf '\nRealm 配置完成！\n' >&2
printf '  配置文件 : /etc/realm/config.toml\n' >&2
printf '  服务状态 : ' >&2
rc-service realm status || true
printf '  监听地址 : 0.0.0.0:%s\n' "$LISTEN_PORT" >&2
printf '  落地目标 : %s\n' "$REMOTE_TARGET" >&2
printf '  转发模式 : %s\n' "$MODE_TEXT" >&2
printf '  日志文件 : /var/log/realm.log /var/log/realm.err\n' >&2

if command -v netstat >/dev/null 2>&1; then
    printf '  监听检查 :\n' >&2
    netstat -lunp 2>/dev/null | grep ":$LISTEN_PORT" >&2 || warn "未检测到 UDP $LISTEN_PORT 监听，请查看日志。"
    if [ "$NO_TCP" = "false" ]; then
        netstat -lntp 2>/dev/null | grep ":$LISTEN_PORT" >&2 || warn "未检测到 TCP $LISTEN_PORT 监听，请查看日志。"
    fi
fi

printf '\n防火墙提醒:\n' >&2
printf '  中转机入站: UDP %s\n' "$LISTEN_PORT" >&2
if [ "$NO_TCP" = "false" ]; then
    printf '               TCP %s\n' "$LISTEN_PORT" >&2
fi
printf '  落地机入站: UDP %s 仅允许来自中转机公网 IP\n' "$REMOTE_PORT" >&2
if [ "$NO_TCP" = "false" ]; then
    printf '               TCP %s\n' "$REMOTE_PORT" >&2
fi
printf '\n提示: Hysteria2 客户端连接本机的 %s 端口；SNI、密码、insecure、pinSHA256 保持落地机的配置不变。\n' "$LISTEN_PORT" >&2
