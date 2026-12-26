#!/bin/sh
# 修正版：脚本主体使用 bash 语法，这里先用 POSIX sh 引导，必要时自动安装 bash 后重新执行。
# 修正内容：无 bash 时的自举、显式 ACME HTTP-01、OpenSSL 3 下的 SNI 提取、自备证书指纹、
#           密码等特殊字符的 YAML/URL 处理、以及若干小笔误。
if [ "$(id -u)" -ne 0 ]; then echo "错误: 请以 root 用户运行此脚本。" >&2; exit 1; fi

if [ -z "${BASH_VERSION:-}" ]; then
    if ! command -v bash >/dev/null 2>&1; then
        if command -v apk >/dev/null 2>&1; then
            echo "检测到当前不是 bash，正在安装 bash..." >&2
            if ! apk add --no-cache bash >/dev/null; then
                echo "错误: 安装 bash 失败，请手动安装后重试。" >&2
                exit 1
            fi
        else
            echo "错误: 未找到 bash，请先安装 bash 后重试。" >&2
            exit 1
        fi
    fi
    exec bash "$0" "$@"
fi

set -o pipefail

# 输出颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m' # 无颜色

echo -e "${YELLOW}Hysteria 2 Alpine Linux 安装脚本${NC}"
echo "---------------------------------------"

# --- 依赖包安装 ---
echo -e "${YELLOW}正在安装必要的软件包...${NC}" >&2
apk update >/dev/null
REQUIRED_PKGS="bash wget curl openssl openrc lsof coreutils ca-certificates"
for pkg in $REQUIRED_PKGS; do
    if ! apk info -e "$pkg" &>/dev/null; then
        echo "正在安装 $pkg..." >&2
        if ! apk add --no-cache "$pkg" > /dev/null; then
            echo -e "${RED}错误: 安装 $pkg 失败。请手动安装后重试。${NC}" >&2
            exit 1
        fi
    else
        echo "$pkg 已安装。" >&2
    fi
done
echo -e "${GREEN}依赖包安装成功。${NC}" >&2

# --- 辅助函数 ---

# 生成符合RFC 4122标准的UUIDv4函数
generate_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid; return; fi
    local bytes=$(od -x -N 16 /dev/urandom | head -1 | awk '{OFS=""; $1=""; print}')
    local byte7=${bytes:12:4}
    byte7=$((0x${byte7} & 0x0fff | 0x4000))
    byte7=$(printf "%04x" $byte7)
    local byte9=${bytes:20:4}
    byte9=$((0x${byte9} & 0x3fff | 0x8000))
    byte9=$(printf "%04x" $byte9)
    echo "${bytes:0:8}-${bytes:8:4}-${byte7}-${byte9}-${bytes:24:12}" | tr '[:upper:]' '[:lower:]'
}

# 生成随机8位小写字母函数
generate_random_lowercase_string() {
    LC_ALL=C tr -dc 'a-z' < /dev/urandom | head -c 8
}

# 生成 YAML 单引号标量（内部的单引号按 YAML 规则双写）
yaml_single_quote() {
    local escaped
    escaped=$(printf '%s' "$1" | sed "s/'/''/g")
    printf "'%s'" "$escaped"
}

# 从证书提取适合作为 SNI 的主机名：优先 SAN 中的非通配符 DNS 名，其次 CN
get_certificate_sni() {
    local cert="$1"
    local name=""

    name=$(openssl x509 -noout -ext subjectAltName -in "$cert" 2>/dev/null \
        | tr ',' '\n' \
        | sed -n 's/^[[:space:]]*DNS:\([^[:space:],]*\).*/\1/p' \
        | grep -v '^\*\.' | head -n 1)

    if [ -z "$name" ]; then
        name=$(openssl x509 -noout -subject -nameopt RFC2253 -in "$cert" 2>/dev/null \
            | sed -n 's/^subject=.*CN=\([^,]*\).*/\1/p' \
            | grep -v '^\*\.' | head -n 1)
    fi

    printf '%s' "$name"
}

