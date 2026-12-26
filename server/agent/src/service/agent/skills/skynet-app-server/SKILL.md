---
name: skynet-app-server
description: Skynet 独立应用纯 Lua 服务端架构、Protobuf 协议命名、database.app 持久化、流式 HTTP 通道、deploy.json 与 Busted 单测规范。
---

# Skynet 独立应用服务端开发规范

## 1. 目录结构（基于 `skynet-platform-sdk-app` 底座）

一个标准独立应用的服务端目录布局（与工作区 `skynet-app init` 生成骨架一致）：

```text
server/
├── VERSION                          # 语义化版本号，如 0.1.0
├── deploy.json                      # 必填部署清单（打包后写入镜像 /opt/skynet/deploy.json）
├── proto/
│   └── <app_id>/schema.proto        # 协议入口，与 deploy.json 的 main.schema 一致
├── src/
│   └── service/
│       └── <service_name>/          # <service_name> = app_id 中的 '-' 替换为 '_'
│           └── init.lua             # 业务服务入口
└── tests/
    └── unit/
        └── <service_name>_spec.lua  # Busted 单元测试
```

重要约束：
- 独立业务应用**必须是纯 Lua**，不得依赖自定义 C 编译扩展或额外系统二进制；运行时直接叠加在 `skynet-platform-sdk-app` 底座镜像之上。
- 启动入口固定复用底座的 `platform.app_host.start()`（`app_main.lua`），无需自写 `etc/config` 或 `main.lua`。
- 平台只读源码参考路径（均可用 `read_file` / `grep_search` / `find_files` 直接查阅，无需调用 `exec_command`）：
  - 公共错误码枚举：`/opt/skynet/common/enum/error_code.lua`
  - 数据库基类与可用命令：`/opt/skynet/server/skynet_base/src/service/database/base.lua`
  - 节点内 RPC 封装：`/opt/skynet/server/skynet_base/src/lualib/base/rpc.lua`
  - Busted 测试模块隔离工具：`/usr/local/share/skynet-testkit/testkit/modules.lua`
- `app_id` 只允许小写字母、数字和连字符（`^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$`，最长 63 字节），不得使用平台保留 ID（`login`、`app-center`、`user-management`）。

## 2. Protobuf 协议规范

- 使用 `syntax = "proto3";` 与 `package skynet.agent.v1;`。
- 对外消息必须以 `app_id` 的 PascalCase 形式作为前缀（例如 `demo-notes` → `DemoNotes`）：
  - 请求/响应必须成对：`DemoNotesListReq` / `DemoNotesListRes`、`DemoNotesSaveReq` / `DemoNotesSaveRes`。
  - 服务端主动推送使用 `Ntf` 后缀：`DemoNotesChangedNtf`。
- 禁止在同一应用内出现短消息名冲突或 FNV-1a 32 位哈希冲突。
- 校验命令：`skynet-app check` 会自动执行底座的 `check_protocol.lua`。

## 3. 服务入口与生命周期

`src/service/<service_name>/init.lua` 按以下约定实现：

```lua
local class = require("class")
local rpc = require("rpc")
local error_code = require("error_code")

---@class my_app.Service
local Service = class()

Service.commands = {
    handle_request = true,
    drain = true,
}

function Service:ctor()
    -- 必须显式声明实例字段，禁止隐式全局状态
end

function Service:init()
    -- 可选初始化逻辑
end

---@param context table
---@param identity { user_id: string, username: string, administrator?: boolean }
---@param name string
---@param args table
---@return table
function Service:handle_request(context, identity, name, args)
    -- 按 name 分发请求，返回对应 *Res 结构
    return { ret = error_code.succ }
end

function Service:drain()
    return true
end

return Service
```

- 实时推送给客户端：`rpc.send(context.source, "publish", identity.username, "<Prefix>*Ntf", payload)`。
- 权限校验：`identity.user_id`、`identity.username` 与 `identity.administrator`（布尔，表示当前用户是否为本应用管理员或超管）均由 Gateway 注入并可信。多用户数据必须严格按 `identity.user_id` 隔离，禁止信任客户端传入的 `user_id`。
- 读取自定义运行参数：`deploy.json` 的 `settings` 会以环境变量注入主容器，在 `Service:init()` 中通过 `os.getenv("<KEY>")` 一次性读取、做类型转换和合法性校验后缓存到 `self.*` 字段。

## 4. 应用专属 MongoDB（`database.app`）

平台已自动启动本地服务 `.database`（隔离到当前应用专属库和账号），通过 `rpc.call_timeout` 调用：

