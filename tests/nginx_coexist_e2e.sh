#!/usr/bin/env bash
# 端到端执行 sing-box.sh 的 nginx 共存层（Git Bash + 仿真 nginx/ss/flock/systemctl）。
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)/sing-box.sh"
export PATH="$HERE/fakebin:$PATH"
chmod +x "$HERE"/fakebin/* 2>/dev/null || true

FAILED=0
CASE_BASELINE=${FAILED}
CASE="init"
LAST_OUT=""
LAST_RC=0
ROOT=""
SB_PID=""
SCRIPT=""

CASE_BASELINE=0
fail() { echo "  FAIL [$CASE] $*" >&2; FAILED=1; }
case_ok() { [[ ${FAILED} -eq ${CASE_BASELINE:-0} ]] && echo "  ok   $1"; }

cleanup_root() {
    [[ -n "$SB_PID" ]] && kill "$SB_PID" 2>/dev/null
    [[ -n "$ROOT" ]] && rm -rf "$ROOT"
}
trap cleanup_root EXIT

setup() {
    cleanup_root
    ROOT="$(mktemp -d)"
    export SBX_ROOT="$ROOT"
    mkdir -p "$ROOT/conf.d" "$ROOT/work"
    cat > "$ROOT/nginx.conf" <<EOF
user nginx;
worker_processes auto;
pid $ROOT/nginx.pid;

events { worker_connections 1024; }

http {
    access_log off;
    error_log $ROOT/error.log;
    include $ROOT/conf.d/*.conf;
}
EOF
    : > "$ROOT/error.log"
    sleep 600 &
    SB_PID=$!
    echo "$SB_PID" > "$ROOT/nginx.pid"
    printf 'vless://fake-uuid@example.com:443?type=tcp#node\n' > "$ROOT/work/url.txt"
    SCRIPT="$ROOT/sb-under-test.sh"
    sed -e 's|^work_dir="/etc/sing-box"$|work_dir="${SBX_ROOT:?}/work"|' \
        -e 's|if command -v allow_port >/dev/null 2>&1; then|if false; then  # harness: skip firewall|' \
        -e 's|/usr/bin/sb|${SBX_ROOT:?}/sb-link|g' \
        -e 's|^\[\[ \$EUID -ne 0 \]\].*exit 1$|: # harness: skip root check|' \
        "$SRC" > "$SCRIPT" || { echo "无法生成测试副本" >&2; exit 1; }
    export SB_NGINX_CONF="$ROOT/nginx.conf"
}

run_sb() {
    LAST_OUT="$(bash "$SCRIPT" "$@" 2>&1)"
    LAST_RC=$?
    return 0
}

frag_port() { sed -n 's/^# listen_port=//p' "$ROOT/conf.d/sing-box.conf" 2>/dev/null | head -n 1; }

echo "== 语法检查 =="
if bash -n "$SRC"; then ok "bash -n sing-box.sh"; else fail "bash -n sing-box.sh"; fi

# ---------------------------------------------------------------- case 1
CASE_BASELINE=${FAILED}
CASE="1 自检（修复前此处会报 master 未运行）"
echo "== $CASE =="
setup
run_sb -s
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -eq 0 ]] || fail "自检退出码 $LAST_RC"
grep -q 'nginx master' <<<"$LAST_OUT" || fail "缺少 master 行"
grep -q '运行中' <<<"$LAST_OUT" || fail "master 未被识别（分号解析 bug 未修复）"
grep -q '目录已被 include' <<<"$LAST_OUT" || fail "缺少 include 判定"
grep -q 'yes' <<<"$LAST_OUT" || fail "include 未判定为 yes"
grep -q 'flock --close' <<<"$LAST_OUT" || fail "未识别 --close 互斥方式"
grep -q '订阅片段 .*未启用\|未启用' <<<"$LAST_OUT" || fail "首跑不应有片段"
case_ok "自检识别 master/片段目录/互斥方式（分号解析修复生效）"

# ---------------------------------------------------------------- case 2
CASE_BASELINE=${FAILED}
CASE="2 重新应用（-n）"
echo "== $CASE =="
before_conf="$(sha256sum "$ROOT/nginx.conf" | awk '{print $1}')"
run_sb -n
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -eq 0 ]] || fail "-n 退出码 $LAST_RC"
grep -q '# managed_by=sing-box' "$ROOT/conf.d/sing-box.conf" || fail "片段未写入或缺少标记"
grep -q '^# listen_port=' "$ROOT/conf.d/sing-box.conf" || fail "缺少 listen_port 标记"
grep -q '^# sub_path=' "$ROOT/conf.d/sing-box.conf" || fail "缺少 sub_path 标记"
PORT1="$(frag_port)"
[[ -n "$PORT1" ]] || fail "解析不到片段端口"
[[ "$(cat "$ROOT/reload.count" 2>/dev/null)" == "1" ]] || fail "未走 nginx -s reload（count=$(cat "$ROOT/reload.count" 2>/dev/null)）"
[[ "$(cat "$ROOT/listening" 2>/dev/null)" == "$PORT1" ]] || fail "端口未进入监听状态"
[[ "$(sha256sum "$ROOT/nginx.conf" | awk '{print $1}')" == "$before_conf" ]] || fail "主配置被改写（违反 C1）"
grep -q 'start nginx' "$ROOT/systemctl.log" 2>/dev/null && fail "错误地走了 systemctl start nginx 分支"
[[ -f "$ROOT/flock.child" ]] || fail "未走 flock --close 子进程路径（函数导出可能失败）"
grep -q 'listen \[::\]' "$ROOT/conf.d/sing-box.conf" && fail "无 IPv6 能力时仍生成 [::] 监听"
case_ok "片段/端口/主配置不变/未误用 systemctl 均符合预期"

# ---------------------------------------------------------------- case 3
CASE_BASELINE=${FAILED}
CASE="3 幂等重跑"
echo "== $CASE =="
run_sb -n
[[ $LAST_RC -eq 0 ]] || fail "第二次 -n 退出码 $LAST_RC"
[[ "$(cat "$ROOT/reload.count")" == "2" ]] || fail "第二次未 reload"
PORT2="$(frag_port)"
[[ "$PORT1" == "$PORT2" ]] || fail "端口被无谓改动：$PORT1 -> $PORT2"
case_ok "重复执行稳定"

# ---------------------------------------------------------------- case 4
CASE_BASELINE=${FAILED}
CASE="4 应用后自检"
echo "== $CASE =="
run_sb -s
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
grep -q '订阅端口.*监听中' <<<"$LAST_OUT" || fail "自检未报告端口监听中"
grep -q '端口独占.*yes' <<<"$LAST_OUT" || fail "自检端口独占判定错误"
grep -q '运行中' <<<"$LAST_OUT" || fail "自检 master 状态错误"
case_ok "应用后自检：端口监听中 + 端口独占"

# ---------------------------------------------------------------- case 5
CASE_BASELINE=${FAILED}
CASE="5 历史 bind 失败不误伤（日志基线）"
echo "== $CASE =="
printf 'bind() to 0.0.0.0:1 failed (98: Address already in use)\n' >> "$ROOT/error.log"
run_sb -n
[[ $LAST_RC -eq 0 ]] || fail "历史日志被误判：$LAST_OUT"
case_ok "仅扫描本次新增日志"

# ---------------------------------------------------------------- case 6
CASE_BASELINE=${FAILED}
CASE="6 bind 失败（端口已监听但日志有错）→ 回滚"
echo "== $CASE =="
echo bind_fail > "$ROOT/mode"
run_sb -n
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -ne 0 ]] || fail "bind 失败未导致回滚"
grep -q '已恢复本篇片段' <<<"$LAST_OUT" || fail "缺少回滚提示"
[[ -f "$ROOT/conf.d/sing-box.conf" ]] || fail "回滚把片段删掉了"
[[ "$(frag_port)" == "$PORT1" ]] || fail "回滚后端口标记改变"
rm -f "$ROOT/mode"
case_ok "按端口精确匹配并回滚自身"

# ---------------------------------------------------------------- case 7
CASE_BASELINE=${FAILED}
CASE="7 nginx -t 失败 → 回滚且不影响其他配置"
echo "== $CASE =="
echo t_fail > "$ROOT/mode"
run_sb -n
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -ne 0 ]] || fail "校验失败未返回非零"
grep -q 'nginx 配置校验失败' <<<"$LAST_OUT" || fail "缺少校验失败提示"
[[ -f "$ROOT/conf.d/sing-box.conf" ]] || fail "片段被删除"
rm -f "$ROOT/mode"
case_ok "校验失败只回滚自己"

# ---------------------------------------------------------------- case 8
CASE_BASELINE=${FAILED}
CASE="8 端口被其他 server 占用 → 自动换端口"
echo "== $CASE =="
cat > "$ROOT/conf.d/other.conf" <<EOF
# managed_by=Nginx-X
server { listen $PORT1; server_name other.example; location / { return 404; } }
EOF
run_sb -n
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -eq 0 ]] || fail "换端口流程失败"
PORT3="$(frag_port)"
[[ "$PORT3" != "$PORT1" ]] || fail "端口冲突未切换"
[[ -f "$ROOT/conf.d/other.conf" ]] || fail "他人配置被误删"
grep -q "换端口\|已被同一 nginx" <<<"$LAST_OUT" || fail "缺少换端口提示"
rm -f "$ROOT/conf.d/other.conf"
case_ok "端口独占生效：$PORT1 -> $PORT3"

# ---------------------------------------------------------------- case 9
CASE_BASELINE=${FAILED}
CASE="9 已安装机器执行 -i（应提示 sb -n 而不是静默退出）"
echo "== $CASE =="
touch "$ROOT/work/sing-box"
run_sb -i
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -eq 0 ]] || fail "-i 退出码 $LAST_RC"
grep -q 'sb -n' <<<"$LAST_OUT" || fail "缺少重新应用提示"
case_ok "提示升级后必须 sb -n"

# ---------------------------------------------------------------- case 10
CASE_BASELINE=${FAILED}
CASE="10 卸载（-u）保留 nginx 与主配置"
echo "== $CASE =="
conf_before="$(sha256sum "$ROOT/nginx.conf" | awk '{print $1}')"
reload_before="$(cat "$ROOT/reload.count")"
run_sb -u
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ ! -e "$ROOT/conf.d/sing-box.conf" ]] || fail "卸载未移除片段"
[[ -f "$ROOT/nginx.conf" ]] || fail "主配置被删除"
[[ "$(sha256sum "$ROOT/nginx.conf" | awk '{print $1}')" == "$conf_before" ]] || fail "主配置被改写"
[[ "$(cat "$ROOT/reload.count")" -gt "$reload_before" ]] || fail "卸载未触发 reload"
[[ -f "$ROOT/nginx.pid" ]] || fail "nginx 主进程标记被破坏"
grep -q '不卸载 nginx' <<<"$LAST_OUT" || fail "缺少共存契约提示"
grep -q 'uninstall nginx' "$ROOT/systemctl.log" 2>/dev/null && fail "错误地卸载了 nginx"
case_ok "卸载只删片段、保留 nginx 与主配置"

# ---------------------------------------------------------------- case 11
CASE_BASELINE=${FAILED}
CASE="11 默认节点IP家族为 IPv4"
echo "== $CASE =="
setup
unset SBX_IPV4 SBX_IPV6 SBX_ORG4 SBX_ORG6
run_sb -s
grep -q '节点IP' <<<"$LAST_OUT" || fail "自检缺少节点IP行"
grep -q 'ipv4' <<<"$LAST_OUT" || fail "默认家族不是 ipv4"
grep -q '203.0.113.7' <<<"$LAST_OUT" || fail "默认未解析到 IPv4"
case_ok "默认 ipv4（203.0.113.7）"

# ---------------------------------------------------------------- case 12
CASE_BASELINE=${FAILED}
CASE="12 显式偏好 ipv6"
echo "== $CASE =="
setup
printf 'ipv6\n' > "$ROOT/work/ip-family"
run_sb -s
grep -q 'ipv6' <<<"$LAST_OUT" || fail "未按偏好使用 ipv6"
grep -qF '[2001:db8::42]' <<<"$LAST_OUT" || fail "IPv6 未按方括号输出"
case_ok "偏好 ipv6 生效且带方括号"

# ---------------------------------------------------------------- case 13
CASE_BASELINE=${FAILED}
CASE="13 IPv4 为 WARP 时回退 IPv6"
echo "== $CASE =="
setup
export SBX_ORG4='AS13335 Cloudflare, Inc.'
run_sb -s
grep -q 'ipv6' <<<"$LAST_OUT" || fail "WARP v4 未回退 v6"
grep -qF '[2001:db8::42]' <<<"$LAST_OUT" || fail "回退的 IPv6 格式错误"
unset SBX_ORG4
case_ok "WARP IPv4 自动回退 IPv6"

# ---------------------------------------------------------------- case 14
CASE_BASELINE=${FAILED}
CASE="14 --node-ip ipv4 转换并重建订阅"
echo "== $CASE =="
setup
cat > "$ROOT/work/url.txt" <<'EOF'
vless://uuid@[2001:db8::42]:443?encryption=none&security=reality#n
hysteria2://uuid@[2001:db8::42]:8443/?sni=b#n
tuic://uuid:uuid@[2001:db8::42]:8444?x=1#n
EOF
# shellcheck disable=SC2034
cp "$ROOT/work/url.txt" "$ROOT/url.before"
run_sb --node-ip ipv4
printf '%s\n' "$LAST_OUT" | sed 's/^/    /'
[[ $LAST_RC -eq 0 ]] || fail "--node-ip ipv4 退出码 $LAST_RC"
grep -q '203.0.113.7' "$ROOT/work/url.txt" || fail "链接未改成 IPv4"
grep -q '@\[' "$ROOT/work/url.txt" && fail "仍残留方括号 IPv6"
grep -qF '203.0.113.7' <<<"$(base64 -d "$ROOT/work/sub.txt")" || fail "sub.txt 未重建"
[[ "$(cat "$ROOT/work/ip-family")" == "ipv4" ]] || fail "未记录 ipv4 偏好"
case_ok "IPv6→IPv4 转换 + 订阅重建 + 偏好持久化"

# ---------------------------------------------------------------- case 15
CASE_BASELINE=${FAILED}
CASE="15 --node-ip ipv6 反向转换"
echo "== $CASE =="
setup
cat > "$ROOT/work/url.txt" <<'EOF'
vless://uuid@198.51.100.9:443?encryption=none#n
hysteria2://uuid@198.51.100.9:8443/?sni=b#n
EOF
run_sb --node-ip ipv6
[[ $LAST_RC -eq 0 ]] || fail "--node-ip ipv6 退出码 $LAST_RC"
grep -qF '@[2001:db8::42]' "$ROOT/work/url.txt" || fail "未转成方括号 IPv6"
grep -qF '@[2001:db8::42]' <<<"$(base64 -d "$ROOT/work/sub.txt")" || fail "sub.txt 未重建"
[[ "$(cat "$ROOT/work/ip-family")" == "ipv6" ]] || fail "未记录 ipv6 偏好"
case_ok "IPv4→IPv6 转换 + 订阅重建"

# ---------------------------------------------------------------- case 16
CASE_BASELINE=${FAILED}
CASE="16 重复切换幂等 + WARP 拒绝"
echo "== $CASE =="
setup
cat > "$ROOT/work/url.txt" <<'EOF'
vless://uuid@203.0.113.7:443?encryption=none#n
EOF
run_sb --node-ip ipv4
[[ $LAST_RC -eq 0 ]] || fail "已是 ipv4 时不应失败"
grep -q '无需切换' <<<"$LAST_OUT" || fail "缺少幂等提示"
export SBX_ORG4='AS13335 Cloudflare, Inc.'
cat > "$ROOT/work/url.txt" <<'EOF'
vless://uuid@[2001:db8::42]:443?encryption=none#n
EOF
run_sb --node-ip ipv4
[[ $LAST_RC -ne 0 ]] || fail "WARP v4 仍被接受"
grep -q 'warp ip' <<<"$LAST_OUT" || fail "缺少 WARP 拒绝提示"
grep -qF '@[2001:db8::42]' "$ROOT/work/url.txt" || fail "拒绝时不应改动链接"
unset SBX_ORG4
case_ok "幂等与 WARP 拒绝均正确"

echo
if [[ $FAILED -eq 0 ]]; then
    echo "RESULT: ALL CASES PASSED"
else
    echo "RESULT: FAILURES PRESENT"
    exit 1
fi