# 根据用户选择获取服务器公网地址并格式化
get_server_address() {
    local ip_version="$1"
    local public_ip=""

    case "$ip_version" in
        4)
            echo "正在获取服务器 IPv4 公网地址..." >&2
            public_ip=$(curl -fs -m 5 -4 ifconfig.me || curl -fs -m 5 -4 ip.sb || curl -fs -m 5 -4 api.ipify.org)
            if [ -n "$public_ip" ] && [[ "$public_ip" != *":"* ]]; then
                echo -e "${GREEN}检测到 IPv4 地址: $public_ip${NC}" >&2
                echo "$public_ip"
                return 0
            fi
            echo -e "${RED}错误: 获取 IPv4 地址失败，请确认服务器具备 IPv4 网络。${NC}" >&2
            return 1
            ;;
        6)
            echo "正在获取服务器 IPv6 公网地址..." >&2
            public_ip=$(curl -fs -m 5 -6 ifconfig.me || curl -fs -m 5 -6 ip.sb || curl -fs -m 5 -6 api64.ipify.org)
            if [ -n "$public_ip" ] && [[ "$public_ip" == *":"* ]]; then
                echo -e "${GREEN}检测到 IPv6 地址: $public_ip${NC}" >&2
                echo "[$public_ip]"
                return 0
            fi
            echo -e "${RED}错误: 获取 IPv6 地址失败，请确认服务器具备 IPv6 网络。${NC}" >&2
            return 1
            ;;
        *)
            echo -e "${RED}错误: 不支持的 IP 版本选择。${NC}" >&2
            return 1
            ;;
    esac
}


# --- 已有安装检测 ---
if [ -f /etc/hysteria/config.yaml ]; then
    echo -e "${YELLOW}检测到已有安装 (/etc/hysteria/config.yaml 已存在)。${NC}" >&2
    read -r -p "是否覆盖现有配置重新安装? [y/N]: " OVERWRITE_CONFIRM
    case "$OVERWRITE_CONFIRM" in
        y|Y) echo "将覆盖现有配置。" >&2 ;;
        *) echo "已取消安装。" >&2; exit 0 ;;
    esac
fi

# --- 用户输入 ---
DEFAULT_MASQUERADE_URL="https://www.bing.com" # 默认伪装网址
DEFAULT_PORT="34567"
DEFAULT_ACME_EMAIL="$(generate_random_lowercase_string)@gmail.com" # 默认ACME邮箱（随机生成）

echo "" >&2
echo -e "${YELLOW}请选择配置方式:${NC}" >&2
echo "1. 全自动选择默认配置" >&2
echo "2. 自定义设置配置" >&2
read -r -p "请选择 [1-2, 默认 1]: " CONFIG_MODE
CONFIG_MODE=${CONFIG_MODE:-1}
case "$CONFIG_MODE" in
    1) AUTO_MODE=1 ;;
    2) AUTO_MODE=0 ;;
    *)
        echo -e "${RED}无效选项，退出脚本。${NC}" >&2
        exit 1
        ;;
esac
if [ "$AUTO_MODE" -eq 1 ]; then
    echo -e "${YELLOW}已选择全自动默认配置：自签名证书 (SNI www.bing.com)、端口 $DEFAULT_PORT、随机密码、伪装站点 $DEFAULT_MASQUERADE_URL、IPv4。${NC}" >&2
fi

echo "" >&2
if [ "$AUTO_MODE" -eq 0 ]; then
    echo -e "${YELLOW}请选择 TLS 验证方式:${NC}" >&2
    echo "1. 自定义证书 (适用于已有证书或 NAT VPS 生成自签名证书)" >&2
    echo "2. ACME HTTP 验证 (需要域名指向本机IP，且本机80端口可被 Hysteria 使用)" >&2
    read -r -p "请选择 [1-2, 默认 1]: " TLS_TYPE
    TLS_TYPE=${TLS_TYPE:-1} # 如果用户未输入，则使用默认值1
else
    TLS_TYPE=1
fi

# 初始化变量
CERT_PATH=""
KEY_PATH=""
DOMAIN=""
SNI=""
ACME_EMAIL="" # ACME申请证书的邮箱
USE_CERT_PIN=0 # 是否在客户端订阅链接中固定当前证书的 SHA-256 指纹
CERT_FINGERPRINT=""

