# 部署文档

## 概述

GitHub Actions 负责测试与构建门禁；**生产构建在服务器本地完成**。  
CI 仅通过 SSH 把目标 git SHA 通知服务器。

## 部署流程

1. **PR 检查**：测试 + production build，不部署
2. **Master 部署**：push / `workflow_dispatch` 且测试通过后，SSH 通知服务器
3. **服务器**：`git fetch` → checkout SHA → `pnpm install` → `pnpm run build` → 校验并切换 release
4. **串行**：`deploy-production` concurrency 防止并发

## 部署架构

```
GitHub Actions
  ↓ 测试 + build gate
  ↓ SSH 仅传递 40 字符 SHA
  ↓
dashcam-deploy-entry（dashcam-deploy 用户）
  ↓ git fetch / checkout
  ↓ pnpm install + build
  ↓ 生成本地 tar.gz
  ↓ sudo dashcam-deploy --archive
提权安装
  ↓ 验证清单 / SHA256
  ↓ releases/<version> + 原子切换 current
  ↓ 健康检查，失败回滚
```

## 配置

- **[SERVER_SETUP.md](SERVER_SETUP.md)** - 服务器端（Node/pnpm、仓库克隆、forced command）
- **[SETUP_REQUIRED.md](SETUP_REQUIRED.md)** - GitHub Secrets / Variables

## 版本结构

```
/srv/dashcam/
├── current -> releases/<rev>-<fingerprint>/
├── releases/
└── .previous-release

/var/lib/dashcam/repo/          # dashcam-deploy 拉代码并构建
```

## 故障排查

### 卡在旧的「等待构建归档…」

说明 forced command 仍在收 CI 上传的二进制包。应改为服务器构建：  
`authorized_keys` 的 `command=` 必须是 `/usr/local/bin/dashcam-deploy-entry`，  
且入口脚本会拉取代码构建（见 SERVER_SETUP.md）。

### SSH / 权限

1. 公钥在 `/home/dashcam-deploy/.ssh/authorized_keys`
2. `command="/usr/local/bin/dashcam-deploy-entry"`
3. 权限：`.ssh` 700，`authorized_keys` 600

### 服务器构建失败

检查：

1. `sudo -u dashcam-deploy node -v && pnpm -v`
2. `sudo -u dashcam-deploy git -C /var/lib/dashcam/repo fetch`
3. 部署日志中的 `pnpm install` / `pnpm run build` 输出

### 健康检查失败

1. `curl -s https://dashcam.abei.me/health.json`
2. `revision` 是否等于本次 SHA
3. `/srv/dashcam/current` 是否指向新 release