- 可用命令：`find`、`find_one`、`find_page`、`insert`、`replace_one`、`store_fields`、`update_fields`、`delete_one`、`delete_many`（要求非空 `filter`，按 `limit = 0` 批量删除并返回删除条数）、`find_and_modify`。
- 示例：
  ```lua
  local code, docs = rpc.call_timeout(150, ".database", "find", "notes",
      { user_id = identity.user_id }, { sort = { updated_at = -1 }, limit = 100 })
  assert(code == error_code.succ, "读取数据失败")
  ```
- 文档结构建议显式保存 `schema_version = 1`、业务主键 `_id`、归属 `user_id` 与毫秒时间戳 `updated_at`：
  - 毫秒时间戳：`math.floor(skynet.time() * 1000)`（Busted 单测未接入 `skynet.time` 时可注入时钟或回退 `os.time() * 1000`）；
  - 唯一 ID：优先用 `require("skynet.crypt").hexencode(require("skynet.crypt").randomkey())`（如 16 位十六进制随机串，必要时拼时间戳），不依赖外部 UUID 库。
- 始终检查返回 `code == error_code.succ`，写操作失败返回清晰错误码与中文提示，不要静默吞错。
- **Skynet BSON 与查询避坑**：TTL 过期时间字段必须写 `bson.date(秒级整数)`（仅接受 `[0, 0xFFFFFFFF]` 32 位秒数，绝不传毫秒或纯数字，否则 TTL 索引静默失效）；写入表禁止稀疏数组、混合键表或非连续整数键映射（映射键统一用字符串，键名不含 `.`、不以 `$` 开头、不含 NUL，字符串值为合法 UTF-8 且不以 `\0` 开头）；查询禁止 `$lookup` 与无界全表扫描。

## 5. 必填部署清单 `server/deploy.json`

```json
{
  "schemaVersion": 1,
  "main": {
    "schema": "demo-notes/schema.proto",
    "memoryMiB": 256,
    "egress": false
  },
  "settings": {
    "APP_INSTANCES": {
      "title": "实例数",
      "default": "1"
    }
  }
}
```

- `schemaVersion` 固定为 `1`。
- `main.schema` **必填**：相对 `.proto` 路径，与 `proto/<main.schema>` 严格对应；App Center 会统一注入环境变量 `APP_SCHEMA`。
- `main.memoryMiB`：64 ~ 16384（默认 512）；`main.egress`：默认 `false`，不需要出网的应用保持 `false`。
- `main.volume.mountPath`（可选）：仅需文件持久化时声明安全绝对路径（如 `/data`），禁止系统/平台保留路径。配合第 6 节流式 HTTP 上传的文件如需跨重启长期保存，须写入此处挂载目录或存入应用数据库。
- **只读根文件系统与可写目录**：独立业务应用容器运行期根文件系统为只读（`readOnlyRootFilesystem: true`），严禁写入 `/opt/skynet` 等镜像内路径；仅 `/tmp`（有界临时目录，容器重启后清空）与已声明的 `main.volume.mountPath` 可写。写入 `/tmp` 的临时文件必须在请求结束或中止（`done`/`eof`/`abort`）时及时删除，避免耗尽配额引发容器驱逐。
- `settings`（可选）：仅限纯字符串参数，不得覆盖平台保留环境变量（`APP_ID`、`APP_SCHEMA`、`APP_DATABASE_CONFIG`、`APP_REGISTRATION_KEY`、`LD_*` 等）；机密参数（`secret: true`）不得声明非空 `default`。
- 普通独立业务应用**严禁声明 `sandboxes`**，否则会被 App Center 拒绝。

## 6. 可选流式 HTTP 文件通道（`/apps/<app_id>/...`）

需要大文件上传下载、图片预览或非 Protobuf 文本/JSON 端点时，在 `Service.commands` 中登记以下 5 个可选回调（未实现 `handle_http_open` 时 `.app_endpoint` 默认返回 `404`）：

- `handle_http_open(context, identity, stream_id, meta)`：`identity` 与 `handle_request` 相同；`meta = { method, path, query, headers, content_length }`（`path` 已剥离 `/apps/<app_id>` 前缀）。返回值三选一：
  - 立即响应：`{ done = true, status, headers, body }`
  - 接收上行流：`{ mode = "upload" }`
  - 进入下行流：`{ mode = "download", status, headers, content_length? }`
- `handle_http_write(context, stream_id, chunk)`：接收一块上行数据；返回 `{ ok = true }` 继续接收，或返回 `{ done = true, status, headers, body }` 提前拒收/结束。
- `handle_http_finish(context, stream_id)`：上行体接收完毕；返回 `{ done = true, status, headers, body }` 或 `{ mode = "download", status, headers, content_length? }`。
- `handle_http_read(context, stream_id)`：返回下行下一分块 `{ chunk = bytes, eof = boolean }`，中途出错返回 `{ error = "..." }`。
- `handle_http_abort(context, stream_id)`：异常中断时由网关调用，释放句柄、临时文件与流记录并返回 `true`。

