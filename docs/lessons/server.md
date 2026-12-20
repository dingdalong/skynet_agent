# Skynet 服务与热修

[返回经验索引](../../LESSONS.md)

<a id="l-002"></a>

### L-002 新增 Lua 搜索目录时同时验证运行时和 Busted

目录模块需要 `?/init.lua`，按短名加载的共享枚举需要 `common/enum/?.lua`。在实际服务和独立测试里用同一模块名加载，才能发现只在一个环境生效的路径改动。 [config.path](../../server/skynet_base/etc/config.path)、[makefile](../../server/makefile)

Verified · Seen: 1× (2026-11-04)

<a id="l-007"></a>

### L-007 改变 require 时机后，在加载被测模块之前注入依赖

顶层加载会捕获当时的依赖，惰性加载会暴露对测试顺序的依赖。显式注入并恢复受影响的 `package.loaded` 项，单独运行原用例。 [modules.lua](../../server/skynet_base/tests/testkit/modules.lua)

Verified · Seen: 2× (2026-11-04, 2026-11-08)

<a id="l-011"></a>

### L-011 热修前后创建的实例都要继续使用稳定类表

构造函数捕获候选类表，会让第二次热修漏掉第一次热修后创建的实例。用接收调用的类表创建实例，再对新旧实例做连续热修。 [class.lua](../../server/skynet_base/src/lualib/base/class.lua)、[hotfix_runtime.lua](../../server/skynet_base/tests/integration/hotfix_runtime.lua)

Verified · Seen: 1× (2026-11-05)

<a id="l-017"></a>

### L-017 共享 Protobuf schema 后，每个 VM 仍要建立本地映射

长期存活的所有者加载共享 C state，消费服务先 `attach` 再初始化名称和哈希映射。用两个真实服务验证跨 VM 收发。 [protobuf.lua](../../server/skynet_base/src/lualib/helper/protobuf.lua)、[protobuf_shared_smoke.sh](../../server/skynet_base/tests/integration/protobuf_shared_smoke.sh)

Verified · Seen: 1× (2026-11-05)

<a id="l-020"></a>

### L-020 异步 RPC 成功要同时检查异常和返回值

无效地址或超大消息可能返回 `nil` 或 `false`。只有受保护调用成功且返回 `0` 才表示已交给 Skynet，交付失败时由发送方回收资源。 [rpc.lua](../../server/skynet_base/src/lualib/base/rpc.lua)、[rpc_spec.lua](../../server/skynet_base/tests/unit/base/rpc_spec.lua)

Verified · Seen: 1× (2026-11-05)

<a id="l-022"></a>

### L-022 关闭验收读取子进程的退出码

收到 stop 响应和进程消失均可能早于结果收集。监督进程执行 `wait`，分别验证正常清理和失败退出。 [shutdown_runtime_smoke.sh](../../server/skynet_base/tests/integration/shutdown_runtime_smoke.sh)、[DEVELOPMENT.md](../../docs/DEVELOPMENT.md)

Verified · Seen: 1× (2026-11-05)

<a id="l-024"></a>

### L-024 关闭前等待在途命令，并汇总迟到的清理错误

先保存要等待的请求，再发出取消并等到实际退出。让释放错误传到节点最终结果，覆盖取消已确认、清理随后失败的时序。 [service.lua](../../server/skynet_base/src/lualib/base/service.lua)、[shutdown_runtime.lua](../../server/skynet_base/tests/integration/shutdown_runtime.lua)

Verified · Seen: 1× (2026-11-05)

<a id="l-027"></a>

### L-027 服务 loader 注入的变量要在离线环境单独提供

Busted 加载入口时要模拟 `SERVICE_NAME` 并恢复模块缓存。静态分析使用声明，运行时继续使用框架提供的值。 [init.lua](../../server/skynet_base/src/service/init.lua)、[service_spec.lua](../../server/skynet_base/tests/unit/base/service_spec.lua)

Verified · Seen: 1× (2026-11-05)

<a id="l-028"></a>

### L-028 标准库扩展从 preload 注入，并排除热修

Lua 会优先返回已加载的 `table`。在预加载阶段安装扩展，热修扫描排除会修改共享状态的顶层模块。 [preload.lua](../../server/skynet_base/src/lualib/base/preload.lua)、[hotfix.lua](../../server/skynet_base/src/lualib/base/hotfix.lua)

Verified · Seen: 1× (2026-11-05)

