#!/bin/sh
# ↑ 故意用 sh：下面会自举到 bash（Alpine 等系统默认只有 busybox ash）

# =========================
# 老王sing-box四合一安装脚本
# vless-version-reality|vmess-ws-tls(tunnel)|hysteria2|tuic5|[可额外添加Anytls，socks5，ss2022等协议] 
# 最后更新时间: 2026.12.02[去掉 nginx 依赖，订阅改由脚本内置轻量 HTTP 服务提供]
# 订阅地址: http://IP:订阅端口/随机路径（端口与路径保存在 /etc/sing-box/sub.conf）
# 兼容: Debian/Ubuntu/CentOS/Alpine；订阅服务优先 python3/python2，无 python 时用 busybox httpd，必要时自动装 python3
# 依赖: bash（缺失时脚本会自动安装）、curl、coreutils；订阅服务不再依赖 nginx
# 安全: /etc/sing-box 权限收紧为 700，private.key/sub.conf/sub.txt 权限 600
# =========================

# ---- 自举：确保用 bash 执行（Alpine 等系统默认只有 busybox ash）----
# 本段必须是纯 POSIX 语法，且位于所有 bashism 之前
if [ -z "${BASH_VERSION:-}" ]; then
    if ! command -v bash >/dev/null 2>&1; then
        echo "[bootstrap] 未检测到 bash，正在安装 bash ..."
        if command -v apk >/dev/null 2>&1; then
            apk add --no-cache bash >/dev/null 2>&1 || apk add bash >/dev/null 2>&1
        elif command -v apt >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt update -y >/dev/null 2>&1
            DEBIAN_FRONTEND=noninteractive apt install -y bash >/dev/null 2>&1
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y bash >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then
            yum install -y bash >/dev/null 2>&1
        fi
    fi
    if command -v bash >/dev/null 2>&1; then
        case "$0" in
            /dev/fd/*|/proc/*/fd/*)
                echo "[bootstrap] 请先执行 apk add bash（或 apt/dnf install bash），再用 bash 运行本脚本" >&2
                exit 1
                ;;
            *)
                exec bash "$0" "$@"
                ;;
        esac
    fi
    echo "[bootstrap] 未找到 bash，请先安装 bash 后重试" >&2
    exit 1
fi

# 优先 UTF-8 locale；Alpine 等没有 en_US.UTF-8 时回退 C.UTF-8
if command -v locale >/dev/null 2>&1 && locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then
    export LANG=en_US.UTF-8
else
    export LANG=C.UTF-8
fi
# 定义颜色
re="\033[0m"
red="\033[1;91m"
green="\e[1;32m"
yellow="\e[1;33m"
purple="\e[1;35m"
skyblue="\e[1;36m"
red() { echo -e "\e[1;91m$1\033[0m"; }
green() { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
skyblue() { echo -e "\e[1;36m$1\033[0m"; }
reading() { read -p "$(red "$1")" "$2"; }

# 定义常量
server_name="sing-box"
work_dir="/etc/sing-box"
conf_dir="${work_dir}/conf"
client_dir="${work_dir}/url.txt"
sub_svc="${server_name}-sub"
sub_conf_file="${work_dir}/sub.conf"
export vless_port=${PORT:-$(shuf -i 1000-65000 -n 1)}
export CFIP=${CFIP:-'cdns.doon.eu.org'} 
export ARGO_PORT=${ARGO_PORT:-'8001'} 
export CFPORT=${CFPORT:-'443'} 

# 检查是否为root下运行
[[ $EUID -ne 0 ]] && red "请在root用户下运行脚本，可输入 sudo -i 回车切换到root用户" && exit 1

# 检查命令是否存在函数
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# 包名 -> 是否已安装（包名≠命令名时单独判断，避免反复重复安装）
package_installed() {
    case "$1" in
        coreutils)           command_exists shuf ;;
        iptables-persistent) command_exists netfilter-persistent || [ -f /etc/iptables/rules.v4 ] ;;
        ca-certificates)     [ -f /etc/ssl/certs/ca-certificates.crt ] || [ -f /etc/pki/tls/certs/ca-bundle.crt ] ;;
        *)                   command_exists "$1" ;;
    esac
}

# 下载文件：失败或空文件直接报错，避免"静默继续"把后续配置写坏
download_file() {
    local url="$1" dest="$2"
    mkdir -p "$(dirname "$dest")" 2>/dev/null
    if ! curl -fsSL --retry 3 --retry-delay 2 -o "$dest" "$url"; then
        red "下载失败: $url"
        rm -f "$dest"
        return 1
    fi
    if [ ! -s "$dest" ]; then
        red "下载内容为空: $url"
        rm -f "$dest"
        return 1
    fi
    chmod +x "$dest" 2>/dev/null
    return 0
}

# base64 编码文件（单行；busybox base64 不支持 -w 时自动回退）
b64_file() {
    base64 -w0 "$1" 2>/dev/null || base64 "$1" 2>/dev/null | tr -d '\n'
}

# base64 编码标准输入（单行）
b64_stdin() {
    base64 -w0 2>/dev/null || base64 2>/dev/null | tr -d '\n'
}

# 判断 TCP 端口是否已被监听（lsof / ss 二选一，都没有则视为空闲）
port_in_use() {
    local p="$1"
    [ -z "$p" ] && return 1
    if command_exists lsof; then
        lsof -iTCP:"$p" -sTCP:LISTEN -t >/dev/null 2>&1 && return 0
    fi
    if command_exists ss; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$" && return 0
    fi
    return 1
}

# 修改节点链接里的端口（兼容 IPv6 字面量地址，如 [2a01::1]:443）
set_url_port() {
    local proto="$1" port="$2" file="${3:-$client_dir}"
    sed -i -E "s#(${proto}://[^@]*@)(\[[^]]*\]|[^:/?#]+):[0-9]+#\1\2:${port}#" "$file"
}

# 获取 ISP 备注名（API 全部失败时回退主机名，避免生成空备注）
get_isp() {
    local isp
    isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" 2>/dev/null | tr -d '\n' | \
        awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' | \
        sed 's/ /_/g')
    if [ -z "$isp" ]; then
        isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://ipapi.co/json" 2>/dev/null | tr -d '\n' | \
            awk -F\" '{c="";o="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="org")o=$(x+2)};if(c&&o)print c"-"o}' | \
            sed 's/ /_/g')
    fi
    [ -z "$isp" ] && isp=$(hostname 2>/dev/null)
    [ -z "$isp" ] && isp="sing-box"
    printf '%s' "$isp"
}

# 服务名 -> 服务程序路径（用于判断服务是否已安装）
service_file_for() {
    case "$1" in
        "${server_name}") echo "${work_dir}/${server_name}" ;;
        argo)             echo "${work_dir}/argo" ;;
        "${sub_svc}")     echo "${work_dir}/sub-server" ;;
        *)                echo "" ;;
    esac
}

# 检查服务状态通用函数（输出纯文本状态，便于 $(...) 捕获后比较）
check_service() {
    local service_name=$1
    local service_file=$2
    
    [ -z "$service_file" ] && service_file=$(service_file_for "$service_name")
    if [ -n "$service_file" ] && [ ! -f "$service_file" ]; then
        echo "not installed"
        return 2
    fi
        
    if command_exists rc-service; then
        if rc-service "${service_name}" status 2>/dev/null | grep -q "started"; then
            echo "running"
        else
            echo "not running"
        fi
    elif command_exists systemctl; then
        if systemctl is-active "${service_name}" 2>/dev/null | grep -q "^active$"; then
            echo "running"
        else
            echo "not running"
        fi
    else
        echo "not running"
    fi
    return 0
}

# 检查sing-box状态
check_singbox() {
    check_service "sing-box" "${work_dir}/${server_name}"
}

# 检查argo状态
check_argo() {
    check_service "argo" "${work_dir}/argo"
}

# 检查订阅服务状态（脚本内置 HTTP 服务，替代 nginx）
check_subsvc() {
    check_service "${sub_svc}" "${work_dir}/sub-server"
}

# 根据系统类型安装、卸载依赖
manage_packages() {
    if [ $# -lt 2 ]; then
        red "Unspecified package name or action"
        return 1
    fi

    action=$1
    shift

    # 首次安装更新系统
    if [ "$action" == "install" ] && [ ! -d "$work_dir" ]; then
        yellow "正在更新系统软件包...\n"
        if command_exists apt; then
            DEBIAN_FRONTEND=noninteractive apt update -y && DEBIAN_FRONTEND=noninteractive apt upgrade -y
        elif command_exists dnf; then
            dnf update -y
        elif command_exists yum; then
            yum update -y
        elif command_exists apk; then
            apk update && apk upgrade
        else
            yellow "Unknown system!\n"
        fi
        green "finished updated system\n"
    fi

    for package in "$@"; do
        if [ "$action" == "install" ]; then
            if package_installed "$package"; then
                green "${package} already installed"
                continue
            fi
            yellow "正在安装 ${package}..."
            if command_exists apt; then
                DEBIAN_FRONTEND=noninteractive apt install -y "$package"
            elif command_exists dnf; then
                dnf install -y "$package"
            elif command_exists yum; then
                yum install -y "$package"
            elif command_exists apk; then
                apk add "$package"
            else
                red "Unknown system!"
                return 1
            fi
        elif [ "$action" == "uninstall" ]; then
            if ! package_installed "$package"; then
                yellow "${package} is not installed"
                continue
            fi
            yellow "正在卸载 ${package}..."
            if command_exists apt; then
                apt remove -y "$package" && apt autoremove -y
            elif command_exists dnf; then
                dnf remove -y "$package" && dnf autoremove -y
            elif command_exists yum; then
                yum remove -y "$package" && yum autoremove -y
            elif command_exists apk; then
                apk del "$package"
            else
                red "Unknown system!"
                return 1
            fi
        else
            red "Unknown action: $action"
            return 1
        fi
    done

    return 0
}

# 获取ip
get_realip() {
    ip=$(curl -4 -sm 2 ip.sb)
    ipv6() { curl -6 -sm 2 ip.sb; }
    if [ -z "$ip" ]; then
        echo "[$(ipv6)]"
    else 
        if curl -4 -sm 2 http://ipinfo.io/org | grep -qE 'Cloudflare|UnReal|AEZA|Andrei'; then
            echo "[$(ipv6)]"
        else
            if grep -qE '^[[:space:]]*precedence[[:space:]]+::ffff:0:0/96[[:space:]]+100' "/etc/gai.conf" 2>/dev/null; then
                echo "$ip"
            else
                v6=$(ipv6)
                [ -n "$v6" ] && echo "[$v6]" || echo "$ip"
            fi
        fi
    fi
}

# 处理防火墙
allow_port() {
    has_ufw=0
    has_firewalld=0
    has_iptables=0
    has_ip6tables=0

    command_exists ufw && has_ufw=1
    command_exists firewall-cmd && systemctl is-active firewalld >/dev/null 2>&1 && has_firewalld=1
    command_exists iptables && has_iptables=1
    command_exists ip6tables && has_ip6tables=1

    [ "$has_ufw" -eq 1 ] && ufw --force default allow outgoing >/dev/null 2>&1
    [ "$has_iptables" -eq 1 ] && {
        iptables -C INPUT -i lo -j ACCEPT 2>/dev/null || iptables -I INPUT 3 -i lo -j ACCEPT
        iptables -C INPUT -p icmp -j ACCEPT 2>/dev/null || iptables -I INPUT 4 -p icmp -j ACCEPT
    }
    [ "$has_ip6tables" -eq 1 ] && {
        ip6tables -C INPUT -i lo -j ACCEPT 2>/dev/null || ip6tables -I INPUT 3 -i lo -j ACCEPT
        ip6tables -C INPUT -p icmp -j ACCEPT 2>/dev/null || ip6tables -I INPUT 4 -p icmp -j ACCEPT
    }

    for rule in "$@"; do
        port=${rule%/*}
        proto=${rule#*/}
        [ "$has_ufw" -eq 1 ] && ufw allow in ${port}/${proto} >/dev/null 2>&1
        [ "$has_firewalld" -eq 1 ] && firewall-cmd --permanent --add-port=${port}/${proto} >/dev/null 2>&1
        [ "$has_iptables" -eq 1 ] && (iptables -C INPUT -p ${proto} --dport ${port} -j ACCEPT 2>/dev/null || iptables -I INPUT 4 -p ${proto} --dport ${port} -j ACCEPT)
        [ "$has_ip6tables" -eq 1 ] && (ip6tables -C INPUT -p ${proto} --dport ${port} -j ACCEPT 2>/dev/null || ip6tables -I INPUT 4 -p ${proto} --dport ${port} -j ACCEPT)
    done

    [ "$has_firewalld" -eq 1 ] && firewall-cmd --reload >/dev/null 2>&1

    # 规则持久化：按系统能力选择；缺失时只提示，不改动全局默认策略
    mkdir -p /etc/iptables 2>/dev/null
    if command_exists rc-service 2>/dev/null; then
        [ "$has_iptables" -eq 1 ] && iptables-save > /etc/iptables/rules.v4 2>/dev/null
        [ "$has_ip6tables" -eq 1 ] && ip6tables-save > /etc/iptables/rules.v6 2>/dev/null
    elif command_exists netfilter-persistent; then
        netfilter-persistent save >/dev/null 2>&1
    elif [ -f /etc/redhat-release ] || [ -f /etc/centos-release ]; then
        command_exists iptables && service iptables save 2>/dev/null
        command_exists ip6tables && service ip6tables save 2>/dev/null
    elif command_exists apt; then
        manage_packages install iptables-persistent >/dev/null 2>&1
        command_exists netfilter-persistent && netfilter-persistent save >/dev/null 2>&1 || \
            yellow "iptables 规则未能持久化，可安装 iptables-persistent 后手动保存"
    fi
}

