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
  const username = require("fs").readFileSync("/mongo-config/username", "utf8").trim();
  const password = require("fs").readFileSync("/mongo-config/password", "utf8").trim();
  authenticated = admin.auth(username, password).ok === 1;
} catch (_) {}
if (!authenticated) {
  console.error("无法用日常 MongoDB Pod 的 Secret 配置目录 /mongo-config 认证");
  quit(1);
}
const agent = db.getSiblingDB("skynet_agent").app_center.findOne({_id: "agent"}, { "database.name": 1 });
const provider = agent?.database?.name && db.getSiblingDB(agent.database.name).app_settings.findOne({_id: "model_provider"});
if (!provider || provider.schema_version !== 2 || !Array.isArray(provider.providers) || provider.providers.length === 0) { console.error("请先在日常 Agent 设置中配置模型供应商"); quit(1); }
print(JSON.stringify({ providers: provider.providers, default_model_id: provider.default_model_id, permission_model_id: provider.permission_model_id }));
'