case $TLS_TYPE in
    1) # 自定义证书模式
        echo -e "${YELLOW}--- 自定义证书模式 ---${NC}" >&2
        if [ "$AUTO_MODE" -eq 1 ]; then
            USER_CERT_PATH=""
        else
            read -r -p "请输入证书 (.crt) 文件绝对路径 (回车则生成自签名证书): " USER_CERT_PATH
        fi
        if [ -z "$USER_CERT_PATH" ]; then # 如果用户未提供证书路径，则生成自签名证书
            USE_CERT_PIN=1
            if ! command -v openssl &> /dev/null; then # 检查openssl命令是否存在
                echo -e "${RED}错误: openssl 未安装，请手动运行 'apk add openssl' 后重试${NC}" >&2
                exit 1
            fi
            if [ "$AUTO_MODE" -eq 1 ]; then
                SELF_SIGN_SNI="www.bing.com"
            else
                read -r -p "请输入用于自签名证书的伪装域名 (默认 www.bing.com): " SELF_SIGN_SNI
                SELF_SIGN_SNI=${SELF_SIGN_SNI:-"www.bing.com"} # 默认自签名SNI
            fi
            SNI="$SELF_SIGN_SNI"

            mkdir -p /etc/hysteria/certs # 创建证书存放目录
            CERT_PATH="/etc/hysteria/certs/server.crt" # 自签名证书路径
            KEY_PATH="/etc/hysteria/certs/server.key" # 自签名私钥路径
            echo "正在生成自签名证书..." >&2
            if ! openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
                -keyout "$KEY_PATH" -out "$CERT_PATH" \
                -subj "/CN=$SNI" -addext "subjectAltName=DNS:$SNI" -days 36500; then
                echo -e "${RED}错误: 自签名证书生成失败，请检查 openssl 配置！${NC}" >&2
                exit 1
            fi
            chmod 600 "$KEY_PATH"
            echo -e "${GREEN}自签名证书已生成: $CERT_PATH, $KEY_PATH${NC}" >&2
        else # 用户提供了证书路径
            read -r -p "请输入私钥 (.key) 文件绝对路径: " USER_KEY_PATH
            if [ -z "$USER_CERT_PATH" ] || [ -z "$USER_KEY_PATH" ]; then
                echo -e "${RED}错误: 证书和私钥路径都不能为空。${NC}" >&2
                exit 1
            fi
            # 获取文件的绝对路径
            CERT_PATH=$(realpath "$USER_CERT_PATH")
            KEY_PATH=$(realpath "$USER_KEY_PATH")

            if [ ! -f "$CERT_PATH" ] || [ ! -f "$KEY_PATH" ]; then # 检查文件是否存在
                echo -e "${RED}错误: 提供的证书或私钥文件路径无效或文件不存在。${NC}" >&2
                exit 1
            fi
            # 尝试从证书中提取 SNI（优先使用 SAN 中的 DNS 名）
            SNI=$(get_certificate_sni "$CERT_PATH")
            if [ -z "$SNI" ]; then # 如果无法自动提取SNI
                read -r -p "无法从证书自动提取域名，请输入您希望使用的SNI: " MANUAL_SNI
                if [ -z "$MANUAL_SNI" ]; then
                    echo -e "${RED}SNI 不能为空！${NC}" >&2
                    exit 1
                fi
                SNI="$MANUAL_SNI"
            else
                echo "从证书中提取到的 SNI: $SNI" >&2
            fi

            echo "提示: 自签名证书或私有 CA 签发的证书请选择 n；选择 n 后会固定当前证书指纹，证书续期/更换后需重新生成订阅链接。" >&2
            read -r -p "该证书是否由公信 CA 签发（如 Let's Encrypt，客户端可直接验证）? [Y/n]: " CERT_TRUSTED
            case "$CERT_TRUSTED" in
                [nN]|[nN][oO])
                    USE_CERT_PIN=1
                    echo -e "${YELLOW}将固定当前证书的 SHA-256 指纹。${NC}" >&2
                    ;;
                *)
                    USE_CERT_PIN=0
                    ;;
            esac
        fi
        ;;
    2) # ACME HTTP 验证模式
        echo -e "${YELLOW}--- ACME HTTP 验证模式 ---${NC}" >&2
        read -r -p "请输入您的域名 (例如: example.com): " DOMAIN
        if [ -z "$DOMAIN" ]; then echo -e "${RED}域名不能为空！${NC}" >&2; exit 1; fi
        read -r -p "请输入用于 ACME 证书申请的邮箱 (回车默认 $DEFAULT_ACME_EMAIL): " INPUT_ACME_EMAIL
        ACME_EMAIL=${INPUT_ACME_EMAIL:-$DEFAULT_ACME_EMAIL} # 用户填写则用用户的，回车则使用默认随机邮箱
        if [ -z "$ACME_EMAIL" ]; then echo -e "${RED}邮箱不能为空！${NC}" >&2; exit 1; fi # 再次检查，防止默认值生成失败
        SNI=$DOMAIN # ACME模式下，SNI与域名相同

        echo "检查 80 端口占用情况..." >&2
        if lsof -i:80 -sTCP:LISTEN -P -n &>/dev/null; then # 检查80端口是否被占用
            echo -e "${YELLOW}警告: 检测到 80 端口已被占用。Hysteria 将尝试使用此端口进行 ACME 验证。${NC}" >&2
            echo "如果 Hysteria 启动失败，请确保没有其他服务 (如nginx, apache) 占用80端口。" >&2
            PID_80=$(lsof -t -i:80 -sTCP:LISTEN) # 获取占用80端口的进程ID
            [ -n "$PID_80" ] && echo "占用80端口的进程 PID(s): $PID_80" >&2
        else
            echo "80 端口未被占用，可用于 ACME HTTP 验证。" >&2
        fi
        # setcap权限将在Hysteria二进制文件下载后设置
        ;;
    *) # 无效选项
        echo -e "${RED}无效选项，退出脚本。${NC}" >&2
        exit 1
        ;;
