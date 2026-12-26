# `skynet_agent` 平台扩展层（`platform_sdk`）

`server/platform_sdk` 叠加在通用底座 [server/skynet_base](../skynet_base/README.md) 之上，承载本仓库平台专属的配置入口、业务应用端点、公共二进制帧协议、K8s 控制面编排库以及跨客户端原生扩展。

## 能力与源码入口

| 场景 | 用什么 | 源码 |
| --- | --- | --- |
| 统一路径入口（含 `common_root` 与三层 `layer_roots`） | `include "../../platform_sdk/etc/config.path"` | [config.path](etc/config.path) |
| 平台配置统一加载与校验（继承 `config.loader`） | `require("platform.config").load(schema)` | [config.lua](src/lualib/platform/config.lua) |
| 业务应用启动、`.app_endpoint` 端点与默认应用库子类 | `require("platform.app_host").start()` · `app_main` · `database.app` | [app_main.lua](src/app_main.lua) · [app_host.lua](src/lualib/platform/app_host.lua) · [app_endpoint/init.lua](src/service/app_endpoint/init.lua) · [database/app.lua](src/service/database/app.lua) |
| 平台集群密钥与动态应用代理（继承 `network.nodes`） | `require("platform.nodes")` | [nodes.lua](src/lualib/platform/nodes.lua) |
| 子应用源码白名单、文件类型与 Git 对象模式共享校验（`app_builder` 与 `agent` 共用） | `require("platform.app_source_filter")` | [app_source_filter.lua](src/lualib/platform/app_source_filter.lua) |
| 子应用上架展示资料与图片魔数/像素校验（`app_builder`、`app_center` 与 `skynet-app` 共用） | `require("platform.store_meta")` | [store_meta.lua](src/lualib/platform/store_meta.lua) |
| 子应用客户端包清单、动作 schema、网络来源与文件完整性共享校验（`app_builder` 与 `app_center` 共用） | `require("platform.client_manifest")` | [client_manifest.lua](src/lualib/platform/client_manifest.lua) |
| 公共二进制帧、透明分片与协议命名校验 | `network.frame`、`network.fragments`、`network.protocol` | [frame.lua](src/lualib/network/frame.lua) · [fragments.lua](src/lualib/network/fragments.lua) · [protocol.lua](src/lualib/network/protocol.lua) |
| 控制面 K8s 命名、`kubectl` 与 `crane`（含分仓库 `append_to_file`/`push`） | `k8s.names`、`k8s.kubectl`、`k8s.crane` | [names.lua](src/lualib/k8s/names.lua) · [kubectl.lua](src/lualib/k8s/kubectl.lua) · [crane.lua](src/lualib/k8s/crane.lua) |
| 跨节点轻量 HTTP/HTTPS JSON 客户端（HTTPS 严格校验服务端证书） | `require("helper.http_client")` | [http_client.lua](src/lualib/helper/http_client.lua) |
| 非阻塞子进程执行器（基于跨端 `agent_runtime`） | `require("helper.process_runner")` | [process_runner.lua](src/lualib/helper/process_runner.lua) |
| 跨端原生 C 扩展、TLS 绑定与 Landlock 子进程沙盒 | `agent_process`、`agent_filesystem`、`agent_archive`、`agent_tls`、`git-sandbox` | [process.c](native/process.c) · [filesystem.c](native/filesystem.c) · [archive.c](native/archive.c) · [agent_tls.c](native/agent_tls.c) · [git_sandbox.c](native/git_sandbox.c) |
| 构建期协议前缀校验与独立应用 CLI | `deploy/check_protocol.lua` · `deploy/app_cli/skynet-app` | [check_protocol.lua](deploy/check_protocol.lua) · [skynet-app](deploy/app_cli/skynet-app) |
| 平台集成测试脚手架 | `testkit.platform_support`、`testkit.gateway_socket`、`testkit.wire_protocol` | [platform_support.lua](tests/testkit/platform_support.lua) · [gateway_socket.lua](tests/testkit/gateway_socket.lua) · [wire_protocol.lua](tests/testkit/wire_protocol.lua) |

## `.app_endpoint` 可选流式 HTTP 回调契约

业务应用工作服务如需承接网关 `/apps/<app_id>/...` 通用流式 HTTP 通道（例如大文件上传、下载与增量导出），可在 `commands` 中按需声明以下 5 个可选命令（未实现时 `.app_endpoint` 直接返回 `404` JSON）：

| 命令 | 入参 | 返回值 |
| --- | --- | --- |
| `handle_http_open` | `(context, identity, stream_id, meta)` | 立即完成：`{ done = true, status, headers, body }`；接收上行流：`{ mode = "upload" }`；进入下行流：`{ mode = "download", status, headers, content_length? }` |
| `handle_http_write` | `(context, stream_id, chunk)` | 继续接收：`{ ok = true }`；提前终止响应：`{ done = true, status, headers, body }` |
| `handle_http_finish` | `(context, stream_id)` | 立即完成：`{ done = true, status, headers, body }`；转下行流：`{ mode = "download", status, headers, content_length? }` |
| `handle_http_read` | `(context, stream_id)` | 下一分块：`{ chunk, eof }`；中途错误：`{ error }`（触发网关直接断连，不写 chunked 结束帧） |
| `handle_http_abort` | `(context, stream_id)` | `true`（释放句柄并删除临时文件） |

## 构建与测试

`platform_sdk` 与全部服务端业务节点继承自 [server/env/Dockerfile](../env/Dockerfile) 产出的第 2 层领域环境镜像（`libarchive`、`kubectl`/`crane`、`agent-workspace-base`、`agent-browser-base`），业务构建统一启用 `BUILD_NETWORK=none` 兜底零联网。

```bash
make -C server/env images                    # 准备全部第 2 层领域预制环境镜像（按内容哈希缓存）
make -C server/platform_sdk images           # 构建 skynet-platform-sdk-{build,runtime,app}:local（零联网）
make -C server/platform_sdk echo-fixture     # 构建内置 echo-fixture 示例镜像（ECHO_IMAGE 可覆盖）
make -C server/platform_sdk dev-image        # 构建 skynet-platform-sdk-dev:local（零联网）
make -C server/platform_sdk test             # 运行 agent_runtime C 测试与平台层单元测试
make -C server/platform_sdk test-integration # 运行探针支持与三层热修集成测试
```
