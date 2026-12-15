#!/usr/bin/env bash
# =============================================================================
# deploy.sh —— frp 纯中转一键部署（在 VPS 上运行）
#
#   架构：被访问端 TARGET ──TLS──► VPS（frps）◄──TLS── 访问端 VISITOR
#         两端客户端都只主动连接 VPS，流量全部经 VPS 中转（STCP），
#         不打洞、不做 P2P（不使用 XTCP），两端都不需要公网 IP 或端口映射。
#         VPS 只开放 frps 服务端口（及可选的 WebUI），不对公网暴露被转发的服务。
#
#   程序来源：frp 全部在线从 GitHub 官方 Releases（github.com/fatedier/frp）获取，
#         并用官方 frp_sha256_checksums.txt 校验 SHA256：
#           · 服务端 frps：由本脚本在 VPS 上下载
#           · 客户端 frpc：由导出的安装脚本在两端电脑上下载（与服务端同版本）
#
#   适用系统：Debian 11 / 12 / 13、Ubuntu 20.04 及以上；amd64 / arm64；systemd
#   运行方式（root，交互式终端）：
#       bash deploy.sh               交互式部署（再次运行即重新部署）
#       bash deploy.sh --uninstall   卸载本脚本部署的 frps
#       bash deploy.sh --self-test   只在临时目录生成配置并自检，不修改系统
#       bash deploy.sh --help
#
#   原则：不执行 apt upgrade；不修改 SSH；本机 UFW 已启用时只放行 frps 的端口；
#         密钥只写入本机与导出目录。
# =============================================================================

# 导出目录为 /root/<节点名称>（填写节点名称后设置）；目录内的标记文件表示由本脚本创建，重新部署时可以覆盖
EXPORT_ROOT=""
EXPORT_MARK=.frp-deploy-export
LOCK_FILE=/run/lock/frp-relay-deploy.lock
# 本脚本添加的 UFW 规则带此注释，重新部署与卸载时按它删除
UFW_TAG=frp-deploy
GH_REPO=https://github.com/fatedier/frp
GH_API=https://api.github.com/repos/fatedier/frp
FRP_MIN_VERSION=0.52.0
UNIT_DESC='frp server (deploy.sh)'
# 客户端安装脚本会用到的官方安装包（写入其 SHA256，供客户端下载后校验）
CLIENT_ASSETS=(windows_amd64.zip windows_arm64.zip linux_amd64.tar.gz linux_arm64.tar.gz linux_arm_hf.tar.gz linux_arm.tar.gz)

# bash 5.2 起 ${var//pat/rep} 中的 & 有特殊含义，关闭以免替换出错
shopt -u patsub_replacement 2>/dev/null || true

# ---------------------------------------------------------------- 全局状态 ----
WORK=""; PHASE='初始化'; EXPORTED=0
ARCH=""; OS_NAME=""; SERVER_IP=""; LABEL=""; EXISTING=0
FRP_VERSION=""
FRPS_PORT=0; FRP_WEB=0; FRP_WEB_PORT=0; FRP_WEB_USER=""; FRP_WEB_PASSWORD=""
FRP_TARGET_PORT=0; FRP_VISITOR_PORT=0; FRP_CERT_DAYS=3650
FRP_TOKEN=""; FRP_STCP_KEY=""; KEYS_DESC='随机生成'
UFW_OPENED=""
declare -A CLIENT_SHA=()
APT_OPTS=(-q -o DPkg::Lock::Timeout=600 -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
CURL_OPTS=(-fL --retry 3 --retry-delay 2 --connect-timeout 15 --proto '=https' --proto-redir '=https' -A 'frp-relay-deploy')

# ----------------------------------------------------------------- 输出交互 ----
# 输出风格：[信息] 蓝、[完成] 绿、[注意] 黄、[错误] 红；「==> 标题」为步骤；「? 」开头为需要输入
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
LINE='------------------------------------------------------------'
banner() { printf '\n%s%s==\n   %s\n%s==%s\n' "$BOLD" "${LINE//-/=}" "$*" "${LINE//-/=}" "$NC"; }
step()  { printf '\n%s==> %s%s\n' "$BLUE$BOLD" "$*" "$NC"; }
sub()   { printf '\n  %s：\n' "$*"; }
# hint 文本：步骤内的说明（缩进两格，不带标签）
hint()  { printf '  %s\n' "$*"; }
note()  { printf '%s %s\n' "${BLUE}[信息]${NC}" "$*"; }
# 摘要框：frame_open 标题 [颜色]、frame_close [颜色]
frame_open()  { printf '\n%s==================== %s ====================%s\n' "${2:-$BOLD}" "$1" "$NC"; }
frame_close() { printf '%s==================================================%s\n' "${1:-$BOLD}" "$NC"; }
recommend() {
    local l
    printf '%s %s\n' "${BLUE}[推荐]${NC}" "$1"; shift
    for l in "$@"; do printf '       %s\n' "$l"; done
}
ok()    { printf '%s %s\n' "${GREEN}[完成]${NC}" "$*"; }
warn()  { printf '%s %s\n' "${YELLOW}[注意]${NC}" "$*" >&2; }
die()   { printf '%s %s\n' "${RED}[错误]${NC}" "$*" >&2; exit 1; }

read_q() {
    local __dest=$1 __prompt=$2
    IFS= read -r -p "$BOLD?$NC ${__prompt}" "$__dest" || die '输入已中断。'
}

ask() {
    local __dest=$1 __prompt=$2 __default=${3-} __reply
    if [[ -n $__default ]]; then
        read_q __reply "$__prompt [默认: $__default]: "
    else
        read_q __reply "$__prompt: "
    fi
    printf -v "$__dest" '%s' "${__reply:-$__default}"
}

yesno() {
    local __prompt=$1 __default=${2:-n} __reply
    while :; do
        if [[ $__default == y ]]; then
            read_q __reply "$__prompt [Y/n]: "
        else
            read_q __reply "$__prompt [y/N]: "
        fi
        case ${__reply:-$__default} in
            y|Y|yes|YES|是) return 0 ;;
            n|N|no|NO|否) return 1 ;;
            *) warn '请输入 y 或 n' ;;
        esac
    done
}

ask_int() {
    local __dest=$1 __prompt=$2 __default=$3 __min=$4 __max=$5 __value
    while :; do
        ask __value "$__prompt" "$__default"
        if [[ $__value =~ ^[0-9]{1,8}$ ]] && (( 10#$__value >= __min && 10#$__value <= __max )); then
            printf -v "$__dest" '%s' "$((10#$__value))"
            return 0
        fi
        warn "请输入 ${__min}～${__max} 之间的整数"
    done
}

ask_secret() {
    local __dest=$1 __label=$2 __v
    while :; do
        read_q __v "$__label（留空自动生成，或输入至少 16 个字符）: "
        if [[ -z $__v ]]; then
            __v=$(openssl rand -hex 32)
            note '已生成。'
            break
        fi
        if (( ${#__v} < 16 )) || [[ $__v =~ [[:cntrl:][:space:]] ]]; then
            warn '至少 16 个字符，且不能包含空格或控制字符。'
            continue
        fi
        break
    done
    printf -v "$__dest" '%s' "$__v"
}

ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" == "$2" ]]; }

# client_name TARGET|VISITOR：客户端的 Windows 计划任务与 Linux 服务名称（两者相同）；
# 多台 VPS 的客户端、同一 VPS 的 TARGET 与 VISITOR 都可在同一台电脑上并存
client_name() { printf 'frpc-%s-%s' "$LABEL" "${1,,}"; }
zip_name()    { printf 'frpc-%s.zip' "$LABEL"; }

# label_clean 文本：转成只含字母、数字、点、连字符的节点名称
label_clean() {
    local s
    s=$(printf '%s' "${1:0:80}" | LC_ALL=C sed -E 's/[^A-Za-z0-9.-]+/-/g; s/^[.-]+//')
    s=${s:0:40}
    while [[ $s == *[.-] ]]; do s=${s%?}; done
    printf '%s' "${s:-server}"
}

label_valid() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,38}[A-Za-z0-9])?$ ]]; }

# export_dir_free 节点名称 [上级目录]：<上级目录>/<节点名称>（默认 /root）不存在，或是本脚本先前创建的导出目录
export_dir_free() {
    local d=${2:-/root}/$1
    [[ ! -e $d && ! -L $d ]] || [[ -d $d && ! -L $d && -f $d/$EXPORT_MARK ]]
}

is_public_v4() {
    python3 - "$1" <<'PY'
import ipaddress, sys
try:
    a = ipaddress.ip_address(sys.argv[1].strip())
except ValueError:
    sys.exit(1)
sys.exit(0 if a.version == 4 and a.is_global and not a.is_multicast else 1)
PY
}

# ------------------------------------------------------------------ 端口 ----
# port_busy 端口：本机是否已有其它程序监听该 TCP 端口（先前部署的 frps 除外，重新部署时会重启它）
port_busy() {
    local out
    out=$(ss -H -ltnp "sport = :$1" 2>/dev/null || true)
    [[ -n $out && $out != *'"frps"'* ]]
}

# ask_port 变量名 用途 默认值 open|local
ask_port() {
    local __dest=$1 __label=$2 __default=$3 __scope=$4 __v
    while :; do
        if [[ $__scope == open ]]; then
            ask_int __v "$__label（TCP，需在主机商防火墙/安全组放行）" "$__default" 1 65535
            if [[ $__v == "$FRPS_PORT" || $__v == "$FRP_WEB_PORT" ]]; then
                warn "TCP $__v 已分配给其它用途。"
                continue
            fi
            if port_busy "$__v"; then
                warn "TCP $__v 已被本机其它程序占用。"
                continue
            fi
        else
            ask_int __v "$__label（TCP，客户端电脑的本机端口，VPS 无需放行）" "$__default" 1 65535
        fi
        break
    done
    printf -v "$__dest" '%s' "$__v"
}

