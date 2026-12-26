#!/bin/sh
set -eu

HTTP_INC="/etc/nginx/conf.d/skynet-access-http.inc"
SERVER_INC="/etc/nginx/conf.d/skynet-access-server.inc"

fail() {
    printf 'skynet web-client 外网配置无效: %s\n' "$1" >&2
    exit 1
}

validate_ipv4_host_cidr() {
    val=$1
    case "$val" in
        */*) ;;
        *) return 1 ;;
    esac
    prefix=${val#*/}
    ip=${val%/*}
    [ "$prefix" = "32" ] || return 1
    case "$ip" in
        *[!0-9.]*|""|.*|*.|*..*) return 1 ;;
    esac
    old_ifs=$IFS
    IFS=.
    set -- $ip
    IFS=$old_ifs
    [ "$#" -eq 4 ] || return 1
    for oct in "$@"; do
        case "$oct" in
            ""|0[0-9]*) return 1 ;;
        esac
        [ "$oct" -ge 0 ] && [ "$oct" -le 255 ] || return 1
    done
    return 0
}

validate_hostname() {
    host=$1
    [ -n "$host" ] && [ "${#host}" -le 253 ] || return 1
    case "$host" in
        *[!A-Za-z0-9.-]*|.*|*.|*..*) return 1 ;;
    esac
    old_ifs=$IFS
    IFS=.
    set -- $host
    IFS=$old_ifs
    for label in "$@"; do
        [ -n "$label" ] && [ "${#label}" -le 63 ] || return 1
        case "$label" in
            -*|*-) return 1 ;;
        esac
    done
    return 0
}

local_entry_cidr=${LOCAL_ENTRY_CIDR:-}
if [ -n "$local_entry_cidr" ]; then
    validate_ipv4_host_cidr "$local_entry_cidr" || fail "LOCAL_ENTRY_CIDR 必须为精确 IPv4 /32（当前=${local_entry_cidr}）"
fi

write_geo_from_local_entry() {
    printf 'geo $realip_remote_addr $from_local_entry {\n'
    printf '    default 0;\n'
    printf '    127.0.0.1/32 1;\n'
    if [ -n "$local_entry_cidr" ]; then
        if [ "$local_entry_cidr" != "127.0.0.1/32" ]; then
            printf '    %s 1;\n' "$local_entry_cidr"
        fi
    else
        printf '    ::1/128 1;\n'
    fi
    printf '}\n\n'
}

raw_public_origin=${PUBLIC_ORIGIN:-}
if [ -z "$raw_public_origin" ]; then
    {
        write_geo_from_local_entry
        cat <<'EOF'
map $http_host $raw_host_port {
    ~:(?<p>[0-9]+)$ $p;
    default "";
}

map "$host:$raw_host_port" $public_host_match {
    default 0;
}

map $http_x_forwarded_proto $public_proto_ok {
    default 0;
}

map "$from_local_entry:$public_host_match" $is_public_host {
    default 0;
}
EOF
    } >"$HTTP_INC"

    cat <<'EOF' >"$SERVER_INC"
set $public_authority "";
set $public_origin "";
EOF
    exit 0
fi

case "$raw_public_origin" in
    https://*) ;;
    *) fail "PUBLIC_ORIGIN 必须以 https:// 开头（当前=${raw_public_origin}）" ;;
esac

raw_authority=${raw_public_origin#https://}
case "$raw_authority" in
    ""|*[[:space:]]*|*/*|*\?*|*\#*|*@*|*\**|*\[*|*\]*)
        fail "PUBLIC_ORIGIN 仅允许精确 https://<host>[:<port>]（当前=${raw_public_origin}）"
        ;;
esac

case "$raw_authority" in
    *:*:*)
        fail "PUBLIC_ORIGIN 包含非法端口分隔（当前=${raw_public_origin}）"
        ;;
    *:*)
        raw_host=${raw_authority%:*}
        raw_port=${raw_authority#*:}
        case "$raw_port" in
            ""|0*|*[!0-9]*) fail "PUBLIC_ORIGIN 端口无效（当前=${raw_public_origin}）" ;;
        esac
        [ "$raw_port" -ge 1 ] && [ "$raw_port" -le 65535 ] || fail "PUBLIC_ORIGIN 端口超出范围（当前=${raw_public_origin}）"
        ;;
    *)
        raw_host=$raw_authority
        raw_port=""
        ;;
esac

validate_hostname "$raw_host" || fail "PUBLIC_ORIGIN 主机名无效（当前=${raw_public_origin}）"
public_host=$(printf '%s' "$raw_host" | tr 'A-Z' 'a-z')
case "$public_host" in
    localhost|*.localhost|127.0.0.1)
        fail "PUBLIC_ORIGIN 不能使用本机回环域名（当前=${raw_public_origin}）"
        ;;
esac

if [ -z "$raw_port" ] || [ "$raw_port" = "443" ]; then
    public_port=""
    public_authority=$public_host
else
    public_port=$raw_port
    public_authority="${public_host}:${public_port}"
fi
public_origin="https://${public_authority}"

real_ip_header=${REAL_IP_HEADER:-X-Forwarded-For}
case "$real_ip_header" in
    X-Forwarded-For|CF-Connecting-IP) ;;
    *) fail "REAL_IP_HEADER 仅支持 X-Forwarded-For 或 CF-Connecting-IP（当前=${real_ip_header}）" ;;
esac

{
    write_geo_from_local_entry
    cat <<'EOF'
map $http_host $raw_host_port {
    ~:(?<p>[0-9]+)$ $p;
    default "";
}

EOF
    printf 'map "$host:$raw_host_port" $public_host_match {\n'
    printf '    default 0;\n'
    printf '    "%s:" 1;\n' "$public_host"
    if [ -z "$public_port" ]; then
        printf '    "%s:443" 1;\n' "$public_host"
    else
        printf '    "%s:%s" 1;\n' "$public_host" "$public_port"
    fi
    printf '}\n\n'
    cat <<'EOF'
map $http_x_forwarded_proto $public_proto_ok {
    default 0;
    "~*(^|[,\s])https\s*$" 1;
}

map "$from_local_entry:$public_host_match" $is_public_host {
    default 0;
    "1:1" 1;
}
EOF
} >"$HTTP_INC"

{
    printf 'set $public_authority "%s";\n' "$public_authority"
    printf 'set $public_origin "%s";\n' "$public_origin"
    if [ -n "$local_entry_cidr" ]; then
        printf 'set_real_ip_from %s;\n' "$local_entry_cidr"
    else
        printf 'set_real_ip_from 127.0.0.1/32;\n'
        printf 'set_real_ip_from ::1/128;\n'
    fi
    printf 'real_ip_header %s;\n' "$real_ip_header"
    printf 'real_ip_recursive off;\n'
} >"$SERVER_INC"
