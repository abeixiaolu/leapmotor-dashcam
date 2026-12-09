#!/usr/bin/env bash
#
# 在生产服务器上以 root 执行：安装部署入口、Node/pnpm、克隆仓库。
#
# 用法（仓库根目录）：
#   scp -r scripts/server-side scripts/lib ubuntu@HOST:/tmp/dashcam-install-src
#   ssh ubuntu@HOST 'sudo bash /tmp/dashcam-install-src/server-side/install-on-server.sh'
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "${SRC_DIR}/deploy-wrapper.sh" ]]; then
    SRC_DIR="/tmp/dashcam-install"
fi
# 支持 scp 了整个 scripts/ 目录的布局
if [[ ! -f "${SRC_DIR}/deploy-wrapper.sh" && -f "${SRC_DIR}/server-side/deploy-wrapper.sh" ]]; then
    LIB_SRC="${SRC_DIR}/lib"
    SRC_DIR="${SRC_DIR}/server-side"
elif [[ -f "${SRC_DIR}/../lib/fingerprint.sh" ]]; then
    LIB_SRC="${SRC_DIR}/../lib"
else
    LIB_SRC="${SRC_DIR}"
fi

REPO_URL="${DASHCAM_REPO_URL:-https://github.com/abeixiaolu/leapmotor-dashcam.git}"
REPO_DIR="/var/lib/dashcam/repo"
NODE_MAJOR=22
PNPM_VERSION="12.18.0"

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

echo "[INFO] 安装 Node.js ${NODE_MAJOR} / pnpm ${PNPM_VERSION} ..."
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v 2>/dev/null | sed 's/^v//' | cut -d. -f1)" != "${NODE_MAJOR}" ]]; then
    apt-get update -y
    apt-get install -y ca-certificates curl gnupg
    mkdir -p /etc/apt/keyrings
    if [[ ! -f /etc/apt/keyrings/nodesource.gpg ]]; then
        curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
            | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
    fi
    echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
        >/etc/apt/sources.list.d/nodesource.list
    apt-get update -y
    apt-get install -y nodejs
fi
# 国内机房直连 npmjs / corepack 常超时，改用 npmmirror
rm -f /usr/bin/pnpm /usr/bin/pnpx 2>/dev/null || true
npm install -g "pnpm@${PNPM_VERSION}" --registry=https://registry.npmmirror.com --force
node -v
pnpm -v

if [[ -f "${LIB_SRC}/fingerprint.sh" ]]; then
    mkdir -p /usr/local/lib/dashcam
    install -m 644 -o root -g root "${LIB_SRC}/fingerprint.sh" /usr/local/lib/dashcam/fingerprint.sh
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

mkdir -p /var/tmp/dashcam-staging /var/lib/dashcam
chmod 1777 /var/tmp/dashcam-staging
chown dashcam-deploy:dashcam-deploy /var/lib/dashcam

if [[ ! -d "${REPO_DIR}/.git" ]]; then
    echo "[INFO] 尝试克隆 ${REPO_URL} → ${REPO_DIR}"
    if ! sudo -u dashcam-deploy -H git clone "${REPO_URL}" "${REPO_DIR}"; then
        echo "[WARN] 无法从 GitHub 克隆。请从可访问环境同步种子仓库到 ${REPO_DIR}" >&2
        echo "[WARN] 之后 CI 会通过 git bundle 补齐新提交。" >&2
        mkdir -p "${REPO_DIR}"
        chown dashcam-deploy:dashcam-deploy "${REPO_DIR}"
    fi
else
    echo "[INFO] 仓库已存在: ${REPO_DIR}"
    sudo -u dashcam-deploy -H git -C "${REPO_DIR}" remote set-url origin "${REPO_URL}" || true
fi

# 依赖镜像（务必在用户 HOME 下配置，避免 cwd 落在他人目录）
sudo -u dashcam-deploy -H bash -c 'cd /tmp && npm config set registry https://registry.npmmirror.com'
sudo -u dashcam-deploy -H bash -c 'cd /tmp && pnpm config set registry https://registry.npmmirror.com'

AUTH_KEYS="/home/dashcam-deploy/.ssh/authorized_keys"
if [[ -f "${AUTH_KEYS}" ]]; then
    if grep -q 'command="/usr/local/bin/dashcam-deploy-entry"' "${AUTH_KEYS}"; then
        echo "[INFO] authorized_keys 已指向 deploy-entry"
    elif grep -q 'command="sudo /usr/local/bin/dashcam-deploy"' "${AUTH_KEYS}"; then
        sed -i 's#command="sudo /usr/local/bin/dashcam-deploy"#command="/usr/local/bin/dashcam-deploy-entry"#' "${AUTH_KEYS}"
        echo "[INFO] 已更新 authorized_keys → deploy-entry"
    else
        echo "[WARN] 请确认 authorized_keys 的 command= 为 /usr/local/bin/dashcam-deploy-entry" >&2
    fi
    chmod 600 "${AUTH_KEYS}"
    chown dashcam-deploy:dashcam-deploy "${AUTH_KEYS}"
fi

# dashcam-deploy 需要能跑 node/pnpm/git
if ! sudo -u dashcam-deploy bash -lc 'command -v node && command -v pnpm && command -v git'; then
    echo "[ERROR] dashcam-deploy 用户找不到 node/pnpm/git" >&2
    exit 1
fi

echo "[INFO] 安装完成"
ls -la /usr/local/bin/dashcam-deploy /usr/local/bin/dashcam-deploy-entry /etc/sudoers.d/dashcam-deploy
sudo -u dashcam-deploy git -C "${REPO_DIR}" rev-parse --short HEAD || true
