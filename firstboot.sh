#!/usr/bin/env bash

set -Eeuo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly BBR_SYSCTL_FILE="/etc/sysctl.d/99-bbr.conf"
readonly NXTRACE_URL="${NXTRACE_URL:-https://nxtrace.org/nt}"

NXTRACE_TMP=""
CURRENT_STEP="启动检查"
CURRENT_COMMAND="脚本启动"
C_DIM=""
C_CYAN=""
C_RED=""
C_RESET=""

log() {
    printf '\n%s[%s]%s %s%s%s\n' \
        "$C_DIM" "$(date '+%F %T')" "$C_RESET" "$C_CYAN" "$*" "$C_RESET"
}

die() {
    printf '\n%s[%s] 部署失败，已停止，不会执行后续步骤。%s\n' "$C_RED" "$SCRIPT_NAME" "$C_RESET" >&2
    printf '步骤：%s\n错误：%s\n' "$CURRENT_STEP" "$*" >&2
    exit 1
}

run_step() {
    local step="$1"
    local previous_step="$CURRENT_STEP"
    local previous_command="$CURRENT_COMMAND"
    shift

    CURRENT_STEP="$step"
    printf -v CURRENT_COMMAND '%q ' "$@"
    CURRENT_COMMAND="${CURRENT_COMMAND% }"
    log "$CURRENT_STEP"
    "$@"

    CURRENT_STEP="$previous_step"
    CURRENT_COMMAND="$previous_command"
}

cleanup() {
    if [[ -n "${NXTRACE_TMP:-}" ]]; then
        rm -f -- "$NXTRACE_TMP"
    fi
}

on_error() {
    local exit_code=$?
    local line_number="${1:-未知}"
    local trap_command="${2:-未知}"

    # Prevent a second ERR trap while printing the failure details.
    trap - ERR
    printf '\n%s[%s] 部署失败，已停止，不会执行后续步骤。%s\n' "$C_RED" "$SCRIPT_NAME" "$C_RESET" >&2
    printf '步骤：%s\n步骤命令：%s\n失败位置：%s\n行号：第 %s 行\n退出码：%s\n' \
        "$CURRENT_STEP" "${CURRENT_COMMAND:-未知}" "$trap_command" "$line_number" "$exit_code" >&2
    printf '请修复上述错误后重新运行脚本。\n' >&2
    exit "$exit_code"
}

trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT

if [[ $# -gt 0 ]]; then
    printf '此脚本不接受参数；是否重启由系统状态自动判断。\n' >&2
    exit 2
fi

CURRENT_STEP="环境检查"
CURRENT_COMMAND="检查 root 权限"
[[ "$EUID" -eq 0 ]] || die "请以 root 身份运行。"
CURRENT_COMMAND="检查 apt-get"
command -v apt-get >/dev/null 2>&1 || die "找不到 apt-get；此脚本适用于 Debian/Ubuntu。"
CURRENT_COMMAND="检查 systemctl"
command -v systemctl >/dev/null 2>&1 || die "找不到 systemctl；此脚本适用于使用 systemd 的虚拟机。"

if [[ -r /etc/os-release ]]; then
    CURRENT_COMMAND="加载 /etc/os-release"
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|ubuntu|linuxmint|pop)
            ;;
        *)
            die "不支持的系统：${PRETTY_NAME:-未知}。"
            ;;
    esac
else
    die "找不到 /etc/os-release，无法确认系统类型。"
fi

LOG_FILE="/var/log/firstboot.log"
if ! touch "$LOG_FILE" 2>/dev/null; then
    LOG_FILE="/tmp/firstboot.log"
    touch "$LOG_FILE"
fi
exec 3>&1
if [[ -t 3 ]]; then
    C_DIM=$'\033[90m'
    C_CYAN=$'\033[36m'
    C_RED=$'\033[31m'
    C_RESET=$'\033[0m'
