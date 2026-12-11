#!/bin/bash

# =========================
# 老王sing-box四合一安装脚本
# vless-version-reality|vmess-ws-tls(tunnel)|hysteria2|tuic5|[可额外添加Anytls，socks5，ss2022等协议] 
# 最后更新时间: 2026.11.25[添加一键设置jetpac esim免流节点]
# =========================

export LANG=en_US.UTF-8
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

# 检查服务状态通用函数
check_service() {
    local service_name=$1
    local service_file=$2
    
    [[ ! -f "${service_file}" ]] && { red "not installed"; return 2; }
        
    if command_exists apk; then
        rc-service "${service_name}" status | grep -q "started" && green "running" || yellow "not running"
    else
        systemctl is-active "${service_name}" | grep -q "^active$" && green "running" || yellow "not running"
    fi
    return $?
}

# 检查sing-box状态
check_singbox() {
    check_service "sing-box" "${work_dir}/${server_name}"
}

# 检查argo状态
check_argo() {
    check_service "argo" "${work_dir}/argo"
}

# 检查nginx状态
check_nginx() {
    command_exists nginx || { red "not installed"; return 2; }
    check_service "nginx" "$(command -v nginx)"
}

# =========================================================
# Nginx 共存层（与 Nginx-X 等"主配置所有者"共存）
#   C1 三态所有权 nx|sb|other：只有 sb 才有主配置写入权
#   C2 目录探测：从 nginx.conf 的 include 图推导 server 片段目录
#   C3 标记协议：# managed_by=sing-box + 元数据注释即真相
#   C4 互斥：对同一 server 目录 inode 加 flock（优先 --close）
#   C5 端口：订阅端口独占；nx 存在时 80/443 默认拒绝
#   C6 卸载：默认不卸载 nginx、不回滚主配置
#   C7 生效验证：nginx -t 不校验 bind，必须复核监听与 error.log
# =========================================================
SB_NGINX_CONF="${SB_NGINX_CONF:-/etc/nginx/nginx.conf}"
SB_NGINX_BIN="${SB_NGINX_BIN:-nginx}"
SB_FRAGMENT_NAME="sing-box.conf"
SB_OWN_MARKER=".installed-by-sb"
SB_BACKUP_DIR="${work_dir}/backup"

# 非标准安装（源码编译到 /usr/local/nginx 等）时回退到 nginx 编译期 conf-path
if [[ ! -r "$SB_NGINX_CONF" ]] && command_exists nginx; then
    _sb_compiled_conf="$("$SB_NGINX_BIN" -V 2>&1 | sed -n 's/.*--conf-path=\([^ ]*\).*/\1/p' | head -n 1)"
    if [[ -n "$_sb_compiled_conf" && -r "$_sb_compiled_conf" ]]; then
        SB_NGINX_CONF="$_sb_compiled_conf"
    fi
    unset _sb_compiled_conf
fi

# C1 三态所有权：nx（Nginx-X 管理）/ sb（本脚本安装）/ other（系统或未知）
sb_nginx_owner() {
    if [[ -d /opt/Nginx-X ]] || [[ -x /usr/local/bin/nx ]] || [[ -d /root/.config/nginxx ]] || command_exists nx; then
        printf '%s\n' nx
    elif [[ -f "${work_dir}/${SB_OWN_MARKER}" ]]; then
        printf '%s\n' sb
    else
        printf '%s\n' other
    fi
}

sb_nginx_owner_label() {
    case "${1:-other}" in
        nx) printf '%s' 'Nginx-X 管理的 nginx' ;;
        sb) printf '%s' '本脚本安装的 nginx' ;;
        *)  printf '%s' '系统/其他方式安装的 nginx' ;;
    esac
}

# C2 从主配置的 include 图推导 server 片段目录（http.d 优先，其次 conf.d）
sb_nginx_server_dir() {
    local conf="$SB_NGINX_CONF" d p
    [[ -f "$conf" ]] || return 1
    for d in /etc/nginx/http.d /etc/nginx/conf.d; do
        [[ -d "$d" ]] || continue
        if grep -qE "^[[:space:]]*include[[:space:]]+${d}/\*\.conf" "$conf" 2>/dev/null; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        d="$(dirname -- "$p")"
        case "$d" in
            */conf.d|*/http.d) printf '%s\n' "$d"; return 0 ;;
        esac
    done < <(grep -oE 'include[[:space:]]+[^;]*/\*\.conf' "$conf" 2>/dev/null | awk '{print $2}')
    return 1
}

sb_nginx_include_ok() {
    local dir="$1"
    [[ -f "$SB_NGINX_CONF" ]] || return 1
    grep -qE "^[[:space:]]*include[[:space:]]+${dir}/\*\.conf" "$SB_NGINX_CONF" 2>/dev/null
}

# 仅在 sb 所有权下使用：结构化定位唯一 http 块，插入一行 include
sb_nginx_inject_include() {
    local dir="$1" conf="$SB_NGINX_CONF" line_inc open close tmp bak
    line_inc="    include ${dir}/*.conf;"
    read -r open close < <(awk '
        {
            line = $0
            sub(/#.*/, "", line)
            if (!started && line ~ /^[[:space:]]*http[[:space:]]*[{]/) started = NR
            o = gsub(/[{]/, "", line)
            c = gsub(/[}]/, "", line)
            depth += o - c
            if (started && depth == 0) { print started, NR; exit }
        }' "$conf")
    if [[ -z "${open:-}" || -z "${close:-}" ]]; then
        red "无法在 ${conf} 中唯一定位 http 块，未修改主配置。"
        return 1
    fi
    mkdir -p "$SB_BACKUP_DIR" || return 1
    bak="${SB_BACKUP_DIR}/nginx.conf.$(date +%Y%m%d%H%M%S).$$.bak"
    cp -a "$conf" "$bak" || return 1
    tmp="$(mktemp)" || return 1
    if ! awk -v n="$close" -v inc="$line_inc" 'NR == n { print inc } { print }' "$conf" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if ! cat "$tmp" > "$conf"; then
        rm -f "$tmp"
        cp -a "$bak" "$conf"
        return 1
    fi
    rm -f "$tmp"
    if ! "$SB_NGINX_BIN" -t >/dev/null 2>&1; then
        red "插入 include 后 nginx 校验失败，已恢复主配置：${bak}"
        cp -a "$bak" "$conf"
        return 1
    fi
    green "已在 ${conf} 的 http 块内加入：${line_inc}"
    return 0
}

sb_nginx_ensure_include() {
    local dir="$1" owner="${2:-other}"
    [[ -f "$SB_NGINX_CONF" ]] || { yellow "未找到主配置 ${SB_NGINX_CONF}"; return 1; }
    sb_nginx_include_ok "$dir" && return 0
    red "主配置未 include ${dir}/*.conf，订阅片段不会生效。"
    case "$owner" in
        sb)
            yellow "本机 nginx 由本脚本安装（${SB_OWN_MARKER}），执行最小化安全插入..."
            sb_nginx_inject_include "$dir"
            ;;
        nx)
            yellow "检测到 Nginx-X 管理 nginx：本脚本不会改写主配置。"
            yellow "请在 Nginx-X 的配置目录完成 include，或手工在 ${SB_NGINX_CONF} 的 http { } 内加入："
            yellow "    include ${dir}/*.conf;"
            return 1
            ;;
        *)
            yellow "未确认 nginx 归属：本脚本不会改写主配置。请手工在 http { } 内加入："
            yellow "    include ${dir}/*.conf;"
            yellow "若确认 nginx 由本脚本独占管理，可执行：touch ${work_dir}/${SB_OWN_MARKER} 后重试。"
            return 1
            ;;
    esac
}

# C3 元数据即真相：自己的片段靠标记头读取，不再 sed 反解
sb_marker_get() {
    local file="$1" key="$2"
    [[ -n "$file" && -f "$file" ]] || return 0
    head -n 20 -- "$file" 2>/dev/null | sed -n "s/^# ${key}=//p" | head -n 1
}

sb_has_marker() {
    local file="$1"
    [[ -f "$file" ]] || return 1
    grep -qx '# managed_by=sing-box' "$file" 2>/dev/null
}