esac

if [ "$AUTO_MODE" -eq 1 ]; then
    PORT=$DEFAULT_PORT
else
    read -r -p "请输入 Hysteria 端口 (默认 $DEFAULT_PORT): " PORT
    PORT=${PORT:-$DEFAULT_PORT} # 如果用户未输入，则使用默认端口
fi
if ! echo "$PORT" | grep -Eq '^[0-9]+$' || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
    echo -e "${RED}错误: 端口必须是 1-65535 的数字。${NC}" >&2
    exit 1
fi

# 密码使用 IFS= read -r，保留首尾空白并避免反斜杠被转义
if [ "$AUTO_MODE" -eq 1 ]; then
    PASSWORD=$(generate_uuid)
    echo "使用随机密码: $PASSWORD" >&2
else
    IFS= read -r -p "请输入 Hysteria 密码 (回车则使用随机UUID): " PASSWORD
    if [ -z "$PASSWORD" ]; then
      PASSWORD=$(generate_uuid) # 如果用户未输入，则生成随机UUID作为密码
      echo "使用随机密码: $PASSWORD" >&2
    fi
fi
if [[ "$PASSWORD" =~ [[:cntrl:]] ]]; then
    echo -e "${RED}错误: 密码不能包含控制字符（如制表符）。${NC}" >&2
    exit 1
fi

if [ "$AUTO_MODE" -eq 1 ]; then
    MASQUERADE_URL=$DEFAULT_MASQUERADE_URL
else
    read -r -p "请输入伪装访问的目标URL (默认 $DEFAULT_MASQUERADE_URL): " MASQUERADE_URL
    MASQUERADE_URL=${MASQUERADE_URL:-$DEFAULT_MASQUERADE_URL} # 如果用户未输入，则使用默认伪装URL
fi

echo "" >&2
if [ "$AUTO_MODE" -eq 0 ]; then
    echo -e "${YELLOW}请选择服务器公网 IP 类型:${NC}" >&2
    echo "1. IPv4" >&2
    echo "2. IPv6" >&2
    read -r -p "请选择 [1-2, 默认 1]: " IP_VERSION_CHOICE
    IP_VERSION_CHOICE=${IP_VERSION_CHOICE:-1} # 如果用户未输入，则默认 IPv4
else
    IP_VERSION_CHOICE=1
fi
case "$IP_VERSION_CHOICE" in
    1) IP_VERSION=4 ;;
    2) IP_VERSION=6 ;;
    *)
        echo -e "${RED}错误: 请输入 1 (IPv4) 或 2 (IPv6)。${NC}" >&2
        exit 1
        ;;
esac

SERVER_PUBLIC_ADDRESS=$(get_server_address "$IP_VERSION") || exit 1 # 按用户选择获取公网 IP
if [ -z "$SERVER_PUBLIC_ADDRESS" ]; then
    echo -e "${RED}错误: 未能获取服务器公网 IP 地址。${NC}" >&2
    exit 1
