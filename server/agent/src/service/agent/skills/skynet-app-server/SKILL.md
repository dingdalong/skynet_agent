---
name: skynet-app-server
description: Skynet 独立应用纯 Lua 服务端架构、Protobuf 协议命名、database.app 持久化、deploy.json 与 Busted 单测规范。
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

## 4. 应用专属 MongoDB（`database.app`）

平台已自动启动本地服务 `.database`（隔离到当前应用专属库和账号），通过 `rpc.call_timeout` 调用：

- 可用命令：`find`、`find_one`、`find_page`、`insert`、`replace_one`、`store_fields`、`update_fields`、`delete_one`、`find_and_modify`。
- 示例：
  ```lua
  local code, docs = rpc.call_timeout(150, ".database", "find", "notes",
      { user_id = identity.user_id }, { sort = { updated_at = -1 }, limit = 100 })
  assert(code == error_code.succ, "读取数据失败")
  ```
- 文档结构建议显式保存 `schema_version = 1`、业务主键 `_id`、归属 `user_id` 与毫秒时间戳 `updated_at`。
- 始终检查返回 `code == error_code.succ`，写操作失败返回清晰错误码与中文提示，不要静默吞错。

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
- `main.volume.mountPath`（可选）：仅需文件持久化时声明安全绝对路径（如 `/data`），禁止系统/平台保留路径。
- `settings`（可选）：仅限纯字符串参数，不得覆盖平台保留环境变量（`APP_ID`、`APP_SCHEMA`、`APP_DATABASE_CONFIG`、`APP_REGISTRATION_KEY`、`LD_*` 等）；机密参数（`secret: true`）不得声明非空 `default`。
- 普通独立业务应用**严禁声明 `sandboxes`**，否则会被 App Center 拒绝。

## 6. Lua 代码质量与单测

- 严禁创建全局变量，禁止与 `skynet_base` / `platform_sdk` 已有模块名冲突（`check_modules.lua` 静态检查跨层模块名冲突）。
- 所有模块文件末尾保留单个换行符，使用 4 空格缩进。
- 在 `server/tests/unit/` 中使用 Busted 编写单元测试，使用 `testkit.modules` 隔离 `rpc` / `skynet` 依赖，覆盖核心增删改查、多用户隔离、参数校验和异常分支。