sb_sub_fragment() {
    local dir
    dir="$(sb_nginx_server_dir)" || return 1
    printf '%s/%s\n' "$dir" "$SB_FRAGMENT_NAME"
}

# 端口检测：ss → netstat → lsof → /proc/net/tcp（BusyBox 兼容）
sb_port_listening() {
    local p="$1" hex file
    if command_exists ss; then
        if ss -lnt 2>/dev/null | awk 'NR > 1 { print $4 }' | grep -qE "(^|:)${p}$"; then
            return 0
        fi
    fi
    if command_exists netstat; then
        if netstat -lnt 2>/dev/null | awk 'NR > 2 { print $4 }' | grep -qE "(^|:)${p}$"; then
            return 0
        fi
    fi
    if command_exists lsof; then
        if lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; then
            return 0
        fi
    fi
    hex="$(printf '%04X' "$p" 2>/dev/null)"
    [[ -n "$hex" ]] || return 1
    for file in /proc/net/tcp /proc/net/tcp6; do
        [[ -r "$file" ]] || continue
        if awk -v hex="$hex" 'NR > 1 { split($2, a, ":"); if (toupper(a[2]) == hex && $4 == "0A") { found = 1 } } END { exit !found }' "$file"; then
            return 0
        fi
    done
    return 1
}

# 片段目录里是否已有 server 监听该端口（可排除自有片段）
# 注意：listen 可能出现在单行紧凑 server 块中，不能锚定行首。
sb_port_in_nginx() {
    local dir="$1" port="$2" skip="${3:-}" f
    [[ -n "$dir" && -d "$dir" ]] || return 1
    for f in "$dir"/*.conf; do
        [[ -f "$f" ]] || continue
        [[ -n "$skip" && "$f" == "$skip" ]] && continue
        if grep -qE "(^|[;{[:space:]])listen[[:space:]]+([^;]*:)?${port}[[:space:];]" "$f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

sb_pick_free_port() {
    local dir="$1"
    shift
    local p exclude i=0
    while (( i < 200 )); do
        i=$((i + 1))
        p="$(shuf -i 2000-65000 -n 1 2>/dev/null)"
        [[ -n "$p" ]] || p=$(( (RANDOM % 60000) + 2000 ))
        case "$p" in 80|443) continue ;; esac
        for exclude in "$@"; do
            [[ -n "$exclude" && "$exclude" == "$p" ]] && { p=""; break; }
        done
        [[ -n "$p" ]] || continue
        sb_port_listening "$p" && continue
        sb_port_in_nginx "$dir" "$p" && continue
        printf '%s\n' "$p"
        return 0
    done
    return 1
}

# C3 + C5 片段模板：标记头 + 独占端口
sb_render_fragment() {
    local port="$1" password="$2" dedicated="${3:-1}" listens
    listens="    listen ${port};"
    if sb_ipv6_available; then
        listens="${listens}"$'\n'"    listen [::]:${port};"
    fi
    cat <<EOF
# managed_by=sing-box
# listen_port=${port}
# server_names=_
# sub_path=${password}
# dedicated_port=${dedicated}
server {
${listens}
    server_name _;

    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";

    location = /${password} {
        alias ${work_dir}/sub.txt;
        default_type 'text/plain; charset=utf-8';
        add_header Cache-Control "no-cache, no-store, must-revalidate";
        add_header Pragma "no-cache";
        add_header Expires "0";
    }

    location / { return 404; }

    location ~ /\\. {
        deny all;
        access_log off;
        log_not_found off;
    }
}
EOF
}

# C7 生效验证所需：从 nginx -T 的配置转储中取单值指令
# 注意：-T 输出的是原始指令行，带行尾分号（"pid /run/nginx.pid;"），
# 必须去掉分号、引号和级别后缀，否则得到的路径永远不可读。
sb_nginx_conf_value() {
    local key="$1" dump
    [[ -n "$key" ]] || return 0
    dump="$("$SB_NGINX_BIN" -T 2>/dev/null || true)"
    [[ -n "$dump" ]] || return 0
    printf '%s\n' "$dump" | awk -v key="$key" '
        $1 == key {
            line = $0
            sub(/#.*/, "", line)
            sub(/^[[:space:]]+/, "", line)
            sub(/^[^[:space:]]+[[:space:]]*/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            if (match(line, /^"[^"]*"/)) {
                line = substr(line, 2, RLENGTH - 2)
            } else {
                sub(/[[:space:]].*$/, "", line)
                sub(/;.*$/, "", line)
            }
            print line
            exit
        }'
}