# 下载并安装 sing-box,cloudflared
install_singbox() {
    clear
    purple "正在安装sing-box中，请稍后..."
    ARCH_RAW=$(uname -m)
    case "${ARCH_RAW}" in
        'x86_64' | 'amd64')  ARCH='amd64' ;;
        'x86' | 'i686' | 'i386') ARCH='386' ;;
        'aarch64' | 'arm64') ARCH='arm64' ;;
        'armv7l')  ARCH='armv7' ;;
        's390x')   ARCH='s390x' ;;
        *) red "不支持的架构: ${ARCH_RAW}"; exit 1 ;;
    esac

    # 目录权限收紧到 700：该目录内是可执行文件与私钥，不能对其他用户可写
    mkdir -p "${work_dir}" "${conf_dir}"
    chmod 700 "${work_dir}" "${conf_dir}"

    # 下载失败必须中止：空文件会让后续 generate reality-keypair / 启动服务连锁失败
    download_file "https://$ARCH.eooce.com/sb" "${work_dir}/sing-box" || { red "sing-box 下载失败，请检查网络后重试"; exit 1; }
    download_file "https://$ARCH.eooce.com/bot" "${work_dir}/argo" || { red "argo 下载失败，请检查网络后重试"; exit 1; }
    download_file "https://$ARCH.eooce.com/qrencode" "${work_dir}/qrencode" || yellow "qrencode 下载失败，将不显示二维码（不影响订阅链接）"
    # 备选源：官方 GitHub releases（需要时可自行替换上面的 eooce 源）
    # curl -fsSLo "${work_dir}/${server_name}.tar.gz" "https://github.com/SagerNet/sing-box/releases/download/v${latest_version}/sing-box-${latest_version}-linux-${ARCH}.tar.gz"
    chown -R root:root "${work_dir}" 2>/dev/null
    chmod +x "${work_dir}/${server_name}" "${work_dir}/argo" 2>/dev/null
    [ -f "${work_dir}/qrencode" ] && chmod +x "${work_dir}/qrencode"

    # 端口占用检测：先保证 vless 端口可用，再按 vless_port+N 派生并整体顺延，避免互相撞端口
    for _ in 1 2 3 4 5 6 7 8 9 10; do port_in_use "$vless_port" || break; vless_port=$((vless_port + 1)); done
    sub_port=$((vless_port + 1))
    tuic_port=$((vless_port + 2))
    hy2_port=$((vless_port + 3))
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if port_in_use "$sub_port" || port_in_use "$tuic_port" || port_in_use "$hy2_port"; then
            sub_port=$((sub_port + 1)); tuic_port=$((tuic_port + 1)); hy2_port=$((hy2_port + 1))
        else
            break
        fi
    done
    uuid=$(cat /proc/sys/kernel/random/uuid)
    password=$(< /dev/urandom tr -dc 'A-Za-z0-9' | head -c 24)
    output=$(/etc/sing-box/sing-box generate reality-keypair)
    private_key=$(echo "${output}" | awk '/PrivateKey:/ {print $2}')
    public_key=$(echo "${output}" | awk '/PublicKey:/ {print $2}')

    allow_port $vless_port/tcp $sub_port/tcp $tuic_port/udp $hy2_port/udp > /dev/null 2>&1

    # 订阅服务端口与随机路径（替代原 nginx 方案，落盘便于管理菜单读取）
    write_sub_conf "$sub_port" "$password"

    openssl ecparam -genkey -name prime256v1 -out "${work_dir}/private.key"
    chmod 600 "${work_dir}/private.key" 2>/dev/null
    openssl req -new -x509 -days 3650 -key "${work_dir}/private.key" -out "${work_dir}/cert.pem" -subj "/CN=bing.com"
    
    fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" | cut -d'=' -f2 | sed 's/:/%3A/g')
    
    dns_strategy=$(ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1 && echo "prefer_ipv4" || \
        (ping -c 1 -W 3 2001:4860:4860::8888 >/dev/null 2>&1 && echo "prefer_ipv6" || echo "prefer_ipv4"))
    
    cat > "${conf_dir}/log.json" << EOF
{
  "log": {
    "disabled": false,
    "level": "error",
    "output": "$work_dir/sb.log",
    "timestamp": true
  }
}
EOF

    cat > ${conf_dir}/ntp.json << EOF
{
    "ntp": {
        "enabled": true,
        "server": "time.apple.com",
        "server_port": 123,
        "interval": "60m"
    }
}
EOF

    cat > "${conf_dir}/dns.json" << EOF
{
  "dns": {
    "servers": [
      {
        "tag": "local",
        "type": "local"
      }
    ],
    "strategy": "$dns_strategy"
  }
}
EOF

    cat > "${conf_dir}/inbounds.json" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "::",
      "listen_port": $vless_port,
      "users": [
        {
          "uuid": "$uuid",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.iij.ad.jp",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.iij.ad.jp",
            "server_port": 443
          },
          "private_key": "$private_key",
          "short_id": [""]
        }
      }
    },
    {
      "type": "vmess",
      "tag": "vmess-ws",
      "listen": "::",
      "listen_port": ${ARGO_PORT},
      "users": [
        {
          "uuid": "$uuid"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "/vmess-argo",
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "::",
      "listen_port": $hy2_port,
      "users": [
        {
          "password": "$uuid"
        }
      ],
      "ignore_client_bandwidth": false,
      "masquerade": "https://bing.com",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "min_version": "1.3",
        "max_version": "1.3",
        "certificate_path": "$work_dir/cert.pem",
        "key_path": "$work_dir/private.key"
      }
    },
    {
      "type": "tuic",
      "tag": "tuic",
      "listen": "::",
      "listen_port": $tuic_port,
      "users": [
        {
          "uuid": "$uuid",
          "password": "$uuid"
        }
      ],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "$work_dir/cert.pem",
        "key_path": "$work_dir/private.key"
      }
    }
  ]
}
EOF

    cat > "${conf_dir}/outbounds.json" << EOF
{
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

    cat > "${conf_dir}/endpoints.json" << EOF
{
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wireguard-out",
      "mtu": 1280,
      "address": [
        "172.16.0.2/32",
        "2606:4700:110:8dfe:d141:69bb:6b80:925/128"
      ],
      "private_key": "YFYOAdbw1bKTHlNNi+aEjBM3BO7unuFC5rOkMRAz9XY=",
      "peers": [
        {
          "address": "engage.cloudflareclient.com",
          "port": 2408,
          "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
          "allowed_ips": ["0.0.0.0/0", "::/0"],
          "reserved": [78, 135, 76]
        }
      ]
    }
  ]
}
EOF

    cat > "${conf_dir}/route.json" << EOF
{
  "route": {
    "rule_set": [
      {"tag":"gemini","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/gemini.srs","download_detour":"direct"},
      {"tag":"claude","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/claude.srs","download_detour":"direct"},
      {"tag":"openai","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/openai.srs","download_detour":"direct"},
      {"tag":"tiktok","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/tiktok.srs","download_detour":"direct"},
      {"tag":"twitter","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/twitter.srs","download_detour":"direct"},
      {"tag":"google","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/google.srs","download_detour":"direct"},
      {"tag":"telegram","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/telegram.srs","download_detour":"direct"},
      {"tag":"youtube","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/youtube.srs","download_detour":"direct"},
      {"tag":"netflix","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/netflix.srs","download_detour":"direct"}
    ],
    "rules": [{"rule_set": []}],
    "final": "direct"
  }
}
EOF
}

# debian/ubuntu/centos 守护进程
main_systemd_services() {
    cat > /etc/systemd/system/sing-box.service << EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
User=root
WorkingDirectory=/etc/sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=/etc/sing-box/sing-box run -C /etc/sing-box/conf
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/argo.service << EOF
[Unit]
Description=Cloudflare Tunnel
After=network.target

[Service]
Type=simple
NoNewPrivileges=yes
TimeoutStartSec=0
ExecStart=/bin/sh -c "/etc/sing-box/argo tunnel --url http://localhost:8001 --no-autoupdate --edge-ip-version auto --protocol http2 > /etc/sing-box/argo.log 2>&1"
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    if [ -f /etc/centos-release ]; then
        yum install -y chrony
        systemctl start chronyd
        systemctl enable chronyd
        chronyc -a makestep
        yum update -y ca-certificates
        bash -c 'echo "0 0" > /proc/sys/net/ipv4/ping_group_range'
    fi
    systemctl daemon-reload
    systemctl enable sing-box
    systemctl start sing-box
    systemctl enable argo
    systemctl start argo
}

# 适配alpine 守护进程
alpine_openrc_services() {
    cat > /etc/init.d/sing-box << 'EOF'
#!/sbin/openrc-run
description="sing-box service"
command="/etc/sing-box/sing-box"
command_args="run -C /etc/sing-box/conf"
command_background=true
pidfile="/var/run/sing-box.pid"
EOF

    # argo 启动器：openrc 的 command_args 不做引号解析（busybox ash 下 -c '...' 会失效），
    # 这里把参数与日志重定向都交给启动器脚本，command_args 只放纯参数
    cat > "${work_dir}/argo-run.sh" << 'EOF'
#!/bin/sh
exec /etc/sing-box/argo "$@" > /etc/sing-box/argo.log 2>&1
EOF
    chmod +x "${work_dir}/argo-run.sh"

    cat > /etc/init.d/argo << 'EOF'
#!/sbin/openrc-run
description="Cloudflare Tunnel"
command="/etc/sing-box/argo-run.sh"
command_args="tunnel --url http://localhost:8001 --no-autoupdate --edge-ip-version auto --protocol http2"
command_background=true
pidfile="/var/run/argo.pid"
EOF

    chmod +x /etc/init.d/sing-box
    chmod +x /etc/init.d/argo
    rc-update add sing-box default > /dev/null 2>&1
    rc-update add argo default     > /dev/null 2>&1
}

# 生成节点和订阅链接
get_info() {
    yellow "\nip检测中,请稍等...\n"
    server_ip=$(get_realip)
    clear
    isp=$(get_isp)

    if [ -f "${work_dir}/argo.log" ]; then
        for i in {1..5}; do
            purple "第 $i 次尝试获取ArgoDoamin中..."
            argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' "${work_dir}/argo.log")
            [ -n "$argodomain" ] && break
            sleep 2
        done
    else
        restart_argo
        sleep 6
        argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' "${work_dir}/argo.log")
    fi

    green "\nArgoDomain：${purple}$argodomain${re}\n"

    VMESS="{ \"v\": \"2\", \"ps\": \"${isp}\", \"add\": \"${CFIP}\", \"port\": \"${CFPORT}\", \"id\": \"${uuid}\", \"aid\": \"0\", \"scy\": \"auto\", \"net\": \"ws\", \"type\": \"none\", \"host\": \"${argodomain}\", \"path\": \"/vmess-argo?ed=2560\", \"tls\": \"tls\", \"sni\": \"${argodomain}\", \"alpn\": \"\", \"fp\": \"firefox\", \"allowInsecure\": \"false\"}"

    extra_lines=""
    if [ -f "${client_dir}" ]; then
        extra_lines=$(grep -vE '^(vless://|vmess://|hysteria2://|tuic://)' "${client_dir}" || true)
    fi

    cat > ${work_dir}/url.txt << EOF
vless://${uuid}@${server_ip}:${vless_port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.iij.ad.jp&fp=firefox&pbk=${public_key}&type=tcp&headerType=none#${isp}

vmess://$(echo "$VMESS" | b64_stdin)

hysteria2://${uuid}@${server_ip}:${hy2_port}/?sni=www.bing.com&insecure=1&pinSHA256=${fingerprint}&alpn=h3&obfs=none#${isp}

tuic://${uuid}:${uuid}@${server_ip}:${tuic_port}?sni=www.bing.com&congestion_control=bbr&udp_relay_mode=native&alpn=h3&allow_insecure=1#${isp}
EOF

    if [ -n "$extra_lines" ]; then
        echo "" >> "${work_dir}/url.txt"
        echo "$extra_lines" >> "${work_dir}/url.txt"
    fi

    echo ""
    while IFS= read -r line; do echo -e "${purple}$line"; done < ${work_dir}/url.txt
    b64_file ${work_dir}/url.txt > ${work_dir}/sub.txt
    chmod 600 ${work_dir}/sub.txt
    yellow "\n温馨提醒:"
    yellow "如果节点里的ip是ipv6的，可在 修改节点配置 菜单切换ipv4后重新订阅节点\n"
    red "如果hysteria2或tuic不通，请尝试将节点里的 "跳过证书验证" 设置为 "true" 或切换内核\n"
    green "V2rayN,Shadowrocket,Nekobox,Loon,Karing,Sterisand订阅链接：${purple}http://${server_ip}:${sub_port}/${password}${re}\n"
    $work_dir/qrencode "http://${server_ip}:${sub_port}/${password}"
    yellow "\n=========================================================================================="
    green "\n\nClash,Mihomo系列订阅链接：${purple}https://sublink.eooce.com/clash?config=http://${server_ip}:${sub_port}/${password}${re}\n"
    $work_dir/qrencode "https://sublink.eooce.com/clash?config=http://${server_ip}:${sub_port}/${password}"
    yellow "\n=========================================================================================="
    green "\n\nSing-box订阅链接：${purple}https://sublink.eooce.com/singbox?config=http://${server_ip}:${sub_port}/${password}${re}\n"
    $work_dir/qrencode "https://sublink.eooce.com/singbox?config=http://${server_ip}:${sub_port}/${password}"
    yellow "\n=========================================================================================="
    green "\n\nSurge订阅链接：${purple}https://sublink.eooce.com/surge?config=http://${server_ip}:${sub_port}/${password}${re}\n"
    $work_dir/qrencode "https://sublink.eooce.com/surge?config=http://${server_ip}:${sub_port}/${password}"
    yellow "\n==========================================================================================\n"
}

# =========================
# 订阅服务：脚本内置轻量 HTTP 服务（彻底去掉 nginx 依赖）
#   1) 订阅文件 sub.txt 由内置服务直接输出，不再依赖 nginx 静态目录/反代
#   2) 订阅端口与随机路径保存在 sub.conf，管理菜单据此换端口、换路径
#   3) 运行环境优先 python3/python2，无 python 时回退 busybox httpd
# =========================

# 读取订阅端口
get_sub_port() {
    [ -f "${sub_conf_file}" ] && sed -n 's/^SUB_PORT=//p' "${sub_conf_file}" | head -1
}

# 读取订阅路径（随机密钥）
get_sub_path() {
    [ -f "${sub_conf_file}" ] && sed -n 's/^SUB_PATH=//p' "${sub_conf_file}" | head -1
}

# 写入订阅端口与路径
write_sub_conf() {
    local port="$1"
    local path="$2"
    if [ -z "$port" ]; then
        red "订阅端口为空，无法写入订阅配置"
        return 1
    fi
    [ -z "$path" ] && path=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
    mkdir -p "${work_dir}"
    cat > "${sub_conf_file}" << EOF
SUB_PORT=${port}
SUB_PATH=${path}
EOF
    chmod 600 "${sub_conf_file}"
}

# 保证订阅配置存在；旧版 nginx 安装的端口/路径会自动迁移过来
ensure_sub_conf() {
    local port path
    local legacy="/etc/nginx/conf.d/sing-box.conf"
    port=$(get_sub_port)
    path=$(get_sub_path)
    if [ -z "$port" ] || [ -z "$path" ]; then
        if [ -f "$legacy" ]; then
            [ -z "$path" ] && path=$(grep -o 'location = /[^ ]*' "$legacy" | head -1 | sed 's|.*/||')
            [ -z "$port" ] && port=$(grep -oE 'listen [0-9]+;' "$legacy" | head -1 | tr -dc '0-9')
        fi
        [ -z "$port" ] && port="${sub_port:-$((${vless_port:-10000} + 1))}"
        [ -z "$path" ] && path="${password:-$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)}"
        write_sub_conf "$port" "$path"
    fi
}

