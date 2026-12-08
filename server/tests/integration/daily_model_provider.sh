#!/bin/sh
set -eu
project=${1:?需要日常 Compose 项目名}
docker compose -p "$project" exec -T mongodb mongosh --quiet --norc --eval '
const admin = db.getSiblingDB("admin");
let authenticated = false;
try {
  const password = require("fs").readFileSync("/mongo-secret/root.password", "utf8").trim();
  authenticated = admin.auth("root", password).ok === 1;
} catch (_) {}
if (!authenticated) {
  console.error("无法用日常 MongoDB 容器的密码文件 /mongo-secret/root.password 认证，请确认日常部署已完成随机密码初始化");
  quit(1);
}
const agent = db.getSiblingDB("skynet_agent").app_center.findOne({_id: "agent"}, { "database.name": 1 });
const provider = agent?.database?.name && db.getSiblingDB(agent.database.name).app_settings.findOne({_id: "model_provider"});
if (!provider?.api_key || provider.schema_version !== 1) { console.error("请先在日常 Agent 设置中配置模型服务"); quit(1); }
print(JSON.stringify({ base_url: provider.base_url, api_key: provider.api_key, models: provider.models, default_model_id: provider.default_model_id, permission_model_id: provider.permission_model_id }));
'