sb_nginx_pid_file() {
    local p
    p="$(sb_nginx_conf_value pid)"
    if [[ -n "$p" ]]; then
        case "$p" in
            /*) printf '%s\n' "$p"; return 0 ;;
        esac
        [[ -r "$p" ]] && { printf '%s\n' "$p"; return 0; }
        [[ -r "/usr/local/nginx/$p" ]] && { printf '%s\n' "/usr/local/nginx/$p"; return 0; }
    fi
    for p in /run/nginx.pid /var/run/nginx.pid /run/nginx/nginx.pid /usr/local/nginx/logs/nginx.pid; do
        [[ -r "$p" ]] && { printf '%s\n' "$p"; return 0; }
    done
    return 1
}

sb_ipv6_available() {
    [[ -s /proc/net/if_inet6 ]]
}

# nginx 是否在运行：pid 文件可读 + 进程存活
sb_nginx_master_running() {
    local pidf pid
    pidf="$(sb_nginx_pid_file)" || return 1
    [[ -r "$pidf" ]] || return 1
    pid="$(tr -dc '0-9' < "$pidf" 2>/dev/null)"
    [[ -n "$pid" ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    return 0
}

sb_nginx_error_log() {
    local p
    p="$(sb_nginx_conf_value error_log)"
    case "$p" in
        stderr|off|/dev/stderr) p="" ;;
    esac
    if [[ -n "$p" ]]; then
        case "$p" in
            /*) ;;
            *) [[ -r "$p" ]] || p="/var/log/nginx/$p" ;;
        esac
        printf '%s\n' "$p"
        return 0
    fi
    for p in /var/log/nginx/error.log /var/log/nginx/nginx-error.log /usr/local/nginx/logs/error.log; do
        [[ -r "$p" ]] && { printf '%s\n' "$p"; return 0; }
    done
    printf '%s\n' /var/log/nginx/error.log
}

sb_nginx_log_lines() {
    local log
    log="$(sb_nginx_error_log)"
    # 日志不可读时不输出基线：调用方据此跳过增量日志校验，
    # 避免把"读不到日志"误当成"从第 1 行开始扫"而误判历史 bind 失败。
    if [[ -n "$log" && -r "$log" ]]; then
        wc -l < "$log" | tr -dc '0-9'
        printf '\n'
    fi
    return 0
}

sb_nginx_reload() {
    if sb_nginx_master_running; then
        "$SB_NGINX_BIN" -s reload 2>/dev/null && return 0
        return 1
    fi
    if command_exists rc-service; then
        rc-service nginx start >/dev/null 2>&1 && return 0
    elif command_exists systemctl; then
        systemctl start nginx >/dev/null 2>&1 && return 0
    elif command_exists service; then
        service nginx start >/dev/null 2>&1 && return 0
    fi
    "$SB_NGINX_BIN" >/dev/null 2>&1
}

# C7：reload 是异步信号，且 nginx -t 不校验 bind，必须复核端口监听与增量日志
sb_nginx_verify() {
    local port="${1:-}" op="${2:-write}" log lines delay i
    sb_nginx_master_running || return 1
    if [[ "$op" == "write" && -n "$port" ]]; then
        delay="0.1"
        sleep 0.1 2>/dev/null || delay="1"
        for ((i = 0; i < 50; i++)); do
            sb_port_listening "$port" && break
            sleep "$delay" 2>/dev/null || sleep 1
        done
        sb_port_listening "$port" || return 1
        # 只认本次操作之后、且只针对本端口的 bind 失败：历史日志与其他端口不误伤
        log="$(sb_nginx_error_log)"
        lines="${SB_VERIFY_LOG_LINES:-}"
        if [[ -n "$log" && -r "$log" && -n "$lines" ]]; then
            if tail -n "+$((lines + 1))" "$log" 2>/dev/null | grep -qF ":$port failed"; then
                return 1
            fi
        fi
    fi
    return 0
}

sb_nginx_restore_fragment() {
    local target="$1" bak="${2:-}"
    if [[ -n "$bak" && -f "$bak" ]]; then
        cp -a "$bak" "$target" 2>/dev/null || return 1
    else
        rm -f "$target" 2>/dev/null || true
    fi
    return 0
}

# 锁内动作：原子落盘/删除自有片段 → nginx -t → reload → 生效验证 → 失败只回滚自己
sb_nginx_apply_locked() {
    local target="${SB_APPLY_TARGET:-}" content="${SB_APPLY_CONTENT:-}"
    local bak="${SB_APPLY_BAK:-}" op="${SB_APPLY_OP:-write}" port="${SB_APPLY_PORT:-}"
    local out tmp
    [[ -n "$target" ]] || { red "内部错误：缺少片段目标路径"; return 1; }
    if [[ "$op" == "remove" ]]; then
        rm -f "$target" || return 1
    else
        [[ -f "$content" ]] || { red "内部错误：缺少片段内容"; return 1; }
        tmp="$(mktemp "${target}.XXXXXX")" || return 1
        if ! cp "$content" "$tmp" || ! chmod 644 "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
        if ! mv -f "$tmp" "$target"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if ! out="$("$SB_NGINX_BIN" -t 2>&1)"; then
        red "nginx 配置校验失败，已恢复本篇片段（其他配置不受影响）："
        printf '%s\n' "$out" | sed 's/^/    /'
        sb_nginx_restore_fragment "$target" "$bak"
        return 1
    fi
    [[ "${SB_SKIP_RELOAD:-0}" == "1" ]] && return 0
    if ! sb_nginx_reload; then
        red "nginx 重载失败，已恢复本篇片段"
        sb_nginx_restore_fragment "$target" "$bak"
        sb_nginx_reload >/dev/null 2>&1 || true
        return 1
    fi
    [[ "${SB_SKIP_VERIFY:-0}" == "1" ]] && return 0
    if ! sb_nginx_verify "$port" "$op"; then
        red "nginx 重载未生效（端口未监听或出现 bind 错误），已恢复本篇片段"
        sb_nginx_restore_fragment "$target" "$bak"
        sb_nginx_reload >/dev/null 2>&1 || true
        return 1
    fi
    return 0
}

# C4 互斥入口：优先 flock --close（reload 也在锁内）；否则锁内校验、锁外 reload
sb_nginx_apply() {
    local target="$1" content="${2:-}" op="${3:-write}" dir bak rc=0
    dir="$(dirname -- "$target")"
    mkdir -p "$SB_BACKUP_DIR" || return 1
    bak="${SB_BACKUP_DIR}/$(basename -- "$target").$(date +%Y%m%d%H%M%S).$$.bak"
    if [[ -f "$target" ]]; then
        cp -a "$target" "$bak" || return 1
    fi
    SB_APPLY_TARGET="$target"
    SB_APPLY_CONTENT="$content"
    SB_APPLY_BAK="$bak"
    SB_APPLY_OP="$op"
    SB_APPLY_PORT="$(sb_marker_get "$content" listen_port)"
    SB_VERIFY_LOG_LINES="$(sb_nginx_log_lines)"
    export SB_APPLY_TARGET SB_APPLY_CONTENT SB_APPLY_BAK SB_APPLY_OP SB_APPLY_PORT SB_VERIFY_LOG_LINES
    export SB_NGINX_BIN SB_NGINX_CONF

    if command_exists flock && flock --help 2>&1 | grep -q -- '--close'; then
        # 导出全部 sb_* 辅助函数：手写清单漏掉新依赖时，子进程会
        # command not found 并误触发回滚（真实环境踩过），这里改成枚举。
        local script fn
        script="$(declare -f command_exists red yellow green)"
        while IFS= read -r fn; do
            [[ -n "$fn" ]] || continue
            script+=$'\n'"$(declare -f "$fn")"
        done < <(compgen -A function sb_ || true)
        script+=$'\n''sb_nginx_apply_locked'
        if [[ "$script" != *sb_nginx_apply_locked* ]]; then
            red "内部错误：无法导出锁内函数，已取消写入"
            return 1
        fi
        flock -x --close "$dir" bash -c "$script" || rc=$?
    elif command_exists flock; then
        local fd
        exec {fd}<"$dir" || return 1
        if ! flock -x "$fd"; then
            exec {fd}<&-
            return 1
        fi
        SB_SKIP_RELOAD=1 sb_nginx_apply_locked || rc=$?
        exec {fd}<&-
        if (( rc == 0 )); then
            if ! sb_nginx_reload; then
                sb_nginx_restore_fragment "$target" "$bak"
                rc=1
            elif ! sb_nginx_verify "$SB_APPLY_PORT" "$op"; then
                sb_nginx_restore_fragment "$target" "$bak"
                sb_nginx_reload >/dev/null 2>&1 || true
                rc=1
            fi
        fi
    else
        yellow "未找到 flock：与其他配置管理器并发写入存在风险，建议安装 util-linux。"
        sb_nginx_apply_locked || rc=$?
    fi
    return "$rc"
}

# 只读自检：核对共存契约各项是否成立，不做任何修改
sb_self_check() {
    local dir owner frag port lock_mode rc=0
    printf '%-28s %s\n' 'nginx 主配置' "$SB_NGINX_CONF"
    if command_exists nginx; then
        printf '%-28s %s\n' 'nginx 版本' "$(nginx -v 2>&1 | sed 's/^nginx version: //')"
        if nginx -t >/dev/null 2>&1; then
            printf '%-28s %s\n' 'nginx -t' '通过'
        else
            printf '%-28s %s\n' 'nginx -t' "失败：$(nginx -t 2>&1 | tail -1)"
            rc=1
        fi
    else
        printf '%-28s %s\n' 'nginx' '未安装'
        return 1
    fi
    owner="$(sb_nginx_owner)"
    printf '%-28s %s\n' '所有权' "$owner（$(sb_nginx_owner_label "$owner")）"
    local sbc_pref sbc_ip sbc_family
    sbc_pref="$(sb_ip_family)"
    sbc_ip="$(get_realip 2>/dev/null)"
    case "$sbc_ip" in
        \[*\]) sbc_family="ipv6" ;;
        "") sbc_family="未解析到" ;;
        *) sbc_family="ipv4" ;;
    esac
    printf '%-28s %s\n' '节点IP' "${sbc_family}（${sbc_ip:-未解析到}）"
    printf '%-28s %s\n' 'IP偏好' "$sbc_pref"
    [[ -n "$sbc_ip" ]] || rc=1
    if dir="$(sb_nginx_server_dir)"; then
        printf '%-28s %s\n' 'server 片段目录' "$dir"
    else
        printf '%-28s %s\n' 'server 片段目录' '无法从主配置推导（订阅不会生效）'
        return 1
    fi
    if sb_nginx_include_ok "$dir"; then
        printf '%-28s %s\n' '目录已被 include' yes
    else
        printf '%-28s %s\n' '目录已被 include' 'no（需要手工或在 sb 所有权下补 include）'
        rc=1
    fi
    if command_exists flock && flock --help 2>&1 | grep -q -- '--close'; then
        lock_mode="flock --close（写配置+nginx -t+reload 全程互斥）"
    elif command_exists flock; then
        lock_mode="flock（锁内校验、锁外 reload）"
    else
        lock_mode="无 flock（并发写入有风险）"
    fi
    printf '%-28s %s\n' '互斥方式' "$lock_mode"
    if sb_nginx_master_running; then
        printf '%-28s %s\n' 'nginx master' '运行中'
    else
        printf '%-28s %s\n' 'nginx master' '未运行/无法确认'
        rc=1
    fi
    frag="$(sb_sub_fragment)" || { printf '%-28s %s\n' '订阅片段' '无法定位'; return 1; }
    if [[ -f "$frag" ]]; then
        printf '%-28s %s\n' '订阅片段' "$frag"
        printf '%-28s %s\n' '片段标记' "$(sb_marker_get "$frag" listen_port)/$(sb_marker_get "$frag" sub_path)"
        port="$(sb_marker_get "$frag" listen_port)"
        if [[ -n "$port" ]] && sb_port_listening "$port"; then
            printf '%-28s %s\n' '订阅端口' "$port（监听中）"
        else
            printf '%-28s %s\n' '订阅端口' "${port:-未知}（未监听）"
            rc=1
        fi
        if sb_port_in_nginx "$dir" "${port:-0}" "$frag"; then
            printf '%-28s %s\n' '端口独占' 'no（同端口还有其他 server 配置）'
            rc=1
        else
            printf '%-28s %s\n' '端口独占' yes
        fi
    else
        printf '%-28s %s\n' '订阅片段' "未启用（${frag} 不存在）"
    fi
    printf '%-28s %s\n' '自检结论' "$([[ $rc -eq 0 ]] && echo '通过' || echo '存在需处理项（见上）')"
    return $rc
}

# 根据系统类型安装、卸载依赖
manage_packages() {
    if [ $# -lt 2 ]; then
        red "Unspecified package name or action"
        return 1
    fi

    action=$1
    shift

    # 首次安装只刷新软件源索引（禁止全系统 upgrade，见共存契约 C8）
    if [ "$action" == "install" ] && [ ! -d "$work_dir" ]; then
        yellow "正在刷新软件源索引（不执行全系统升级）...\n"
        if command_exists apt; then
            DEBIAN_FRONTEND=noninteractive apt update -y >/dev/null 2>&1
        elif command_exists dnf; then
            dnf makecache -y >/dev/null 2>&1
        elif command_exists yum; then
            yum makecache -y >/dev/null 2>&1
        elif command_exists apk; then
            apk update >/dev/null 2>&1
        else
            yellow "Unknown system!\n"
        fi
        green "软件源索引已刷新（未升级任何已装软件，避免改动 Nginx-X 管理的 nginx）\n"
    fi

    for package in "$@"; do
        if [ "$action" == "install" ]; then
            # 共存契约 C1/C6：Nginx-X 管理的 nginx 由它负责版本，本脚本只复用
            if [ "$package" == "nginx" ] && [ "$(sb_nginx_owner)" == "nx" ]; then
                green "检测到 Nginx-X 管理的 nginx，复用现有安装（不改动版本）\n"
                continue
            fi
            if command_exists "$package"; then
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
            # 记录 nginx 归属，供卸载/共存判定使用（不清空既有标记）
            if [ "$package" == "nginx" ]; then
                mkdir -p "$work_dir" 2>/dev/null || true
                touch "${work_dir}/${SB_OWN_MARKER}" 2>/dev/null || true
            fi
        elif [ "$action" == "uninstall" ]; then
            if ! command_exists "$package"; then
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
# 节点 IP 家族偏好：持久化在 /etc/sing-box/ip-family，默认 ipv4。
# 原因：多数客户端与订阅转换器只有 IPv4；除非显式选择 IPv6 或 IPv4 不可用，默认不生成 IPv6 节点。
sb_ip_family() {
    local f
    f="$(cat "${work_dir}/ip-family" 2>/dev/null | tr -d '[:space:]')"
    case "$f" in
        ipv4|ipv6) printf '%s\n' "$f"; return 0 ;;
    esac
    case "${SB_IP_FAMILY:-}" in
        ipv4|ipv6) printf '%s\n' "$SB_IP_FAMILY"; return 0 ;;
    esac
    printf 'ipv4\n'
}

sb_set_ip_family() {
    case "${1:-}" in
        ipv4|ipv6) ;;
        *) return 1 ;;
    esac
    mkdir -p "$work_dir" 2>/dev/null || true
    printf '%s\n' "$1" > "${work_dir}/ip-family"
}

# WARP / 代理出口 IP 不能作为直连节点地址（按家族查询出口组织）
sb_ip_is_warp() {
    local fam="$1" org
    org="$(curl -"$fam" -sm 2 http://ipinfo.io/org 2>/dev/null)"
    [[ -n "$org" ]] || return 1
    grep -qE 'Cloudflare|UnReal|AEZA|Andrei' <<< "$org"
}

sb_emit_ip() {
    if [[ "$2" == "6" ]]; then
        printf '[%s]\n' "$1"
    else
        printf '%s\n' "$1"
    fi
}

sb_fetch_ip() {
    curl -"$1" -sm "$2" ip.sb 2>/dev/null
}

# 按偏好取公网 IP：偏好家族优先 → 另一家族 → 兜底（即便疑似 WARP，避免生成空地址）
# 注意：告警必须写 stderr，本函数输出会被 $(...) 捕获成节点地址。
get_realip() {
    local pref first second v shown
    pref="$(sb_ip_family)"
    if [[ "$pref" == "ipv6" ]]; then first=6; second=4; else first=4; second=6; fi
    v="$(sb_fetch_ip "$first" 2)"
    if [[ -n "$v" ]] && ! sb_ip_is_warp "$first"; then
        sb_emit_ip "$v" "$first"
        return 0
    fi
    v="$(sb_fetch_ip "$second" 3)"
    if [[ -n "$v" ]] && ! sb_ip_is_warp "$second"; then
        sb_emit_ip "$v" "$second"
        return 0
    fi
    v="$(sb_fetch_ip "$first" 2)"
    if [[ -n "$v" ]]; then
        if [[ "$first" == 6 ]]; then shown="[$v]"; else shown="$v"; fi
        printf '[警告] 未取得可用公网 IP，回退使用 %s（疑似 WARP/代理，节点可能无法直连）\n' "$shown" >&2
        printf '%s\n' "$shown"
        return 0
    fi
    v="$(sb_fetch_ip "$second" 3)"
    if [[ -n "$v" ]]; then sb_emit_ip "$v" "$second"; return 0; fi
    return 1
}

# 切换节点 IP 家族（菜单 7/8 与 --node-ip 共用）：
# 改链接 → 重建订阅 → 记录偏好，保证后续 check_nodes/改端口/端口跳跃沿用同一家族。
sb_node_ip_rewrite() {
    local fam="$1" new_ip
    case "$fam" in
        ipv4|ipv6) ;;
        *) red "\n不支持的类型: ${fam:-<空>}\n"; return 1 ;;
    esac
    [ -f "$client_dir" ] || {
        red "\n错误: $client_dir 不存在\n"
        return 1
    }
    if [[ "$fam" == "ipv4" ]]; then
        new_ip="$(curl -4 -sm 2 ip.sb 2>/dev/null)"
        if ! printf '%s' "$new_ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
            red "\n错误: 获取 IPv4 失败: ${new_ip:-<空>}\n"
            return 1
        fi
        if sb_ip_is_warp 4; then
            red "\n当前服务器的ipv4: $new_ip 为warp ip,无法作为直连节点使用\n"
            return 1
        fi
        if ! grep -Eq '^(vless|hysteria2|tuic|anytls|socks|ss)://[^@]+@\[[0-9a-fA-F:]+\]' "$client_dir"; then
            sb_set_ip_family ipv4 || true
            yellow "\n当前已是ipv4, 无需切换（已记录节点IP偏好为 ipv4）\n"
            return 0
        fi
        sed -i -E "/^(vless|hysteria2|tuic|anytls|socks|ss):\/\// s#@\[[0-9a-fA-F:]+\]#@${new_ip}#g" "$client_dir" || return 1
        sb_set_ip_family ipv4 || true
        base64 -w 0 "$client_dir" > "${work_dir}/sub.txt" 2>/dev/null || base64 "$client_dir" | tr -d '\n' > "${work_dir}/sub.txt"
        if grep -Eq '@\[[0-9a-fA-F:]+\]' "$client_dir"; then
            yellow "\n警告：仍有节点链接包含 IPv6 地址，请检查：grep -n '@\\[' $client_dir\n"
        fi
        green "\n已将节点IP切换为 IPv4: ${new_ip}，订阅已重建\n"
    else
        new_ip="$(curl -6 -sm 3 ip.sb 2>/dev/null)"
        if ! printf '%s' "$new_ip" | grep -Eq '^[0-9a-fA-F:]+$'; then
            red "\n当前服务器没有可用的ipv6\n"
            return 1
        fi
        if sb_ip_is_warp 6; then
            red "\n当前服务器的ipv6 $new_ip 为warp ip,无法作为直连节点使用\n"
            return 1
        fi
        if ! grep -Eq '^(vless|hysteria2|tuic|anytls|socks|ss)://[^@]+@([0-9]{1,3}\.){3}[0-9]{1,3}' "$client_dir"; then
            sb_set_ip_family ipv6 || true
            yellow "\n当前已是ipv6, 无需切换（已记录节点IP偏好为 ipv6）\n"
            return 0
        fi
        sed -i -E "/^(vless|hysteria2|tuic|anytls|socks|ss):\/\// s#@(([0-9]{1,3}\.){3}[0-9]{1,3})#@[${new_ip}]#g" "$client_dir" || return 1
        sb_set_ip_family ipv6 || true
        base64 -w 0 "$client_dir" > "${work_dir}/sub.txt" 2>/dev/null || base64 "$client_dir" | tr -d '\n' > "${work_dir}/sub.txt"
        green "\n已将节点IP切换为 IPv6: [${new_ip}]，订阅已重建\n"
    fi
    return 0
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
    [ "$has_firewalld" -eq 1 ] && firewall-cmd --permanent --zone=public --set-target=ACCEPT >/dev/null 2>&1
    [ "$has_iptables" -eq 1 ] && {
        iptables -C INPUT -i lo -j ACCEPT 2>/dev/null || iptables -I INPUT 3 -i lo -j ACCEPT
        iptables -C INPUT -p icmp -j ACCEPT 2>/dev/null || iptables -I INPUT 4 -p icmp -j ACCEPT
        iptables -P FORWARD DROP 2>/dev/null || true
        iptables -P OUTPUT ACCEPT 2>/dev/null || true
    }
    [ "$has_ip6tables" -eq 1 ] && {
        ip6tables -C INPUT -i lo -j ACCEPT 2>/dev/null || ip6tables -I INPUT 3 -i lo -j ACCEPT
        ip6tables -C INPUT -p icmp -j ACCEPT 2>/dev/null || ip6tables -I INPUT 4 -p icmp -j ACCEPT
        ip6tables -P FORWARD DROP 2>/dev/null || true
        ip6tables -P OUTPUT ACCEPT 2>/dev/null || true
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

    if command_exists rc-service 2>/dev/null; then
        [ "$has_iptables" -eq 1 ] && iptables-save > /etc/iptables/rules.v4 2>/dev/null
        [ "$has_ip6tables" -eq 1 ] && ip6tables-save > /etc/iptables/rules.v6 2>/dev/null
    else
        if ! command_exists netfilter-persistent; then
            manage_packages install iptables-persistent || yellow "请手动安装netfilter-persistent或保存iptables规则"
            netfilter-persistent save >/dev/null 2>&1
        elif command_exists service; then
            service iptables save 2>/dev/null
            service ip6tables save 2>/dev/null
        fi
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

    [ ! -d "${work_dir}" ] && mkdir -p "${work_dir}" && chmod 777 "${work_dir}" && mkdir -p "${conf_dir}"
    # latest_version=$(curl -s "https://api.github.com/repos/SagerNet/sing-box/releases" | jq -r '[.[] | select(.prerelease==false)][0].tag_name | sub("^v"; "")')
    # curl -sLo "${work_dir}/${server_name}.tar.gz" "https://github.com/SagerNet/sing-box/releases/download/v${latest_version}/sing-box-${latest_version}-linux-${ARCH}.tar.gz"
    # curl -sLo "${work_dir}/qrencode" "https://github.com/eooce/test/releases/download/${ARCH}/qrencode-linux-${ARCH}"
    curl -sLo "${work_dir}/qrencode" "https://$ARCH.eooce.com/qrencode"
    curl -sLo "${work_dir}/sing-box" "https://$ARCH.eooce.com/sb"
    curl -sLo "${work_dir}/argo" "https://$ARCH.eooce.com/bot"
    # tar -xzvf "${work_dir}/${server_name}.tar.gz" -C "${work_dir}/" && \
    # mv "${work_dir}/sing-box-${latest_version}-linux-${ARCH}/sing-box" "${work_dir}/" && \
    # rm -rf "${work_dir}/${server_name}.tar.gz" "${work_dir}/sing-box-${latest_version}-linux-${ARCH}"
    chown root:root ${work_dir} && chmod +x ${work_dir}/${server_name} ${work_dir}/argo ${work_dir}/qrencode

    nginx_port=$(($vless_port + 1))
    tuic_port=$(($vless_port + 2))
    hy2_port=$(($vless_port + 3))
    uuid=$(cat /proc/sys/kernel/random/uuid)
    password=$(< /dev/urandom tr -dc 'A-Za-z0-9' | head -c 24)
    output=$(/etc/sing-box/sing-box generate reality-keypair)
    private_key=$(echo "${output}" | awk '/PrivateKey:/ {print $2}')
    public_key=$(echo "${output}" | awk '/PublicKey:/ {print $2}')

    allow_port $vless_port/tcp $nginx_port/tcp $tuic_port/udp $hy2_port/udp > /dev/null 2>&1

    openssl ecparam -genkey -name prime256v1 -out "${work_dir}/private.key"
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

    cat > /etc/init.d/argo << 'EOF'
#!/sbin/openrc-run
description="Cloudflare Tunnel"
command="/bin/sh"
command_args="-c '/etc/sing-box/argo tunnel --url http://localhost:8001 --no-autoupdate --edge-ip-version auto --protocol http2 > /etc/sing-box/argo.log 2>&1'"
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
    if [ -z "$server_ip" ]; then
        red "\n未能获取公网 IP，节点链接可能不可用；请检查网络或执行 sb --node-ip 指定\n"
    fi
    clear
    isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' | \
        awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' | \
        sed 's/ /_/g' || \
        curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://ipapi.co/json" | tr -d '\n' | \
        awk -F\" '{c="";o="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="org")o=$(x+2)};if(c&&o)print c"-"o}' | \
        sed 's/ /_/g' || echo "$hostname")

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

vmess://$(echo "$VMESS" | base64 -w0)

hysteria2://${uuid}@${server_ip}:${hy2_port}/?sni=www.bing.com&insecure=1&pinSHA256=${fingerprint}&alpn=h3&obfs=none#${isp}

tuic://${uuid}:${uuid}@${server_ip}:${tuic_port}?sni=www.bing.com&congestion_control=bbr&udp_relay_mode=native&alpn=h3&allow_insecure=1#${isp}
EOF

    if [ -n "$extra_lines" ]; then
        echo "" >> "${work_dir}/url.txt"
        echo "$extra_lines" >> "${work_dir}/url.txt"
    fi

    echo ""
    while IFS= read -r line; do echo -e "${purple}$line"; done < ${work_dir}/url.txt
    base64 -w0 ${work_dir}/url.txt > ${work_dir}/sub.txt
    chmod 644 ${work_dir}/sub.txt
    yellow "\n温馨提醒:"
    yellow "节点IP默认使用 IPv4；如需 IPv6，可在 修改节点配置 菜单切换，或执行 sb --node-ip ipv6\n"
    red "如果hysteria2或tuic不通，请尝试将节点里的 "跳过证书验证" 设置为 "true" 或切换内核\n"
    green "V2rayN,Shadowrocket,Nekobox,Loon,Karing,Sterisand订阅链接：${purple}http://${server_ip}:${nginx_port}/${password}${re}\n"
    $work_dir/qrencode "http://${server_ip}:${nginx_port}/${password}"
    yellow "\n=========================================================================================="
    green "\n\nClash,Mihomo系列订阅链接：${purple}https://sublink.eooce.com/clash?config=http://${server_ip}:${nginx_port}/${password}${re}\n"
    $work_dir/qrencode "https://sublink.eooce.com/clash?config=http://${server_ip}:${nginx_port}/${password}"
    yellow "\n=========================================================================================="
    green "\n\nSing-box订阅链接：${purple}https://sublink.eooce.com/singbox?config=http://${server_ip}:${nginx_port}/${password}${re}\n"
    $work_dir/qrencode "https://sublink.eooce.com/singbox?config=http://${server_ip}:${nginx_port}/${password}"
    yellow "\n=========================================================================================="
    green "\n\nSurge订阅链接：${purple}https://sublink.eooce.com/surge?config=http://${server_ip}:${nginx_port}/${password}${re}\n"
    $work_dir/qrencode "https://sublink.eooce.com/surge?config=http://${server_ip}:${nginx_port}/${password}"
    yellow "\n==========================================================================================\n"
}

# nginx订阅配置（共存：只写自己的片段，不改主配置、不停服务）
add_nginx_conf() {
    if ! command_exists nginx; then
        red "nginx未安装,无法配置订阅服务"
        return 1
    fi

    local config_dir owner fragment content port password_now dedicated=1
    if ! config_dir="$(sb_nginx_server_dir)"; then
        red "无法从 ${SB_NGINX_CONF} 推导 nginx 的 server 片段目录。"
        yellow "请确认 nginx.conf 中存在 include /etc/nginx/{conf.d,http.d}/*.conf 之类的 server 片段目录。"
        return 1
    fi
    mkdir -p "$config_dir" || return 1
    owner="$(sb_nginx_owner)"
    fragment="${config_dir}/${SB_FRAGMENT_NAME}"

    port="${nginx_port:-}"
    [[ -n "$port" ]] || port="$(cat "${work_dir}/nginx-port" 2>/dev/null)"
    [[ -n "$port" ]] || port="$(sb_marker_get "$fragment" listen_port)"
    if [[ -z "$port" ]]; then
        port="$(sb_pick_free_port "$config_dir" "${vless_port:-0}" "${tuic_port:-0}" "${hy2_port:-0}")" || {
            red "找不到可用的订阅端口"
            return 1
        }
    fi
    password_now="${password:-}"
    [[ -n "$password_now" ]] || password_now="$(sb_marker_get "$fragment" sub_path)"
    if [[ -z "$password_now" ]]; then
        password_now="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)"
    fi

    # C5 端口独占：站点常用端口与已被其他 server 占用的端口默认拒绝
    if [[ "${SB_ALLOW_SHARED_PORT:-0}" == "1" ]]; then
        dedicated=0
        yellow "已显式允许共享端口（SB_ALLOW_SHARED_PORT=1）：Nginx-X 的仅域名访问会自动避让本端口。"
    else
        if [[ "$port" == "80" || "$port" == "443" ]]; then
            yellow "订阅端口 ${port} 属于站点常用端口，自动改用独立端口。"
            port="$(sb_pick_free_port "$config_dir" "${vless_port:-0}" "${tuic_port:-0}" "${hy2_port:-0}")" || {
                red "找不到可用的订阅端口"
                return 1
            }
        fi
        if sb_port_in_nginx "$config_dir" "$port" "$fragment"; then
            yellow "端口 ${port} 已被同一 nginx 的其他 server 占用（可能来自 Nginx-X），自动改用独立端口。"
            port="$(sb_pick_free_port "$config_dir" "${vless_port:-0}" "${tuic_port:-0}" "${hy2_port:-0}")" || {
                red "找不到可用的订阅端口"
                return 1
            }
        fi
    fi
    nginx_port="$port"
    printf '%s\n' "$port" > "${work_dir}/nginx-port" 2>/dev/null || true
    if command -v allow_port >/dev/null 2>&1; then
        allow_port "$port/tcp" > /dev/null 2>&1
    fi

    if ! sb_nginx_ensure_include "$config_dir" "$owner"; then
        return 1
    fi

    # 片段先于 get_info 生效：确保被 alias 的订阅文件存在，避免短暂 404
    [[ -f "${work_dir}/sub.txt" ]] || : > "${work_dir}/sub.txt"

    content="$(mktemp /tmp/sb-nginx-frag-XXXXXX)" || return 1
    if ! sb_render_fragment "$port" "$password_now" "$dedicated" > "$content"; then
        rm -f "$content"
        return 1
    fi
    if ! sb_nginx_apply "$fragment" "$content"; then
        rm -f "$content"
        red "订阅配置未生效（已回滚，其他站点不受影响）"
        return 1
    fi
    rm -f "$content"
    green "nginx订阅配置已加载（管理方: $(sb_nginx_owner_label "$owner")，片段: ${fragment}，端口: ${port}）"
    return 0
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

    local status=$(check_service "$service_name" 2>/dev/null)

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
start_nginx()    { manage_service "nginx" "start"; }
restart_nginx()  { manage_service "nginx" "restart"; }

# 卸载 sing-box（交互式；按共存契约 C6 默认保留 nginx）
uninstall_singbox() {
    reading "确定要卸载 sing-box 吗? (y/n): " choice
    case "${choice}" in
        y|Y)
            yellow "正在卸载 sing-box"
            local frag owner
            frag="$(sb_sub_fragment 2>/dev/null || true)"
            owner="$(sb_nginx_owner)"
            # 先停用自己的订阅片段：只删片段 + reload，绝不停 nginx 服务
            if [[ -n "$frag" && -f "$frag" ]]; then
                if sb_nginx_apply "$frag" "" remove; then
                    green "已停用订阅片段：${frag}"
                else
                    yellow "订阅片段停用失败，请手工检查：${frag}"
                fi
            fi
            if command_exists rc-service; then
                rc-service sing-box stop; rc-service argo stop
                rm -f /etc/init.d/sing-box /etc/init.d/argo
                rc-update del sing-box default; rc-update del argo default
            else
                systemctl stop "${server_name}"; systemctl stop argo
                systemctl disable "${server_name}"; systemctl disable argo
                systemctl daemon-reload || true
            fi
            rm -rf "${work_dir}" || true
            rm -f /etc/systemd/system/sing-box.service /etc/systemd/system/argo.service

            if command_exists nginx; then
                reading "\n是否卸载 Nginx？${green}(回车保留；输入 ${yellow}y${re} ${green}卸载，Nginx-X 管理的 nginx 会被拒绝)${re} (y/n): " choice
                case "${choice}" in
                    y|Y)
                        if [[ "$owner" == "sb" ]]; then
                            manage_packages uninstall nginx
                        else
                            red "\nnginx 由 $(sb_nginx_owner_label "$owner")，按共存契约拒绝在此卸载。"
                            yellow "如需卸载，请使用对应管理工具（例如 Nginx-X 的卸载菜单）。\n"
                        fi
                        ;;
                    *) yellow "\n已保留 Nginx（网站继续服务）\n" ;;
                esac
            else
                yellow "Nginx 未安装，跳过。"
            fi
            green "\nsing-box 卸载成功（Nginx 与网站配置按共存契约保留）\n\n" && exit 0
            ;;
        *) purple "已取消卸载操作\n\n" ;;
    esac
}

# 创建快捷指令
# 创建快捷指令：优先固化本脚本副本，保证已打上的补丁在 `sb` 下真正生效；
# 仅当从管道/临时 fd 运行时才回退到上游 URL（fork 场景这是常见的"改了没生效"陷阱）。
create_shortcut() {
    local self="" copied=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" && -r "${BASH_SOURCE[0]}" ]]; then
        self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
    fi
    case "$self" in
        /dev/fd/*|/proc/*/fd/*|/dev/null) self="" ;;
    esac
    if [[ -n "$self" ]] && cp -f "$self" "$work_dir/sing-box.sh" 2>/dev/null; then
        chmod 700 "$work_dir/sing-box.sh" 2>/dev/null || true
        copied="$work_dir/sing-box.sh"
    fi
    if [[ -n "$copied" ]]; then
        cat > "$work_dir/sb.sh" <<EOF
#!/usr/bin/env bash
exec bash "$copied" "\$@"
EOF
    else
        cat > "$work_dir/sb.sh" << 'EOF'
#!/usr/bin/env bash
bash <(curl -Ls https://raw.githubusercontent.com/eooce/sing-box/main/sing-box.sh) "$1"
EOF
    fi
    chmod +x "$work_dir/sb.sh"
    ln -sf "$work_dir/sb.sh" /usr/bin/sb
    [ -s /usr/bin/sb ] && green "\n快捷指令 sb 创建成功\n" || red "\n快捷指令创建失败\n"
}

# 适配alpine
change_hosts() {
    sh -c 'echo "0 0" > /proc/sys/net/ipv4/ping_group_range'
    sed -i '1s/.*/127.0.0.1   localhost/' /etc/hosts
    sed -i '2s/.*/::1         localhost/' /etc/hosts
}