# 生成订阅服务端程序（python2/python3 通用：只输出 /<SUB_PATH>，其余一律 404）
write_sub_server_py() {
    cat > "${work_dir}/sub-server.py" << 'PYEOF'
#!/usr/bin/env python
# -*- coding: utf-8 -*-
# sing-box 订阅服务：仅对外提供 /<SUB_PATH> 一个静态路径，其余请求全部 404
# 不依赖第三方库，兼容 python2 / python3
import io
import socket
import sys

try:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
except ImportError:  # python2 / 老版本 python3
    from BaseHTTPServer import BaseHTTPRequestHandler, HTTPServer
    from SocketServer import ThreadingMixIn

    class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

CONF_FILE = '/etc/sing-box/sub.conf'
SUB_FILE = '/etc/sing-box/sub.txt'


def conf_get(key, default=''):
    try:
        with io.open(CONF_FILE, 'r') as fp:
            for raw in fp:
                line = raw.strip()
                if not line or line.startswith('#') or '=' not in line:
                    continue
                k, v = line.split('=', 1)
                if k.strip() == key:
                    return v.strip()
    except IOError:
        pass
    return default


class Handler(BaseHTTPRequestHandler):
    server_version = 'subd'
    protocol_version = 'HTTP/1.0'
    timeout = 15

    def log_message(self, fmt, *args):
        pass

    def _reply(self, code, body=b''):
        self.send_response(code)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-cache, no-store, must-revalidate')
        self.send_header('Pragma', 'no-cache')
        self.send_header('Expires', '0')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.end_headers()
        if body and getattr(self, 'command', 'GET') != 'HEAD':
            self.wfile.write(body)

    def do_GET(self):
        secret = conf_get('SUB_PATH')
        path = self.path.split('?', 1)[0]
        if secret and path == '/' + secret:
            try:
                with io.open(SUB_FILE, 'rb') as fp:
                    body = fp.read()
            except IOError:
                return self._reply(404, b'not found')
            return self._reply(200, body)
        return self._reply(404, b'not found')

    do_HEAD = do_GET


class Server4(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class Server6(ThreadingHTTPServer):
    address_family = socket.AF_INET6
    daemon_threads = True
    allow_reuse_address = True

    def server_bind(self):
        # 优先双栈监听，同时服务 IPv4 与 IPv6 客户端
        try:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        except (socket.error, OSError):
            pass
        ThreadingHTTPServer.server_bind(self)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else int(conf_get('SUB_PORT', '8001'))
    try:
        httpd = Server6(('::', port), Handler)
    except (socket.error, OSError):
        httpd = Server4(('0.0.0.0', port), Handler)
    sys.stderr.write('subd: listening on port %d' % port)
    httpd.serve_forever()


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        pass
PYEOF
    chmod 600 "${work_dir}/sub-server.py"
}

# 生成订阅服务启动器（自动选择 python3 / python2 / busybox httpd）
write_sub_server_sh() {
    cat > "${work_dir}/sub-server" << 'SUBSRV'
#!/bin/sh
# sing-box 订阅服务启动器（不依赖 nginx）
# 优先 python3/python2；完全没有 python 时用 busybox httpd（仅映射订阅路径）
CONF=/etc/sing-box/sub.conf
SUB_FILE=/etc/sing-box/sub.txt
WEB_DIR=/etc/sing-box/subweb
LOG=/etc/sing-box/subd.log

port=$(sed -n 's/^SUB_PORT=//p' "$CONF" 2>/dev/null | head -1)
path=$(sed -n 's/^SUB_PATH=//p' "$CONF" 2>/dev/null | head -1)
[ -z "$port" ] && port=8001

# 日志超过 1MB 时清空，避免长期运行无限增长
[ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null)" -gt 1048576 ] 2>/dev/null && : > "$LOG"
exec >> "$LOG" 2>&1
echo "----- $(date '+%Y-%m-%d %H:%M:%S') subd start, port=$port -----"

if [ -z "$path" ]; then
    echo "subd: SUB_PATH missing in $CONF"
    exit 1
fi

if command -v python3 >/dev/null 2>&1; then
    exec python3 /etc/sing-box/sub-server.py "$port"
fi
if command -v python2 >/dev/null 2>&1; then
    exec python2 /etc/sing-box/sub-server.py "$port"
fi
if command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx httpd; then
    # 没有 python 时用 busybox httpd 的静态目录模式：
    # 目录里只放占位 index.html 和订阅文件的硬链接（文件名就是随机路径），
    # 所以 /<SUB_PATH> 能取到订阅、其余路径 404，也不会暴露 /etc/sing-box 下其他文件
    rm -rf "$WEB_DIR"
    mkdir -p "$WEB_DIR" || exit 1
    printf 'not found\n' > "$WEB_DIR/index.html"
    ln -f "$SUB_FILE" "$WEB_DIR/$path" 2>/dev/null || cp -f "$SUB_FILE" "$WEB_DIR/$path" 2>/dev/null
    exec busybox httpd -f -p "$port" -h "$WEB_DIR"
fi
echo "subd: need python3/python2 or busybox httpd"
exit 1
SUBSRV
    chmod +x "${work_dir}/sub-server"
}

# 安装订阅服务守护进程（systemd / openrc）
install_sub_service() {
    local rc=0
    if command_exists systemctl; then
        cat > "/etc/systemd/system/${sub_svc}.service" << EOF
[Unit]
Description=sing-box subscription http service
After=network.target

[Service]
Type=simple
WorkingDirectory=/etc/sing-box
ExecStart=/etc/sing-box/sub-server
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload > /dev/null 2>&1
        systemctl enable "${sub_svc}" > /dev/null 2>&1
        systemctl restart "${sub_svc}" > /dev/null 2>&1 || rc=1
    elif command_exists rc-service; then
        cat > "/etc/init.d/${sub_svc}" << EOF
#!/sbin/openrc-run
description="sing-box subscription http service"
command="/etc/sing-box/sub-server"
command_background=true
pidfile="/var/run/${sub_svc}.pid"
EOF
        chmod +x "/etc/init.d/${sub_svc}"
        rc-update add "${sub_svc}" default > /dev/null 2>&1
        rc-service "${sub_svc}" restart > /dev/null 2>&1 || rc=1
    else
        red "不支持的 init 系统，无法启动订阅服务"
        return 1
    fi
    return $rc
}

# 订阅服务启停控制
subsvc_ctrl() {
    local action="$1"
    if [ ! -f "${work_dir}/sub-server" ]; then
        red "订阅服务未安装，请重新安装 sing-box"
        return 2
    fi
    if command_exists systemctl; then
        [ "$action" = "restart" ] && systemctl daemon-reload > /dev/null 2>&1
        systemctl "$action" "${sub_svc}"
    elif command_exists rc-service; then
        rc-service "${sub_svc}" "$action"
    else
        red "不支持的 init 系统"
        return 1
    fi
}

start_subsvc() {
    if [ ! -f "${work_dir}/sub-server" ]; then
        add_sub_conf
        return $?
    fi
    # 订阅路径可能已变更（busybox httpd 模式靠启动时重建目录），统一用 restart 让服务重读配置
    subsvc_ctrl restart
}

stop_subsvc()    { subsvc_ctrl stop; }
restart_subsvc() { subsvc_ctrl restart; }

# 清理旧版 nginx 订阅配置（nginx 本体不再安装/卸载，避免误伤其他站点）
remove_legacy_nginx_conf() {
    local conf="/etc/nginx/conf.d/sing-box.conf"
    [ -f "$conf" ] || return 0
    rm -f "$conf"
    if command_exists nginx; then
        nginx -t > /dev/null 2>&1 && nginx -s reload > /dev/null 2>&1
    fi
    yellow "已移除旧版 nginx 订阅配置（nginx 软件本身不做卸载）"
}

# 订阅服务自检：本地请求一次订阅，HTTP 200 视为正常（无 curl 时返回 3）
sub_self_check() {
    local port="$1" path="$2" code
    command_exists curl || return 3
    [ -z "$port" ] && return 1
    code=$(curl -sm 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/${path}" 2>/dev/null)
    [ "$code" = "200" ]
}

# 配置并启动订阅服务（替代原 nginx 方案）
add_sub_conf() {
    ensure_sub_conf
    local port path ok=1
    port=$(get_sub_port)
    path=$(get_sub_path)
    [ -z "$port" ] && { red "订阅端口未生成，无法启动订阅服务"; return 1; }

    # 精简系统（如 Alpine 容器/云镜像）可能没有 python，先按现有环境启动
    write_sub_server_py
    write_sub_server_sh

    install_sub_service > /dev/null
    sleep 1
    sub_self_check "$port" "$path" && ok=0

    # 无 python 时用的是 busybox httpd，个别精简镜像可能缺少该 applet 或启动失败，
    # 此时自动安装 python3 作为后备运行环境后重试一次
    if [ $ok -ne 0 ] && command_exists curl && ! command_exists python3 && ! command_exists python2; then
        yellow "内置订阅服务自检未通过，正在安装 python3 作为后备运行环境..."
        command_exists apk && apk update > /dev/null 2>&1
        manage_packages install python3
        install_sub_service > /dev/null
        sleep 1
        sub_self_check "$port" "$path" && ok=0
    fi

    if [ $ok -eq 0 ]; then
        green "订阅服务已启动：端口 ${port}（内置 HTTP，无需 nginx）"
    elif ! command_exists curl; then
        yellow "未安装 curl，跳过订阅自检；订阅服务端口 ${port}"
    else
        yellow "订阅服务未通过自检，请查看 ${work_dir}/subd.log（旧版 nginx 订阅配置已保留）"
        return 1
    fi

    remove_legacy_nginx_conf
}

# 从已安装配置中获取UUID
get_current_uuid() {
    local inbounds_file="${conf_dir}/inbounds.json"
    if [ -f "$inbounds_file" ]; then
        local uuid
        uuid=$(jq -r '.inbounds[] | select(.type == "vless") | .users[0].uuid // empty' "$inbounds_file" 2>/dev/null | head -1)
        [ -z "$uuid" ] && uuid=$(jq -r '.inbounds[] | select(.type == "vmess") | .users[0].uuid // empty' "$inbounds_file" 2>/dev/null | head -1)
        [ -z "$uuid" ] && uuid=$(jq -r '.inbounds[] | select(.type == "hysteria2") | .users[0].password // empty' "$inbounds_file" 2>/dev/null | head -1)
        echo "$uuid"
    fi
}

# 通用服务管理函数
manage_service() {
    local service_name="$1"
    local action="$2"

    if [ -z "$service_name" ] || [ -z "$action" ]; then
        red "缺少服务名或操作参数\n"; return 1
    fi

    local status
    status=$(check_service "$service_name" "$(service_file_for "$service_name")" 2>/dev/null)

    case "$action" in
        "start")
            [ "$status" == "running" ] && { yellow "${service_name} 正在运行\n"; return 0; }
            [ "$status" == "not installed" ] && { yellow "${service_name} 尚未安装!\n"; return 1; }
            yellow "正在启动 ${service_name} 服务\n"
            if command_exists rc-service; then rc-service "$service_name" start
            elif command_exists systemctl; then systemctl daemon-reload && systemctl start "$service_name"; fi
            [ $? -eq 0 ] && green "${service_name} 服务已成功启动\n" || red "${service_name} 服务启动失败\n"
            ;;
        "stop")
            [ "$status" == "not installed" ] && { yellow "${service_name} 尚未安装！\n"; return 2; }
            [ "$status" == "not running" ]   && { yellow "${service_name} 未运行\n"; return 1; }
            yellow "正在停止 ${service_name} 服务\n"
            if command_exists rc-service; then rc-service "$service_name" stop
            elif command_exists systemctl; then systemctl stop "$service_name"; fi
            [ $? -eq 0 ] && green "${service_name} 服务已成功停止\n" || red "${service_name} 服务停止失败\n"
            ;;
        "restart")
            [ "$status" == "not installed" ] && { yellow "${service_name} 尚未安装！\n"; return 1; }
            yellow "正在重启 ${service_name} 服务\n"
            if command_exists rc-service; then rc-service "$service_name" restart
            elif command_exists systemctl; then systemctl daemon-reload && systemctl restart "$service_name"; fi
            [ $? -eq 0 ] && green "${service_name} 服务已成功重启\n" || red "${service_name} 服务重启失败\n"
            ;;
        *)
            red "无效的操作: $action\n"; return 1 ;;
    esac
}

start_singbox()  { manage_service "sing-box" "start"; }
stop_singbox()   { manage_service "sing-box" "stop"; }
restart_singbox(){ manage_service "sing-box" "restart"; }
start_argo()     { manage_service "argo" "start"; }
stop_argo()      { manage_service "argo" "stop"; }
restart_argo()   { manage_service "argo" "restart"; }

# 卸载 sing-box（交互式）
uninstall_singbox() {
    reading "确定要卸载 sing-box 吗? (y/n): " choice
    case "${choice}" in
        y|Y)
            yellow "正在卸载 sing-box"
            if command_exists rc-service; then
                rc-service sing-box stop
                rc-service argo stop
                rc-service "${sub_svc}" stop > /dev/null 2>&1
                rm -f /etc/init.d/sing-box /etc/init.d/argo "/etc/init.d/${sub_svc}"
                rc-update del sing-box default
                rc-update del argo default
                rc-update del "${sub_svc}" default > /dev/null 2>&1
            else
                systemctl stop "${server_name}"
                systemctl stop argo
                systemctl stop "${sub_svc}" > /dev/null 2>&1
                systemctl disable "${server_name}"
                systemctl disable argo
                systemctl disable "${sub_svc}" > /dev/null 2>&1
                systemctl daemon-reload || true
            fi
            rm -rf "${work_dir}" || true
            rm -f /usr/bin/sb
            rm -f /etc/systemd/system/sing-box.service
            rm -f /etc/systemd/system/argo.service
            rm -f "/etc/systemd/system/${sub_svc}.service"
            # 旧版升级用户：清理残留的 nginx 订阅配置（nginx 本体不卸载）
            remove_legacy_nginx_conf
            green "\nsing-box 及订阅服务卸载成功\n\n" && exit 0
            ;;
        *) purple "已取消卸载操作\n\n" ;;
    esac
}

# 创建快捷指令
create_shortcut() {
    cat > "$work_dir/sb.sh" << 'EOF'
#!/usr/bin/env bash
bash <(curl -Ls https://raw.githubusercontent.com/eooce/sing-box/main/sing-box.sh) $1
EOF
    chmod +x "$work_dir/sb.sh"
    ln -sf "$work_dir/sb.sh" /usr/bin/sb
    [ -s /usr/bin/sb ] && green "\n快捷指令 sb 创建成功\n" || red "\n快捷指令创建失败\n"
}

# 适配alpine
change_hosts() {
    sh -c 'echo "0 0" > /proc/sys/net/ipv4/ping_group_range' 2>/dev/null
    # 仅当第 1/2 行确实是 localhost 映射时才修正，避免破坏容器里已有的 /etc/hosts
    local l1 l2
    l1=$(sed -n '1p' /etc/hosts 2>/dev/null)
    l2=$(sed -n '2p' /etc/hosts 2>/dev/null)
    case "$l1" in
        *localhost*) sed -i '1s/.*/127.0.0.1   localhost/' /etc/hosts ;;
    esac
    case "$l2" in
        *localhost*) sed -i '2s/.*/::1         localhost/' /etc/hosts ;;
    esac
    # 缺少 localhost 解析时补一条（追加，不覆盖已有内容）
    grep -qE '^127\.0\.0\.1[[:space:]]+localhost' /etc/hosts 2>/dev/null || echo '127.0.0.1   localhost' >> /etc/hosts
    grep -qE '^::1[[:space:]]+localhost' /etc/hosts 2>/dev/null || echo '::1         localhost' >> /etc/hosts
}

