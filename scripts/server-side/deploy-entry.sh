#!/usr/bin/env bash
#
# SSH forced-command 入口：接收 revision（SSH_ORIGINAL_COMMAND），
# 可选从 stdin 接收 git bundle（国内机常无法直连 GitHub），
# 本机构建后 sudo 安装。
#
# CI：ssh host <sha> < bundle
# 本地已有该提交时可：ssh host <sha> </dev/null

set -euo pipefail

REPO_DIR="${DASHCAM_REPO_DIR:-/var/lib/dashcam/repo}"
STAGING_BASE="/var/tmp/dashcam-staging"
LOCK_FILE="${STAGING_BASE}/deploy.lock"
MAX_BUNDLE_SIZE=$((200 * 1024 * 1024))
MAX_ARCHIVE_SIZE=$((200 * 1024 * 1024))

log_info() { echo "[INFO] $*" >&2; }
log_error() { echo "[ERROR] $*" >&2; }

resolve_revision() {
    local raw="${SSH_ORIGINAL_COMMAND:-}"
    if [[ -z "${raw}" && $# -gt 0 ]]; then
        raw="$1"
    fi
    raw="$(printf '%s' "${raw}" | tr -d '[:space:]')"
    if [[ ! "${raw}" =~ ^[0-9a-f]{40}$ ]]; then
        log_error "需要 40 字符 git SHA，收到: ${raw:-<empty>}"
        exit 1
    fi
    printf '%s\n' "${raw}"
}

ensure_writable_staging() {
    mkdir -p "${STAGING_BASE}" 2>/dev/null || true
    chmod 1777 "${STAGING_BASE}" 2>/dev/null || true
    if [[ ! -d "${STAGING_BASE}" || ! -w "${STAGING_BASE}" ]]; then
        log_error "暂存目录不可写: ${STAGING_BASE}"
        exit 1
    fi
}

receive_optional_bundle() {
    local bundle_file="$1"
    # 无 stdin 或空：跳过
    if [[ -t 0 ]]; then
        return 1
    fi
    # 读完 stdin；0 字节视为无 bundle
    dd bs=65536 of="${bundle_file}" 2>/dev/null || true
    local size
    size="$(stat -c%s "${bundle_file}" 2>/dev/null || echo 0)"
    if [[ "${size}" -eq 0 ]]; then
        rm -f "${bundle_file}"
        return 1
    fi
    if [[ "${size}" -gt "${MAX_BUNDLE_SIZE}" ]]; then
        rm -f "${bundle_file}"
        log_error "git bundle 过大: ${size}"
        exit 1
    fi
    log_info "收到 git bundle: ${size} bytes"
    return 0
}

ensure_revision() {
    local revision="$1"
    local bundle_file="$2"

    if [[ ! -d "${REPO_DIR}/.git" ]]; then
        log_error "缺少仓库 ${REPO_DIR}，请先用 install-on-server / 同步种子仓库"
        exit 1
    fi

    if git -C "${REPO_DIR}" cat-file -e "${revision}^{commit}" 2>/dev/null; then
        log_info "本地已有提交 ${revision}"
    else
        if [[ -z "${bundle_file}" || ! -f "${bundle_file}" ]]; then
            log_error "本地无 ${revision}，且未收到 git bundle（服务器可能无法访问 GitHub）"
            exit 1
        fi
        log_info "从 bundle 导入提交..."
        git -C "${REPO_DIR}" bundle verify "${bundle_file}" >&2
        # CI bundle 通常带临时分支 ref；同时尝试按 SHA 取
        git -C "${REPO_DIR}" fetch "${bundle_file}" \
            "+refs/heads/*:refs/remotes/bundle/*" \
            "+HEAD:refs/remotes/bundle/HEAD" || true
        git -C "${REPO_DIR}" fetch "${bundle_file}" "${revision}" || true
        if ! git -C "${REPO_DIR}" cat-file -e "${revision}^{commit}" 2>/dev/null; then
            log_error "bundle 中仍找不到 ${revision}"
            exit 1
        fi
    fi

    log_info "检出 ${revision}"
    git -C "${REPO_DIR}" checkout --force --detach "${revision}"
    git -C "${REPO_DIR}" reset --hard "${revision}"
    git -C "${REPO_DIR}" clean -fdx --exclude=node_modules --exclude=.pnpm-store
}

build_and_manifest() {
    local revision="$1"
    local run_id="${GITHUB_RUN_ID:-server}"
    local build_time
    build_time="$(date -u +%Y%m%d-%H%M%S)"

    log_info "安装依赖..."
    (
        cd "${REPO_DIR}"
        export CI=1
        export NODE_ENV=production
        # 优先国内镜像（若用户已 config 则沿用）
        pnpm install --frozen-lockfile
    )

    log_info "构建..."
    (
        cd "${REPO_DIR}"
        export NODE_ENV=production
        pnpm run build
    )

    if [[ ! -d "${REPO_DIR}/dist" || ! -f "${REPO_DIR}/dist/index.html" ]]; then
        log_error "构建未产出 dist/index.html"
        exit 1
    fi

    log_info "生成 build-manifest.txt ..."
    local manifest="${REPO_DIR}/build-manifest.txt"
    (
        cd "${REPO_DIR}/dist"
        find . -type f ! -name 'health.json' | sed 's|^\./||' | sort | while read -r file; do
            sha256sum "$file"
        done >"${manifest}"
        echo "REVISION=${revision}" >>"${manifest}"
        echo "BUILD_TIME=${build_time}" >>"${manifest}"
        echo "GITHUB_RUN_ID=${run_id}" >>"${manifest}"

        local fingerprint version
        fingerprint="$(grep -v '^[0-9a-f]\{64\}  health\.json$' "${manifest}" | sha256sum | cut -c1-8)"
        version="${revision:0:8}-${fingerprint}"

        if [[ -f health.json ]]; then
            sed -i "s/__VERSION_PLACEHOLDER__/${version}/g" health.json
            sed -i "s/__REVISION_PLACEHOLDER__/${revision}/g" health.json
            sed -i "s/__BUILD_TIME_PLACEHOLDER__/${build_time}/g" health.json
            sha256sum health.json >>"${manifest}"
        fi
        printf '%s\n' "${version}" >"${REPO_DIR}/.dashcam-build-version"
    )
}

package_bundle_tar() {
    local bundle_dir archive
    bundle_dir="$(mktemp -d -p "${STAGING_BASE}" "bundle.XXXXXXXXXX")"
    archive="$(mktemp -p "${STAGING_BASE}" "upload.XXXXXXXXXX.tar.gz")"

    cp -a "${REPO_DIR}/dist/." "${bundle_dir}/"
    cp -f "${REPO_DIR}/build-manifest.txt" "${bundle_dir}/"
    tar -C "${bundle_dir}" -czf "${archive}" .
    rm -rf "${bundle_dir}"

    local size
    size="$(stat -c%s "${archive}")"
    if [[ "${size}" -eq 0 || "${size}" -gt "${MAX_ARCHIVE_SIZE}" ]]; then
        rm -f "${archive}"
        log_error "归档大小异常: ${size}"
        exit 1
    fi
    log_info "本机构建包: ${size} bytes"
    printf '%s\n' "${archive}"
}

main() {
    local revision
    revision="$(resolve_revision "$@")"
    log_info "==================== 服务器构建部署 ===================="
    log_info "Revision: ${revision}"

    ensure_writable_staging

    exec 9>"${LOCK_FILE}"
    if ! flock -n 9; then
        log_error "已有部署在进行中"
        exit 1
    fi

    local bundle_file=""
    local tmp_bundle
    tmp_bundle="$(mktemp -p "${STAGING_BASE}" "gitbundle.XXXXXXXXXX")"
    if receive_optional_bundle "${tmp_bundle}"; then
        bundle_file="${tmp_bundle}"
    else
        rm -f "${tmp_bundle}"
    fi

    ensure_revision "${revision}" "${bundle_file}"
    rm -f "${bundle_file}"

    build_and_manifest "${revision}"

    local archive version
    archive="$(package_bundle_tar)"
    version="$(cat "${REPO_DIR}/.dashcam-build-version" 2>/dev/null || true)"

    cleanup_archive() { rm -f "${archive}"; }
    trap cleanup_archive EXIT

    log_info "提权安装 release..."
    sudo -n /usr/local/bin/dashcam-deploy --archive "${archive}"

    trap - EXIT
    rm -f "${archive}"

    log_info "==================== 部署成功 ===================="
    if [[ -n "${version}" ]]; then
        log_info "Version: ${version}"
        printf 'OK %s %s\n' "${revision}" "${version}"
    else
        printf 'OK %s\n' "${revision}"
    fi
}

main "$@"