firewall_text() {
    printf '  主机商防火墙 / 安全组需放行的入站规则：\n'
    printf '  TCP %-6s 必须：frps 服务端口（两端客户端都连接它）\n' "$FRPS_PORT"
    if (( FRP_WEB )); then
        printf '  TCP %-6s 可选：frp WebUI（建议只对自己的 IP 放行）\n' "$FRP_WEB_PORT"
    fi
    printf '  其它端口都不需要放行：TARGET %s 与 VISITOR %s 是客户端电脑的本机端口，\n' "$FRP_TARGET_PORT" "$FRP_VISITOR_PORT"
    printf '  VPS 上不开放任何映射端口（STCP 中转只经过 frps 服务端口）。\n'
}

detect_local_firewall() {
    local u
    local -a active=()
    if ufw_active; then
        note "本机 UFW 已启用：部署时自动放行 $(ufw_ports_text)。"
    fi
    for u in firewalld nftables; do
        if systemctl is-active --quiet "$u.service" 2>/dev/null; then active+=("$u"); fi
    done
    if (( ${#active[@]} )); then
        warn "本机防火墙 ${active[*]} 正在运行，请确认上述端口已放行（本脚本只自动处理 UFW）。"
    fi
    return 0
}

ufw_active() { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; }

# 需要在本机 UFW 放行的端口（ufw 写法：端口/协议）
ufw_ports() {
    printf '%s/tcp\n' "$FRPS_PORT"
    if (( FRP_WEB )); then printf '%s/tcp\n' "$FRP_WEB_PORT"; fi
}

ufw_ports_text() {
    local t="TCP $FRPS_PORT"
    if (( FRP_WEB )); then t+="、$FRP_WEB_PORT"; fi
    printf '%s' "$t"
}

# 删除本脚本先前添加的 UFW 规则（按注释识别；UFW 未启用时同样有效）。输出删除的条数
ufw_remove_ours() {
    local rule n=0
    if ! command -v ufw >/dev/null 2>&1; then printf '0'; return 0; fi
    while read -r rule; do
        if ufw delete allow "$rule" >/dev/null 2>&1; then n=$((n + 1)); fi
    done < <(ufw show added 2>/dev/null | sed -nE "s/^ufw allow ([0-9]+\/(tcp|udp)) comment '${UFW_TAG}'$/\1/p")
    printf '%s' "$n"
}

# UFW 已启用时放行 frps 的端口；先删除本脚本以前添加的规则，端口变化后不留旧规则
setup_ufw() {
    local p
    if ! ufw_active; then return 0; fi
    PHASE='放行 UFW 端口'
    ufw_remove_ours >/dev/null
    while read -r p; do
        ufw allow "$p" comment "$UFW_TAG" >/dev/null
    done < <(ufw_ports)
    UFW_OPENED=$(ufw_ports_text)
    ok "本机 UFW 已放行：$UFW_OPENED"
}

# ------------------------------------------------------------------ 清理 ----
on_exit() {
    local status=$?
    trap - ERR
    set +e
    if (( status != 0 && EXPORTED )); then note "已导出的文件：$EXPORT_ROOT"; fi
    if [[ -n $WORK && -d $WORK ]]; then rm -rf -- "$WORK"; fi
    exit "$status"
}

fail_trap() {
    printf '%s 阶段「%s」在脚本第 %s 行出错（状态码 %s）。\n' "${RED}[错误]${NC}" "$PHASE" "$2" "$1" >&2
    printf '（为避免泄露密钥，不显示出错命令；请查看上方输出。）\n' >&2
    exit "$1"
}

# ------------------------------------------------------------------ APT ----
pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -qx 'install ok installed'; }

# 系统自动更新（apt-daily / unattended-upgrades）或其它 apt/dpkg 进程是否在运行
# （unattended-upgrades 由 apt-daily-upgrade.service 运行；不按进程名 unattended-upgr 判断，
#   因为常驻的 unattended-upgrade-shutdown 进程也叫这个名字，会导致一直等待）
apt_busy() {
    local u s
    for u in apt-daily.service apt-daily-upgrade.service; do
        s=$(systemctl show -p ActiveState --value "$u" 2>/dev/null || true)
        case $s in active|activating|deactivating|reloading) return 0 ;; esac
    done
    if command -v pgrep >/dev/null 2>&1 && pgrep -x 'apt|apt-get|dpkg' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

wait_apt_idle() {
    local waited=0
    if ! apt_busy; then return 0; fi
    warn '系统自动更新（apt-daily / unattended-upgrades）或其它 apt 进程正在运行，等待结束。'
    while apt_busy; do
        sleep 10
        waited=$((waited + 10))
        if (( waited % 60 == 0 )); then note "已等待 $((waited / 60)) 分钟"; fi
        if (( waited % 900 == 0 )) && ! yesno '继续等待？' y; then return 1; fi
    done
    ok '其它 apt 进程已结束'
}

ensure_deps() {
    local p
    local -a need=(curl ca-certificates openssl python3 tar gzip iproute2 coreutils) missing=()
    PHASE='安装基础依赖'
    for p in "${need[@]}"; do
        if ! pkg_installed "$p"; then missing+=("$p"); fi
    done
    if (( ${#missing[@]} == 0 )); then
        ok '基础依赖已就绪'
        return 0
    fi
    note "安装基础依赖：${missing[*]}（不升级系统）"
    wait_apt_idle || die '已取消，系统未修改。'
    DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" update </dev/null \
        || warn 'apt-get update 有错误（见上方输出），继续尝试安装。'
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get "${APT_OPTS[@]}" install -y --no-install-recommends "${missing[@]}" </dev/null \
        || die '基础依赖安装失败（见上方 apt 输出）。'
    ok '基础依赖已安装'
}

# ------------------------------------------------- 下载与校验（GitHub 官方）----
# fetch URL 输出文件 [quiet]：60 秒内平均速度低于 1 KB/s 视为卡住，中止后重试
fetch() {
    local -a opts=("${CURL_OPTS[@]}" --max-time 1800 --speed-limit 1024 --speed-time 60 -o "$2")
    if [[ ${3-} == quiet ]]; then opts+=(-sS); else opts+=(--progress-bar); fi
    curl "${opts[@]}" "$1"
}

# fetch_retry URL 输出文件：显示进度条，失败后询问是否重试
fetch_retry() {
    while ! fetch "$1" "$2"; do
        warn "下载失败：$1"
        if ! yesno '重试？' y; then return 1; fi
    done
}

gh_asset_url() { printf '%s/releases/download/v%s/%s' "$GH_REPO" "$FRP_VERSION" "$1"; }

# GitHub 上 frp 的最新正式版本号；无法访问时输出为空
frp_latest_version() {
    local v
    # github.com/…/releases/latest 会跳转到 …/releases/tag/v<版本>，不消耗 API 配额
    v=$(curl "${CURL_OPTS[@]}" -sS -I -o /dev/null -w '%{url_effective}' --max-time 30 "$GH_REPO/releases/latest" 2>/dev/null || true)
    v=${v##*/tag/}; v=${v#v}
    if [[ ! $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        v=$(curl "${CURL_OPTS[@]}" -sS --max-time 30 "$GH_API/releases/latest" 2>/dev/null \
            | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v?([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' | head -n 1 || true)
    fi
    if [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then printf '%s' "$v"; fi
    return 0
}

# 下载所选版本的官方校验文件 frp_sha256_checksums.txt
fetch_checksums() {
    local f=$WORK/frp_sha256_checksums.txt
    rm -f -- "$f"
    fetch "$(gh_asset_url frp_sha256_checksums.txt)" "$f" quiet 2>/dev/null && [[ -s $f ]]
}

# checksum_of 文件名：从官方校验文件中取 SHA256
checksum_of() {
    local v
    v=$(awk -v f="$1" '($2 == f || $2 == "*" f) && length($1) == 64 && $1 ~ /^[0-9a-fA-F]+$/ { print tolower($1); exit }' \
        "$WORK/frp_sha256_checksums.txt" 2>/dev/null || true)
    [[ -n $v ]] || return 1
    printf '%s' "$v"
}

verify_sha256() {
    local file=$1 want=${2,,} got
    [[ $want =~ ^[0-9a-f]{64}$ ]] || die "缺少有效的 SHA256：${file##*/}"
    got=$(sha256sum -- "$file" | awk '{print $1}')
    [[ $got == "$want" ]] || die "SHA256 校验失败：${file##*/}（文件可能被篡改或下载不完整）"
    ok "SHA256 校验通过：${file##*/}"
}

check_version() {
    local out
    out=$(timeout 15 "$1" -v 2>/dev/null || true)
    out=${out//[$'\r\n ']/}
    [[ $out == "$2" ]] || die "$3 的版本（${out:-未知}）与安装包版本 $2 不一致。"
}

ensure_system_user() {
    if getent passwd "$1" >/dev/null; then return 0; fi
    if getent group "$1" >/dev/null; then
        useradd --system --gid "$1" --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$1"
    else
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$1"
    fi
}

cap_lines() {
    local p
    for p in "$@"; do
        if (( p < 1024 )); then
            printf 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n'
            return 0
        fi
    done
    printf 'CapabilityBoundingSet=\nAmbientCapabilities=\n'
}

# ------------------------------------------------------------------ 预检 ----
preflight() {
    local id ver major
    [[ $EUID -eq 0 ]] || die '请以 root 身份运行。'
    [[ -t 0 && -t 1 ]] || die '请在交互式终端中运行（不支持管道或重定向输入）。'
    [[ -r /etc/os-release ]] || die '无法识别操作系统（缺少 /etc/os-release）。'
    id=$(. /etc/os-release && printf '%s' "${ID-}")
    ver=$(. /etc/os-release && printf '%s' "${VERSION_ID-}")
    OS_NAME=$(. /etc/os-release && printf '%s' "${PRETTY_NAME-}")
    command -v apt-get >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1 \
        || die '需要使用 apt 的系统（Debian / Ubuntu）。'
    [[ -d /run/systemd/system ]] || die '需要由 systemd 管理的系统（不支持普通容器或 chroot）。'
    major=${ver%%.*}
    if ! { [[ $id == debian && $major =~ ^[0-9]+$ ]] && (( major >= 11 )); } \
        && ! { [[ $id == ubuntu && $major =~ ^[0-9]+$ ]] && (( major >= 20 )); }; then
        warn "当前系统 ${OS_NAME:-未知} 不在支持列表（Debian 11+ / Ubuntu 20.04+）中。"
        yesno '仍然继续？' n || die '已退出，系统未修改。'
    fi
    case $(uname -m) in
        x86_64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        *) die "只支持 amd64 / arm64，当前为 $(uname -m)。" ;;
    esac
    command -v flock >/dev/null 2>&1 || die '缺少 flock（util-linux），请先安装。'
    exec 9>"$LOCK_FILE"
    flock -n 9 || die '另一个部署脚本正在运行。'
}

detect_existing() {
    local unit=/etc/systemd/system/frps.service
    EXISTING=0
    if [[ -f $unit ]]; then
        grep -qF "$UNIT_DESC" "$unit" \
            || die "已存在其它来源的 $unit，为避免冲突，本脚本不覆盖。"
        EXISTING=1
        warn '检测到本脚本先前部署的 frps。'
        warn '重新部署会生成新的密钥与证书并覆盖 /etc/frp，旧的客户端包将失效，两端需改用新导出的客户端包。'
        yesno '继续重新部署？' y || die '已取消，系统未修改。'
    elif [[ -e /usr/local/bin/frps || -e /etc/frp ]]; then
        warn '检测到 /usr/local/bin/frps 或 /etc/frp（不是本脚本的服务），继续将覆盖它们。'
        yesno '继续？' n || die '已取消，系统未修改。'
    fi
    if [[ -n ${SSH_CONNECTION:-} && -z ${TMUX:-} && ${TERM:-} != screen* ]]; then
        note '建议在 tmux / screen 中运行，防止 SSH 断线中断部署。'
    fi
    return 0
}

# -------------------------------------------------------------- 交互收集 ----
collect_label() {
    local h def
    step '节点名称'
    h=$(hostnamectl --static 2>/dev/null || hostname 2>/dev/null || true)
    def=$(label_clean "$h")
    hint "节点名称用于导出目录 /root/<节点名称>、客户端包文件名和客户端的计划任务 / 服务名称（例如 frpc-${def}-target）。"
    hint '多台 VPS 使用不同的节点名称，客户端可在同一台电脑上并存。'
    while :; do
        ask LABEL '节点名称（字母、数字、点、连字符，最多 40 位）' "$def"
        if ! label_valid "$LABEL"; then
            warn '格式不正确：只能包含字母、数字、点、连字符，且首尾须为字母或数字。'
            continue
        fi
        if ! export_dir_free "$LABEL"; then
            warn "/root/$LABEL 已存在，且不是本脚本的导出目录；请换一个节点名称。"
            continue
        fi
        break
    done
    EXPORT_ROOT=/root/$LABEL
    if [[ -d $EXPORT_ROOT ]]; then note "导出目录 $EXPORT_ROOT 已存在（先前部署），同名文件将被覆盖。"; fi
}

collect_ip() {
    local cand="" a v url
    step '服务器公网 IPv4'
    while read -r a; do
        if is_public_v4 "$a"; then cand=$a; break; fi
    done < <({ ip -4 -o addr show scope global 2>/dev/null || true; } | awk '{split($4, p, "/"); print p[1]}')
    if [[ -n $cand ]]; then
        note "网卡上找到公网地址：$cand"
    else
        note '网卡上无公网 IPv4（1:1 NAT），查询出口地址。'
        # 多个来源依次尝试；4.ipw.cn、myip.ipip.net 在中国大陆可用
        for url in https://api.ipify.org https://4.ipw.cn https://myip.ipip.net https://ipv4.icanhazip.com; do
            v=$(curl --noproxy '*' -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null \
                | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1 || true)
            if [[ -n $v ]] && is_public_v4 "$v"; then cand=$v; break; fi
        done
        if [[ -n $cand ]]; then note "查询结果：$cand"; else warn '查询失败，请手动输入。'; fi
    fi
    while :; do
        ask SERVER_IP '服务器公网 IPv4（两端客户端连接此地址，请与主机商控制台核对）' "$cand"
        if [[ -n $SERVER_IP ]] && is_public_v4 "$SERVER_IP"; then break; fi
        warn '请输入有效的公网 IPv4 地址。'
    done
}

collect_version() {
    local latest
    step 'frp 版本（GitHub 官方 Releases）'
    note "查询 $GH_REPO 的最新版本……"
    latest=$(frp_latest_version)
    if [[ -n $latest ]]; then
        note "最新版本：$latest"
    else
        warn '无法从 GitHub 查询最新版本，请检查本机能否访问 github.com（也可手动输入版本号）。'
    fi
    while :; do
        if [[ -n $latest ]]; then
            ask FRP_VERSION 'frp 版本号（回车使用最新版本）' "$latest"
        else
            ask FRP_VERSION 'frp 版本号（例如 0.72.1）' ''
        fi
        FRP_VERSION=${FRP_VERSION#v}
        if [[ ! $FRP_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            warn '格式应为 主版本.次版本.修订号，例如 0.72.1。'
            continue
        fi
        if ! ver_ge "$FRP_VERSION" "$FRP_MIN_VERSION"; then
            warn "本脚本生成的是 TOML 配置，需要 frp $FRP_MIN_VERSION 及以上。"
            continue
        fi
        note "获取 v$FRP_VERSION 的官方校验文件……"
        if fetch_checksums; then
            ok "GitHub 上存在 frp v$FRP_VERSION"
            break
        fi
        warn "无法下载 v$FRP_VERSION 的 frp_sha256_checksums.txt（版本不存在，或无法访问 github.com）。"
        if ! yesno '重新输入 / 重试？' y; then die '已取消，未部署 frps。'; fi
    done
}

collect_ports() {
    step '端口与 WebUI'
    ask_port FRPS_PORT 'frps 服务端口' 7500 open
    FRP_WEB=0; FRP_WEB_PORT=0
    if yesno '启用 frp WebUI 管理面板（HTTPS，可查看两端是否在线）？' y; then
        FRP_WEB=1
        ask_port FRP_WEB_PORT 'frp WebUI 端口' 8000 open
        while :; do
            ask FRP_WEB_USER 'WebUI 用户名' admin
            if [[ -n $FRP_WEB_USER && ! $FRP_WEB_USER =~ [[:cntrl:][:space:]] ]]; then break; fi
            warn '用户名不能为空或含空格。'
        done
        while :; do
            read_q FRP_WEB_PASSWORD 'WebUI 密码（留空自动生成）: '
            if [[ -z $FRP_WEB_PASSWORD ]]; then FRP_WEB_PASSWORD=$(openssl rand -hex 12); note '已生成，见部署摘要。'; break; fi
            if (( ${#FRP_WEB_PASSWORD} >= 8 )) && [[ ! $FRP_WEB_PASSWORD =~ [[:cntrl:]] ]]; then break; fi
            warn '密码至少 8 个字符。'
        done
    fi
}

collect_relay() {
    step '中转的服务'
    hint 'TARGET（被访问端）把本机的一个 TCP 端口经 VPS 中转给 VISITOR（访问端）。'
    hint 'VISITOR 在本机 127.0.0.1 上监听，连接它即经 VPS 到达 TARGET。'
    hint '共享远程桌面填 3389，共享 SSH 填 22。'
    ask_port FRP_TARGET_PORT 'TARGET 共享的本机端口' 3389 local
    ask_port FRP_VISITOR_PORT 'VISITOR 本机监听端口' 9969 local
}

collect_keys() {
    step '证书与密钥'
    FRP_CERT_DAYS=3650; KEYS_DESC='随机生成'
    recommend 'TLS 证书有效期 3650 天；自动生成随机的认证 Token 与 STCP 访问密钥'
    if yesno '使用推荐设置？' y; then
        FRP_TOKEN=$(openssl rand -hex 32)
        FRP_STCP_KEY=$(openssl rand -hex 32)
        note '已生成随机密钥。'
        return 0
    fi
    ask_int FRP_CERT_DAYS 'frp TLS 证书有效天数' 3650 30 36500
    ask_secret FRP_TOKEN 'frps 认证 Token'
    ask_secret FRP_STCP_KEY 'STCP 访问密钥'
    while [[ $FRP_STCP_KEY == "$FRP_TOKEN" ]]; do
        warn '访问密钥不能与 Token 相同。'
        ask_secret FRP_STCP_KEY 'STCP 访问密钥'
    done
    KEYS_DESC='自定义 / 生成'
}

show_summary() {
    local web_desc='不启用'
    frame_open '配置摘要'
    if (( FRP_WEB )); then web_desc="TCP $FRP_WEB_PORT（用户 $FRP_WEB_USER）"; fi
    printf '  节点名称     : %s（客户端计划任务 / 服务名称：%s 等）\n' "$LABEL" "$(client_name TARGET)"
    printf '  公网 IPv4    : %s\n' "$SERVER_IP"
    printf '  frp 版本     : %s（GitHub 官方 Releases，SHA256 校验；客户端安装时同样从 GitHub 下载）\n' "$FRP_VERSION"
    printf '  frps         : TCP %s（强制 TLS）；WebUI：%s\n' "$FRPS_PORT" "$web_desc"
    printf '  中转         : TARGET 本机 TCP %s ⇄ VPS（STCP，不打洞）⇄ VISITOR 本机 127.0.0.1:%s\n' "$FRP_TARGET_PORT" "$FRP_VISITOR_PORT"
    printf '  证书         : %s 天；密钥：%s\n' "$FRP_CERT_DAYS" "$KEYS_DESC"
    if (( EXISTING )); then printf '  重新部署     : 覆盖现有 frps 配置，旧客户端包失效\n'; fi
    frame_close
    printf '\n'
    firewall_text
    detect_local_firewall
}

# ------------------------------------------------------- 证书与配置生成 ----
make_frp_pki() {
    local d=$1
    install -d -m 700 "$d"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
        -days "$((FRP_CERT_DAYS + 365))" -subj '/CN=frp private CA' \
        -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
        -addext 'keyUsage=critical,keyCertSign,cRLSign' \
        -addext 'subjectKeyIdentifier=hash' \
        -keyout "$d/ca.key" -out "$d/ca.crt" 2>/dev/null
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
        -subj "/CN=$SERVER_IP" -keyout "$d/server.key" -out "$d/server.csr" 2>/dev/null
    cat > "$d/server.ext" <<EOF
subjectAltName=IP:$SERVER_IP
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
    openssl x509 -req -in "$d/server.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" \
        -set_serial "0x$(openssl rand -hex 16)" -days "$FRP_CERT_DAYS" -sha256 \
        -extfile "$d/server.ext" -out "$d/server.crt" 2>/dev/null
    openssl verify -CAfile "$d/ca.crt" -purpose sslserver -verify_ip "$SERVER_IP" "$d/server.crt" >/dev/null \
        || die 'frp 服务器证书校验失败。'
    # CA 签发私钥只在本次运行中使用，签发后立即删除，不保存、不导出。
    rm -f -- "$d/ca.key" "$d/server.csr" "$d/server.ext"
}

# toml_q 文本：TOML 基本字符串（输入已排除控制字符）
toml_q() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '"%s"' "$s"
}

# fill 模板文本 键 值 [键 值 ...]：替换模板中的 @键@
fill() {
    local t=$1
    shift
    while (( $# >= 2 )); do
        t=${t//"@$1@"/"$2"}
        shift 2
    done
    printf '%s\n' "$t"
}

# win_text 文件 [bom]：标准输入 → Windows 文本（CRLF，可选 UTF-8 BOM）
win_text() {
    { if [[ ${2-} == bom ]]; then printf '\xEF\xBB\xBF'; fi; sed 's/\r$//; s/$/\r/'; } > "$1"
}

frps_toml() {
    cat <<EOF
# frps 服务端配置（由 deploy.sh 生成，含认证密钥，请勿公开）
# 纯中转：两端客户端只通过 STCP 经本机转发，不打洞，不对公网开放任何映射端口
bindAddr = "0.0.0.0"
bindPort = $FRPS_PORT
# 客户端如果额外创建了 tcp / udp 映射，只监听本机回环地址，不对外暴露
proxyBindAddr = "127.0.0.1"
detailedErrorsToClient = false
auth.method = "token"
auth.token = $(toml_q "$FRP_TOKEN")
auth.additionalScopes = ["HeartBeats", "NewWorkConns"]
transport.tls.force = true
transport.tls.certFile = "/etc/frp/server.crt"
transport.tls.keyFile = "/etc/frp/server.key"
EOF
    if (( FRP_WEB )); then
        cat <<EOF
# WebUI 管理面板（HTTPS，与服务端口使用同一张证书）
webServer.addr = "0.0.0.0"
webServer.port = $FRP_WEB_PORT
webServer.user = $(toml_q "$FRP_WEB_USER")
webServer.password = $(toml_q "$FRP_WEB_PASSWORD")
webServer.tls.certFile = "/etc/frp/server.crt"
webServer.tls.keyFile = "/etc/frp/server.key"
webServer.pprofEnable = false
EOF
    fi
    printf 'log.to = "console"\nlog.level = "warn"\n'
}

# frpc_toml TARGET|VISITOR
frpc_toml() {
    local role=$1 desc='访问端 VISITOR'
    if [[ $role == TARGET ]]; then desc='被访问端 TARGET'; fi
    cat <<EOF
# frpc 配置 —— ${desc}（由 deploy.sh 生成，含认证密钥与访问密钥，请勿公开）
# 纯中转（STCP）：只连接 VPS，流量全部经 VPS 转发，不打洞
serverAddr = $(toml_q "$SERVER_IP")
serverPort = $FRPS_PORT
loginFailExit = false
auth.method = "token"
auth.token = $(toml_q "$FRP_TOKEN")
auth.additionalScopes = ["HeartBeats", "NewWorkConns"]
transport.protocol = "tcp"
transport.tls.enable = true
transport.tls.trustedCaFile = "./ca.crt"
transport.tls.serverName = $(toml_q "$SERVER_IP")
# info：连上 VPS 时输出 login to server success，便于排查
log.to = "console"
log.level = "info"

EOF
    if [[ $role == TARGET ]]; then
        cat <<EOF
# 把本机 TCP ${FRP_TARGET_PORT} 提供给持有访问密钥的 VISITOR（只经 VPS 中转，VPS 不开放端口）
[[proxies]]
name = "relay_stcp"
type = "stcp"
secretKey = $(toml_q "$FRP_STCP_KEY")
localIP = "127.0.0.1"
localPort = $FRP_TARGET_PORT
transport.useEncryption = true
transport.useCompression = false
EOF
    else
        cat <<EOF
# 本机 127.0.0.1:${FRP_VISITOR_PORT} → VPS 中转 → TARGET 的 TCP ${FRP_TARGET_PORT}
[[visitors]]
name = "relay_stcp_visitor"
type = "stcp"
serverName = "relay_stcp"
secretKey = $(toml_q "$FRP_STCP_KEY")
bindAddr = "127.0.0.1"
bindPort = $FRP_VISITOR_PORT
transport.useEncryption = true
transport.useCompression = false
EOF
    fi
}

# ---------- 客户端文件模板（@键@ 由 fill 替换） ----------
tpl_run_bat() {
    cat <<'EOF'
@echo off
rem Install / update frpc: downloads frpc.exe from GitHub and creates the autostart task. Administrator rights will be requested.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-task.ps1"
EOF
}

tpl_uninstall_bat() {
    cat <<'EOF'
@echo off
rem Remove the frpc autostart task and stop frpc started from this folder. Administrator rights will be requested.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-task.ps1" -Uninstall
EOF
}

tpl_install_ps1() {
    cat <<'EOF'
# frpc 安装 / 卸载脚本（Windows，由 deploy.sh 生成）
#   run.bat        安装或更新：从 GitHub 官方 Releases 下载 frpc.exe（与服务端同版本，SHA256 校验），
#                  创建开机自启计划任务，以 LocalService（本地服务）身份在后台运行
#   uninstall.bat  卸载：删除计划任务，并结束从本目录启动的 frpc
param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$TaskName = '@TASK_NAME@'
$TaskDesc = '@TASK_DESC@'
$Version  = '@VERSION@'
$Sha256   = @{ 'amd64' = '@SHA_WINDOWS_AMD64@'; 'arm64' = '@SHA_WINDOWS_ARM64@' }
$Marker   = '由 deploy.sh 创建'
# 旧版本使用的计划任务名称（末尾带 -autostart），安装或卸载时一并删除
$LegacyName = $TaskName + '-autostart'

function Wait-Close([int]$Code) {
    Write-Host ''
    [void](Read-Host '按回车键关闭窗口')
    exit $Code
}

$current = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $current.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host '请求管理员权限。'
    try {
        $argsList = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
        if ($Uninstall) { $argsList += '-Uninstall' }
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $argsList | Out-Null
    } catch {
        Write-Host '没有获得管理员权限，已取消。' -ForegroundColor Red
        Wait-Close 1
    }
    exit 0
}

$Dir    = Split-Path -Parent $PSCommandPath
$Exe    = Join-Path $Dir 'frpc.exe'
$NewExe = Join-Path $Dir 'frpc-new.exe'

# 运行外部程序，返回退出码与输出（不因其写入 stderr 而中断）
function Invoke-Quiet([string]$Path, [string[]]$Arguments) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Path @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } catch {
        $out = $_.Exception.Message
        $code = 1
    } finally {
        $ErrorActionPreference = $saved
    }
    return @{ Code = $code; Output = ([string]$out).Trim() }
}

function Get-ExeVersion([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $r = Invoke-Quiet $Path @('-v')
    if ($r.Code -ne 0) { return '' }
    return $r.Output
}

# 删除本脚本创建的计划任务（含旧版本名称 $LegacyName），并结束由它们及从本目录启动的 frpc；
# -Report 时逐个显示删除的任务（旧版本名称的任务总是显示）。返回是否找到计划任务
function Remove-FrpcTask([switch]$Report) {
    $found = $false
    foreach ($name in @($TaskName, $LegacyName)) {
        $old = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
        if ($null -eq $old) { continue }
        if ($old.Description -notlike ('*' + $Marker)) {
            if ($name -eq $TaskName) { throw ('已存在非本脚本创建的同名计划任务「' + $TaskName + '」，未修改。') }
            continue
        }
        $oldExe = [string]$old.Actions[0].Execute
        Stop-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false
        if ($oldExe) {
            Get-Process -Name 'frpc' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $oldExe } | Stop-Process -Force -ErrorAction SilentlyContinue
        }
        if ($Report -or $name -ne $TaskName) { Write-Host ('已删除计划任务：' + $name) -ForegroundColor Green }
        $found = $true
    }
    Get-Process -Name 'frpc' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Exe } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    return $found
}

# 从 GitHub 官方 Releases 下载 frpc.exe 到 frpc-new.exe，并校验 SHA256 与版本
function Save-Frpc {
    $arch = $env:PROCESSOR_ARCHITEW6432
    if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
    switch ($arch) {
        'AMD64' { $a = 'amd64' }
        'ARM64' { $a = 'arm64' }
        default { throw ('不支持的 CPU 架构：' + $arch + '（frp 只提供 Windows x64 / ARM64 版本）') }
    }
    $want = [string]$Sha256[$a]
    if ($want -notmatch '^[0-9a-f]{64}$') { throw ('缺少 Windows ' + $a + ' 安装包的 SHA256。') }
    $name = 'frp_{0}_windows_{1}' -f $Version, $a
    $url  = 'https://github.com/fatedier/frp/releases/download/v{0}/{1}.zip' -f $Version, $name
    $zip  = Join-Path $Dir ($name + '.zip.part')
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'

    while ($true) {
        Write-Host ('下载（GitHub 官方）：' + $url)
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        $done = $false
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            if (Test-Path -LiteralPath $curl -PathType Leaf) {
                # 下载内容由下方的 SHA256 保证完整与未被篡改；--ssl-no-revoke 避免证书吊销服务器不可达时失败
                & $curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --speed-limit 1024 --speed-time 60 --ssl-no-revoke --proto '=https' --proto-redir '=https' -o $zip $url
                $done = ($LASTEXITCODE -eq 0)
            } else {
                [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                $ProgressPreference = 'SilentlyContinue'
                Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -ErrorAction Stop
                $done = $true
            }
        } catch {
            Write-Host $_.Exception.Message -ForegroundColor Yellow
        } finally {
            $ErrorActionPreference = $saved
        }
        if ($done -and (Test-Path -LiteralPath $zip -PathType Leaf)) {
            $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLowerInvariant()
            if ($got -eq $want) { break }
            Write-Host 'SHA256 校验失败（下载不完整或文件被篡改），已丢弃。' -ForegroundColor Red
        } else {
            Write-Host '下载失败，请检查本机能否访问 github.com。' -ForegroundColor Red
        }
        $reply = Read-Host '重试下载？[Y/n]'
        if ($reply -match '^\s*[nN]') {
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            throw '已取消下载。'
        }
    }
    Write-Host 'SHA256 校验通过。' -ForegroundColor Green

    Remove-Item -LiteralPath $NewExe -Force -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null
    $z = [System.IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $entry = $z.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq ($name + '/frpc.exe') } | Select-Object -First 1
        if ($null -eq $entry) { throw '压缩包中没有 frpc.exe。' }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $NewExe, $true)
    } finally {
        $z.Dispose()
    }
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    if (-not (Test-Path -LiteralPath $NewExe -PathType Leaf)) {
        throw 'frpc.exe 解压后消失，可能被杀毒软件（含 Windows Defender）删除，请为本文件夹添加排除项后重试。'
    }
    $v = Get-ExeVersion $NewExe
    if ($v -ne $Version) { throw ('下载的 frpc 版本（' + $v + '）与预期的 ' + $Version + ' 不一致。') }
}

function Install-Frpc {
    foreach ($name in @('frpc.toml', 'ca.crt')) {
        $path = Join-Path $Dir $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('缺少文件：' + $path) }
    }
    $candidate = $Exe
    if ((Get-ExeVersion $Exe) -eq $Version) {
        Write-Host ('本目录已有 frpc ' + $Version + '，跳过下载。')
    } else {
        Save-Frpc
        $candidate = $NewExe
    }

    # 校验配置（frpc.toml 中的 ./ca.crt 以本目录为准）
    Push-Location -LiteralPath $Dir
    try { $r = Invoke-Quiet $candidate @('verify', '-c', 'frpc.toml') } finally { Pop-Location }
    if ($r.Code -ne 0) { throw ('frpc.toml 校验失败：' + $r.Output) }

    [void](Remove-FrpcTask)
    if ($candidate -ne $Exe) { Move-Item -LiteralPath $NewExe -Destination $Exe -Force }

    # 允许 LocalService 读取本目录（不改动其它权限）
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $Dir /grant '*S-1-5-19:(OI)(CI)(RX)' /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '无法为 LocalService 授予本目录的读取权限。' }

    $action    = New-ScheduledTaskAction -Execute $Exe -Argument '-c frpc.toml' -WorkingDirectory $Dir
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-19' -LogonType ServiceAccount -RunLevel Limited
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $TaskDesc -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName -TaskPath '\'

    Start-Sleep -Seconds 3
    $running = Get-Process -Name 'frpc' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Exe }
    if ($running) {
        Write-Host ('完成：frpc ' + $Version + ' 已在后台运行，并设为开机自启。') -ForegroundColor Green
    } else {
        Write-Host '计划任务已创建，但未检测到 frpc 进程，请检查 frpc.exe 是否被杀毒软件拦截。' -ForegroundColor Yellow
    }
    Write-Host ('计划任务名称：' + $TaskName)
    Write-Host '移动文件夹或更新配置后，请重新运行 run.bat；卸载请运行 uninstall.bat。'
}

function Uninstall-Frpc {
    if (-not (Remove-FrpcTask -Report)) {
        Write-Host ('没有找到计划任务「' + $TaskName + '」。')
    }
    Write-Host '已结束从本目录启动的 frpc，现在可以删除本文件夹。'
}

try {
    if ($Uninstall) { Uninstall-Frpc } else { Install-Frpc }
    Wait-Close 0
} catch {
    Write-Host ('失败：' + $_.Exception.Message) -ForegroundColor Red
    Wait-Close 1
}
EOF
}

tpl_install_sh() {
    cat <<'EOF'
#!/usr/bin/env bash
# frpc 安装 / 卸载脚本（Linux + systemd，由 deploy.sh 生成）
#   sudo bash install.sh               安装或更新：从 GitHub 官方 Releases 下载 frpc（与服务端同版本，
#                                      SHA256 校验），安装为 systemd 服务并设为开机自启
#   sudo bash install.sh --uninstall   卸载
set -Eeuo pipefail
umask 022

ROLE='@ROLE@'
VERSION='@VERSION@'
SERVICE='@SERVICE@'
DESC='@DESC@'
LOW_PORT='@LOW_PORT@'
DEST="/opt/$SERVICE"
UNIT="/etc/systemd/system/$SERVICE.service"
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

sha_of() {
    case $1 in
        amd64)  printf '%s' '@SHA_LINUX_AMD64@' ;;
        arm64)  printf '%s' '@SHA_LINUX_ARM64@' ;;
        arm_hf) printf '%s' '@SHA_LINUX_ARM_HF@' ;;
        arm)    printf '%s' '@SHA_LINUX_ARM@' ;;
    esac
}

ok()   { printf '\033[0;32m[完成]\033[0m %s\n' "$*"; }
note() { printf '\033[0;34m[信息]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[注意]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[0;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die '请用 root 运行：sudo bash install.sh'
[[ -d /run/systemd/system ]] || die '需要由 systemd 管理的系统。'

if [[ $# -gt 0 && $1 == --uninstall ]]; then
    if [[ -f $UNIT ]] && ! grep -qF '(deploy.sh)' "$UNIT"; then die "$UNIT 不是本脚本创建的，未修改。"; fi
    systemctl disable --now "$SERVICE.service" >/dev/null 2>&1 || true
    rm -f -- "$UNIT"
    systemctl daemon-reload
    rm -rf -- "$DEST"
    ok "已卸载 $SERVICE（系统账户 frpc 保留，不再需要时可执行 userdel frpc）"
    exit 0
fi
[[ $# -eq 0 ]] || die '用法：sudo bash install.sh [--uninstall]'

for f in frpc.toml ca.crt; do [[ -f $SRC/$f ]] || die "缺少文件：$SRC/$f"; done
for c in curl tar sha256sum awk; do
    command -v "$c" >/dev/null 2>&1 || die "缺少 $c，请先安装（Debian / Ubuntu：apt-get install -y curl tar coreutils gawk）。"
done
case $(uname -m) in
    x86_64|amd64)  A=amd64 ;;
    aarch64|arm64) A=arm64 ;;
    armv7*|armv8l) A=arm_hf ;;
    armv5*|armv6*) A=arm ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
esac

# 暂存目录放在 /var/tmp：部分系统的 /tmp 挂载为 noexec，无法运行下载的 frpc
TMP=$(mktemp -d /var/tmp/frpc-install.XXXXXXXX)
trap 'rm -rf -- "$TMP"' EXIT
BIN=""
if [[ -x $DEST/frpc && $("$DEST/frpc" -v 2>/dev/null || true) == "$VERSION" ]]; then
    BIN=$DEST/frpc
    note "已安装 frpc $VERSION，跳过下载。"
else
    WANT=$(sha_of "$A")
    [[ $WANT =~ ^[0-9a-f]{64}$ ]] || die "缺少 linux_$A 安装包的 SHA256。"
    NAME="frp_${VERSION}_linux_${A}"
    URL="https://github.com/fatedier/frp/releases/download/v${VERSION}/${NAME}.tar.gz"
    while :; do
        note "下载（GitHub 官方）：$URL"
        if curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --speed-limit 1024 --speed-time 60 \
               --proto '=https' --proto-redir '=https' --progress-bar -o "$TMP/frp.tar.gz" "$URL"; then
            if [[ $(sha256sum "$TMP/frp.tar.gz" | awk '{print $1}') == "$WANT" ]]; then break; fi
            printf 'SHA256 校验失败（下载不完整或文件被篡改）。\n' >&2
        else
            printf '下载失败，请检查本机能否访问 github.com。\n' >&2
        fi
        read -r -p $'\033[1m?\033[0m 重试？ [Y/n]: ' reply || reply=n
        if [[ $reply =~ ^[nN] ]]; then die '已取消。'; fi
    done
    ok 'SHA256 校验通过'
    tar -xzf "$TMP/frp.tar.gz" -C "$TMP" --no-same-owner "$NAME/frpc" || die '解压失败。'
    [[ -f $TMP/$NAME/frpc && ! -L $TMP/$NAME/frpc ]] || die '安装包中的 frpc 不是普通文件。'
    chmod 755 "$TMP/$NAME/frpc"
    [[ $("$TMP/$NAME/frpc" -v 2>/dev/null || true) == "$VERSION" ]] || die "下载的 frpc 版本与预期的 $VERSION 不一致。"
    BIN=$TMP/$NAME/frpc
fi

( cd "$SRC" && "$BIN" verify -c ./frpc.toml >/dev/null ) || die 'frpc.toml 校验失败。'

if ! getent passwd frpc >/dev/null; then
    if getent group frpc >/dev/null; then
        useradd --system --gid frpc --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin frpc
    else
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin frpc
    fi
fi
systemctl stop "$SERVICE.service" >/dev/null 2>&1 || true
install -d -m 750 -o root -g frpc "$DEST"
if [[ $BIN != "$DEST/frpc" ]]; then install -m 755 "$BIN" "$DEST/frpc"; fi
install -m 640 -o root -g frpc "$SRC/frpc.toml" "$DEST/frpc.toml"
install -m 644 -o root -g frpc "$SRC/ca.crt" "$DEST/ca.crt"

CAPS=$'CapabilityBoundingSet=\nAmbientCapabilities='
if [[ $LOW_PORT == 1 ]]; then
    CAPS=$'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE'
fi
cat > "$UNIT" <<UNIT_EOF
[Unit]
Description=$DESC
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=frpc
Group=frpc
WorkingDirectory=$DEST
ExecStart=$DEST/frpc -c $DEST/frpc.toml
Restart=always
RestartSec=5
TimeoutStopSec=15
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
$CAPS

[Install]
WantedBy=multi-user.target
UNIT_EOF
chmod 644 "$UNIT"
systemctl daemon-reload
systemctl enable "$SERVICE.service" >/dev/null 2>&1
systemctl restart "$SERVICE.service"
sleep 3
if systemctl is-active --quiet "$SERVICE.service"; then
    ok "frpc $VERSION（$ROLE）已运行，并设为开机自启：$SERVICE.service"
    note "查看日志：journalctl -u $SERVICE -f"
else
    journalctl -u "$SERVICE.service" -n 20 --no-pager >&2 || true
    die "$SERVICE 启动失败（见上方日志）。"
fi
EOF
}

# client_doc TARGET|VISITOR：客户端目录中的 使用说明.txt
client_doc() {
    local role=$1 name
    name=$(client_name "$role")
    if [[ $role == TARGET ]]; then
        cat <<EOF
frp 客户端 —— 被访问端（TARGET）
==============================================

作用：把本机 TCP ${FRP_TARGET_PORT} 端口（例如远程桌面 3389）经 VPS 中转，提供给访问端（VISITOR）。
EOF
    else
        cat <<EOF
frp 客户端 —— 访问端（VISITOR）
==============================================

作用：在本机监听 127.0.0.1:${FRP_VISITOR_PORT}，连接它即经 VPS 中转到被访问端电脑的 TCP ${FRP_TARGET_PORT} 端口。
      例如远程桌面：运行 mstsc，「计算机」填写 127.0.0.1:${FRP_VISITOR_PORT}。
EOF
    fi
    cat <<EOF
连接方式：STCP 纯中转——本机只主动连接 VPS，流量全部经 VPS 转发，不打洞；
          两端都不需要公网 IP，也不需要在路由器上做端口映射。
服务器：${SERVER_IP}:${FRPS_PORT}（TLS 加密，用本目录的 ca.crt 校验服务器证书）
frp 版本：${FRP_VERSION}（安装时从 GitHub 官方 Releases 在线下载，并校验官方 SHA256）

【Windows】
1. 把整个文件夹放到固定位置，例如 C:\frpc\\${LABEL}-${role,,}（安装后不要移动或删除）。
2. 双击 run.bat，在授权窗口中选择「是」。脚本会：
   - 从 github.com 下载 frpc.exe 并校验 SHA256（本目录已有同版本时跳过）；
   - 创建开机自启计划任务「${name}」，以 LocalService 身份在后台运行。
3. 移动文件夹或替换 frpc.toml / ca.crt 后，需重新运行 run.bat。
卸载：双击 uninstall.bat，然后删除文件夹。

【Linux（systemd）】
1. 把整个文件夹复制到电脑上，在文件夹中执行：sudo bash install.sh
   frpc 安装到 /opt/${name}，服务名称 ${name}.service。
2. 查看状态：systemctl status ${name}    查看日志：journalctl -u ${name} -f
卸载：sudo bash install.sh --uninstall

注意事项：
- frpc.toml 内含认证密钥与访问密钥，请勿公开或上传到网上。
- 安装时需要能访问 github.com；下载失败可按提示重试。
- 杀毒软件（含 Windows Defender）可能误删 frpc.exe，必要时为该文件夹添加排除项。
- 本机端口无需放行；VPS 需放行 TCP ${FRPS_PORT}。
EOF
    if [[ $role == TARGET ]]; then
        printf -- '- 被访问端须开启对应服务（例如远程桌面），并使用强密码；远程桌面建议开启网络级别身份验证（NLA）。\n'
    else
        printf -- '- 127.0.0.1:%s 只有本机可以连接。\n' "$FRP_VISITOR_PORT"
    fi
}

# build_frp_files 输出目录：frps.toml 与 clients/TARGET、clients/VISITOR
build_frp_files() {
    local root=$1 r d low
    install -d -m 700 "$root" "$root/clients/TARGET" "$root/clients/VISITOR"
    frps_toml > "$root/frps.toml"
    for r in TARGET VISITOR; do
        d=$root/clients/$r
        low=0
        if [[ $r == VISITOR ]] && (( FRP_VISITOR_PORT < 1024 )); then low=1; fi
        frpc_toml "$r" > "$d/frpc.toml"
        fill "$(tpl_install_ps1)" \
            TASK_NAME "$(client_name "$r")" \
            TASK_DESC "frpc ${r}：服务器 ${LABEL}（${SERVER_IP}:${FRPS_PORT}），由 deploy.sh 创建" \
            VERSION "$FRP_VERSION" \
            SHA_WINDOWS_AMD64 "${CLIENT_SHA[windows_amd64]-}" \
            SHA_WINDOWS_ARM64 "${CLIENT_SHA[windows_arm64]-}" \
            | win_text "$d/install-task.ps1" bom
        tpl_run_bat | win_text "$d/run.bat"
        tpl_uninstall_bat | win_text "$d/uninstall.bat"
        fill "$(tpl_install_sh)" \
            ROLE "$r" VERSION "$FRP_VERSION" SERVICE "$(client_name "$r")" LOW_PORT "$low" \
            DESC "frpc ${r} for ${LABEL} (${SERVER_IP}:${FRPS_PORT}) (deploy.sh)" \
            SHA_LINUX_AMD64 "${CLIENT_SHA[linux_amd64]-}" \
            SHA_LINUX_ARM64 "${CLIENT_SHA[linux_arm64]-}" \
            SHA_LINUX_ARM_HF "${CLIENT_SHA[linux_arm_hf]-}" \
            SHA_LINUX_ARM "${CLIENT_SHA[linux_arm]-}" \
            > "$d/install.sh"
        chmod 755 "$d/install.sh"
        client_doc "$r" | win_text "$d/使用说明.txt" bom
    done
    if grep -qE '@[A-Z][A-Z0-9_]*@' "$root"/clients/*/install-task.ps1 "$root"/clients/*/install.sh; then
        die '内部错误：客户端安装脚本中有未替换的占位符。'
    fi
}

# make_zip 目录 输出文件
make_zip() {
    python3 - "$1" "$2" <<'PY'
import pathlib, sys, zipfile
root, out = pathlib.Path(sys.argv[1]), sys.argv[2]
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
    for p in sorted(root.rglob('*')):
        if p.is_symlink():
            continue
        if p.suffix in ('.key', '.csr'):
            sys.exit('私钥不得放入客户端包')
        if p.is_dir() or p.is_file():
            z.write(p, p.relative_to(root).as_posix())
with zipfile.ZipFile(out) as z:
    if z.testzip() is not None:
        sys.exit('ZIP 校验失败')
PY
}

# ------------------------------------------------- 下载阶段（不修改系统）----
load_client_sha() {
    local a
    for a in "${CLIENT_ASSETS[@]}"; do
        CLIENT_SHA[${a%%.*}]=$(checksum_of "frp_${FRP_VERSION}_$a" || true)
    done
    [[ -n ${CLIENT_SHA[windows_amd64]} && -n ${CLIENT_SHA[linux_amd64]} ]] \
        || die '官方校验文件中缺少客户端安装包的 SHA256。'
}

stage_frp() {
    local dir=$WORK/frp asset top b r
    PHASE='下载并校验 frp'
    step '下载并校验 frp（GitHub 官方 Releases）'
    install -d -m 700 "$dir" "$dir/bin"
    asset="frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
    note "下载 $asset"
    fetch_retry "$(gh_asset_url "$asset")" "$dir/$asset" || die "下载失败：$asset。请检查本机能否访问 github.com。"
    verify_sha256 "$dir/$asset" "$(checksum_of "$asset" || true)"
    top="frp_${FRP_VERSION}_linux_${ARCH}"
    tar -xzf "$dir/$asset" -C "$dir" --no-same-owner --no-same-permissions "$top/frps" "$top/frpc" \
        || die '解压 frp 安装包失败。'
    for b in frps frpc; do
        [[ -f $dir/$top/$b && ! -L $dir/$top/$b ]] || die "安装包中的 $b 不是普通文件。"
        install -m 755 "$dir/$top/$b" "$dir/bin/$b"
        check_version "$dir/bin/$b" "$FRP_VERSION" "$b"
    done
    load_client_sha

    PHASE='生成证书与配置'
    make_frp_pki "$dir/pki"
    build_frp_files "$dir/stage"
    for r in TARGET VISITOR; do
        cp "$dir/pki/ca.crt" "$dir/stage/clients/$r/ca.crt"
        ( cd "$dir/stage/clients/$r" && "$dir/bin/frpc" verify -c ./frpc.toml >/dev/null ) \
            || die "$r 的 frpc.toml 未通过 frpc 官方校验。"
    done
    ok "frp $FRP_VERSION、证书与客户端配置已准备好"
}

# ----------------------------------------------------------- 安装阶段 ----
write_frps_unit() {
    local -a ports=("$FRPS_PORT")
    if (( FRP_WEB )); then ports+=("$FRP_WEB_PORT"); fi
    cat <<EOF
[Unit]
Description=$UNIT_DESC
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=frp
Group=frp
ExecStart=/usr/local/bin/frps -c /etc/frp/frps.toml
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0077
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=/etc/frp
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
$(cap_lines "${ports[@]}")

[Install]
WantedBy=multi-user.target
EOF
}

wait_tls() {
    local port=$1 i
    for i in $(seq 1 20); do
        if timeout 5 openssl s_client -connect "127.0.0.1:$port" -CAfile /etc/frp/ca.crt \
               -verify_ip "$SERVER_IP" -verify_return_error </dev/null >"$WORK/tls-test.log" 2>&1; then
            return 0
        fi
        sleep 1
    done
    tail -n 5 "$WORK/tls-test.log" >&2 || true
    return 1
}

install_frps() {
    PHASE='安装 frps'
    step '安装 frp 服务端'
    ensure_system_user frp
    if systemctl is-active --quiet frps.service 2>/dev/null; then
        note '停止现有的 frps'
        systemctl stop frps.service
    fi
    install -d -o root -g frp -m 750 /etc/frp
    install -m 755 "$WORK/frp/bin/frps" /usr/local/bin/frps
    install -o root -g frp -m 640 "$WORK/frp/stage/frps.toml" /etc/frp/frps.toml
    install -o root -g frp -m 644 "$WORK/frp/pki/server.crt" /etc/frp/server.crt
    install -o root -g frp -m 640 "$WORK/frp/pki/server.key" /etc/frp/server.key
    install -o root -g frp -m 644 "$WORK/frp/pki/ca.crt" /etc/frp/ca.crt
    write_frps_unit > "$WORK/frps.service"
    install -m 644 "$WORK/frps.service" /etc/systemd/system/frps.service
    runuser -u frp -- /usr/local/bin/frps verify -c /etc/frp/frps.toml >/dev/null || die 'frps 配置未通过官方校验。'
    systemctl daemon-reload
    systemctl restart frps.service || die 'frps 启动失败，请查看 journalctl -u frps。'
    wait_tls "$FRPS_PORT" || die 'frps 本机 TLS 自检失败。'
    if (( FRP_WEB )); then wait_tls "$FRP_WEB_PORT" || die 'frp WebUI 本机 TLS 自检失败。'; fi
    systemctl enable frps.service >/dev/null 2>&1
    ok "frps 已运行：TCP $FRPS_PORT$( if (( FRP_WEB )); then printf '，WebUI TCP %s' "$FRP_WEB_PORT"; fi )"
}

# ------------------------------------------------------------ 导出与报告 ----
export_clients() {
    local out tmp
    PHASE='导出客户端'
    out="$EXPORT_ROOT/$(zip_name)"
    tmp="$EXPORT_ROOT/.$(zip_name).tmp"
    export_dir_free "$LABEL" || die "$EXPORT_ROOT 已被其它程序占用（不是本脚本的导出目录），未写入。"
    install -d -m 700 "$EXPORT_ROOT"
    printf '由 deploy.sh 创建的导出目录（含密钥）。\n' > "$EXPORT_ROOT/$EXPORT_MARK"
    EXPORTED=1
    rm -f -- "$tmp"
    make_zip "$WORK/frp/stage/clients" "$tmp" || die '生成客户端包失败。'
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$out"
    # 旧版本的客户端包名称；其中是旧密钥，删除以免误用
    rm -f -- "$EXPORT_ROOT/frp-clients-$LABEL.zip"
    ok "已导出：$out"
}

write_summary_file() {
    local f="$EXPORT_ROOT/部署摘要.txt" n=1
    {
        printf '部署摘要（%s）\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '==================================================\n'
        printf '  节点名称     : %s\n' "$LABEL"
        printf '  公网 IPv4    : %s\n' "$SERVER_IP"
        printf '\n[frp %s] 服务状态：%s\n' "$FRP_VERSION" "$(systemctl is-active frps.service 2>/dev/null || true)"
        printf '  服务端口     : %s:%s（TCP，强制 TLS）\n' "$SERVER_IP" "$FRPS_PORT"
        if (( FRP_WEB )); then
            printf '  WebUI        : https://%s:%s；用户名：%s；密码：%s\n' "$SERVER_IP" "$FRP_WEB_PORT" "$FRP_WEB_USER" "$FRP_WEB_PASSWORD"
            printf '                 证书由私有 CA 签发，浏览器会提示不受信任；可导入客户端包中的 ca.crt。\n'
        fi
        printf '  中转         : TARGET 本机 TCP %s → VPS（STCP）→ VISITOR 本机 127.0.0.1:%s\n' "$FRP_TARGET_PORT" "$FRP_VISITOR_PORT"
        printf '  客户端包     : %s/%s\n' "$EXPORT_ROOT" "$(zip_name)"
        printf '  服务端日志   : journalctl -u frps -f\n'
        if [[ -n $UFW_OPENED ]]; then printf '  本机 UFW     : 已放行 %s\n' "$UFW_OPENED"; fi
        printf '\n'
        firewall_text
        printf '\n下一步：\n'
        printf '  %d. 在主机商防火墙 / 安全组按上表放行入站端口。\n' "$((n++))"
        printf '  %d. 用 scp / SFTP / WinSCP 下载 %s/%s。\n' "$((n++))" "$EXPORT_ROOT" "$(zip_name)"
        printf '  %d. 解压后，TARGET 目录放到被访问的电脑，VISITOR 目录放到访问的电脑：\n' "$((n++))"
        printf '       Windows : 双击 run.bat（从 GitHub 下载 frpc.exe，创建开机自启计划任务 %s / %s）\n' \
            "$(client_name TARGET)" "$(client_name VISITOR)"
        printf '       Linux   : sudo bash install.sh（从 GitHub 下载 frpc，安装为服务 %s / %s）\n' \
            "$(client_name TARGET)" "$(client_name VISITOR)"
        printf '     两端电脑安装时都需要能访问 github.com。\n'
        printf '  %d. 在访问端连接 127.0.0.1:%s（远程桌面「计算机」填 127.0.0.1:%s）。\n' "$((n++))" "$FRP_VISITOR_PORT" "$FRP_VISITOR_PORT"
        printf '  %d. %s 含密钥，下载后删除：rm -rf %s\n' "$((n++))" "$EXPORT_ROOT" "$EXPORT_ROOT"
    } > "$f"
    chmod 600 "$f"
}

# 旧版本使用固定的导出目录 /root/frp-export，提示删除（其中的密钥已失效或不再需要）
legacy_export_note() {
    if [[ -d /root/frp-export && ! -f /root/frp-export/$EXPORT_MARK ]]; then
        note '旧版本的导出目录 /root/frp-export 已不再使用（含旧密钥），不需要时请删除：rm -rf /root/frp-export'
    fi
    return 0
}

# ----------------------------------------------------------------- 卸载 ----
uninstall() {
    local unit=/etc/systemd/system/frps.service
    set -Eeuo pipefail
    preflight
    [[ -f $unit ]] && grep -qF "$UNIT_DESC" "$unit" || die '没有找到本脚本部署的 frps。'
    yesno '卸载 frps（停止服务，删除 /usr/local/bin/frps、/etc/frp、系统账户 frp 与本脚本添加的 UFW 规则）？' n || { note '已取消。'; exit 0; }
    systemctl disable --now frps.service >/dev/null 2>&1 || true
    rm -f -- "$unit"
    systemctl daemon-reload
    rm -f -- /usr/local/bin/frps
    rm -rf -- /etc/frp
    if getent passwd frp >/dev/null; then userdel frp 2>/dev/null || warn '删除系统账户 frp 失败，可稍后手动执行 userdel frp。'; fi
    if [[ $(ufw_remove_ours) != 0 ]]; then ok '已删除本脚本添加的 UFW 规则。'; fi
    ok 'frps 已卸载。'
    local m
    for m in /root/*/"$EXPORT_MARK"; do
        [[ -f $m ]] || continue
        note "导出目录 ${m%/*} 仍在（含密钥），不需要时请删除：rm -rf ${m%/*}"
    done
    legacy_export_note
    note '两端客户端请各自卸载：Windows 运行 uninstall.bat；Linux 执行 sudo bash install.sh --uninstall。'
}

# ----------------------------------------------------------------- 自检 ----
self_test() {
    local r f a
    set -Eeuo pipefail
    umask 077
    command -v python3 >/dev/null 2>&1 || die '自检需要 python3。'
    command -v openssl >/dev/null 2>&1 || die '自检需要 openssl。'
    WORK=$(mktemp -d)
    trap on_exit EXIT
    trap 'fail_trap "$?" "$LINENO"' ERR
    PHASE='自检'
    SERVER_IP=203.0.113.10; ARCH=amd64; LABEL=test-server
    FRPS_PORT=7500; FRP_WEB=1; FRP_WEB_PORT=8000; FRP_WEB_USER=admin
    FRP_WEB_PASSWORD='p@ss "quoted" \ back&slash'
    FRP_TARGET_PORT=3389; FRP_VISITOR_PORT=9969; FRP_CERT_DAYS=3650; FRP_VERSION=0.72.1
    FRP_TOKEN='token"with\quotes&amp-1234567890'
    FRP_STCP_KEY=$(openssl rand -hex 32)
    for a in "${CLIENT_ASSETS[@]}"; do CLIENT_SHA[${a%%.*}]=$(openssl rand -hex 32); done

    make_frp_pki "$WORK/frp/pki"
    if openssl verify -CAfile "$WORK/frp/pki/ca.crt" -verify_ip 203.0.113.11 "$WORK/frp/pki/server.crt" >/dev/null 2>&1; then
        die '自检异常：错误的 IP 通过了证书校验。'
    fi
    [[ ! -e $WORK/frp/pki/ca.key ]] || die '自检异常：CA 私钥没有被删除。'

    build_frp_files "$WORK/frp/stage"
    for r in TARGET VISITOR; do
        cp "$WORK/frp/pki/ca.crt" "$WORK/frp/stage/clients/$r/ca.crt"
        for f in frpc.toml ca.crt run.bat uninstall.bat install-task.ps1 install.sh 使用说明.txt; do
            [[ -s $WORK/frp/stage/clients/$r/$f ]] || die "自检异常：缺少 $r/$f"
        done
        bash -n "$WORK/frp/stage/clients/$r/install.sh" || die "自检异常：$r/install.sh 语法错误。"
        grep -qF "\$LegacyName = \$TaskName + '-autostart'" "$WORK/frp/stage/clients/$r/install-task.ps1" \
            || die "自检异常：$r/install-task.ps1 缺少旧任务清理。"
        grep -qF "\$TaskName = 'frpc-test-server-${r,,}'" "$WORK/frp/stage/clients/$r/install-task.ps1" \
            || die "自检异常：$r/install-task.ps1 计划任务名称不正确。"
        grep -qF "'amd64' = '${CLIENT_SHA[windows_amd64]}'" "$WORK/frp/stage/clients/$r/install-task.ps1" \
            || die "自检异常：$r/install-task.ps1 缺少 SHA256。"
        grep -qF "SERVICE='frpc-test-server-${r,,}'" "$WORK/frp/stage/clients/$r/install.sh" \
            || die "自检异常：$r/install.sh 服务名称不正确。"
        grep -qF "计划任务「frpc-test-server-${r,,}」" "$WORK/frp/stage/clients/$r/使用说明.txt" \
            || die "自检异常：$r/使用说明.txt 未写入计划任务名称。"
        grep -qF "C:\\frpc\\test-server-${r,,}" "$WORK/frp/stage/clients/$r/使用说明.txt" \
            || die "自检异常：$r/使用说明.txt 中的 Windows 路径不正确。"
    done

    # 编码、换行、TOML 内容与「不打洞」检查
    python3 - "$WORK/frp/stage" "$FRP_TOKEN" "$FRP_WEB_PASSWORD" "$FRP_STCP_KEY" <<'PY'
import pathlib, sys
root, token, webpw, key = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
def fail(m):
    sys.exit('自检异常：' + m)
for role in ('TARGET', 'VISITOR'):
    d = root / 'clients' / role
    for name in ('install-task.ps1', '使用说明.txt'):
        b = (d / name).read_bytes()
        if not b.startswith(b'\xef\xbb\xbf'):
            fail('%s/%s 缺少 UTF-8 BOM' % (role, name))
    for name in ('install-task.ps1', 'run.bat', 'uninstall.bat', '使用说明.txt'):
        b = (d / name).read_bytes()
        if b.count(b'\n') != b.count(b'\r\n'):
            fail('%s/%s 不是 CRLF 换行' % (role, name))
    if b'\r' in (d / 'install.sh').read_bytes():
        fail('%s/install.sh 含 CR' % role)
    for name in ('run.bat', 'uninstall.bat'):
        (d / name).read_bytes().decode('ascii')
    text = (d / 'frpc.toml').read_text(encoding='utf-8')
    if 'xtcp' in text or 'natHole' in text:
        fail('%s 配置中出现了打洞（XTCP）相关内容' % role)
try:
    import tomllib
except ImportError:
    print('[信息] Python 低于 3.11，跳过 TOML 解析检查（部署时由 frp 官方 verify 校验）')
    sys.exit(0)
s = tomllib.loads((root / 'frps.toml').read_text(encoding='utf-8'))
if s['auth']['token'] != token or s['webServer']['password'] != webpw:
    fail('frps.toml 中的字符串转义不正确')
if s['proxyBindAddr'] != '127.0.0.1' or s['transport']['tls']['force'] is not True:
    fail('frps.toml 安全设置不正确')
t = tomllib.loads((root / 'clients/TARGET/frpc.toml').read_text(encoding='utf-8'))
v = tomllib.loads((root / 'clients/VISITOR/frpc.toml').read_text(encoding='utf-8'))
p, vi = t['proxies'][0], v['visitors'][0]
if t['auth']['token'] != token or v['auth']['token'] != token:
    fail('客户端 Token 不正确')
if p['type'] != 'stcp' or vi['type'] != 'stcp' or vi['serverName'] != p['name']:
    fail('STCP 配置不匹配')
if p['secretKey'] != key or vi['secretKey'] != key:
    fail('STCP 访问密钥不匹配')
if 'visitors' in t or 'proxies' in v or len(t['proxies']) != 1 or len(v['visitors']) != 1:
    fail('TARGET / VISITOR 角色内容不正确')
if vi['bindAddr'] != '127.0.0.1' or vi['bindPort'] != 9969 or p['localPort'] != 3389:
    fail('端口设置不正确')
PY

    make_zip "$WORK/frp/stage/clients" "$WORK/clients.zip"
    python3 - "$WORK/clients.zip" <<'PY'
import sys, zipfile
names = set(zipfile.ZipFile(sys.argv[1]).namelist())
for role in ('TARGET', 'VISITOR'):
    for f in ('frpc.toml', 'ca.crt', 'run.bat', 'uninstall.bat', 'install-task.ps1', 'install.sh', '使用说明.txt'):
        if '%s/%s' % (role, f) not in names:
            sys.exit('自检异常：ZIP 中缺少 %s/%s' % (role, f))
if any(n.endswith(('.key', '.csr', '.exe')) for n in names):
    sys.exit('自检异常：ZIP 中不应有私钥或程序文件')
PY
    install -d -m 700 "$WORK/badzip"
    : > "$WORK/badzip/server.key"
    if make_zip "$WORK/badzip" "$WORK/bad.zip" 2>/dev/null; then die '自检异常：私钥被放入了 ZIP。'; fi

    [[ $(label_clean 'My VPS_01!') == My-VPS-01 ]] || die '自检异常：节点名称清理不正确。'
    [[ $(label_clean '...') == server ]] || die '自检异常：空节点名称未使用默认值。'
    label_valid node-01 || die '自检异常：合法节点名称被拒绝。'
    ! label_valid 'bad;name' || die '自检异常：非法节点名称被接受。'
    ! label_valid '-bad' || die '自检异常：以连字符开头的节点名称被接受。'
    printf 'aaaa  frp_x_linux_amd64.tar.gz\n%s  frp_0.72.1_linux_amd64.tar.gz\n' "$(printf 'A%.0s' {1..64})" > "$WORK/frp_sha256_checksums.txt"
    [[ $(checksum_of frp_0.72.1_linux_amd64.tar.gz) == "$(printf 'a%.0s' {1..64})" ]] || die '自检异常：校验文件解析不正确。'
    ! checksum_of frp_x_linux_amd64.tar.gz >/dev/null || die '自检异常：无效的 SHA256 被接受。'
    ! is_public_v4 10.0.0.1 || die '自检异常：私有地址被当成公网地址。'
    ! is_public_v4 100.64.0.1 || die '自检异常：CGNAT 地址被当成公网地址。'
    is_public_v4 8.8.8.8 || die '自检异常：公网地址校验失败。'
    install -d "$WORK/root/mine" "$WORK/root/other"
    : > "$WORK/root/mine/$EXPORT_MARK"
    export_dir_free new "$WORK/root" || die '自检异常：不存在的导出目录被拒绝。'
    export_dir_free mine "$WORK/root" || die '自检异常：本脚本的导出目录被拒绝。'
    ! export_dir_free other "$WORK/root" || die '自检异常：其它程序的目录被当成导出目录。'
    ok '自检通过：证书、frps / frpc 配置（STCP 纯中转）、Windows / Linux 客户端安装脚本、客户端包、导出目录与输入校验。'
    printf '自检不修改系统，不访问网络；部署时还会用 frp 官方程序校验配置（frps / frpc verify）。\n'
}

# ------------------------------------------------------------------ 主流程 ----
usage() {
    printf '用法：\n'
    printf '  bash deploy.sh               交互式部署 frp 纯中转服务端（再次运行即重新部署）\n'
    printf '  bash deploy.sh --uninstall   卸载本脚本部署的 frps\n'
    printf '  bash deploy.sh --self-test   在临时目录生成配置并自检，不修改系统\n'
    printf '  bash deploy.sh --help        显示本帮助\n'
    printf '支持 Debian 11+ / Ubuntu 20.04+（amd64、arm64），需要 root 在交互式终端运行。\n'
    printf 'frp 程序在线从 GitHub 官方 Releases 获取，详见 README.md。\n'
}

main() {
    set -Eeuo pipefail
    umask 077
    preflight
    WORK=$(mktemp -d /root/.frp-deploy.XXXXXXXX)
    trap on_exit EXIT
    trap 'fail_trap "$?" "$LINENO"' ERR
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    banner 'frp 纯中转（STCP）一键部署'

    step '准备工作'
    note "系统：${OS_NAME:-未知} / $ARCH"
    detect_existing
    ensure_deps

    PHASE='收集部署选项'
    collect_label
    collect_ip
    collect_version
    collect_ports
    collect_relay
    collect_keys

    show_summary
    if ! yesno '开始部署？' y; then
        note '已取消，未部署 frps。'
        exit 0
    fi

    stage_frp
    install_frps
    setup_ufw
    export_clients
    write_summary_file

    PHASE='完成'
    frame_open '部署完成' "$GREEN$BOLD"
    tail -n +3 "$EXPORT_ROOT/部署摘要.txt"
    frame_close "$GREEN$BOLD"
    legacy_export_note
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1-} in
        '') main ;;
        --uninstall) uninstall ;;
        --self-test) self_test ;;
        -h|--help) usage ;;
        *) usage; exit 2 ;;
    esac
fi