# 非交互静默安装（-i 参数）
auto_install() {
    check_singbox &>/dev/null
    if [ $? -eq 0 ]; then
        yellow "sing-box 已经安装，跳过安装流程。"
        # 兼容旧版本升级：补齐内置订阅服务，并清理旧版 nginx 订阅配置
        [ -f "${work_dir}/sub-server" ] || add_sub_conf
        exit 0
    fi

    green "开始无交互式安装 sing-box..."
    manage_packages install curl jq tar openssl lsof coreutils
    install_singbox

    if command_exists systemctl; then
        main_systemd_services
    elif command_exists rc-update; then
        alpine_openrc_services
        change_hosts
        rc-service sing-box restart
        rc-service argo restart
    else
        red "不支持的 init 系统，安装中止。"
        exit 1
    fi

    sleep 5
    get_info
    add_sub_conf
    create_shortcut
    green "\nsing-box 安装完成\n"
}

# 无交互静默卸载（-u 参数），含订阅服务
auto_uninstall() {
    green "开始无交互式卸载sing-box..."

    if command_exists rc-service; then
        rc-service sing-box stop  > /dev/null 2>&1
        rc-service argo stop      > /dev/null 2>&1
        rc-update del sing-box default > /dev/null 2>&1
        rc-update del argo default     > /dev/null 2>&1
        rm -f /etc/init.d/sing-box /etc/init.d/argo
    elif command_exists systemctl; then
        systemctl stop    sing-box > /dev/null 2>&1
        systemctl stop    argo     > /dev/null 2>&1
        systemctl disable sing-box > /dev/null 2>&1
        systemctl disable argo     > /dev/null 2>&1
        systemctl daemon-reload    > /dev/null 2>&1
        rm -f /etc/systemd/system/sing-box.service \
              /etc/systemd/system/argo.service
    fi

    rm -rf "${work_dir}"
    rm -f /usr/bin/sb

    if command_exists rc-service; then
        rc-service "${sub_svc}" stop > /dev/null 2>&1
        rc-update del "${sub_svc}" default > /dev/null 2>&1
        rm -f "/etc/init.d/${sub_svc}"
    elif command_exists systemctl; then
        systemctl stop "${sub_svc}" > /dev/null 2>&1
        systemctl disable "${sub_svc}" > /dev/null 2>&1
        rm -f "/etc/systemd/system/${sub_svc}.service"
        systemctl daemon-reload > /dev/null 2>&1
    fi
    remove_legacy_nginx_conf

    green "\nsing-box 及订阅服务已完全卸载!\n"
}

# 变更配置
change_config() {
    local singbox_status singbox_installed
    singbox_status=$(check_singbox 2>/dev/null)
    singbox_installed=$?

    if [ $singbox_installed -eq 2 ]; then
        yellow "sing-box 尚未安装！"; sleep 1; menu; return
    fi

    clear; echo ""
    green "=== 修改节点配置 ===\n"
    green "sing-box当前状态: $singbox_status\n"
    green "1. 修改端口"
    skyblue "------------"
    green "2. 修改UUID"
    skyblue "------------"
    green "3. 修改Reality伪装域名"
    skyblue "------------"
    green "4. 添加hysteria2端口跳跃"
    skyblue "------------"
    green "5. 删除hysteria2端口跳跃"
    skyblue "------------"
    green "6. 修改vmess-argo优选域名"
    skyblue "------------"
    green "7. 修改节点ip为ipv4"
    skyblue "------------"
    green "8. 修改节点ip为ipv6"
    skyblue "------------"
    green "9. 一键设置节点为Jetpac-Esim免流节点"
    skyblue "------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    reading "请输入选择: " choice
    case "${choice}" in
        1)
            echo ""
            green "1. 修改vless-reality端口"
            skyblue "------------"
            green "2. 修改hysteria2端口"
            skyblue "------------"
            green "3. 修改tuic端口"
            skyblue "------------"
            green "4. 修改vmess-argo端口"
            skyblue "------------"
            purple "0. 返回上一级菜单"
            skyblue "------------"
            reading "请输入选择: " choice
            local inbounds_file="${conf_dir}/inbounds.json"
            case "${choice}" in
                1)
                    reading "\n请输入vless-reality端口 (回车跳过将使用随机端口): " new_port
                    [ -z "$new_port" ] && new_port=$(shuf -i 2000-65000 -n 1)
                    jq --arg port "$new_port" \
                       '(.inbounds[] | select(.type == "vless").listen_port) = ($port | tonumber)' \
                       "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
                    restart_singbox
                    allow_port $new_port/tcp > /dev/null 2>&1
                    set_url_port vless "$new_port"
                    b64_file /etc/sing-box/url.txt > /etc/sing-box/sub.txt
                    while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
                    green "\nvless-reality端口已修改成：${purple}$new_port${re}\n"
                    ;;
                2)
                    reading "\n请输入hysteria2端口 (回车跳过将使用随机端口): " new_port
                    [ -z "$new_port" ] && new_port=$(shuf -i 2000-65000 -n 1)
                    jq --arg port "$new_port" \
                       '(.inbounds[] | select(.type == "hysteria2").listen_port) = ($port | tonumber)' \
                       "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
                    restart_singbox
                    allow_port $new_port/udp > /dev/null 2>&1
                    set_url_port hysteria2 "$new_port"
                    b64_file $client_dir > /etc/sing-box/sub.txt
                    while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
                    green "\nhysteria2端口已修改为：${purple}${new_port}${re}\n"
                    ;;
                3)
                    reading "\n请输入tuic端口 (回车跳过将使用随机端口): " new_port
                    [ -z "$new_port" ] && new_port=$(shuf -i 2000-65000 -n 1)
                    jq --arg port "$new_port" \
                       '(.inbounds[] | select(.type == "tuic").listen_port) = ($port | tonumber)' \
                       "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
                    restart_singbox
                    allow_port $new_port/udp > /dev/null 2>&1
                    set_url_port tuic "$new_port"
                    b64_file $client_dir > /etc/sing-box/sub.txt
                    while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
                    green "\ntuic端口已修改为：${purple}${new_port}${re}\n"
                    ;;
                4)
                    reading "\n请输入vmess-argo端口 (回车跳过将使用随机端口): " new_port
                    [ -z "$new_port" ] && new_port=$(shuf -i 2000-65000 -n 1)
                    jq --arg port "$new_port" \
                       '(.inbounds[] | select(.type == "vmess").listen_port) = ($port | tonumber)' \
                       "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
                    allow_port $new_port/tcp > /dev/null 2>&1
                    if command_exists rc-service; then
                        grep -q "localhost:" /etc/init.d/argo && \
                            sed -i 's/localhost:[0-9]\{1,\}/localhost:'"$new_port"'/' /etc/init.d/argo && \
                            get_quick_tunnel && change_argo_domain
                    else
                        grep -q "localhost:" /etc/systemd/system/argo.service && \
                            sed -i 's/localhost:[0-9]\{1,\}/localhost:'"$new_port"'/' /etc/systemd/system/argo.service && \
                            get_quick_tunnel && change_argo_domain
                    fi
                    restart_singbox
                    green "\nvmess-argo端口已修改为：${purple}${new_port}${re}\n"
                    ;;
                0) change_config ;;
                *) red "无效的选项，请输入 1 到 4" ;;
            esac
            ;;
        2)
            reading "\n请输入新的UUID(直接回车随机生成UUID): " new_uuid
            [ -z "$new_uuid" ] && new_uuid=$(cat /proc/sys/kernel/random/uuid)
            jq --arg uuid "$new_uuid" \
               '(.inbounds[] | select(.users != null) | .users[] | select(.uuid != null).uuid) = $uuid |
                (.inbounds[] | select(.users != null) | .users[] | select(.password != null).password) = $uuid' \
               "${conf_dir}/inbounds.json" > "${conf_dir}/inbounds.json.tmp" && mv "${conf_dir}/inbounds.json.tmp" "${conf_dir}/inbounds.json"
            restart_singbox
            sed -i -E 's/(vless:\/\/|hysteria2:\/\/|anytls:\/\/)[^@]*(@.*)/\1'"$new_uuid"'\2/' $client_dir
            sed -i -E "s#tuic://[0-9a-f-]{36}:[0-9a-f-]{36}@#tuic://$new_uuid:$new_uuid@#g" $client_dir
            isp=$(get_isp)
            argodomain=$(grep -oE 'https://[[:alnum:]+\.-]+\.trycloudflare\.com' "${work_dir}/argo.log" | sed 's@https://@@')
            VMESS="{ \"v\": \"2\", \"ps\": \"${isp}\", \"add\": \"${CFIP}\", \"port\": \"${CFPORT:-443}\", \"id\": \"${new_uuid}\", \"aid\": \"0\", \"scy\": \"auto\", \"net\": \"ws\", \"type\": \"none\", \"host\": \"${argodomain}\", \"path\": \"/vmess-argo?ed=2560\", \"tls\": \"tls\", \"sni\": \"${argodomain}\", \"alpn\": \"\", \"fp\": \"\", \"allowInsecure\": \"false\"}"
            encoded_vmess=$(echo "$VMESS" | b64_stdin)
            sed -i -E '/vmess:\/\//{s@vmess://.*@vmess://'"$encoded_vmess"'@}' $client_dir
            b64_file $client_dir > /etc/sing-box/sub.txt
            while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
            green "\nUUID已修改为：${purple}${new_uuid}${re}\n"
            ;;
        3)
            clear
            green "\n1. www.joom.com\n\n2. www.stengg.com\n\n3. www.wedgehr.com\n\n4. www.cerebrium.ai\n\n5. www.nazhumi.com\n"
            reading "\n请输入新的Reality伪装域名(可自定义输入,回车留空将使用默认1): " new_sni
            case "$new_sni" in
                ""|"1") new_sni="www.joom.com" ;;
                "2") new_sni="www.stengg.com" ;;
                "3") new_sni="www.wedgehr.com" ;;
                "4") new_sni="www.cerebrium.ai" ;;
                "5") new_sni="www.nazhumi.com" ;;
            esac
            # 域名白名单校验：避免 & / 等特殊字符注入后续 sed 表达式
            if ! printf '%s' "$new_sni" | grep -qE '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'; then
                red "域名格式不合法: ${new_sni}"
                sleep 2
                return
            fi
            jq --arg sni "$new_sni" \
               '(.inbounds[] | select(.type == "vless") | .tls.server_name) = $sni |
                (.inbounds[] | select(.type == "vless") | .tls.reality.handshake.server) = $sni' \
               "${conf_dir}/inbounds.json" > "${conf_dir}/inbounds.json.tmp" && mv "${conf_dir}/inbounds.json.tmp" "${conf_dir}/inbounds.json"
            restart_singbox
            sed -i "s/\(vless:\/\/[^\?]*\?\([^\&]*\&\)*sni=\)[^&]*/\1$new_sni/" $client_dir
            b64_file $client_dir > /etc/sing-box/sub.txt
            while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
            green "\nReality sni已修改为：${purple}${new_sni}${re}\n"
            ;;
        4)
            purple "端口跳跃需确保跳跃区间的端口没有被占用\n"
            reading "请输入跳跃起始端口 (回车跳过将使用随机端口): " min_port
            [ -z "$min_port" ] && min_port=$(shuf -i 50000-65000 -n 1)
            yellow "你的起始端口为：$min_port"
            reading "\n请输入跳跃结束端口 (需大于起始端口): " max_port
            [ -z "$max_port" ] && max_port=$(($min_port + 100))
            yellow "你的结束端口为：$max_port\n"
            listen_port=$(jq -r '.inbounds[] | select(.type == "hysteria2").listen_port' "${conf_dir}/inbounds.json")
            iptables -t nat -A PREROUTING -p udp --dport $min_port:$max_port -j DNAT --to-destination :$listen_port > /dev/null
            command -v ip6tables &> /dev/null && ip6tables -t nat -A PREROUTING -p udp --dport $min_port:$max_port -j DNAT --to-destination :$listen_port > /dev/null
            if command_exists rc-service 2>/dev/null; then
                iptables-save > /etc/iptables/rules.v4
                command -v ip6tables &> /dev/null && ip6tables-save > /etc/iptables/rules.v6
                cat << 'IEOF' > /etc/init.d/iptables