<a id="l-029"></a>

### L-029 公共服务入口排在专用脚本和内置服务之后

固定的 `service/init.lua` 可以匹配任意服务名，业务服务入口统一放在 `src/service/<name>/init.lua`。启动业务服务和内置服务各一次，核对 loader 选择的入口。 [config.path](../../server/skynet_base/etc/config.path)、[service_runtime_smoke.sh](../../server/skynet_base/tests/integration/service_runtime_smoke.sh)

Verified · Seen: 1× (2026-11-06)

<a id="l-031"></a>

### L-031 验证热修时检查触发方式、目标 VM 和实际更新模块

每个 VM 有独立缓存。通过请求文件协调器和管理命令分别核对各目标的 updated/skipped、语法预检拦截和失败回滚，并在已经存在的实例上执行变更的方法。 [hotfix_watch_probe.lua](../../server/skynet_base/tests/integration/hotfix_watch_probe.lua)、[hotfix_runtime.lua](../../server/skynet_base/tests/integration/hotfix_runtime.lua)

Verified · Seen: 2× (2026-11-06, 2026-11-13)

<a id="l-032"></a>

### L-032 多 VM 热修先编译同一份快照，再由各 VM 检查兼容性

节点仅编译候选源码，避免语法错误导致部分 VM 先更新。运行时错误与接口兼容性由目标 VM 判定，按批次汇总成功、跳过和失败。 [node.lua](../../server/skynet_base/src/lualib/base/node.lua)、[node_spec.lua](../../server/skynet_base/tests/unit/base/node_spec.lua)

Verified · Seen: 1× (2026-11-06)

<a id="l-139"></a>

### L-139 服务端审批的客户端包不能比宿主的安装校验更宽

服务端只看 `actions` 是否为 table，JSON 数组也会通过，宿主却按对象解码而失败；只差大小写的路径在 macOS 默认文件系统上会冲突。提交时用区分数组与对象的解码器，按宿主的 schema 子集校验动作，路径限定为可移植名称并按大小写不敏感去重。包清理区分「确定没写入」和「回执丢失」，状态不确定时保留包，对账后再清。 [client_package_extract.lua](../../server/app_center/deploy/client_package_extract.lua)、[app_catalog.lua](../../server/app_center/src/service/app_center/app_catalog.lua)、[app-center-package-e2e.mjs](../../client/tooling/app-center-package-e2e.mjs)

Verified · Seen: 1× (2026-12-02)

<a id="l-144"></a>

### L-144 合并服务进同一 VM 后，外部数据库调用必须保持有界 `rpc.call`

将独立服务合并为模块直调会消除原有服务间的 `rpc.call` 超时边界。如果内部继续沿用 `rpc.call_no_timeout(".database", ...)`，在 MongoDB 暂停或假死时会让 HTTP 认证处理器无限挂起；须统一改用有界 `rpc.call` 并在单测与 Docker 暂停验收中验证队列深度归零和可重试响应。 [auth_store.lua](../../server/gateway/src/service/gateway/auth_store.lua)、[auth_store_spec.lua](../../server/gateway/tests/unit/auth_store_spec.lua)

Verified · Seen: 1× (2026-12-07)

<a id="l-145"></a>

### L-145 Skynet `http.websocket.connect` 默认省略 `Host` 端口，探针须显式补全 authority

Skynet `http.websocket.connect` 构造握手请求时把不含端口的 `host_addr` 填入 `Host`，导致开启 `Origin == Host` 同源校验时被 403 拒绝。集成测试客户端须默认把 URL authority 写入 `headers.Host` 以对齐真实浏览器与反向代理行为。 [gateway_socket.lua](../../server/platform_sdk/tests/testkit/gateway_socket.lua)、[agent_gateway_probe.lua](../../server/tests/integration/agent_gateway_probe.lua)

Verified · Seen: 1× (2026-12-07)

<a id="l-152"></a>

### L-152 K8s 应用 Service 使用 `ClusterIP` + `publishNotReadyAddresses` 避开 CoreDNS 30 秒缓存黑洞

`k3s` 默认 CoreDNS 带 `cache 30`，若应用采用 `clusterIP: None`（Headless Service），Pod 重建换 IP 后网关和中心节点在缓存过期前最长 30 秒仍连向旧 Pod IP。应用改用稳定 `ClusterIP` 并开启 `publishNotReadyAddresses: true`，由 `kube-proxy` 百毫秒内刷新后端并在强杀/升级后验收零黑洞恢复。 [k8s_compiler.lua](../../server/app_center/src/lualib/k8s_compiler.lua)、[k8s_compiler_spec.lua](../../server/app_center/tests/unit/k8s_compiler_spec.lua)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-08)

