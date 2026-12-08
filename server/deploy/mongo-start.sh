#!/bin/bash
set -euo pipefail

secret_dir="/mongo-secret"
secret_file="${secret_dir}/root.password"
data_dir="/data/db"

has_data=0
for path in \
    "${data_dir}/WiredTiger" \
    "${data_dir}/journal" \
    "${data_dir}/local.0" \
    "${data_dir}/storage.bson"
do
    if [ -e "${path}" ]; then
        has_data=1
        break
    fi
done

if [ ! -f "${secret_file}" ]; then
    if [ "${has_data}" -eq 1 ]; then
        echo "错误：${data_dir} 已有数据库文件，但缺少密码文件 ${secret_file}。请清理旧的 mongo-data 数据卷后重新启动。" >&2
        exit 1
    fi
    mkdir -p "${secret_dir}"
    tmp_file="${secret_file}.tmp.$$"
    umask 077
    od -An -N 32 -tx1 /dev/urandom | tr -d ' \n' > "${tmp_file}"
    chown mongodb:mongodb "${tmp_file}"
    chmod 0600 "${tmp_file}"
    mv -f "${tmp_file}" "${secret_file}"
fi

if [ ! -s "${secret_file}" ]; then
    echo "错误：MongoDB 密码文件 ${secret_file} 为空。" >&2
    exit 1
fi

if [ "$(id -u)" = "0" ]; then
    chown mongodb:mongodb "${secret_file}"
    chmod 0600 "${secret_file}"
fi

unset MONGO_ROOT_PASSWORD MONGO_INITDB_ROOT_PASSWORD
export MONGO_INITDB_ROOT_PASSWORD_FILE="${secret_file}"
exec /usr/local/bin/docker-entrypoint.sh mongod --bind_ip_all