#!/sbin/openrc-run
depend() { need net; }
start() {
    [ -f /etc/iptables/rules.v4 ] && iptables-restore < /etc/iptables/rules.v4
    command -v ip6tables &> /dev/null && [ -f /etc/iptables/rules.v6 ] && ip6tables-restore < /etc/iptables/rules.v6
}
IEOF
                chmod +x /etc/init.d/iptables && rc-update add iptables default && /etc/init.d/iptables start
            elif [ -f /etc/debian_version ]; then
                DEBIAN_FRONTEND=noninteractive apt install -y iptables-persistent > /dev/null 2>&1 && netfilter-persistent save > /dev/null 2>&1
                systemctl enable netfilter-persistent > /dev/null 2>&1 && systemctl start netfilter-persistent > /dev/null 2>&1
            elif [ -f /etc/redhat-release ]; then
                manage_packages install iptables-services > /dev/null 2>&1 && service iptables save > /dev/null 2>&1
                systemctl enable iptables > /dev/null 2>&1 && systemctl start iptables > /dev/null 2>&1
                command -v ip6tables &> /dev/null && service ip6tables save > /dev/null 2>&1
                systemctl enable ip6tables > /dev/null 2>&1 && systemctl start ip6tables > /dev/null 2>&1
            fi
            restart_singbox
            ip=$(get_realip)
            fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" | cut -d'=' -f2 | sed 's/:/%3A/g')
            uuid=$(sed -n 's/.*hysteria2:\/\/\([^@]*\)@.*/\1/p' $client_dir)
            line_number=$(grep -n 'hysteria2://' $client_dir | cut -d':' -f1)
            isp=$(get_isp)
            sed -i.bak "/hysteria2:/d" $client_dir
            sed -i "${line_number}i hysteria2://$uuid@$ip:$listen_port?peer=www.bing.com&insecure=1&pinSHA256=${fingerprint}&alpn=h3&obfs=none&mport=$listen_port,$min_port-$max_port#$isp" $client_dir
            b64_file $client_dir > /etc/sing-box/sub.txt
            while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
            green "\nhysteria2端口跳跃已开启：${purple}$min_port-$max_port${re}\n"
            ;;
        5)
            iptables -t nat -F PREROUTING > /dev/null 2>&1
            command -v ip6tables &> /dev/null && ip6tables -t nat -F PREROUTING > /dev/null 2>&1
            if command_exists rc-service 2>/dev/null; then
                rc-update del iptables default && rm -rf /etc/init.d/iptables
            elif [ -f /etc/debian_version ]; then
                netfilter-persistent save > /dev/null 2>&1
            elif [ -f /etc/redhat-release ]; then
                service iptables save > /dev/null 2>&1
                command -v ip6tables &> /dev/null && service ip6tables save > /dev/null 2>&1
            fi
            sed -i '/hysteria2/s/&mport=[^#&]*//g' /etc/sing-box/url.txt
            b64_file $client_dir > /etc/sing-box/sub.txt
            green "\n端口跳跃已删除\n"
            ;;
        6) change_cfip ;;
        7)  
            local new_ipv4
            [ -f "$client_dir" ] || {
                red "\n错误: $client_dir 不存在\n"
                return 1
            }
            new_ipv4=$(curl -4 -sm 2 ip.sb)
            if ! printf '%s' "$new_ipv4" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
                red "\n错误: 获取 IPv4 失败: $new_ipv4\n"
                return 1
            fi
            if curl -4 -sm 2 http://ipinfo.io/org | grep -qE 'Cloudflare|UnReal|AEZA|Andrei'; then
                red "\n当前服务器的ipv4: $new_ipv4 为warp ip,无法作为直连节点使用\n"
                return 1
            fi
            if grep -Eq '^(vless|hysteria2|tuic|anytls|socks|ss)://[^@]+@\[[0-9a-fA-F:]+\]' "$client_dir"; then
                sed -i -E "/^(vless|hysteria2|tuic|anytls|socks|ss):\/\// s#@\[[0-9a-fA-F:]+\]#@${new_ipv4}#g" "$client_dir"
                green "\n已将 IPv6 修改为 IPv4: $new_ipv4 可复制以下节点或更新订阅\n"
                check_nodes
            else
                yellow "\n当前已是ipv4, 无需切换\n" && return 0
            fi
            b64_file "$client_dir" > "${work_dir}/sub.txt"
           ;;
        8) 
            local new_ipv6
            [ -f "$client_dir" ] || {
                red "\n错误: $client_dir 不存在\n"
                return 1
            }
            new_ipv6=$(curl -6 -sm 3 ip.sb)
            if ! printf '%s' "$new_ipv6" | grep -Eq '^[0-9a-fA-F:]+$'; then
                red "\n当前服务器没有可用的ipv6\n"
                return 1
            fi
            if curl -6 -sm 2 http://ipinfo.io/org | grep -qE 'Cloudflare|UnReal|AEZA|Andrei'; then
                red "\n当前服务器的ipv6 $new_ipv6 为warp ip,无法作为直连节点使用\n"
                return 1
            fi
            if grep -Eq '^(vless|hysteria2|tuic|anytls|socks|ss)://[^@]+@([0-9]{1,3}\.){3}[0-9]{1,3}' "$client_dir"; then
                sed -i -E "/^(vless|hysteria2|tuic|anytls|socks|ss):\/\// s#@(([0-9]{1,3}\.){3}[0-9]{1,3})#@[${new_ipv6}]#g" "$client_dir"
                green "\n已将 IPv4 修改为 IPv6: [${new_ipv6}] 可复制以下节点或更新订阅\n"
                check_nodes
            else
                yellow "\n当前已是ipv6, 无需切换\n" && return 0
            fi
            b64_file "$client_dir" > "${work_dir}/sub.txt"
           ;;
        9) set_jetpac_esim ;;
        0) menu ;;
        *) red "无效的选项！\n" ;;
    esac
}

set_jetpac_esim() {
    clear
    echo ""
    green "=== 一键设置 Jetpac eSIM 免流节点 ===\n"
    green "请选择免流域名:"
    echo "  1. maps.google.com"
    echo "  2. api.whatsapp.com"
    echo "  3. grab.com"
    echo "  4. wa.me"
    green "  或直接输入自定义域名 (如: custom.domain.com)"
    skyblue "--------------------------------"

    local domain=""
    while true; do
        reading "请输入选择或自定义域名(直接回车默认使用 1): " esim_choice

        # 去除首尾空格
        esim_choice=$(printf '%s' "$esim_choice" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')

        # 空输入默认选项 1
        if [ -z "$esim_choice" ]; then
            domain="maps.google.com"
            break
        fi

        # 选项匹配
        case "$esim_choice" in
            1) domain="maps.google.com"; break ;;
            2) domain="api.whatsapp.com"; break ;;
            3) domain="grab.com"; break ;;
            4) domain="wa.me"; break ;;
            *)
                # 自定义域名格式校验 (标准的域名正则表达式，不含协议头，至少包含一个点)
                if printf '%s' "$esim_choice" | grep -Eq '^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'; then
                    domain="$esim_choice"
                    break
                else
                    red "错误：域名格式不合法！请不要包含 http/https 或特殊字符。"
                    echo ""
                fi
                ;;
        esac
    done

    green "\n已选择免流域名：${purple}${domain}${re}\n"

    # 1. 修改 inbounds.json
    local inbounds_file="${conf_dir}/inbounds.json"
    if [ ! -f "$inbounds_file" ]; then
        red "错误：未找到 ${inbounds_file}"
        return 1
    fi

    yellow "正在修改配置文件 ..."
    jq --arg domain "$domain" '
        (.inbounds[] | select(.tag == "vless-reality") | .tls.server_name) = $domain |
        (.inbounds[] | select(.tag == "vless-reality") | .tls.reality.handshake.server) = $domain |
        (.inbounds[] | select(.tag == "hysteria2") | .masquerade) = ("https://" + $domain)
    ' "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    # 2. 重新生成证书和指纹
    yellow "正在重新生成证书和指纹 ..."
    openssl ecparam -genkey -name prime256v1 -out "${work_dir}/private.key" 2>/dev/null
    openssl req -new -x509 -days 3650 -key "${work_dir}/private.key" \
        -out "${work_dir}/cert.pem" -subj "/CN=${domain}" 2>/dev/null
    fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" \
        | cut -d'=' -f2 | sed 's/:/%3A/g')
    # green "新证书指纹：${purple}${fingerprint}${re}"

    # 3. 重启 sing-box
    restart_singbox
    sleep 2

    # 4. 修改 url.txt 中的节点链接
    local client_file="${client_dir}"
    if [ ! -f "$client_file" ]; then
        red "错误：未找到 ${client_file}"
        return 1
    fi

    yellow "正在更新节点链接中的域名与指纹 ..."
    local tmp_url="${client_file}.tmp"
    > "$tmp_url"

    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            vless://*)
                line=$(echo "$line" | sed -E 's|([?&]sni=)[^&#]*|\1'"$domain"'|')
                ;;
            hysteria2://*)
                line=$(echo "$line" | sed -E \
                    -e 's|([?&]sni=)[^&#]*|\1'"$domain"'|' \
                    -e 's|([?&]pinSHA256=)[^&#]*|\1'"$fingerprint"'|')
                ;;
            tuic://*)
                line=$(echo "$line" | sed -E 's|([?&]sni=)[^&#]*|\1'"$domain"'|')
                ;;
            anytls://*)
                line=$(echo "$line" | sed -E 's|([?&]sni=)[^&#]*|\1'"$domain"'|')
                ;;
        esac
        echo "$line" >> "$tmp_url"
    done < "$client_file"

    mv "$tmp_url" "$client_file"

    # 5. 重新生成 sub.txt
    b64_file "$client_file" > "${work_dir}/sub.txt"
    chmod 600 "${work_dir}/sub.txt"

    # 6. 打印更新后的节点信息
    echo ""
    green "=== 更新后的节点信息 ===\n"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        echo -e "${purple}${line}${re}\n"
    done < "$client_file"

    green "\nJetpac eSIM 免流节点设置完成！"
    green "免流域名：${purple}${domain}${re}"
    green "订阅已更新，请在客户端更新订阅。\n"
}

disable_open_sub() {
    local singbox_installed
    check_singbox &>/dev/null; singbox_installed=$?
    if [ $singbox_installed -eq 2 ]; then
        yellow "sing-box 尚未安装！"; sleep 1; menu; return
    fi

    clear; echo ""
    green "=== 管理节点订阅 ===\n"
    skyblue "------------"
    green "1. 关闭节点订阅"
    skyblue "------------"
    green "2. 开启节点订阅"
    skyblue "------------"
    green "3. 更换订阅端口"
    skyblue "------------"
    green "4. 重启订阅服务"
    skyblue "------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    reading "请输入选择: " choice
    case "${choice}" in
        1)
            stop_subsvc > /dev/null 2>&1
            remove_legacy_nginx_conf > /dev/null 2>&1
            green "\n已关闭节点订阅\n"
            ;;
        2)
            server_ip=$(get_realip)
            password=$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 32)
            local sp link
            ensure_sub_conf
            sp=$(get_sub_port)
            write_sub_conf "$sp" "$password"
            start_subsvc > /dev/null 2>&1
            [ "$sp" -eq 80 ] 2>/dev/null && link="http://$server_ip/$password" || link="http://$server_ip:$sp/$password"
            green "\n已开启节点订阅\n新的节点订阅链接：$link\n"
            ;;
        3)
            reading "请输入新的订阅端口(1-65535,直接回车随机生成):" sub_port
            [ -z "$sub_port" ] && sub_port=$(shuf -i 2000-65000 -n 1)
            until [[ -z $(lsof -iTCP:"$sub_port" -sTCP:LISTEN -t) ]]; do
                echo -e "${red}端口 $sub_port 已被占用${re}"
                reading "请输入新的订阅端口(1-65535):" sub_port
                [[ -z $sub_port ]] && sub_port=$(shuf -i 2000-65000 -n 1)
            done
            green "新的订阅端口为：${purple}${sub_port}${re}"
            new_path=$(get_sub_path)
            write_sub_conf "$sub_port" "$new_path"
            server_ip=$(get_realip)
            allow_port $sub_port/tcp > /dev/null 2>&1
            restart_subsvc > /dev/null 2>&1
            green "\n订阅端口更换成功\n新的订阅链接为：${purple}http://${server_ip}:${sub_port}/${new_path}${re}\n"
            ;;
        4) restart_subsvc ;;
        0) menu ;;
        *) red "无效的选项！" ;;
    esac
    read -n 1 -s -r -p $'\n\033[1;91m按任意键返回...\033[0m\n'
}

# singbox 管理
manage_singbox() {
    local singbox_status=$(check_singbox 2>/dev/null)
    clear; echo ""
    green "=== sing-box 管理 ===\n"
    green "sing-box当前状态: $singbox_status\n"
    green "1. 启动sing-box服务"
    skyblue "-------------------"
    green "2. 停止sing-box服务"
    skyblue "-------------------"
    green "3. 重启sing-box服务"
    skyblue "-------------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    reading "\n请输入选择: " choice
    case "${choice}" in
        1) start_singbox ;;
        2) stop_singbox ;;
        3) restart_singbox ;;
        0) menu ;;
        *) red "无效的选项！" && sleep 1 && manage_singbox ;;
    esac
    read -n 1 -s -r -p $'\n\033[1;91m按任意键返回...\033[0m\n'
}

# Argo 管理
manage_argo() {
    local argo_status=$(check_argo 2>/dev/null)
    clear; echo ""
    green "=== Argo 隧道管理 ===\n"
    green "Argo当前状态: $argo_status\n"
    green "1. 启动Argo服务"
    skyblue "------------"
    green "2. 停止Argo服务"
    skyblue "------------"
    green "3. 重启Argo服务"
    skyblue "------------"
    green "4. 添加Argo固定隧道"
    skyblue "----------------"
    green "5. 切换回Argo临时隧道"
    skyblue "------------------"
    green "6. 重新获取Argo临时域名"
    skyblue "-------------------"
    purple "0. 返回主菜单"
    skyblue "-----------"
    reading "\n请输入选择: " choice
    case "${choice}" in
        1) start_argo ;;
        2) stop_argo ;;
        3)
            clear
            if command_exists rc-service 2>/dev/null; then
                grep -Fq -- '--url http://localhost' /etc/init.d/argo && get_quick_tunnel && change_argo_domain || \
                    { green "\n当前使用固定隧道,无需获取临时域名"; sleep 2; menu; }
            else
                grep -q 'ExecStart=.*--url http://localhost' /etc/systemd/system/argo.service && get_quick_tunnel && change_argo_domain || \
                    { green "\n当前使用固定隧道,无需获取临时域名"; sleep 2; menu; }
            fi
            ;;
        4)
            clear
            yellow "\n固定隧道可为json或token，固定隧道端口为8001, 使用token请在cloudflare里设置一致\njson获取地址：${purple}https://fscarmen.cloudflare.now.cc${re}\n"
            reading "\n请输入你的argo域名: " argo_domain
            ArgoDomain=$argo_domain
            reading "\n请输入你的argo密钥(token或json): " argo_auth
            if [[ $argo_auth =~ TunnelSecret ]]; then
                echo $argo_auth > ${work_dir}/tunnel.json
                cat > ${work_dir}/tunnel.yml << EOF
tunnel: $(cut -d\" -f12 <<< "$argo_auth")
credentials-file: ${work_dir}/tunnel.json
protocol: http2

ingress:
  - hostname: $ArgoDomain
    service: http://localhost:8001
    originRequest:
      noTLSVerify: true
  - service: http_status:404
EOF
                if command_exists rc-service 2>/dev/null; then
                    sed -i '/^command_args=/c\command_args="tunnel --edge-ip-version auto --config /etc/sing-box/tunnel.yml run"' /etc/init.d/argo
                else
                    sed -i '/^ExecStart=/c ExecStart=/bin/sh -c "/etc/sing-box/argo tunnel --edge-ip-version auto --config /etc/sing-box/tunnel.yml run 2>&1"' /etc/systemd/system/argo.service
                fi
                restart_argo; sleep 1; change_argo_domain
            elif [[ $argo_auth =~ ^[A-Z0-9a-z=]{120,250}$ ]]; then
                if command_exists rc-service 2>/dev/null; then
                    sed -i "/^command_args=/c\command_args=\"tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token $argo_auth\"" /etc/init.d/argo
                else
                    sed -i '/^ExecStart=/c ExecStart=/bin/sh -c "/etc/sing-box/argo tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token '$argo_auth' 2>&1"' /etc/systemd/system/argo.service
                fi
                restart_argo; sleep 1; change_argo_domain
            else
                yellow "输入不匹配，请重新输入"; manage_argo
            fi
            ;;
        5)
            clear
            if command_exists rc-service 2>/dev/null; then alpine_openrc_services
            else main_systemd_services; fi
            get_quick_tunnel; change_argo_domain
            ;;
        6)
            if command_exists rc-service 2>/dev/null; then
                grep -Fq -- '--url http://localhost' "/etc/init.d/argo" && get_quick_tunnel && change_argo_domain || \
                    { yellow "当前使用固定隧道，无法获取临时隧道"; sleep 2; menu; }
            else
                grep -q 'ExecStart=.*--url http://localhost' "/etc/systemd/system/argo.service" && get_quick_tunnel && change_argo_domain || \
                    { yellow "当前使用固定隧道，无法获取临时隧道"; sleep 2; menu; }
            fi
            ;;
        0) menu ;;
        *) red "无效的选项！" ;;
    esac
}