关键约束：
- **用户归属与三路径清理防泄漏**：只有 `handle_http_open` 能拿到 `identity`，后续 4 个回调只有 `stream_id`；必须在 `open` 时按 `stream_id` 把归属用户与流状态记在 `self` 上（同一用户的请求固定路由到同一 worker）。网关**只在异常中断时**才调用 `handle_http_abort`，正常结束不会通知应用，因此必须在 **`done`（`open`/`write`/`finish`）、`eof`（`read`）、`abort`** 三种结束路径都删除 `self` 上该 `stream_id` 的记录与临时文件。
- **提前拒收与持久化**：`open` 或 `write` 均可直接返回 `{ done = true, status, headers, body }` 提前拒收请求（例如超限时返回 `413`）。上传的文件若需跨重启长期保存，须写入第 5 节声明的 `main.volume.mountPath` 目录或存入应用数据库，否则容器重启后会丢失。
- **并发、大小与超时**：每用户同时最多 `4` 条流、全局最多 `32` 条（超限返回 `429`）；单次上传上限 `64 MiB`；仅允许 `GET`、`POST`、`PUT`、`DELETE`；普通流式回调（`open`/`write`/`finish`/`read`）必须在 **30 秒**内返回，`handle_http_abort` 必须在 **5 秒**内返回（网关 RPC 超时）。
- **请求头/响应头白名单与沙盒 CSP**：请求头仅转发 `content-type`、`accept`、`if-none-match`、`if-modified-since`；响应头仅保留 `content-type`、`content-disposition`、`cache-control`、`etag`、`last-modified`（自定义响应头会被丢弃，下载文件名须通过 `content-disposition` 指定；未设 `cache-control` 时网关自动补 `private, no-store`）。网关对所有响应统一附加 `content-security-policy: sandbox`，该通道仅适合传文件、图片和 JSON，不能用来放可运行的网页。

## 7. Lua 代码质量与单测

- 严禁创建全局变量，禁止与 `skynet_base` / `platform_sdk` 已有模块名冲突（`check_modules.lua` 静态检查跨层模块名冲突）。
- 上架前 AI 审查避坑要点（对应平台 `R1`–`R7` 红线）：
  - **R1 / R2**：所有多用户数据的查/改/删与流式 HTTP 访问必须严格过滤可信 `identity.user_id`（不得轻信客户端入参 `user_id` 或裸 `_id`）；管理接口必须显式校验 `identity.administrator == true`。
  - **R3 / R4**：`deploy.json` 仅按最小需求申请 `memoryMiB`、`egress`、`volume`；数据库 `find` 必带合理 `limit`，`delete_many` 严禁空过滤条件；进程内缓存须有界；`handle_http_*` 必须在 `done`/`eof`/`abort` 三路径清理状态与 `/tmp` 临时文件。
  - **R5 / R6 / R7**：源码、注释与应用名称/简介不得夹带误导描述或对抗审查字样；始终检查 `.database` 返回 `code == error_code.succ` 并校验关键入参边界；严禁使用 `load`/`loadfile`/`dofile`、修改 `package.path`/`package.cpath`、调用 `package.loadlib` 或从 `/tmp`/挂载卷 `require`。
- 所有模块文件末尾保留单个换行符，使用 4 空格缩进。
- 在 `server/tests/unit/` 中使用 Busted 编写单元测试，覆盖核心增删改查、多用户隔离、参数校验和异常分支。`skynet-app check` 已将 `testkit` 加入 Lua 搜索路径，可直接 `require("testkit.modules")` 隔离 `rpc` / `skynet` 依赖：
  ```lua
  local Scope = require("testkit.modules")
  local error_code = require("error_code")

  describe("demo_notes 服务", function()
      local scope, Service, calls

      before_each(function()
          calls = {}
          scope = Scope.new({
              -- 必须将待测业务服务模块设为 false，并在 Scope.new 之后再 require，
              -- 否则服务持有的仍是缓存里的真实 rpc。
              demo_notes = false,
              rpc = {
                  call_timeout = function(_, target, cmd, ...)
                      calls[#calls + 1] = { target = target, cmd = cmd, args = { ... } }
                      return error_code.succ, {}
                  end,
                  send = function() end,
              },
          })
          Service = require("demo_notes")
      end)

      after_each(function()
          scope:restore()
      end)

      it("按当前登录用户隔离读取数据", function()
          local svc = Service:new()
          svc:init()
          local res = svc:handle_request({}, { user_id = "u1", username = "alice" }, "DemoNotesListReq", {})
          assert.are.equal(error_code.succ, res.ret)
          assert.are.equal(".database", calls[1].target)
      end)
  end)
  ```