<a id="l-153"></a>

### L-153 Lua `cjson` 编码 K8s 清单里的空数组须挂 `cjson.empty_array_mt`

Lua 空表 `{}` 会被 `cjson.encode` 编码为 JSON 对象 `{}` 而非 `[]`，提交 `NetworkPolicy`（如 `ingress = {}`）时会被 K8s API 以 `expected list` 拒绝。对所有可能为空的清单数组字段显式挂载 `cjson.empty_array_mt` 并在单测断言 JSON 序列化结果。 [k8s_compiler.lua](../../server/app_center/src/lualib/k8s_compiler.lua)、[k8s_compiler_spec.lua](../../server/app_center/tests/unit/k8s_compiler_spec.lua)

Verified · Seen: 1× (2026-12-08)

<a id="l-158"></a>

### L-158 K8s `apply --server-side` 写 `Secret.stringData` 删不掉旧键，宜用不可变内容哈希 Secret

`kubectl apply --server-side` 传入 `stringData` 时，API Server 会将其转为 `data` 但不会自动清理此前写入而本次未声明的旧键，导致清空非必填运行参数后旧环境变量仍残留在 Secret 与 Pod 中。应采用按确定性排序内容哈希命名的 `immutable: true` Secret（`app-<hash>-env-<sha256_10>`），不存在时 `create`、变更时切换 Deployment `secretRef` 触发重建并按 `skynet.io/env-hash!=<当前值>` 清理旧 Secret，并在端到端验收清空参数后检查 Secret 与 Pod 环境变量。 [k8s_compiler.lua](../../server/app_center/src/lualib/k8s_compiler.lua)、[k8s_deployer.lua](../../server/app_center/deploy/k8s_deployer.lua)、[k8s-apps-e2e.mjs](../../client/tooling/k8s-apps-e2e.mjs)

Verified · Seen: 1× (2026-12-09)

<a id="l-159"></a>

### L-159 沙盒内存租约池须防锁提前删除、瞬时查询误杀与删除失败分叉

在协程锁退出后无条件 `locks[hash] = nil` 会令排队中的请求与新请求分持两把锁并发建出重复 Pod，将 API 瞬时超时当成 Pod 死亡会误杀在途沙盒，删除失败直接清表则遗留孤儿 Pod。须采用锁引用计数、三态状态查询（`alive`/`dead`/`unknown`）、按租约标签删除并留表 `doomed` 重试，并用应用 Pod `ownerReferences`（配合 `skynet.io/owner-uid` 校验）将跨应用生命周期回收交给 K8s GC。 [lease_pool.lua](../../server/sandbox_manager/src/service/sandbox_manager/lease_pool.lua)、[driver_k8s.lua](../../server/sandbox_manager/src/service/sandbox_manager/driver_k8s.lua)、[lease_pool_spec.lua](../../server/sandbox_manager/tests/unit/lease_pool_spec.lua)

Verified · Seen: 1× (2026-12-09)

<a id="l-165"></a>

### L-165 跨协程 `socket.close(fd)` 与无长度 `socket.read(fd)` 存在边界 `DATA` 挂死竞态

Skynet `socket.read(fd)`（无 `sz` 参数）不像带 `sz` 分支那样检查 `s.closing`；当定时器或取消协程调用 `socket.close(fd)` 发出 `driver.close` 并挂起于 `s.closing` 时，若在 `CLOSE` 抵达前恰有一条边界 `DATA` 唤醒读协程，读协程只将关闭协程入队而不让出便返回数据；若读循环未检查本地 `fd_closing` 标记就立刻再次 `socket.read(fd)` 挂起，随后关闭协程恢复并清空 `socket_pool[fd]`，读协程将永久挂死并泄漏并发槽位。跨协程调 `socket.close(fd)` 时须维护本地 `fd_closing` 守卫并在读循环入口与每次读返回后立刻检查退出，单测须覆盖该边界竞态。 [http_app.lua](../../server/gateway/src/service/gateway/http_app.lua)、[http_app_spec.lua](../../server/gateway/tests/unit/http_app_spec.lua)

Verified · Seen: 1× (2026-12-20)