fi

mkdir -p /etc/hysteria # 创建Hysteria配置目录

# --- Hysteria 二进制文件下载与权限设置 ---
HYSTERIA_BIN="/usr/local/bin/hysteria" # Hysteria二进制文件路径
echo -e "${YELLOW}正在下载 Hysteria 最新版...${NC}" >&2
ARCH=$(uname -m) # 获取系统架构
case ${ARCH} in
    x86_64) HYSTERIA_ARCH="amd64";;
    aarch64) HYSTERIA_ARCH="arm64";;
    armv7l) HYSTERIA_ARCH="arm";; # 兼容armv7架构
    *) echo -e "${RED}不支持的系统架构: ${ARCH}${NC}" >&2; exit 1;;
esac

# 下载Hysteria二进制文件
if ! wget -qO "$HYSTERIA_BIN" "https://download.hysteria.network/app/latest/hysteria-linux-${HYSTERIA_ARCH}"; then
    echo -e "${RED}下载 Hysteria 失败，请检查网络或手动下载。${NC}" >&2; exit 1
fi
chmod +x "$HYSTERIA_BIN" # 赋予执行权限
echo -e "${GREEN}Hysteria 下载并设置权限完成: $HYSTERIA_BIN${NC}" >&2

# 如果是ACME HTTP模式，为Hysteria设置绑定低端口（如80）的权限
if [ "$TLS_TYPE" -eq 2 ]; then
    echo "为 Hysteria 二进制文件设置 cap_net_bind_service 权限..." >&2
    if ! command -v setcap &>/dev/null; then # 检查setcap命令是否存在
        echo -e "${YELLOW}setcap 命令未找到，尝试安装 libcap...${NC}" >&2
        apk add libcap --no-cache >/dev/null # 安装libcap包
    fi
    if ! setcap 'cap_net_bind_service=+ep' "$HYSTERIA_BIN"; then # 设置权限
        echo -e "${RED}错误: setcap 失败。ACME HTTP 验证可能无法工作。${NC}" >&2
    else
        echo -e "${GREEN}setcap 成功。${NC}" >&2
    fi
fi

# --- 生成 Hysteria 配置文件 config.yaml ---
echo -e "${YELLOW}正在生成配置文件 /etc/hysteria/config.yaml...${NC}" >&2
# 生成 YAML 单引号标量，安全处理密码/URL/路径/域名中的特殊字符
YAML_PASSWORD=$(yaml_single_quote "$PASSWORD")
YAML_MASQUERADE_URL=$(yaml_single_quote "$MASQUERADE_URL")
YAML_CERT_PATH=$(yaml_single_quote "$CERT_PATH")
YAML_KEY_PATH=$(yaml_single_quote "$KEY_PATH")
YAML_DOMAIN=$(yaml_single_quote "$DOMAIN")
YAML_ACME_EMAIL=$(yaml_single_quote "$ACME_EMAIL")

cat > /etc/hysteria/config.yaml << EOF
listen: :$PORT # 监听地址和端口
auth:
  type: password
  password: $YAML_PASSWORD # 认证方式及密码
masquerade:
  type: proxy
  proxy:
    url: $YAML_MASQUERADE_URL # 伪装配置
    rewriteHost: true # 是否重写Host头，通常为true
EOF

# 根据选择的TLS类型，追加相应的TLS/ACME配置
case $TLS_TYPE in
    1) # 自定义证书
        cat >> /etc/hysteria/config.yaml << EOF
tls:
  cert: $YAML_CERT_PATH # 证书路径
  key: $YAML_KEY_PATH   # 私钥路径
EOF
        LINK_SNI="$SNI"
        LINK_ADDRESS="$SERVER_PUBLIC_ADDRESS"

        if [ "$USE_CERT_PIN" -eq 1 ]; then
            # 自动生成的自签名证书或用户确认需要固定指纹的证书
            CERT_FINGERPRINT=$(openssl x509 -noout -fingerprint -sha256 -in "$CERT_PATH" 2>/dev/null | sed 's/^[^=]*=//' | tr -d '\r')

            if [ -z "$CERT_FINGERPRINT" ]; then
                echo -e "${RED}错误: 无法提取证书的 SHA-256 指纹。${NC}" >&2
                exit 1
            fi

            # 跳过 CA 验证，同时用 pinSHA256 固定当前证书
            LINK_INSECURE=1
        else
            # 公信 CA 签发的证书，按正常 CA 验证
            LINK_INSECURE=0
        fi
        ;;
    2) # ACME HTTP
        cat >> /etc/hysteria/config.yaml << EOF
