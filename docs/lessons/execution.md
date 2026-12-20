# 工具执行与沙盒

[返回经验索引](../../LESSONS.md)

<a id="l-050"></a>

### L-050 核验容器隔离边界时分别检查容器内视图、卷边界与全出网 NetworkPolicy

工作区文件系统隔离由干净的 `agent-workspace` 镜像、只读根文件系统和按项目 `subpath` 挂载承担，Landlock ABI 6 负责容器内出站 TCP 端口白名单与信号/抽象 socket 作用域，Kubernetes `NetworkPolicy` 负责所有出网 Pod（应用主 Pod 与沙盒 Pod）的网段封禁（含内网网段、其他应用 Pod IP 与云主机元数据 `169.254.0.0/16`）。核验隔离边界时必须分别实测容器内视图、卷内其他项目目录、Landlock 信号/socket 拦截以及 `169.254.169.254` / 私网 / Gateway 明文端口的网络阻断，避免伪成功掩盖越界。 [workspace_sandbox.c](../../server/agent/native/workspace_sandbox.c)、[project_containers.sh](../../server/agent/tests/integration/project_containers.sh)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 2× (2026-11-08, 2026-12-08)

<a id="l-055"></a>

### L-055 用容器外实际结果验收受限操作

最后一个子命令可能掩盖前面的拒绝。验收 Landlock TCP 拦截或文件操作边界时，分别核对每个受限操作的退出码、输出与卷内实际文件状态。 [tool_process_probe.lua](../../server/agent/tests/integration/tool_process_probe.lua)、[project_containers.sh](../../server/agent/tests/integration/project_containers.sh)

Verified · Seen: 1× (2026-11-08)

<a id="l-057"></a>

### L-057 通过目录描述符打开项目规则文件

路径检查与打开之间可能发生替换。逐级拒绝符号链接，打开后用 `fstat` 确认普通文件，覆盖 FIFO 造成的阻塞风险。 [filesystem.c](../../common/native/agent_runtime/filesystem.c)、[test_runtime.c](../../common/native/agent_runtime/test_runtime.c)

Verified · Seen: 1× (2026-11-09)

<a id="l-058"></a>

### L-058 验收自动注入项目规则时，隔离其它信息来源

每轮使用只写入规则文件的随机目标，排除用户消息、历史和工具读取泄露答案的路径，再从实际产物核验模型使用了目标。 [PROMPTS.md](../../docs/architecture/PROMPTS.md)、[prompts_spec.lua](../../server/agent/tests/unit/prompts_spec.lua)

Verified · Seen: 1× (2026-11-09)

<a id="l-065"></a>

### L-065 原生构建参数改变时按配置内容使对象失效

秒级时间戳可能让同一秒更新的 stamp 与旧对象同龄。配置内容改变才强制重建，连续切换参数并检查实际编译。 [makefile](../../common/native/agent_runtime/makefile)

Verified · Seen: 1× (2026-11-10)

<a id="l-154"></a>

### L-154 K8s `ValidatingAdmissionPolicy` 拦截 `pods/exec` 须拆分独立 `CONNECT` 规则

`pods/exec` 的 `CONNECT` 准入上下文中 `object` 是 `PodExecOptions` 而非 `Pod`，若与 `CREATE/UPDATE` 合并进引用 `object.spec` 的策略会导致校验报错或失效。须将 `pods` 与 `pods/exec` 拆为两条独立 VAP（`exec` 按 `request.name.startsWith('sb-')` 校验）并在集群中分别实测拦截。 [admission-policy.yaml](../../deploy/k8s/base/admission-policy.yaml)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-08)

<a id="l-156"></a>

### L-156 K8s `NetworkPolicy` 命名空间必须配 `podSelector: {}` 默认拒绝兜底

K8s 中未被任何 `NetworkPolicy` 选中的 Pod 默认全放行；若 Pod 标签错配或策略尚未下发，单靠正向放行规则会让隔离静默失效。须在目标命名空间放置 `podSelector: {}` 的 `Ingress+Egress` 默认拒绝策略，并用无标签探测 Pod 实测阻断元数据与公网端口。 [network-policy-apps.yaml](../../deploy/k8s/base/network-policy-apps.yaml)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-09)

<a id="l-157"></a>

### L-157 VAP 校验 Pod 卷须用白名单，黑名单会被 `projected` 卷绕过挂载 Secret

仅在 CEL 中排除 `!has(v.secret) && !has(v.hostPath)` 会遗漏 `projected`、`csi`、`configMap` 等卷类型，攻击者仍可通过 `projected.sources[].secret` 挂载目标 Secret。须改为卷源白名单（仅允许 `emptyDir` 与精确匹配 `vol-<app-hash>` 的 PVC）并实测拒绝 `projected` Secret 卷。 [admission-policy.yaml](../../deploy/k8s/base/admission-policy.yaml)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-09)

<a id="l-162"></a>

### L-162 Linux 下 `openat(..., O_DIRECTORY | O_NOFOLLOW)` 遇符号链接返回 `ENOTDIR` 而非 macOS 的 `ELOOP`

POSIX 允许同时带 `O_DIRECTORY | O_NOFOLLOW` 打开符号链接时返回 `ELOOP` 或 `ENOTDIR`：macOS 返回 `ELOOP`（本机 C 单测通过），Linux 容器内返回 `ENOTDIR`，会令按 `ELOOP` 判 `403` 拒访的接口在 K8s 误返 `400`。封装 `openat_dir_nofollow` 在 `errno == ENOTDIR` 时用 `fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW)` 复核 `S_ISLNK` 并归一化为 `ELOOP`，并在 Linux 容器单测与 K8s E2E 中实测符号链接目录拒访。 [filesystem.c](../../common/native/agent_runtime/filesystem.c)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-20)
