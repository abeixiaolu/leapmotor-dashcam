#!/usr/bin/env bash
#
# SSH forced-command 入口：先以 dashcam-deploy 用户接收归档，再 sudo 安装。
#
# 安装位置：/usr/local/bin/dashcam-deploy-entry
# authorized_keys:
#   command="/usr/local/bin/dashcam-deploy-entry",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ...
#
# 为何不直接 sudo 读 stdin：
# 全局 Defaults use_pty 会把二进制 stdin 经 PTY 中继，GitHub Actions（高 RTT）
# → 国内机房时吞吐塌到约 10KB/s，表现为卡在「等待构建归档…」直至 timeout。

set -euo pipefail

STAGING_BASE="/var/tmp/dashcam-staging"
MAX_ARCHIVE_SIZE=$((200 * 1024 * 1024))
# SSH/管道上单次 read 常只有 16–64KB；短读不等于 EOF，只有 0 字节才结束
CHUNK_SIZE=$((64 * 1024))
LOG_EVERY=$((2 * 1024 * 1024))

log_info() { echo "[INFO] $*" >&2; }
log_error() { echo "[ERROR] $*" >&2; }

# 暂存目录由 root 预置为 1777；入口用户通常改不了权限，失败时不要中断收包
mkdir -p "${STAGING_BASE}" 2>/dev/null || true
chmod 1777 "${STAGING_BASE}" 2>/dev/null || true
if [[ ! -d "${STAGING_BASE}" || ! -w "${STAGING_BASE}" ]]; then
    log_error "暂存目录不可写: ${STAGING_BASE}（请 root 执行: mkdir -p ${STAGING_BASE} && chmod 1777 ${STAGING_BASE}）"
    exit 1
fi

archive="$(mktemp -p "${STAGING_BASE}" "upload.XXXXXXXXXX.tar.gz")"
chunk="$(mktemp -p "${STAGING_BASE}" "chunk.XXXXXXXXXX")"

cleanup() {
    rm -f "${archive}" "${chunk}"
}
trap cleanup EXIT

log_info "等待构建归档..."

received=0
last_logged=0
: >"${archive}"
while ((received <= MAX_ARCHIVE_SIZE)); do
    dd bs="${CHUNK_SIZE}" count=1 of="${chunk}" 2>/dev/null || true
    part_size="$(stat -c%s "${chunk}" 2>/dev/null || echo 0)"
    if [[ "${part_size}" -eq 0 ]]; then
        break
    fi
    cat "${chunk}" >>"${archive}"
    received=$((received + part_size))
    if ((received - last_logged >= LOG_EVERY)); then
        log_info "已接收: ${received} bytes"
        last_logged=${received}
    fi
done

if [[ "${received}" -eq 0 ]]; then
    log_error "接收到空归档"
    exit 1
fi

if [[ "${received}" -gt "${MAX_ARCHIVE_SIZE}" ]]; then
    log_error "归档超过大小限制: ${received} > ${MAX_ARCHIVE_SIZE}"
    exit 1
fi

log_info "归档接收完成: ${received} bytes"

# 仅把路径交给提权脚本；二进制不再经过 sudo stdin/PTY
sudo -n /usr/local/bin/dashcam-deploy --archive "${archive}"