acme:
  type: http # 显式使用 HTTP-01 质询（TCP 80）
  domains:
    - $YAML_DOMAIN # 申请证书的域名
  email: $YAML_ACME_EMAIL # 申请证书的邮箱
EOF
        LINK_SNI="$DOMAIN"; LINK_ADDRESS="$DOMAIN"; LINK_INSECURE=0 # ACME证书是受信任的
        ;;
esac
chmod 600 /etc/hysteria/config.yaml
echo -e "${GREEN}配置文件生成完毕。${NC}" >&2

# --- 创建 OpenRC 服务文件 ---
echo -e "${YELLOW}正在创建 OpenRC 服务文件 /etc/init.d/hysteria...${NC}" >&2
cat > /etc/init.d/hysteria << EOF
#!/sbin/openrc-run
name="hysteria" # 服务名称
command="/usr/local/bin/hysteria" # Hysteria可执行文件路径
command_args="server --config /etc/hysteria/config.yaml" # Hysteria启动参数
pidfile="/var/run/\${name}.pid" # PID文件路径
command_background="yes" # 后台运行
output_log="/var/log/hysteria.log" # 标准输出日志
error_log="/var/log/hysteria.error.log" # 错误输出日志

depend() { # 依赖项
  need net      # 需要网络服务
  after firewall # 在防火墙服务之后启动
}

start_pre() { # 启动前执行的命令
  checkpath -f \$output_log -m 0644 # 检查并创建日志文件，设置权限
  checkpath -f \$error_log -m 0644 # 检查并创建错误日志文件，设置权限
}

start() { # 启动服务函数
  ebegin "Starting \$name" # 开始启动服务的提示
  start-stop-daemon --start --quiet --background \\
    --make-pidfile --pidfile \$pidfile \\
    --stdout \$output_log --stderr \$error_log \\
    --exec \$command -- \$command_args # 启动进程
  eend \$? # 结束启动服务的提示，并显示结果
}

stop() { # 停止服务函数
    ebegin "Stopping \$name" # 开始停止服务的提示
    start-stop-daemon --stop --quiet --pidfile \$pidfile # 停止进程
    eend \$? # 结束停止服务的提示，并显示结果
}
# restart 命令由OpenRC通过调用stop然后start来处理
EOF
chmod +x /etc/init.d/hysteria # 赋予服务文件执行权限
echo -e "${GREEN}OpenRC 服务文件创建成功。${NC}" >&2

# --- 启用并启动服务 ---
echo -e "${YELLOW}正在启用并启动 Hysteria 服务...${NC}" >&2
rc-update add hysteria default >/dev/null # 将服务添加到默认运行级别
service hysteria stop >/dev/null 2>&1 # 尝试停止任何可能已在运行的实例
if ! service hysteria start; then # 启动服务并检查是否成功
    echo -e "${RED}Hysteria 服务启动失败。请检查以下日志获取错误信息:${NC}" >&2
    echo "  输出日志: tail -n 20 /var/log/hysteria.log" >&2
    echo "  错误日志: tail -n 20 /var/log/hysteria.error.log" >&2
    echo "  配置文件: cat /etc/hysteria/config.yaml" >&2
    exit 1
fi
echo -e "${GREEN}等待服务启动...${NC}" >&2; sleep 3 # 等待片刻让服务有时间启动和记录日志

# --- 显示结果 ---
if service hysteria status | grep -q "started"; then # 检查服务状态
    echo -e "${GREEN}Hysteria 服务已成功启动！${NC}"
else
    echo -e "${RED}Hysteria 服务状态异常。请检查日志:${NC}"
    echo "  输出日志: tail -n 20 /var/log/hysteria.log"
    echo "  错误日志: tail -n 20 /var/log/hysteria.error.log"
    echo "  配置文件: cat /etc/hysteria/config.yaml"
    exit 1
fi