fi
if command -v stdbuf >/dev/null 2>&1; then
    exec > >(stdbuf -oL tee >(sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE")) 2>&1
else
    exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE")) 2>&1
fi

log "日志文件：$LOG_FILE"
if [[ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ]] && [[ -z "${TMUX:-}" && -z "${STY:-}" ]]; then
    log "警告：当前是 SSH 直连会话，full-upgrade 期间断线可能导致 dpkg 半配置；建议在 tmux/screen 中运行。"
fi

apt_noninteractive() {
    DEBIAN_FRONTEND=noninteractive apt-get "$@"
}

download_nxtrace() {
    if ! NXTRACE_TMP="$(mktemp)"; then
        NXTRACE_TMP=""
        log "nxtrace：创建临时文件失败，已跳过。"
        return 0
    fi
    if ! curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --proto '=https' \
        --proto-redir '=https' \
        --tlsv1.2 \
        --retry 3 \
        --connect-timeout 15 \
        --max-time 120 \
        "$NXTRACE_URL" \
        --output "$NXTRACE_TMP"; then
        rm -f -- "$NXTRACE_TMP"
        NXTRACE_TMP=""
        log "nxtrace 下载失败，已跳过（不影响 BBR 和后续步骤）。"
        return 0
    fi
    if ! bash "$NXTRACE_TMP"; then
        rm -f -- "$NXTRACE_TMP"
        NXTRACE_TMP=""
        log "nxtrace 安装失败，已跳过（不影响 BBR 和后续步骤）。"
        return 0
    fi
}

run_step "更新软件包索引" apt-get update

run_step "执行系统完整升级" apt_noninteractive \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    full-upgrade -y

run_step "清理不再需要的软件包" apt_noninteractive autoremove -y

run_step "安装常用工具" apt_noninteractive install -y \
    wget \
    curl \
    unzip \
    tar \
    cron \
    socat \
    bash-completion \
    command-not-found \
    htop \
    vim \
    dnsutils \
    iperf3 \
    mtr-tiny \
    vnstat \
    lsof \
    systemd-timesyncd \
    jq

configure_shell_colors() {
    local bashrc="/root/.bashrc"

    if [[ ! -e "$bashrc" ]]; then
        : > "$bashrc"
    fi

    if grep -qF "alias ls='ls --color=auto'" "$bashrc"; then
        log "root 的 ls 颜色配置已存在，跳过。"
        return 0
    fi

    cat >> "$bashrc" <<'EOF'

# firstboot: enable colorized ls/grep
if [ -x /usr/bin/dircolors ]; then
    eval "$(dircolors -b)"
    alias ls='ls --color=auto'
    alias grep='grep --color=auto'
    alias ll='ls -alF'
    alias la='ls -A'
    alias l='ls -CF'
fi
EOF
    log "已写入 $bashrc 颜色配置（重新登录后生效）。"
}

configure_bbr() {
    local available current_cc current_qdisc backup_file

    command -v sysctl >/dev/null 2>&1 || \
        die "找不到 sysctl 命令，无法配置 BBR。"
    [[ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]] || \
        die "当前内核没有 tcp_available_congestion_control，无法配置 BBR。"

    available="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
    if ! grep -qw bbr <<<"$available" && command -v modprobe >/dev/null 2>&1; then
        run_step "加载 tcp_bbr 内核模块" modprobe tcp_bbr
        available="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
    fi

    grep -qw bbr <<<"$available" || \
        die "当前内核不支持 BBR（可用算法：$available）。请更换支持 BBR 的内核后再运行。"

    current_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
    current_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"

    if [[ -f "$BBR_SYSCTL_FILE" ]] && ! grep -Eq \
        '^[[:space:]]*net\.core\.default_qdisc[[:space:]]*=[[:space:]]*fq[[:space:]]*$' \
        "$BBR_SYSCTL_FILE"; then
        backup_file="${BBR_SYSCTL_FILE}.bak.$(date '+%Y%m%d%H%M%S')"
        cp -a -- "$BBR_SYSCTL_FILE" "$backup_file"
        log "已备份原有 BBR 配置：$backup_file"
    elif [[ -f "$BBR_SYSCTL_FILE" ]] && ! grep -Eq \
        '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*bbr[[:space:]]*$' \
        "$BBR_SYSCTL_FILE"; then
        backup_file="${BBR_SYSCTL_FILE}.bak.$(date '+%Y%m%d%H%M%S')"
        cp -a -- "$BBR_SYSCTL_FILE" "$backup_file"
        log "已备份原有 BBR 配置：$backup_file"
    fi

    install -d -m 0755 /etc/sysctl.d
    printf '%s\n' \
        'net.core.default_qdisc = fq' \
        'net.ipv4.tcp_congestion_control = bbr' \
        > "$BBR_SYSCTL_FILE"
    chmod 0644 "$BBR_SYSCTL_FILE"

    # If BBR is a loadable module, load it on every boot before sysctl is applied.
    if [[ -d /etc/modules-load.d ]] && [[ -e /sys/module/tcp_bbr ]]; then
        printf 'tcp_bbr\n' > /etc/modules-load.d/tcp_bbr.conf
        chmod 0644 /etc/modules-load.d/tcp_bbr.conf
    fi

    log "应用 BBR + FQ 配置。"
    sysctl --system

    current_cc="$(sysctl -n net.ipv4.tcp_congestion_control)"
    current_qdisc="$(sysctl -n net.core.default_qdisc)"
    [[ "$current_cc" == "bbr" ]] || die "BBR 未生效，当前拥塞控制算法为：$current_cc"
    [[ "$current_qdisc" == "fq" ]] || die "FQ 未生效，当前默认队列规则为：$current_qdisc"
}

run_step "配置 root shell 颜色" configure_shell_colors

run_step "配置并验证 BBR + FQ" configure_bbr

run_step "下载并安装 nxtrace" download_nxtrace

final_cc="$(sysctl -n net.ipv4.tcp_congestion_control)"
final_qdisc="$(sysctl -n net.core.default_qdisc)"
log "部署完成：BBR=$final_cc，FQ=$final_qdisc。"

need_reboot() {
    local running latest

    if [[ -f /var/run/reboot-required ]]; then
        log "检测到 /var/run/reboot-required，需要重启。"
        if [[ -s /var/run/reboot-required.pkgs ]]; then
            log "触发包：$(tr '\n' ' ' < /var/run/reboot-required.pkgs)"
        fi
        return 0
    fi

    running="$(uname -r)"
    latest="$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V | tail -n 1)"
    if [[ -n "$latest" && "$latest" != "$running" ]] && dpkg --compare-versions "$latest" gt "$running"; then
        log "运行内核 $running，已安装更新的内核 $latest，需要重启。"
        return 0
    fi

    log "运行内核 $running，未检测到需要重启的系统状态。"
    return 1
}

CURRENT_STEP="检查是否需要重启"
CURRENT_COMMAND="need_reboot"
if need_reboot; then
    CURRENT_STEP="重启系统"
    CURRENT_COMMAND="systemctl reboot"
    log "所有步骤完成，系统将在 5 秒后重启。"
    sleep 5
    sync
    systemctl reboot
else
    log "不需要重启，脚本结束。"
fi