# 非交互静默安装（-i 参数）
auto_install() {
    check_singbox &>/dev/null
    if [ $? -eq 0 ]; then
        yellow "sing-box 已经安装，跳过安装流程。"
        yellow "如需重新应用 nginx 订阅配置（升级/修复脚本后），请执行：sb -n（或菜单 7 → 2）"
        exit 0
    fi

    green "开始无交互式安装 sing-box..."
    manage_packages install nginx jq tar openssl lsof coreutils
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
    # 先落订阅片段（可能因端口冲突改端口），再生成订阅链接，避免链接用旧端口
    add_nginx_conf
    get_info
    create_shortcut
    green "\nsing-box 安装完成\n"
}

# 无交互静默卸载（-u 参数）：按共存契约 C6 保留 nginx 与网站配置
auto_uninstall() {
    green "开始无交互式卸载sing-box..."

    local frag
    frag="$(sb_sub_fragment 2>/dev/null || true)"
    if [[ -n "$frag" && -f "$frag" ]]; then
        if sb_nginx_apply "$frag" "" remove >/dev/null 2>&1; then
            green "已停用订阅片段：${frag}"
        else
            yellow "订阅片段停用失败，请手工检查：${frag}"
        fi
    fi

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

    if command_exists nginx; then
        yellow "已按共存契约保留 Nginx：不卸载 nginx 包、不回滚 nginx.conf，网站继续服务。"
        yellow "如需卸载 Nginx，请使用 Nginx-X 等管理工具的卸载菜单。"
    fi

    green "\nsing-box 已卸载（Nginx 与网站配置保留）\n"
}