# 对密码做 URL 编码，避免特殊字符破坏订阅链接
url_encode() {
    local LC_ALL=C
    local string="$1" encoded="" i c hex
    for (( i=0; i<${#string}; i++ )); do
        c="${string:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) encoded+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; encoded+="$hex" ;;
        esac
    done
    printf '%s' "$encoded"
}
ENCODED_PASSWORD=$(url_encode "$PASSWORD")
ENCODED_SNI=$(url_encode "$LINK_SNI")
SUBSCRIPTION_LINK="hysteria2://${ENCODED_PASSWORD}@${LINK_ADDRESS}:${PORT}/?sni=${ENCODED_SNI}&alpn=h3&insecure=${LINK_INSECURE}"

# 只有需要固定证书指纹时才添加指纹
if [ "$USE_CERT_PIN" -eq 1 ]; then
    SUBSCRIPTION_LINK="${SUBSCRIPTION_LINK}&pinSHA256=${CERT_FINGERPRINT}"
fi

SUBSCRIPTION_LINK="${SUBSCRIPTION_LINK}#Hysteria-${SNI}" # 生成订阅链接

echo "" # 输出空行，用于格式化
echo "------------------------------------------------------------------------"
echo -e "${GREEN}Hysteria 2 安装和配置完成！${NC}"
echo "------------------------------------------------------------------------"
echo "服务器地址 (用于客户端配置): $LINK_ADDRESS"
echo "端口: $PORT"
echo "密码: $PASSWORD"
echo "SNI / 伪装域名: $LINK_SNI"
echo "伪装目标站点: $MASQUERADE_URL"
echo "TLS 模式: $TLS_TYPE (1:Custom, 2:ACME-HTTP)"
if [ "$TLS_TYPE" -eq 1 ]; then
    echo "证书路径: $CERT_PATH; 私钥路径: $KEY_PATH"

    if [ -n "$CERT_FINGERPRINT" ]; then
        echo "证书 SHA-256 指纹: $CERT_FINGERPRINT"
    fi # 如果是自定义证书模式，显示证书路径
elif [ "$TLS_TYPE" -eq 2 ]; then
    echo "ACME 邮箱: $ACME_EMAIL" # 如果是ACME模式，显示使用的邮箱
fi
echo "客户端 insecure (0=false, 1=true): $LINK_INSECURE"
echo "------------------------------------------------------------------------"
echo -e "${YELLOW}订阅链接 (Hysteria V2):${NC}"
echo "$SUBSCRIPTION_LINK" # 输出订阅链接
echo "------------------------------------------------------------------------"

# 可选：显示二维码
if command -v qrencode &> /dev/null; then # 检查qrencode命令是否存在
    echo -e "${YELLOW}订阅链接二维码:${NC}"
    qrencode -t ANSIUTF8 "$SUBSCRIPTION_LINK" # 生成并显示二维码
else
    echo -e "${YELLOW}提示: 安装 'qrencode' (apk add qrencode) 后可显示二维码。${NC}"
fi
echo "------------------------------------------------------------------------"
echo "管理命令："
echo "  service hysteria start   - 启动服务"
echo "  service hysteria stop    - 停止服务"
echo "  service hysteria restart - 重启服务"
echo "  service hysteria status  - 查看状态"
echo "  cat /etc/hysteria/config.yaml - 查看配置文件"
echo "  tail -f /var/log/hysteria.log - 查看实时日志"
echo "  tail -f /var/log/hysteria.error.log - 查看实时错误日志"
echo "防火墙提醒："
echo "  请在云安全组/本机防火墙放行 UDP $PORT"
if [ "$TLS_TYPE" -eq 2 ]; then
    echo "  ACME HTTP-01 验证还需要放行 TCP 80"
fi
echo "一键卸载命令："
SCRIPT_PATH=""
if [ -f "$0" ]; then
    SCRIPT_PATH=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
fi
UNINSTALL_CMD="service hysteria stop ; rc-update del hysteria ; rm /etc/init.d/hysteria ; rm /usr/local/bin/hysteria ; rm -rf /etc/hysteria"
if [ -n "$SCRIPT_PATH" ]; then
    UNINSTALL_CMD="${UNINSTALL_CMD} ; rm -- $(printf '%q' "$SCRIPT_PATH")"
fi
echo "  $UNINSTALL_CMD"
echo "------------------------------------------------------------------------"
