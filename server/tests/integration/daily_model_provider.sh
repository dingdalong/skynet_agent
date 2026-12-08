#!/bin/sh
set -eu
project=${1:-$(sh "$(dirname "$0")/../../deploy/project-name.sh")}
core_ns="${CORE_NAMESPACE:-${project}-core}"
kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}
kctl -n "$core_ns" exec statefulset/mongodb -- mongosh --quiet --norc --eval '
const admin = db.getSiblingDB("admin");
let authenticated = false;
try {
  const password = require("fs").readFileSync("/mongo-secret/root.password", "utf8").trim();
  authenticated = admin.auth("root", password).ok === 1;
} catch (_) {}
if (!authenticated) {
  console.error("无法用日常 MongoDB Pod 的 Secret 密码文件 /mongo-secret/root.password 认证");
  quit(1);
}
const agent = db.getSiblingDB("skynet_agent").app_center.findOne({_id: "agent"}, { "database.name": 1 });
const provider = agent?.database?.name && db.getSiblingDB(agent.database.name).app_settings.findOne({_id: "model_provider"});
if (!provider?.api_key || provider.schema_version !== 1) { console.error("请先在日常 Agent 设置中配置模型服务"); quit(1); }
print(JSON.stringify({ base_url: provider.base_url, api_key: provider.api_key, models: provider.models, default_model_id: provider.default_model_id, permission_model_id: provider.permission_model_id }));
'
