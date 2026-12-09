#!/usr/bin/env bash
#
# GitHub Actions → 通知服务器：传递 SHA + git bundle，服务器本机构建部署。
# 不上传 dist（避免大包经海外链路）；bundle 仅为源码对象。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DEPLOY_USER="${DEPLOY_USER:-}"
DEPLOY_HOST="${DEPLOY_HOST:-}"
REVISION="${REVISION:-}"

log_info() { echo "[INFO] $*" >&2; }
log_warn() { echo "[WARN] $*" >&2; }
log_error() { echo "[ERROR] $*" >&2; }

validate_params() {
    local missing=()
    [[ -z "${DEPLOY_USER}" ]] && missing+=("DEPLOY_USER")
    [[ -z "${DEPLOY_HOST}" ]] && missing+=("DEPLOY_HOST")
    [[ -z "${REVISION}" ]] && missing+=("REVISION")
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "缺少参数: ${missing[*]}"
        exit 1
    fi
    if [[ ! "${REVISION}" =~ ^[0-9a-f]{40}$ ]]; then
        log_error "REVISION 必须是 40 字符十六进制 SHA: ${REVISION}"
        exit 1
    fi
}

make_git_bundle() {
    local bundle_file="$1"
    local tip
    tip="$(git -C "${REPO_ROOT}" rev-parse --verify "${REVISION}^{commit}")"
    log_info "创建 git bundle（供服务器导入，无需访问 GitHub）..."
    # 裸 SHA 在部分 git 版本会生成 empty bundle；用临时 ref 打包完整历史
    git -C "${REPO_ROOT}" branch -f __dashcam_deploy_bundle "${tip}"
    git -C "${REPO_ROOT}" bundle create "${bundle_file}" __dashcam_deploy_bundle
    git -C "${REPO_ROOT}" branch -D __dashcam_deploy_bundle >/dev/null
    local size
    size=$(stat -f%z "${bundle_file}" 2>/dev/null || stat -c%s "${bundle_file}" 2>/dev/null)
    if [[ -z "${size}" || "${size}" -lt 100 ]]; then
        log_error "git bundle 异常过小: ${size:-0}"
        exit 1
    fi
    log_info "git bundle: ${size} bytes"
}

notify_server() {
    local bundle_file="$1"
    log_info "通知服务器构建并部署 ${REVISION} ..."
    log_info "目标: ${DEPLOY_USER}@${DEPLOY_HOST}"

    local output
    if ! output="$(
        ssh -o BatchMode=yes \
            -o StrictHostKeyChecking=yes \
            -o IdentitiesOnly=yes \
            -o IPQoS=throughput \
            -o ServerAliveInterval=15 \
            -o ServerAliveCountMax=20 \
            -o Compression=no \
            "${DEPLOY_USER}@${DEPLOY_HOST}" \
            "${REVISION}" \
            <"${bundle_file}" 2>&1
    )"; then
        printf '%s\n' "${output}" >&2
        log_error "服务器部署失败"
        return 1
    fi

    printf '%s\n' "${output}" >&2

    if ! printf '%s\n' "${output}" | grep -Eq "OK ${REVISION}( |$)"; then
        log_error "未看到服务器成功标记 OK ${REVISION}"
        return 1
    fi

    log_info "服务器已确认部署"
    return 0
}

verify_deployment() {
    log_info "验证 HTTP 健康检查..."
    sleep 2

    local health_url="https://dashcam.abei.me/health.json"
    local max_retries=8
    local retry=0
    local health_response=""

    while [[ ${retry} -lt ${max_retries} ]]; do
        log_info "尝试健康检查 ($((retry + 1))/${max_retries})..."
        if health_response="$(curl -sf --max-time 10 "${health_url}" 2>&1)"; then
            if ! printf '%s' "${health_response}" | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"'; then
                log_error "健康端点状态异常: ${health_response}"
                return 1
            fi
            if ! printf '%s' "${health_response}" | grep -q "\"revision\"[[:space:]]*:[[:space:]]*\"${REVISION}\""; then
                log_warn "revision 尚未切换，响应: ${health_response}"
                retry=$((retry + 1))
                sleep 3
                continue
            fi
            log_info "HTTP 健康检查通过"
            log_info "响应: ${health_response}"
            return 0
        fi
        log_warn "HTTP 请求失败，重试..."
        retry=$((retry + 1))
        sleep 3
    done

    log_error "HTTP 健康检查失败"
    return 1
}

main() {
    log_info "==================== 开始部署（服务器构建） ===================="
    log_info "Revision: ${REVISION}"
    log_info "Target: ${DEPLOY_USER}@${DEPLOY_HOST}"

    validate_params

    local bundle_file bundle_dir
    bundle_dir="$(mktemp -d)"
    bundle_file="${bundle_dir}/deploy.bundle"
    trap 'rm -rf "${bundle_dir}"' EXIT

    make_git_bundle "${bundle_file}"

    if notify_server "${bundle_file}"; then
        verify_deployment
        log_info "==================== 部署成功 ===================="
        log_info "访问地址: https://dashcam.abei.me"
        exit 0
    fi

    log_error "==================== 部署失败 ===================="
    exit 1
}

trap 'log_error "部署过程中发生错误，退出码: $?"' ERR
main "$@"