# 获取argo临时隧道
get_quick_tunnel() {
    restart_argo
    yellow "获取临时argo域名中，请稍等...\n"
    sleep 3
    if [ -f /etc/sing-box/argo.log ]; then
        for i in {1..5}; do
            purple "第 $i 次尝试获取ArgoDoamin中..."
            get_argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' "/etc/sing-box/argo.log")
            [ -n "$get_argodomain" ] && break
            sleep 2
        done
    else
        restart_argo; sleep 6
        get_argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' "/etc/sing-box/argo.log")
    fi
    green "ArgoDomain：${purple}$get_argodomain${re}\n"
    ArgoDomain=$get_argodomain
}

# 更新Argo域名到订阅
change_argo_domain() {
    local vmess_url vmess_prefix encoded_vmess decoded_vmess updated_vmess encoded_updated_vmess new_vmess_url
    vmess_url=$(grep -m1 -o 'vmess://[^[:space:]]*' "$client_dir")
    if [ -z "$vmess_url" ]; then
        red "未找到 vmess 节点，跳过 argo 域名更新"
        return 1
    fi
    vmess_prefix="vmess://"
    encoded_vmess="${vmess_url#"$vmess_prefix"}"
    decoded_vmess=$(printf '%s' "$encoded_vmess" | base64 -d 2>/dev/null)
    if [ -z "$decoded_vmess" ]; then
        red "vmess 节点解码失败"
        return 1
    fi
    updated_vmess=$(printf '%s' "$decoded_vmess" | jq --arg new_domain "$ArgoDomain" '.host = $new_domain | .sni = $new_domain' 2>/dev/null)
    if [ -z "$updated_vmess" ]; then
        red "vmess 节点更新失败"
        return 1
    fi
    encoded_updated_vmess=$(printf '%s' "$updated_vmess" | b64_stdin)
    new_vmess_url="${vmess_prefix}${encoded_updated_vmess}"
    # 用 awk 的 index/substr 做字面量替换：base64 里可能含 & / 等 sed 元字符
    awk -v old="$vmess_url" -v new="$new_vmess_url" '
        {
            while ((pos = index($0, old)) > 0) {
                $0 = substr($0, 1, pos - 1) new substr($0, pos + length(old))
            }
            print
        }
    ' "$client_dir" > "${client_dir}.tmp" && mv "${client_dir}.tmp" "$client_dir"
    chmod 600 "$client_dir" 2>/dev/null
    b64_file "${work_dir}/url.txt" > "${work_dir}/sub.txt"
    chmod 600 "${work_dir}/sub.txt" 2>/dev/null
    green "vmess节点已更新\n"
    purple "$new_vmess_url\n"
}

# 查看节点信息和订阅链接
check_nodes() {
    if [ ! -f "${work_dir}/url.txt" ]; then
        red "节点信息文件不存在，请先安装 sing-box"; return 1
    fi

    server_ip=$(get_realip)
    local lujing sub_port base64_url

    # 订阅端口与路径由内置订阅服务配置提供（旧版 nginx 配置会自动迁移）
    ensure_sub_conf
    lujing=$(get_sub_path)
    sub_port=$(get_sub_port)
    base64_url="http://${server_ip}:${sub_port}/${lujing}"

    clear; echo ""
    green "=== 当前节点信息 ===\n"

    while IFS= read -r line; do
        [ -z "$line" ] && continue
        echo -e "${purple}${line}${re}\n"
    done < "${work_dir}/url.txt"

    yellow "\n温馨提醒: 如果hysteria2或tuic不通，请尝试将节点里的 "跳过证书验证" 设置为 "true" 或切换内核\n"
    green "\n=== 订阅链接 ===\n"

    green "V2rayN/Shadowrocket/Nekobox/Karing 订阅链接:\n${purple}${base64_url}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "${base64_url}"
    yellow "\n=========================================================================================="

    green "\nClash/Mihomo 订阅链接:\n${purple}https://sublink.eooce.com/clash?config=${base64_url}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "https://sublink.eooce.com/clash?config=${base64_url}"
    yellow "\n=========================================================================================="

    green "\nSing-box 订阅链接:\n${purple}https://sublink.eooce.com/singbox?config=${base64_url}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "https://sublink.eooce.com/singbox?config=${base64_url}"
    yellow "\n=========================================================================================="

    green "\nSurge 订阅链接:\n${purple}https://sublink.eooce.com/surge?config=${base64_url}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "https://sublink.eooce.com/surge?config=${base64_url}"
    yellow "\n==========================================================================================\n"
}

change_cfip() {
    clear
    yellow "修改vmess-argo优选域名\n"
    green "1: saas.sin.fan  2: cf.877774.xyz  3: cf.877771.xyz  4: cdns.doon.eu.org  5: cdn.664667.xyz  6: time.is\n"

    local cfip=""
    local cfport="443"

    # 进入输入验证循环
    while true; do
        reading "请输入你的优选域名或优选IP\n(请输入1至6选项,可输入域名:端口 或 IP:端口,直接回车默认使用1): " cfip_input

        # 去除首尾空白（防止用户多打空格）
        cfip_input=$(printf '%s' "$cfip_input" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')

        # 如果按回车直接跳出循环，使用默认值
        if [ -z "$cfip_input" ]; then
            cfip="ccf.877774.xyz"
            cfport="443"
            break
        fi

        case "$cfip_input" in
            1) cfip="saas.sin.fan"; cfport="443"; break ;;
            2) cfip="cf.877774.xyz"; cfport="443"; break ;;
            3) cfip="cf.877771.xyz"; cfport="443"; break ;;
            4) cfip="cdns.doon.eu.org"; cfport="443"; break ;;
            5) cfip="cdn.664667.xyz"; cfport="443"; break ;;
            6) cfip="time.is"; cfport="443"; break ;;
            *)
                local input_host=""
                local input_port="443"
                local has_error=0

                # 依次识别: [IPv6]:port / [IPv6] / 裸 IPv6 / host:port / host
                if [[ "$cfip_input" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
                    input_host="${BASH_REMATCH[1]}"
                    input_port="${BASH_REMATCH[2]}"
                elif [[ "$cfip_input" =~ ^\[([^]]+)\]$ ]]; then
                    input_host="${BASH_REMATCH[1]}"
                elif [[ "$cfip_input" == *:*:* ]]; then
                    # 多个冒号 => 视为裸 IPv6（不带端口）
                    input_host="$cfip_input"
                elif [[ "$cfip_input" == *:* ]]; then
                    input_host="${cfip_input%:*}"
                    input_port="${cfip_input##*:}"
                else
                    input_host="$cfip_input"
                fi

                # 1. host 非空检查
                if [ -z "$input_host" ]; then
                    red "错误：域名/IP 不能为空！"
                    has_error=1
                fi

                # 2. host 格式校验：域名 / IPv4 / 必须带冒号的 IPv6
                if [ "$has_error" -eq 0 ] && ! printf '%s' "$input_host" | grep -Eq \
                    '^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$|^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9a-fA-F]*:[0-9a-fA-F:]*$'; then
                    red "错误：域名/IP 格式不合法：${input_host}"
                    has_error=1
                fi

                # 3. IPv4 每段 0-255 校验
                if [ "$has_error" -eq 0 ] && printf '%s' "$input_host" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
                    local octet
                    for octet in ${input_host//./ }; do
                        if [ "$octet" -lt 0 ] || [ "$octet" -gt 255 ]; then
                            red "错误：IPv4 地址不合法：${input_host}"
                            has_error=1
                            break
                        fi
                    done
                fi

                # 4. 端口校验：纯数字 + 1-65535 范围
                if [ "$has_error" -eq 0 ]; then
                    if ! printf '%s' "$input_port" | grep -Eq '^[0-9]+$'; then
                        red "错误：端口必须为数字：${input_port}"
                        has_error=1
                    elif [ "$input_port" -lt 1 ] || [ "$input_port" -gt 65535 ]; then
                        red "错误：端口范围必须为 1-65535：${input_port}"
                        has_error=1
                    fi
                fi

                # 如果发生错误，打印空行并 continue 重新循环；否则赋值并 break
                if [ "$has_error" -eq 1 ]; then
                    echo ""
                    continue
                else
                    cfip="$input_host"
                    cfport="$input_port"
                    break
                fi
                ;;
        esac
    done

    # 文件存在性检查
    if [ ! -f "${client_dir}" ]; then
        red "\n错误：未找到 ${client_dir}\n"
        return 1
    fi

    local vmess_url
    vmess_url=$(grep -m1 -o 'vmess://[^[:space:]]*' "$client_dir")
    if [ -z "$vmess_url" ]; then
        red "\n错误：未在 ${client_dir} 中找到 vmess 节点\n"
        return 1
    fi

    # 解码 / 校验 / 修改
    local encoded_part decoded_json updated_json new_encoded_part new_vmess_url
    encoded_part="${vmess_url#vmess://}"
    decoded_json=$(printf '%s' "$encoded_part" | base64 -d 2>/dev/null)
    if [ -z "$decoded_json" ]; then
        red "\n错误：vmess 节点解码失败\n"
        return 1
    fi
    if ! printf '%s' "$decoded_json" | jq -e . >/dev/null 2>&1; then
        red "\n错误：vmess 节点 JSON 解析失败\n"
        return 1
    fi

    updated_json=$(printf '%s' "$decoded_json" | jq \
        --arg add "$cfip" --argjson port "$cfport" \
        '.add = $add | .port = $port' 2>/dev/null)
    if [ -z "$updated_json" ]; then
        red "\n错误：JSON 更新失败\n"
        return 1
    fi

    new_encoded_part=$(printf '%s' "$updated_json" | b64_stdin)
    new_vmess_url="vmess://${new_encoded_part}"

    # 使用 awk 的 index/substr 做字面量替换，避免 sed 分隔符冲突与正则元字符问题
    awk -v old="$vmess_url" -v new="$new_vmess_url" '
        {
            while ((pos = index($0, old)) > 0) {
                $0 = substr($0, 1, pos - 1) new substr($0, pos + length(old))
            }
            print
        }
    ' "$client_dir" > "${client_dir}.tmp" && mv "${client_dir}.tmp" "$client_dir"
    chmod 600 "$client_dir" 2>/dev/null

    # 重新生成订阅
    b64_file "${work_dir}/url.txt" > "${work_dir}/sub.txt"
    chmod 600 "${work_dir}/sub.txt" 2>/dev/null

    green "\nvmess节点优选域名已更新为：${purple}${cfip}:${cfport}${re}\n"
    purple "${new_vmess_url}\n"
}

# WARP 分流管理
warp_manage() {
    check_singbox &>/dev/null
    if [ $? -eq 2 ]; then
        yellow "sing-box 尚未安装！"; sleep 1; menu; return
    fi

    clear
    route_file="${conf_dir}/route.json"
    outbound_file="${conf_dir}/outbounds.json"

    echo ""
    green "=== WARP 分流管理 ===\n"
    green "当前已启用的分流规则集:"
    jq -r '.route.rules[] | select(.rule_set != null) | .rule_set[]?' "$route_file" 2>/dev/null | sort -u | while read tag; do
        echo -e " - ${skyblue}$tag${re}"
    done || echo "  无"
    green "\n已添加的socks/http代理出站:"
    jq -r '.outbounds[] | select(.tag != "direct") | " - \(.tag) [\(.type)]"' "$outbound_file" 2>/dev/null || echo "  无"

    echo ""
    green "1. 设置分流服务 (未添加socks/http直接设置则使用WARP)"
    skyblue "----------------------"
    red "2. 删除分流服务"
    skyblue "--------------"
    green "3. 添加 Socks5/HTTP 出站"
    skyblue "----------------------"
    red "4. 删除 Socks5/HTTP 出站"
    skyblue "----------------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    purple "00. 退出脚本"
    skyblue "------------"
    reading "请输入选择: " choice
    case "${choice}" in
        1)  add_rule_menu ;;
        2)  delete_rule_menu ;;
        3)  add_socks5_proxy ;;
        4)  delete_socks5_proxy ;;
        0)  menu ;;
        00) exit 0 ;;
        *)  red "无效选项"; sleep 1; warp_manage ;;
    esac
}