# 变更配置
change_config() {
    local singbox_status=$(check_singbox 2>/dev/null)
    local singbox_installed=$?

    if [ $singbox_installed -eq 2 ]; then
        yellow "sing-box 尚未安装！"; sleep 1; menu; return
    fi

    clear; echo ""
    green "=== 修改节点配置 ===\n"
    green "sing-box当前状态: $singbox_status\n"
    green "当前节点IP偏好: ${purple}$(sb_ip_family)${re}\n"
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
                    sed -i 's/\(vless:\/\/[^@]*@[^:]*:\)[0-9]\{1,\}/\1'"$new_port"'/' $client_dir
                    base64 -w0 /etc/sing-box/url.txt > /etc/sing-box/sub.txt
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
                    sed -i 's/\(hysteria2:\/\/[^@]*@[^:]*:\)[0-9]\{1,\}/\1'"$new_port"'/' $client_dir
                    base64 -w0 $client_dir > /etc/sing-box/sub.txt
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
                    sed -i 's/\(tuic:\/\/[^@]*@[^:]*:\)[0-9]\{1,\}/\1'"$new_port"'/' $client_dir
                    base64 -w0 $client_dir > /etc/sing-box/sub.txt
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
            isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' | \
                awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' | sed 's/ /_/g' || echo "$hostname")
            argodomain=$(grep -oE 'https://[[:alnum:]+\.-]+\.trycloudflare\.com' "${work_dir}/argo.log" | sed 's@https://@@')
            VMESS="{ \"v\": \"2\", \"ps\": \"${isp}\", \"add\": \"${CFIP}\", \"port\": \"443\", \"id\": \"${new_uuid}\", \"aid\": \"0\", \"scy\": \"none\", \"net\": \"ws\", \"type\": \"none\", \"host\": \"${argodomain}\", \"path\": \"/vmess-argo?ed=2560\", \"tls\": \"tls\", \"sni\": \"${argodomain}\", \"alpn\": \"\", \"fp\": \"\", \"allowInsecure\": \"false\"}"
            encoded_vmess=$(echo "$VMESS" | base64 -w0)
            sed -i -E '/vmess:\/\//{s@vmess://.*@vmess://'"$encoded_vmess"'@}' $client_dir
            base64 -w0 $client_dir > /etc/sing-box/sub.txt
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
            jq --arg sni "$new_sni" \
               '(.inbounds[] | select(.type == "vless") | .tls.server_name) = $sni |
                (.inbounds[] | select(.type == "vless") | .tls.reality.handshake.server) = $sni' \
               "${conf_dir}/inbounds.json" > "${conf_dir}/inbounds.json.tmp" && mv "${conf_dir}/inbounds.json.tmp" "${conf_dir}/inbounds.json"
            restart_singbox
            sed -i "s/\(vless:\/\/[^\?]*\?\([^\&]*\&\)*sni=\)[^&]*/\1$new_sni/" $client_dir
            base64 -w0 $client_dir > /etc/sing-box/sub.txt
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
            isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' | \
                awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' | sed 's/ /_/g' || echo "$hostname")
            sed -i.bak "/hysteria2:/d" $client_dir
            sed -i "${line_number}i hysteria2://$uuid@$ip:$listen_port?peer=www.bing.com&insecure=1&pinSHA256=${fingerprint}&alpn=h3&obfs=none&mport=$listen_port,$min_port-$max_port#$isp" $client_dir
            base64 -w0 $client_dir > /etc/sing-box/sub.txt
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
            base64 -w0 $client_dir > /etc/sing-box/sub.txt
            green "\n端口跳跃已删除\n"
            ;;
        6) change_cfip ;;
        7)
            sb_node_ip_rewrite ipv4 && check_nodes
            ;;
        8)
            sb_node_ip_rewrite ipv6 && check_nodes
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
    base64 -w0 "$client_file" > "${work_dir}/sub.txt"
    chmod 644 "${work_dir}/sub.txt"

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
    local singbox_installed=$?
    check_singbox &>/dev/null; singbox_installed=$?
    if [ $singbox_installed -eq 2 ]; then
        yellow "sing-box 尚未安装！"; sleep 1; menu; return
    fi

    clear; echo ""
    green "=== 管理节点订阅 ===\n"
    skyblue "------------"
    green "1. 关闭节点订阅（只停片段，不停 nginx）"
    skyblue "------------"
    green "2. 开启节点订阅"
    skyblue "------------"
    green "3. 更换订阅端口"
    skyblue "------------"
    green "4. 重载订阅配置（不重启 nginx）"
    skyblue "------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    reading "请输入选择: " choice
    case "${choice}" in
        1)
            local frag
            frag="$(sb_sub_fragment 2>/dev/null || true)"
            if [[ -z "$frag" ]]; then
                yellow "Nginx is not installed"
            elif [[ ! -f "$frag" ]]; then
                yellow "订阅当前未开启（未找到 ${frag}）"
            elif sb_nginx_apply "$frag" "" remove; then
                green "\n已关闭节点订阅（仅停用片段，nginx 与其余站点继续服务）\n"
            else
                red "关闭订阅失败，已回滚"
            fi
            ;;
        2)
            server_ip=$(get_realip)
            password=$(tr -dc A-Za-z < /dev/urandom | head -c 32)
            nginx_port="$(sb_marker_get "$(sb_sub_fragment 2>/dev/null || true)" listen_port)"
            if ! add_nginx_conf; then
                red "开启订阅失败"
                return 1
            fi
            local link sub_port
            sub_port="$(sb_marker_get "$(sb_sub_fragment 2>/dev/null || true)" listen_port)"
            [ -z "$sub_port" ] && sub_port="$nginx_port"
            if [ "${sub_port:-0}" -eq 80 ] 2>/dev/null; then
                link="http://$server_ip/$password"
            else
                link="http://$server_ip:$sub_port/$password"
            fi
            green "\n已开启节点订阅\n新的节点订阅链接：$link\n"
            ;;
        3)
            local sub_port frag3 dir3
            reading "请输入新的订阅端口(1-65535,直接回车随机生成):" sub_port
            dir3="$(sb_nginx_server_dir 2>/dev/null || true)"
            if [[ -z "$dir3" ]]; then
                yellow "Nginx is not installed"
                return 1
            fi
            if [[ -z "$sub_port" ]]; then
                sub_port="$(sb_pick_free_port "$dir3")" || { red "找不到可用的订阅端口"; return 1; }
            fi
            if ! [[ "$sub_port" =~ ^[0-9]+$ ]] || (( sub_port < 1 || sub_port > 65535 )); then
                red "端口不合法"
                return 1
            fi
            if (( sub_port == 80 || sub_port == 443 )); then
                red "订阅端口需要独占，请勿使用 80/443（站点常用端口）"
                return 1
            fi
            frag3="$dir3/${SB_FRAGMENT_NAME}"
            if sb_port_listening "$sub_port"; then
                red "端口 $sub_port 已被占用"
                return 1
            fi
            if sb_port_in_nginx "$dir3" "$sub_port" "$frag3"; then
                red "端口 $sub_port 已被同一 nginx 的其他 server 配置占用"
                return 1
            fi
            nginx_port="$sub_port"
            if ! add_nginx_conf; then
                red "更换订阅端口失败，已回滚"
                return 1
            fi
            password="$(sb_marker_get "$frag3" sub_path)"
            server_ip=$(get_realip)
            allow_port "$sub_port/tcp" > /dev/null 2>&1
            green "\n订阅端口更换成功\n新的订阅链接为：${purple}http://${server_ip}:${sub_port}/${password}${re}\n"
            ;;
        4)
            if [[ ! -f "$(sb_sub_fragment 2>/dev/null || true)" ]]; then
                yellow "订阅当前未开启，无需重载"
            elif sb_nginx_reload; then
                green "\n订阅配置已重载（nginx 服务未重启，站点无中断）\n"
            else
                red "重载失败，请检查 nginx 状态"
            fi
            ;;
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
                    sed -i '/^command_args=/c\command_args="-c '\''/etc/sing-box/argo tunnel --edge-ip-version auto --config /etc/sing-box/tunnel.yml run 2>&1'\''"' /etc/init.d/argo
                else
                    sed -i '/^ExecStart=/c ExecStart=/bin/sh -c "/etc/sing-box/argo tunnel --edge-ip-version auto --config /etc/sing-box/tunnel.yml run 2>&1"' /etc/systemd/system/argo.service
                fi
                restart_argo; sleep 1; change_argo_domain
            elif [[ $argo_auth =~ ^[A-Z0-9a-z=]{120,250}$ ]]; then
                if command_exists rc-service 2>/dev/null; then
                    sed -i "/^command_args=/c\command_args=\"-c '/etc/sing-box/argo tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token $argo_auth 2>&1'\"" /etc/init.d/argo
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
    content=$(cat "$client_dir")
    vmess_url=$(grep -o 'vmess://[^ ]*' "$client_dir")
    vmess_prefix="vmess://"
    encoded_vmess="${vmess_url#"$vmess_prefix"}"
    decoded_vmess=$(echo "$encoded_vmess" | base64 --decode)
    updated_vmess=$(echo "$decoded_vmess" | jq --arg new_domain "$ArgoDomain" '.host = $new_domain | .sni = $new_domain')
    encoded_updated_vmess=$(echo "$updated_vmess" | base64 | tr -d '\n')
    new_vmess_url="${vmess_prefix}${encoded_updated_vmess}"
    new_content=$(echo "$content" | sed "s|$vmess_url|$new_vmess_url|")
    echo "$new_content" > "$client_dir"
    base64 -w0 ${work_dir}/url.txt > ${work_dir}/sub.txt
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

    local frag_n
    frag_n="$(sb_sub_fragment 2>/dev/null || true)"
    if [[ -n "$frag_n" && -f "$frag_n" ]]; then
        # C3：元数据即真相；旧版无标记片段才回落到 sed 反解
        lujing="$(sb_marker_get "$frag_n" sub_path)"
        sub_port="$(sb_marker_get "$frag_n" listen_port)"
        [[ -n "$lujing" ]] || lujing="$(sed -n 's|.*location = /\([^ ]*\).*|\1|p' "$frag_n")"
        [[ -n "$sub_port" ]] || sub_port="$(sed -n 's/^[[:space:]]*listen \([0-9]\+\);/\1/p' "$frag_n" | head -1)"
    fi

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
    decoded_json=$(printf '%s' "$encoded_part" | base64 --decode 2>/dev/null)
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

    new_encoded_part=$(printf '%s' "$updated_json" | base64 -w0)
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

    # 重新生成订阅
    base64 -w0 "${work_dir}/url.txt" > "${work_dir}/sub.txt"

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

    proto=$(echo "$proxy_url" | grep -oP '^[a-zA-Z0-9]+(?=://)')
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
    isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' \
        | awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' \
        | sed 's/ /_/g' || echo "Socks5")

    local url_line="socks://$(printf '%s' "${sk_user}:${sk_pass}" | base64 -w0)@${server_ip}:${sk_port}#${isp}"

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
    isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' \
        | awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' \
        | sed 's/ /_/g' || echo "AnyTLS")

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
    ss_key=$(dd if=/dev/urandom bs=1 count=${key_len} 2>/dev/null | base64 -w0)
    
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
    isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' \
        | awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' \
        | sed 's/ /_/g' || echo "SS2022")

    local ss_userinfo
    ss_userinfo=$(printf '%s:%s' "${ss_method}" "${ss_key}" | base64 -w0)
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
    nginx_status=$(check_nginx 2>/dev/null)
    argo_status=$(check_argo 2>/dev/null)
    local nginx_owner_label nginx_frag_hint="" nginx_frag=""
    nginx_owner_label="$(sb_nginx_owner_label "$(sb_nginx_owner)")"
    if nginx_frag="$(sb_sub_fragment 2>/dev/null)"; then :; else nginx_frag=""; fi
    if [[ -n "$nginx_frag" && -f "$nginx_frag" ]]; then
        nginx_frag_hint="，订阅端口 $(sb_marker_get "$nginx_frag" listen_port)"
    fi

    clear; echo ""
    green "Telegram群组: ${purple}https://t.me/eooceu${re}"
    green "YouTube频道: ${purple}https://youtube.com/@eooce${re}"
    green "Github地址: ${purple}https://github.com/eooce/sing-box${re}\n"
    purple "=== 老王sing-box四合一安装脚本 ===\n"
    purple "---Argo 状态: ${argo_status}"
    purple "--Nginx 状态: ${nginx_status}（管理方: ${nginx_owner_label}${nginx_frag_hint}）"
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
    --node-ip)
        sb_node_ip_rewrite "${2:-ipv4}"
        exit $?
        ;;
    --ipv4)
        sb_node_ip_rewrite ipv4
        exit $?
        ;;
    --ipv6)
        sb_node_ip_rewrite ipv6
        exit $?
        ;;
    -s | --self-check)
        sb_self_check
        exit $?
        ;;
    -n | --reapply-nginx)
        # 已安装机器升级/修复脚本后，重新应用订阅片段（幂等，可反复执行）
        command_exists nginx || { red "nginx 未安装，无法应用订阅配置"; exit 1; }
        local_reapply_frag="$(sb_sub_fragment 2>/dev/null || true)"
        if [[ -z "$local_reapply_frag" ]]; then
            red "无法从 ${SB_NGINX_CONF} 推导 server 片段目录"
            exit 1
        fi
        nginx_port="$(sb_marker_get "$local_reapply_frag" listen_port)"
        password="$(sb_marker_get "$local_reapply_frag" sub_path)"
        add_nginx_conf || exit 1
        green "订阅配置已重新应用（片段：$(sb_sub_fragment)）"
        if [[ -f "${work_dir}/url.txt" ]]; then
            check_nodes
        else
            yellow "未找到节点信息文件，可用 sb -c 查看订阅链接"
        fi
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
        green "  -s, --self-check  只读自检（nginx 归属/片段目录/互斥方式/订阅端口）"
        green "  --node-ip <ipv4|ipv6>  切换节点IP并重建订阅（默认 ipv4）"
        green "  -n, --reapply-nginx  重新应用 nginx 订阅配置（升级/修复后幂等执行）"
        green "  -c, --check       查看节点信息和订阅链接"
        green "  -r, --restart     重新获取argo临时隧道并更新到订阅"
        green "  -u, --uninstall   无交互卸载sing-box（保留 nginx 与网站配置)"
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
                    else
                        manage_packages install nginx jq tar openssl lsof coreutils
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
                        add_nginx_conf
                        get_info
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
