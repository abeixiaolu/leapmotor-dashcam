#!/usr/bin/env bash
#
# 在生产服务器上以 root 执行：安装/更新部署入口，避免归档经 sudo PTY。
#
# 用法（在仓库根目录）：
#   scp scripts/server-side/deploy-wrapper.sh \
#       scripts/server-side/deploy-entry.sh \
#       scripts/server-side/sudoers-dashcam-deploy \
#       scripts/server-side/install-on-server.sh \
#       scripts/lib/fingerprint.sh \
#       root@124.223.96.15:/tmp/dashcam-install/
#   ssh root@124.223.96.15 'bash /tmp/dashcam-install/install-on-server.sh'
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "${SRC_DIR}/deploy-wrapper.sh" ]]; then
    SRC_DIR="/tmp/dashcam-install"
fi

need() {
    local f="$1"
    if [[ ! -f "${SRC_DIR}/${f}" ]]; then
        echo "[ERROR] 缺少 ${SRC_DIR}/${f}" >&2
        exit 1
    fi
}

need deploy-wrapper.sh
need deploy-entry.sh
need sudoers-dashcam-deploy

if [[ -f "${SRC_DIR}/fingerprint.sh" ]]; then
    mkdir -p /usr/local/lib/dashcam
    install -m 644 -o root -g root "${SRC_DIR}/fingerprint.sh" /usr/local/lib/dashcam/fingerprint.sh
elif [[ -f /usr/local/lib/dashcam/fingerprint.sh ]]; then
    echo "[INFO] 保留已有 fingerprint.sh"
else
    echo "[ERROR] 缺少 fingerprint.sh" >&2
    exit 1
fi

install -m 755 -o root -g root "${SRC_DIR}/deploy-wrapper.sh" /usr/local/bin/dashcam-deploy
install -m 755 -o root -g root "${SRC_DIR}/deploy-entry.sh" /usr/local/bin/dashcam-deploy-entry

install -m 440 -o root -g root "${SRC_DIR}/sudoers-dashcam-deploy" /etc/sudoers.d/dashcam-deploy
visudo -c -f /etc/sudoers.d/dashcam-deploy

mkdir -p /var/tmp/dashcam-staging
chmod 1777 /var/tmp/dashcam-staging

AUTH_KEYS="/home/dashcam-deploy/.ssh/authorized_keys"
if [[ -f "${AUTH_KEYS}" ]]; then
    # 将 forced command 从「直接 sudo 读 stdin」改为 entry 先收包
    if grep -q 'command="/usr/local/bin/dashcam-deploy-entry"' "${AUTH_KEYS}"; then
        echo "[INFO] authorized_keys 已指向 deploy-entry"
    elif grep -q 'command="sudo /usr/local/bin/dashcam-deploy"' "${AUTH_KEYS}"; then
        sed -i 's#command="sudo /usr/local/bin/dashcam-deploy"#command="/usr/local/bin/dashcam-deploy-entry"#' "${AUTH_KEYS}"
        echo "[INFO] 已更新 authorized_keys forced command → deploy-entry"
    else
        echo "[WARN] 未能自动改写 authorized_keys，请手动将 command= 设为 /usr/local/bin/dashcam-deploy-entry" >&2
    fi
    chmod 600 "${AUTH_KEYS}"
    chown dashcam-deploy:dashcam-deploy "${AUTH_KEYS}"
else
    echo "[WARN] 未找到 ${AUTH_KEYS}" >&2
fi

echo "[INFO] 安装完成"
ls -la /usr/local/bin/dashcam-deploy /usr/local/bin/dashcam-deploy-entry /etc/sudoers.d/dashcam-deploy