add_rule_menu() {
    clear
    green "选择要分流的服务:\n"
    green "1.  OpenAI"
    green "2.  Claude"
    green "3.  Gemini"
    green "4.  Google"
    green "5.  Tiktok"
    green "6.  Twitter"
    green "7.  YouTube"
    green "8.  Netflix"
    green "9.  Telegram"
    skyblue "-----------------------------"
    green "10. 设置全局代理出站 (所有流量走指定代理)"
    green "11. 恢复服务器原IP出站 (所有流量走服务器ip)"
    skyblue "-----------------------------"
    purple "0.  返回上级菜单"
    skyblue "-----------------------------"
    reading "请输入选择: " add_choice
    case "$add_choice" in
        1)  rule_tag="openai"   ;;
        2)  rule_tag="claude"   ;;
        3)  rule_tag="gemini"   ;;
        4)  rule_tag="google"   ;;
        5)  rule_tag="tiktok"   ;;
        6)  rule_tag="twitter"  ;;
        7)  rule_tag="youtube"  ;;
        8)  rule_tag="netflix"  ;;
        9)  rule_tag="telegram" ;;
        10) set_global_outbound; return ;;
        11) restore_direct_outbound; return ;;
        0)  warp_manage; return ;;
        *)  red "无效选项"; sleep 1; add_rule_menu; return ;;
    esac

    if jq -e --arg tag "$rule_tag" \
        '.route.rules[] | select(.rule_set != null) | .rule_set[]? | select(. == $tag)' \
        "$route_file" > /dev/null 2>&1; then
        yellow "规则集 '${rule_tag}' 已启用。"; sleep 1; warp_manage; return
    fi

    jq 'if (.route.rules | length) == 1 and (.route.rules[0].rule_set | length) == 0
        then .route.rules = []
        else . end' \
        "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"

    local out_tags=($(jq -r '.outbounds[] | select(.tag != "direct") | .tag' "$outbound_file" 2>/dev/null))
    if [ ${#out_tags[@]} -eq 0 ]; then
        selected_out="wireguard-out"
        yellow "未找到其他出站，将自动使用 wireguard-out。"
    else
        echo ""
        green "请选择分流流量要走的出站:"
        for i in "${!out_tags[@]}"; do
            echo -e "  ${green}$((i+1)). ${skyblue}${out_tags[$i]}${re}"
        done
        reading "请输入编号: " out_choice
        if [[ ! "$out_choice" =~ ^[0-9]+$ ]] || \
           [ "$out_choice" -lt 1 ] || \
           [ "$out_choice" -gt "${#out_tags[@]}" ]; then
            red "无效选择"; sleep 1; warp_manage; return
        fi
        selected_out="${out_tags[$((out_choice-1))]}"
    fi

    jq --arg tag "$rule_tag" --arg out "$selected_out" '
        if (.route.rules | length) == 0 then
            .route.rules = [{"rule_set": [$tag], "outbound": $out}]
        else
            (first(.route.rules[] | select(.outbound == $out)) | .rule_set) as $existing
            | if $existing then
                .route.rules = [.route.rules[] | select(.outbound == $out).rule_set += [$tag]]
              else
                .route.rules += [{"rule_set": [$tag], "outbound": $out}]
              end
        end
    ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"

    restart_singbox
    green "'${rule_tag}' 已分流至出站 '${selected_out}'"
    sleep 1; warp_manage
}

# 设置全局代理出站
set_global_outbound() {
    # 检查是否存在 socks5/http 代理出站（排除 direct 和 wireguard-out）
    local proxy_tags
    proxy_tags=($(jq -r '.outbounds[] | select(.tag != "direct" and .tag != "wireguard-out") | .tag' \
        "$outbound_file" 2>/dev/null))

    if [ ${#proxy_tags[@]} -eq 0 ]; then
        yellow "\n当前没有可用的 socks5/http 代理出站。"
        yellow "请先返回 → 设置分流服务 → 添加 Socks5/HTTP 出站，再设置全局代理。\n"
        sleep 3; add_rule_menu; return
    fi

    echo ""
    green "请选择全局代理出站:"
    for i in "${!proxy_tags[@]}"; do
        echo -e "  ${green}$((i+1)). ${skyblue}${proxy_tags[$i]}${re}"
    done
    echo ""
    reading "请输入编号: " out_choice
    if [[ ! "$out_choice" =~ ^[0-9]+$ ]] || \
       [ "$out_choice" -lt 1 ] || \
       [ "$out_choice" -gt "${#proxy_tags[@]}" ]; then
        red "无效选择"; sleep 1; add_rule_menu; return
    fi
    local selected_out="${proxy_tags[$((out_choice-1))]}"

    # 从 outbounds.json 中删除 direct 出站，防止流量绕过代理
    jq 'del(.outbounds[] | select(.tag == "direct"))' \
        "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
    rm -rf ${route_file} ${conf_dir}/endpoints.json
    restart_singbox
    green "\n已设置全局代理出站：${purple}${selected_out}${re}"
    yellow "所有流量将通过 ${selected_out} 转发，如需恢复请选择「恢复服务器原IP出站」\n"
    sleep 2; warp_manage
}


# 恢复服务器原IP出站（恢复默认 route.json）
restore_direct_outbound() {
    yellow "\n正在恢复默认路由配置...\n"

    # 恢复 outbounds.json 中的 direct 出站（不存在则插入到数组最前面）
    if ! jq -e '.outbounds[] | select(.tag == "direct")' "$outbound_file" > /dev/null 2>&1; then
        jq '.outbounds = [{"type": "direct", "tag": "direct"}] + .outbounds' \
            "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
    fi

    # 恢复默认 route.json
    cat > "${route_file}" << 'EOF'
{
  "route": {
    "rule_set": [
      {"tag":"gemini","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/gemini.srs","download_detour":"direct"},
      {"tag":"claude","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/claude.srs","download_detour":"direct"},
      {"tag":"openai","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/openai.srs","download_detour":"direct"},
      {"tag":"tiktok","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/tiktok.srs","download_detour":"direct"},
      {"tag":"twitter","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/twitter.srs","download_detour":"direct"},
      {"tag":"google","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/google.srs","download_detour":"direct"},
      {"tag":"telegram","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/telegram.srs","download_detour":"direct"},
      {"tag":"youtube","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/youtube.srs","download_detour":"direct"},
      {"tag":"netflix","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/netflix.srs","download_detour":"direct"}
    ],
    "rules": [{"rule_set": []}],
    "final": "direct"
  }
}
EOF

    # 恢复默认 endpoints.json
    cat > "${conf_dir}/endpoints.json" << EOF
{
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wireguard-out",
      "mtu": 1280,
      "address": [
        "172.16.0.2/32",
        "2606:4700:110:8dfe:d141:69bb:6b80:925/128"
      ],
      "private_key": "YFYOAdbw1bKTHlNNi+aEjBM3BO7unuFC5rOkMRAz9XY=",
      "peers": [
        {
          "address": "engage.cloudflareclient.com",
          "port": 2408,
          "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
          "allowed_ips": ["0.0.0.0/0", "::/0"],
          "reserved": [78, 135, 76]
        }
      ]
    }
  ]
}
EOF
    restart_singbox
    green "\n已恢复服务器原IP出站，所有流量走 direct。\n"
    sleep 2; warp_manage
}

delete_rule_menu() {
    clear
    green "当前已启用的分流规则集:"
    jq -r '.route.rules[] | select(.rule_set != null) | .rule_set[]?' "$route_file" | nl -w2 -s'. '
    reading "\n输入要删除的规则名称或序号: " del_input
    if [[ "$del_input" =~ ^[0-9]+$ ]]; then
        tag=$(jq -r --arg idx "$del_input" '[.route.rules[] | select(.rule_set != null) | .rule_set[]] | .[(($idx | tonumber) - 1)]' "$route_file")
    else
        tag="$del_input"
    fi
    if [ -z "$tag" ] || [ "$tag" == "null" ]; then
        red "无效的选择"; sleep 1; warp_manage; return
    fi
    jq --arg tag "$tag" \
       'del(.route.rules[] | select(.rule_set != null) | .rule_set[] | select(. == $tag)) |
        .route.rules = [.route.rules[] | select(.rule_set != null and (.rule_set | length) > 0)]' \
       "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"
    restart_singbox
    green "规则集 '${tag}' 已禁用。"
    sleep 1; warp_manage
}

add_socks5_proxy() {
    clear
    reading "请输入代理URL (支持socks://,socks5://,http:// 支持v2rayN导出的节点链接): " proxy_url
    [ -z "$proxy_url" ] && { red "输入为空！"; sleep 1; return; }

    proto=$(printf '%s' "$proxy_url" | sed -n 's#^\([a-zA-Z0-9][a-zA-Z0-9+.-]*\)://.*#\1#p')
    [[ ! "$proto" =~ ^(socks5|socks|http)$ ]] && { red "不支持的协议"; sleep 2; return; }
    case "$proto" in
        socks|socks5) outbound_type="socks" ;;
        http)         outbound_type="http" ;;
    esac

    after_proto="${proxy_url#*://}"
    if [[ "$after_proto" == *"#"* ]]; then
        tag_from_url="${after_proto##*#}"; after_proto="${after_proto%%#*}"
    else
        tag_from_url=""
    fi

    if [[ "$after_proto" == *"@"* ]]; then
        user_pass="${after_proto%%@*}"; host_port="${after_proto##*@}"
    else
        user_pass=""; host_port="$after_proto"
    fi

    user=""; password=""
    if [ -n "$user_pass" ]; then
        decoded=$(echo "$user_pass" | base64 -d 2>/dev/null)
        if [ -n "$decoded" ] && [[ "$decoded" != "$user_pass" ]] && [[ "$decoded" == *":"* ]]; then
            user="${decoded%%:*}"; password="${decoded#*:}"
        elif [[ "$user_pass" == *":"* ]]; then
            user="${user_pass%%:*}"; password="${user_pass#*:}"
        else
            user="$user_pass"
        fi
    fi

    server="${host_port%%:*}"; port="${host_port##*:}"
    [ -z "$server" ] || [ -z "$port" ] && { red "格式错误：缺少ip或端口"; sleep 2; return; }

    [[ "$proto" == "socks" || "$proto" == "socks5" ]] && check_proto="socks5" || check_proto="$proto"


    local proxy_auth=""
    [ -n "$user" ] && [ -n "$password" ] && proxy_auth="${user}:${password}@" || \
        { [ -n "$user" ] && proxy_auth="${user}@"; }

    # 测试连通性
    yellow "检测到代理 ${check_proto}://${server}:${port}，正在测试连通性..."
    local curl_proxy_url="${check_proto}://${proxy_auth}${server}:${port}"
    local test_result
    test_result=$(curl -s --max-time 10 --proxy "$curl_proxy_url" "https://api.ip.sb" 2>/dev/null)
    if [ -z "$test_result" ]; then
        yellow "警告：通过本地代理访问外网失败，请确认代理服务正在运行。"
        reading "是否仍然添加此代理？(y/n): " force_add
        [[ ! "$force_add" =~ ^[yY]$ ]] && { yellow "已取消"; sleep 1; return; }
    else
        green "${check_proto}代理可用，出口IP: $test_result"
    fi

    [ -n "$tag_from_url" ] && tag="$tag_from_url" || tag="${outbound_type}-${server}-${port}"
    jq -e --arg tag "$tag" '.outbounds[] | select(.tag == $tag)' "$outbound_file" >/dev/null 2>&1 \
        && { red "出站标签 '${tag}' 已存在"; sleep 2; return; }

    # 根据是否有账号密码，决定写入字段，避免空字符串导致 sing-box 报错
    if [ -n "$user" ] && [ -n "$password" ]; then
        jq --arg type "$outbound_type" --arg tag "$tag" --arg server "$server" \
           --arg port "$port" --arg user "$user" --arg password "$password" \
           '.outbounds += [{"type":$type,"tag":$tag,"server":$server,"server_port":($port|tonumber),"username":$user,"password":$password}]' \
           "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
    else
        # 无账号密码：不写 username/password 字段
        jq --arg type "$outbound_type" --arg tag "$tag" --arg server "$server" \
           --arg port "$port" \
           '.outbounds += [{"type":$type,"tag":$tag,"server":$server,"server_port":($port|tonumber)}]' \
           "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
    fi

    if jq -e '.route.rules | length > 0' "$route_file" >/dev/null 2>&1; then
        jq --arg tag "$tag" '.route.rules[].outbound = $tag' "$route_file" > "${route_file}.tmp" \
            && mv "${route_file}.tmp" "$route_file"
        yellow "已将现有分流规则出站切换为 '${tag}'。"
    fi

    restart_singbox
    green "\n${tag} 代理出站已添加\n"
    sleep 2; warp_manage
}

delete_socks5_proxy() {
    clear
    green "当前可用出站列表:"
    local out_list=$(jq -r '[.outbounds[] | select(.tag != "direct")] | to_entries | .[] | "\(.key+1). \(.value.tag) [\(.value.type)]"' "$outbound_file" 2>/dev/null)
    [ -z "$out_list" ] && { yellow "没有可删除的出站。"; sleep 2; return; }
    echo "$out_list"

    reading "输入要删除的出站编号或标签: " del_input
    if [[ "$del_input" =~ ^[0-9]+$ ]]; then
        tag=$(jq -r --arg idx "$del_input" '.outbounds | map(select(.tag != "direct")) | .[($idx | tonumber)-1].tag // empty' "$outbound_file")
        [ -z "$tag" ] && { red "编号无效！"; sleep 1; return; }
    else
        tag="$del_input"
        jq -e --arg tag "$tag" '.outbounds[] | select(.tag == $tag)' "$outbound_file" > /dev/null 2>&1 || { red "标签 '${tag}' 不存在！"; sleep 1; return; }
    fi
    [ "$tag" == "wireguard-out" ] && { red "wireguard-out 为系统内置，不可删除！"; sleep 2; return; }

    jq --arg tag "$tag" 'del(.outbounds[] | select(.tag == $tag))' "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
    jq --arg tag "$tag" '.route.rules = [.route.rules[] | select(.outbound != $tag)]' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"

    restart_singbox
    green "${tag} 代理出站已删除。"
    sleep 1
}

# ============================================================
# 协议管理模块 - 增加/删除 socks5 / anytls / shadowsocks-2022
# ============================================================

# 检查指定 tag 是否已在 inbounds 中存在
proto_exists() {
    local tag="$1"
    jq -e --arg tag "$tag" '.inbounds[] | select(.tag == $tag)' "${conf_dir}/inbounds.json" > /dev/null 2>&1
}

# 更新订阅文件
remove_url_by_tag() {
    local tag="$1"
    sed -i '/'^${tag}':\/\//d' "$client_dir"
    sed -i '/^$/{N; /\n$/D}' "$client_dir"
}

update_sub() {
    local sub_file="${work_dir}/sub.txt"
    base64_content=$(cat "$client_dir" | base64 | tr -d '\n\r')
    echo "$base64_content" > "$sub_file"
}

# ---- Socks5 入站 ----
add_socks5_inbound() {
    local inbounds_file="${conf_dir}/inbounds.json"
    local tag="socks5-in"

    if proto_exists "$tag"; then
        yellow "Socks5 协议已存在，无需重复添加。"; sleep 1; return
    fi

    # 获取当前UUID用于自动填充
    local current_uuid
    current_uuid=$(get_current_uuid | tr -d '\n\r')

    # 端口输入验证循环
    while true; do
        reading "请输入 Socks5 监听端口 (回车随机生成): " sk_port
        if [ -z "$sk_port" ]; then
            sk_port=$(shuf -i 10000-65000 -n 1)
            green "socks5监听端口：${purple}${sk_port}${re}"
            break
        fi
        
        # 统一验证端口格式和范围
        if [[ ! "$sk_port" =~ ^[0-9]+$ ]] || [ "$sk_port" -gt 65535 ] || [ "$sk_port" -lt 1 ]; then
            yellow "错误：端口必须是1-65535之间的数字！"
            continue
        fi
        
        green "socks5监听端口：${purple}${sk_port}${re}"
        break
    done

    reading "请输入 Socks5 用户名 (回车自动使用UUID前8位): " sk_user
    if [ -n "$sk_user" ]; then
        green "socks5用户名：${purple}${sk_user}${re}"
    else
        if [ -n "$current_uuid" ]; then
            sk_user=$(printf '%s' "${current_uuid:0:8}" | tr -d '\n\r')
            green "自动设置用户名: ${purple}${sk_user}${re}"
        else
            red "无法获取UUID，请手动输入用户名"
            reading "请输入 Socks5 用户名: " sk_user
            [ -z "$sk_user" ] && { red "用户名不能为空"; sleep 1; return; }
        fi
    fi

    reading "请输入 Socks5 密码 (回车自动使用UUID后12位): " sk_pass
    if [ -n "$sk_pass" ]; then
        green "socks5密码：${purple}${sk_pass}${re}"
    else
        if [ -n "$current_uuid" ]; then
            sk_pass=$(printf '%s' "${current_uuid: -12}" | tr -d '\n\r')
            green "自动设置密码: ${purple}${sk_pass}${re}"
        else
            red "无法获取UUID，请手动输入密码"
            reading "请输入 Socks5 密码: " sk_pass
            [ -z "$sk_pass" ] && { red "密码不能为空"; sleep 1; return; }
        fi
    fi

    jq --arg tag "$tag" \
       --argjson port "$sk_port" \
       --arg user "$sk_user" \
       --arg pass "$sk_pass" \
       '.inbounds += [{
           "type": "socks",
           "tag": $tag,
           "listen": "::",
           "listen_port": $port,
           "users": [{"username": $user, "password": $pass}]
       }]' "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    allow_port ${sk_port}/tcp ${sk_port}/udp > /dev/null 2>&1

    local server_ip
    server_ip=$(get_realip)
    local isp
    isp=$(get_isp)

    local url_line="socks://$(printf '%s' "${sk_user}:${sk_pass}" | b64_stdin)@${server_ip}:${sk_port}#${isp}"

    echo "" >> "${client_dir}"
    echo "${url_line}" >> "${client_dir}"
    update_sub

    restart_singbox

    green "\nSocks5 协议已添加！"
    green "端口: ${purple}${sk_port}${re}"
    green "用户名: ${purple}${sk_user}${re}  ${green}密码:${re} ${purple}${sk_pass}${re}"
    green "节点链接: ${purple}${url_line}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "$url_line"
}

remove_socks5_inbound() {
    local inbounds_file="${conf_dir}/inbounds.json"
    local tag="socks5-in"

    if ! proto_exists "$tag"; then
        yellow "Socks5 协议未添加，无需删除。"; sleep 1; return
    fi

    jq --arg tag "$tag" 'del(.inbounds[] | select(.tag == $tag))' \
        "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    remove_url_by_tag "socks"
    update_sub
    restart_singbox
    green "\nSocks5 协议已删除\n"
}

# ---- AnyTLS ----
add_anytls() {
    local inbounds_file="${conf_dir}/inbounds.json"
    local tag="anytls"

    if proto_exists "$tag"; then
        yellow "AnyTLS 协议已存在，无需重复添加。"; sleep 1; return
    fi

    # 使用已安装协议的UUID作为密码
    local current_uuid
    current_uuid=$(get_current_uuid)
    if [ -z "$current_uuid" ]; then
        red "无法获取当前UUID，请确认 sing-box 已正确安装并配置。"; sleep 2; return
    fi

    # 端口输入验证循环
    while true; do
        reading "请输入 AnyTLS 监听端口 (回车随机生成): " at_port
        
        if [ -z "$at_port" ]; then
            at_port=$(shuf -i 10000-65000 -n 1)
            green "Anytls监听端口：${purple}${at_port}${re}"
            break
        fi
        
        if [[ ! "$at_port" =~ ^[0-9]+$ ]] || [ "$at_port" -gt 65535 ] || [ "$at_port" -lt 1 ]; then
            yellow "错误：端口必须是1-65535之间的数字！"
            continue
        fi
        
        green "Anytls监听端口：${purple}${at_port}${re}"
        break
    done

    jq --arg tag "$tag" \
       --argjson port "$at_port" \
       --arg pass "$current_uuid" \
       --arg cert "${work_dir}/cert.pem" \
       --arg key "${work_dir}/private.key" \
       '.inbounds += [{
           "type": "anytls",
           "tag": $tag,
           "listen": "::",
           "listen_port": $port,
           "users": [{"password": $pass}],
           "tls": {
               "enabled": true,
               "certificate_path": $cert,
               "key_path": $key
           }
       }]' "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    allow_port ${at_port}/tcp > /dev/null 2>&1

    local server_ip
    server_ip=$(get_realip)
    local isp
    isp=$(get_isp)

    local url_line="anytls://${current_uuid}@${server_ip}:${at_port}?insecure=1&sni=bing.com#${isp}"

    echo "" >> "${client_dir}"
    echo "${url_line}" >> "${client_dir}"
    update_sub

    restart_singbox

    green "\nAnyTLS 协议已添加！"
    green "密码(UUID): ${purple}${current_uuid}${re}"
    green "端口: ${purple}${at_port}${re}"
    green "节点链接:\n${purple}${url_line}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "$url_line"
}

remove_anytls() {
    local inbounds_file="${conf_dir}/inbounds.json"
    local tag="anytls"

    if ! proto_exists "$tag"; then
        yellow "AnyTLS 协议未添加，无需删除。"; sleep 1; return
    fi

    jq --arg tag "$tag" 'del(.inbounds[] | select(.tag == $tag))' \
        "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    remove_url_by_tag "anytls"
    update_sub
    restart_singbox
    green "\nAnyTLS 协议已删除\n"
}

# ---- Shadowsocks-2022 ----
add_ss2022() {
    local inbounds_file="${conf_dir}/inbounds.json"
    local tag="shadowsocks-2022"

    if proto_exists "$tag"; then
        yellow "Shadowsocks-2022 协议已存在，无需重复添加。"; sleep 1; return
    fi

    # 端口输入验证循环
    while true; do
        reading "请输入 Shadowsocks-2022 监听端口 (回车随机生成): " ss_port
        
        if [ -z "$ss_port" ]; then
            ss_port=$(shuf -i 10000-65000 -n 1)
            green "Shadowsocks-2022监听端口：${purple}${ss_port}${re}"
            break
        fi
        
        if [[ ! "$ss_port" =~ ^[0-9]+$ ]] || [ "$ss_port" -gt 65535 ] || [ "$ss_port" -lt 1 ]; then
            yellow "错误：端口必须是1-65535之间的数字！"
            continue
        fi
        
        green "Shadowsocks-2022监听端口：${purple}${ss_port}${re}"
        break
    done

    echo ""
    green "请选择加密方式:"
    green "1. 2022-blake3-aes-128-gcm       (推荐，密钥16字节)"
    green "2. 2022-blake3-aes-256-gcm       (密钥32字节)"
    green "3. 2022-blake3-chacha20-poly1305 (密钥32字节)"
    reading "请输入选择 (默认1): " ss_method_choice
    local ss_method key_len
    case "${ss_method_choice}" in
        2) ss_method="2022-blake3-aes-256-gcm";        key_len=32 ;;
        3) ss_method="2022-blake3-chacha20-poly1305";   key_len=32 ;;
        *) ss_method="2022-blake3-aes-128-gcm";         key_len=16 ;;
    esac
    green "加密方式为：${purple}${ss_method}${re}"
    local ss_key
    ss_key=$(dd if=/dev/urandom bs=1 count=${key_len} 2>/dev/null | b64_stdin)
    
    jq --arg tag "$tag" \
       --argjson port "$ss_port" \
       --arg method "$ss_method" \
       --arg key "$ss_key" \
       '.inbounds += [{
           "type": "shadowsocks",
           "tag": $tag,
           "listen": "::",
           "listen_port": $port,
           "method": $method,
           "password": $key,
           "multiplex": {"enabled": true}
       }]' "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    allow_port ${ss_port}/tcp ${ss_port}/udp > /dev/null 2>&1

    local server_ip
    server_ip=$(get_realip)
    local isp
    isp=$(get_isp)

    local ss_userinfo
    ss_userinfo=$(printf '%s:%s' "${ss_method}" "${ss_key}" | b64_stdin)
    local url_line="ss://${ss_userinfo}@${server_ip}:${ss_port}#${isp}"

    echo "" >> "${client_dir}"
    echo "${url_line}" >> "${client_dir}"
    update_sub

    restart_singbox

    green "\nShadowsocks-2022 协议已添加！"
    green "加密方式: ${purple}${ss_method}${re}"
    green "密钥(base64): ${purple}${ss_key}${re}"
    green "端口: ${purple}${ss_port}${re}"
    green "节点链接:\n${purple}${url_line}${re}\n"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "$url_line"
}

remove_ss2022() {
    local inbounds_file="${conf_dir}/inbounds.json"
    local tag="shadowsocks-2022"

    if ! proto_exists "$tag"; then
        yellow "Shadowsocks-2022 协议未添加，无需删除。"; sleep 1; return
    fi

    jq --arg tag "$tag" 'del(.inbounds[] | select(.tag == $tag))' \
        "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"

    remove_url_by_tag "ss"
    update_sub
    restart_singbox
    green "\nShadowsocks-2022 协议已删除\n"
}

# 显示当前已启用的额外协议状态
show_extra_proto_status() {
    local inbounds_file="${conf_dir}/inbounds.json"
    echo ""
    green "--- 额外协议状态 ---"

    # Socks5
    if jq -e '.inbounds[] | select(.tag == "socks5-in")' "$inbounds_file" > /dev/null 2>&1; then
        local sk_port sk_user
        sk_port=$(jq -r '.inbounds[] | select(.tag == "socks5-in") | .listen_port' "$inbounds_file")
        sk_user=$(jq -r '.inbounds[] | select(.tag == "socks5-in") | .users[0].username // "N/A"' "$inbounds_file")
        sk_pass=$(jq -r '.inbounds[] | select(.tag == "socks5-in") | .users[0].password // "N/A"' "$inbounds_file")
        echo -e " Socks5:           ${green}已启用${re} (端口: ${skyblue}${sk_port}${re}, 用户名: ${skyblue}${sk_user}${re}，密码：${skyblue}${sk_pass}${re})"
    else
        echo -e " Socks5:           ${yellow}未启用${re}"
    fi

    # AnyTLS
    if jq -e '.inbounds[] | select(.tag == "anytls")' "$inbounds_file" > /dev/null 2>&1; then
        local at_port at_pass
        at_port=$(jq -r '.inbounds[] | select(.tag == "anytls") | .listen_port' "$inbounds_file")
        at_pass=$(jq -r '.inbounds[] | select(.tag == "anytls") | .users[0].password // "N/A"' "$inbounds_file")
        echo -e " AnyTLS:           ${green}已启用${re} (端口: ${skyblue}${at_port}${re}, 密码: ${skyblue}${at_pass}${re})"
    else
        echo -e " AnyTLS:           ${yellow}未启用${re}"
    fi

    # Shadowsocks-2022
    if jq -e '.inbounds[] | select(.tag == "shadowsocks-2022")' "$inbounds_file" > /dev/null 2>&1; then
        local ss_port ss_method
        ss_port=$(jq -r '.inbounds[] | select(.tag == "shadowsocks-2022") | .listen_port' "$inbounds_file")
        ss_method=$(jq -r '.inbounds[] | select(.tag == "shadowsocks-2022") | .method' "$inbounds_file")
        echo -e " Shadowsocks-2022: ${green}已启用${re} (端口: ${skyblue}${ss_port}${re}, 加密: ${skyblue}${ss_method}${re})"
    else
        echo -e " Shadowsocks-2022: ${yellow}未启用${re}"
    fi
    echo ""
}

# 协议管理主菜单
manage_protocols() {
    check_singbox &>/dev/null
    if [ $? -eq 2 ]; then
        yellow "sing-box 尚未安装！请先安装 sing-box。"; sleep 2; menu; return
    fi

    clear; echo ""
    green "=== 协议管理 (增加/删除) ===\n"
    show_extra_proto_status

    green "--- Socks5 协议 ---"
    green "1. 添加 Socks5 协议"
    red   "2. 删除 Socks5 协议"
    skyblue "-----------------------------"
    green "--- AnyTLS 协议 ---"
    green "3. 添加 AnyTLS 协议"
    red   "4. 删除 AnyTLS 协议"
    skyblue "-----------------------------"
    green "--- Shadowsocks-2022 协议 ---"
    green "5. 添加 Shadowsocks-2022 协议"
    red   "6. 删除 Shadowsocks-2022 协议"
    skyblue "-----------------------------"
    purple "0. 返回主菜单"
    skyblue "-----------------------------"
    reading "请输入选择: " proto_choice
    echo ""
    case "${proto_choice}" in
        1) add_socks5_inbound ;;
        2) remove_socks5_inbound ;;
        3) add_anytls ;;
        4) remove_anytls ;;
        5) add_ss2022 ;;
        6) remove_ss2022 ;;
        0) menu; return ;;
        *) red "无效的选项！" ;;
    esac
    read -n 1 -s -r -p $'\n\033[1;91m按任意键返回协议管理菜单...\033[0m\n'
    manage_protocols
}

# 主菜单
menu() {
    singbox_status=$(check_singbox 2>/dev/null)
    sub_status=$(check_subsvc 2>/dev/null)
    argo_status=$(check_argo 2>/dev/null)

    clear; echo ""
    green "Telegram群组: ${purple}https://t.me/eooceu${re}"
    green "YouTube频道: ${purple}https://youtube.com/@eooce${re}"
    green "Github地址: ${purple}https://github.com/eooce/sing-box${re}\n"
    purple "=== 老王sing-box四合一安装脚本 ===\n"
    purple "---Argo 状态: ${argo_status}"
    purple "--订阅服务状态: ${sub_status}"
    purple "singbox 状态: ${singbox_status}\n"
    green "1. 安装sing-box"
    red   "2. 卸载sing-box"
    echo "==============="
    green "3. sing-box管理"
    green "4. Argo隧道管理"
    echo "==============="
    green "5. 查看节点信息"
    green "6. 修改节点配置"
    green "7. 管理节点订阅"
    green "8. WARP分流管理"
    echo "==============="
    green "9. 增加/删除协议"
    echo "==============="
    purple "10. ssh综合工具箱"
    echo "==============="
    red "0. 退出脚本"
    echo "==========="
    # ← 去掉 reading，只负责显示
}

# 捕获 Ctrl+C
trap 'red "\n强制退出"; exit' INT

# ---- 参数解析入口 ----
case "$1" in
    -i | --install)
        auto_install
        exit 0
        ;;
    -u | --uninstall)
        auto_uninstall
        exit 0
        ;;
    -c | --check)
        check_nodes
        exit 0
        ;;
    -r | --restart)
        get_quick_tunnel
        change_argo_domain
        exit 0
        ;;
    -h | --help)
        echo ""
        green "用法: [sb或脚本] [参数], 示例: sb -c(查看节点信息)"
        echo ""
        green "  -i, --install     无交互安装sing-box"
        green "  -c, --check       查看节点信息和订阅链接"
        green "  -r, --restart     重新获取argo临时隧道并更新到订阅"
        green "  -u, --uninstall   无交互卸载sing-box（含订阅服务）"
        green "  -h, --help        显示此帮助信息"
        echo ""
        green "  不带参数          进入交互式主菜单"
        echo ""
        exit 0
        ;;
    "")
        # 无参数：进入交互式主菜单
        while true; do
            menu
            reading "请输入选择(0-10): " choice 
            echo ""
            need_pause=true  
            case "${choice}" in
                1)
                    check_singbox &>/dev/null; singbox_check=$?
                    if [ ${singbox_check} -eq 0 ]; then
                        yellow "sing-box 已经安装！\n"
                        [ -f "${work_dir}/sub-server" ] || add_sub_conf
                    else
                        manage_packages install curl jq tar openssl lsof coreutils
                        install_singbox
                        if command_exists systemctl; then
                            main_systemd_services
                        elif command_exists rc-update; then
                            alpine_openrc_services
                            change_hosts
                            rc-service sing-box restart
                            rc-service argo restart
                        else
                            echo "Unsupported init system"; exit 1
                        fi
                        sleep 5
                        get_info
                        add_sub_conf
                        create_shortcut
                    fi
                    ;;
                2)  uninstall_singbox;  need_pause=false ;;
                3)  manage_singbox;     need_pause=false ;;
                4)  manage_argo;        need_pause=true ;;
                5)  check_nodes;        need_pause=true ;;
                6)  change_config;      need_pause=true ;;
                7)  disable_open_sub;   need_pause=true ;;
                8)  warp_manage;        need_pause=false ;;
                9)  manage_protocols;   need_pause=false ;;
                10)
                    clear
                    bash <(curl -Ls ssh_tool.eooce.com)
                    need_pause=false
                    ;;
                0)  exit 0 ;;       
                *)
                    red "无效的选项，请输入 0-10"
                    need_pause=true
                    ;;
            esac
            [ "$need_pause" = true ] && read -n 1 -s -r -p $'\033[1;91m按任意键返回...\033[0m'
        done
        ;;
    *)
        red "未知参数: $1"
        echo ""
        green "用法: sb [参数],相关参数:[-i|-u|-c|-r|-h], 首次安装：bash脚本 -i(前面可带环境变量)"
        exit 1
        ;;
esac
