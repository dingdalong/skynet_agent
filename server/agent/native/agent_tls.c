#include <lauxlib.h>
#include <lua.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

typedef struct {
    SSL_CTX *ctx;
    SSL *ssl;
    BIO *in_bio;
    BIO *out_bio;
} AgentTls;

typedef struct {
    SSL_CTX *ctx;
} CachedClientCtx;

static const char *const tls_type = "agent.tls";
static const char *const tls_ctx_cache_type = "agent.tls.ctx_cache";
static const char *const tls_ctx_cache_key = "agent.tls.default_client_ctx";

static int free_cached_ctx(lua_State *L) {
    CachedClientCtx *cache = luaL_checkudata(L, 1, tls_ctx_cache_type);
    if (cache->ctx) {
        SSL_CTX_free(cache->ctx);
        cache->ctx = NULL;
    }
    return 0;
}

static AgentTls *check_tls(lua_State *L) {
    AgentTls *self = luaL_checkudata(L, 1, tls_type);
    if (!self->ssl)
        luaL_error(L, "TLS 连接已关闭");
    return self;
}

static int close_tls(lua_State *L) {
    AgentTls *self = luaL_checkudata(L, 1, tls_type);
    if (self->ssl) {
        SSL_free(self->ssl);
        self->ssl = NULL;
        self->in_bio = NULL;
        self->out_bio = NULL;
    }
    if (self->ctx) {
        SSL_CTX_free(self->ctx);
        self->ctx = NULL;
    }
    return 0;
}

static bool is_cert_or_config_error(long verify, unsigned long code, const char *action) {
    if (verify != X509_V_OK)
        return true;
    if (code != 0) {
        int lib = ERR_GET_LIB(code);
        int reason = ERR_GET_REASON(code);
        if (lib == ERR_LIB_X509 || lib == ERR_LIB_X509V3)
            return true;
        if (lib == ERR_LIB_SSL) {
            if (reason == SSL_R_CERTIFICATE_VERIFY_FAILED
                || reason == SSL_R_UNSUPPORTED_PROTOCOL
                || reason == SSL_R_WRONG_VERSION_NUMBER
                || reason == SSL_R_NO_SHARED_CIPHER
#ifdef SSL_R_TLSV1_ALERT_UNKNOWN_CA
                || reason == SSL_R_TLSV1_ALERT_UNKNOWN_CA
#endif
#ifdef SSL_R_SSLV3_ALERT_BAD_CERTIFICATE
                || reason == SSL_R_SSLV3_ALERT_BAD_CERTIFICATE
#endif
            )
                return true;
        }
    }
    if (action && (strcmp(action, "初始化") == 0
        || strcmp(action, "配置协议版本") == 0
        || strcmp(action, "加载系统根证书") == 0
        || strcmp(action, "加载根证书") == 0
        || strcmp(action, "配置主机校验") == 0
        || strcmp(action, "配置 SNI") == 0))
        return true;
    return false;
}

static int push_tls_error(lua_State *L, SSL *ssl, const char *action, int ssl_err) {
    long verify = ssl ? SSL_get_verify_result(ssl) : X509_V_OK;
    unsigned long code = ERR_get_error();
    char errbuf[256] = {0};
    if (code != 0)
        ERR_error_string_n(code, errbuf, sizeof(errbuf));
    ERR_clear_error();
    const char *prefix = is_cert_or_config_error(verify, code, action) ? "[TLS_CERT_ERROR] " : "";
    if (verify != X509_V_OK) {
        const char *reason = X509_verify_cert_error_string(verify);
        if (errbuf[0] != '\0')
            return luaL_error(L, "%sTLS %s失败: 证书校验失败 (%s): %s", prefix, action, reason, errbuf);
        return luaL_error(L, "%sTLS %s失败: 证书校验失败 (%s)", prefix, action, reason);
    }
    if (errbuf[0] != '\0')
        return luaL_error(L, "%sTLS %s失败: %s", prefix, action, errbuf);
    return luaL_error(L, "%sTLS %s失败 (ssl_err=%d)", prefix, action, ssl_err);
}

static void feed_in_bio(lua_State *L, BIO *bio, int idx) {
    if (lua_isnoneornil(L, idx))
        return;
    size_t len = 0;
    const char *data = luaL_checklstring(L, idx, &len);
    size_t offset = 0;
    while (offset < len) {
        size_t chunk = len - offset;
        if (chunk > 65536)
            chunk = 65536;
        int written = BIO_write(bio, data + offset, (int)chunk);
        if (written <= 0)
            luaL_error(L, "TLS 输入缓冲写入失败");
        offset += (size_t)written;
    }
}

static void push_out_bio(lua_State *L, BIO *bio, bool nil_if_empty) {
    size_t pending = BIO_ctrl_pending(bio);
    if (pending == 0) {
        if (nil_if_empty)
            lua_pushnil(L);
        else
            lua_pushliteral(L, "");
        return;
    }
    luaL_Buffer buf;
    luaL_buffinit(L, &buf);
    while (pending > 0) {
        size_t chunk = pending > 65536 ? 65536 : pending;
        char *dst = luaL_prepbuffsize(&buf, chunk);
        int n = BIO_read(bio, dst, (int)chunk);
        if (n <= 0)
            break;
        luaL_addsize(&buf, (size_t)n);
        pending = BIO_ctrl_pending(bio);
    }
    luaL_pushresult(&buf);
}

static void attach_bios(lua_State *L, AgentTls *self) {
    BIO *in_bio = BIO_new(BIO_s_mem());
    BIO *out_bio = BIO_new(BIO_s_mem());
    if (!in_bio || !out_bio) {
        if (in_bio)
            BIO_free(in_bio);
        if (out_bio)
            BIO_free(out_bio);
        luaL_error(L, "TLS 内存缓冲创建失败");
    }
    BIO_set_mem_eof_return(in_bio, -1);
    BIO_set_mem_eof_return(out_bio, -1);
    SSL_set_bio(self->ssl, in_bio, out_bio);
    self->in_bio = in_bio;
    self->out_bio = out_bio;
}

static SSL_CTX *acquire_default_client_ctx(lua_State *L) {
    lua_getfield(L, LUA_REGISTRYINDEX, tls_ctx_cache_key);
    if (!lua_isnil(L, -1)) {
        CachedClientCtx *cache = luaL_checkudata(L, -1, tls_ctx_cache_type);
        SSL_CTX *ctx = cache->ctx;
        lua_pop(L, 1);
        if (ctx) {
            if (SSL_CTX_up_ref(ctx) != 1)
                luaL_error(L, "TLS 上下文引用失败");
            return ctx;
        }
    } else {
        lua_pop(L, 1);
    }

    CachedClientCtx *cache = lua_newuserdatauv(L, sizeof(*cache), 0);
    *cache = (CachedClientCtx){0};
    luaL_setmetatable(L, tls_ctx_cache_type);

    ERR_clear_error();
    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx)
        push_tls_error(L, NULL, "初始化", 0);
    cache->ctx = ctx;
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1)
        push_tls_error(L, NULL, "配置协议版本", 0);
    if (SSL_CTX_set_default_verify_paths(ctx) != 1)
        push_tls_error(L, NULL, "加载系统根证书", 0);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);

    lua_setfield(L, LUA_REGISTRYINDEX, tls_ctx_cache_key);
    if (SSL_CTX_up_ref(ctx) != 1)
        luaL_error(L, "TLS 上下文引用失败");
    return ctx;
}

static int new_client(lua_State *L) {
    size_t host_len = 0;
    const char *host = luaL_checklstring(L, 1, &host_len);
    const char *ca_file = luaL_optstring(L, 2, NULL);
    if (host_len == 0 || memchr(host, '\0', host_len) != NULL)
        return luaL_argerror(L, 1, "TLS 主机名无效");

    char host_buf[256];
    const char *target_host = host;
    size_t target_len = host_len;
    if (host_len >= 2 && host[0] == '[' && host[host_len - 1] == ']') {
        target_len = host_len - 2;
        if (target_len == 0 || target_len >= sizeof(host_buf))
            return luaL_argerror(L, 1, "TLS IPv6 主机名无效");
        memcpy(host_buf, host + 1, target_len);
        host_buf[target_len] = '\0';
        target_host = host_buf;
    }

    AgentTls *self = lua_newuserdatauv(L, sizeof(*self), 0);
    *self = (AgentTls){0};
    luaL_setmetatable(L, tls_type);

    ERR_clear_error();
    if (ca_file) {
        self->ctx = SSL_CTX_new(TLS_client_method());
        if (!self->ctx)
            return push_tls_error(L, NULL, "初始化", 0);
        if (SSL_CTX_set_min_proto_version(self->ctx, TLS1_2_VERSION) != 1)
            return push_tls_error(L, NULL, "配置协议版本", 0);
        if (SSL_CTX_load_verify_locations(self->ctx, ca_file, NULL) != 1)
            return push_tls_error(L, NULL, "加载根证书", 0);
        SSL_CTX_set_verify(self->ctx, SSL_VERIFY_PEER, NULL);
    } else {
        self->ctx = acquire_default_client_ctx(L);
    }

    self->ssl = SSL_new(self->ctx);
    if (!self->ssl)
        return push_tls_error(L, NULL, "创建会话", 0);

    X509_VERIFY_PARAM *param = SSL_get0_param(self->ssl);
    if (X509_VERIFY_PARAM_set1_ip_asc(param, target_host) != 1) {
        ERR_clear_error();
        X509_VERIFY_PARAM_set_hostflags(param, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
        if (X509_VERIFY_PARAM_set1_host(param, target_host, target_len) != 1)
            return push_tls_error(L, self->ssl, "配置主机校验", 0);
        if (SSL_set_tlsext_host_name(self->ssl, target_host) != 1)
            return push_tls_error(L, self->ssl, "配置 SNI", 0);
    }

    attach_bios(L, self);
    SSL_set_connect_state(self->ssl);
    return 1;
}

static int new_server(lua_State *L) {
    const char *cert_file = luaL_checkstring(L, 1);
    const char *key_file = luaL_checkstring(L, 2);

    AgentTls *self = lua_newuserdatauv(L, sizeof(*self), 0);
    *self = (AgentTls){0};
    luaL_setmetatable(L, tls_type);

    ERR_clear_error();
    self->ctx = SSL_CTX_new(TLS_server_method());
    if (!self->ctx)
        return push_tls_error(L, NULL, "初始化服务端", 0);
    if (SSL_CTX_set_min_proto_version(self->ctx, TLS1_2_VERSION) != 1)
        return push_tls_error(L, NULL, "配置服务端协议版本", 0);
    if (SSL_CTX_use_certificate_chain_file(self->ctx, cert_file) != 1)
        return push_tls_error(L, NULL, "加载服务端证书", 0);
    if (SSL_CTX_use_PrivateKey_file(self->ctx, key_file, SSL_FILETYPE_PEM) != 1)
        return push_tls_error(L, NULL, "加载服务端私钥", 0);
    if (SSL_CTX_check_private_key(self->ctx) != 1)
        return push_tls_error(L, NULL, "校验证书私钥", 0);

    self->ssl = SSL_new(self->ctx);
    if (!self->ssl)
        return push_tls_error(L, NULL, "创建服务端会话", 0);

    attach_bios(L, self);
    SSL_set_accept_state(self->ssl);
    return 1;
}

static int tls_handshake(lua_State *L) {
    AgentTls *self = check_tls(L);
    feed_in_bio(L, self->in_bio, 2);
    ERR_clear_error();
    int ret = SSL_do_handshake(self->ssl);
    if (ret <= 0) {
        int err = SSL_get_error(self->ssl, ret);
        if (err != SSL_ERROR_WANT_READ && err != SSL_ERROR_WANT_WRITE)
            return push_tls_error(L, self->ssl, "握手", err);
    }
    push_out_bio(L, self->out_bio, true);
    return 1;
}

static int tls_finished(lua_State *L) {
    AgentTls *self = check_tls(L);
    lua_pushboolean(L, SSL_is_init_finished(self->ssl) != 0);
    return 1;
}

static int tls_read(lua_State *L) {
    AgentTls *self = check_tls(L);
    feed_in_bio(L, self->in_bio, 2);
    luaL_Buffer buf;
    luaL_buffinit(L, &buf);
    bool eof = false;
    for (;;) {
        char chunk[16384];
        ERR_clear_error();
        int n = SSL_read(self->ssl, chunk, (int)sizeof(chunk));
        if (n > 0) {
            luaL_addlstring(&buf, chunk, (size_t)n);
            continue;
        }
        int err = SSL_get_error(self->ssl, n);
        if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE)
            break;
        if (err == SSL_ERROR_ZERO_RETURN) {
            eof = true;
            break;
        }
        return push_tls_error(L, self->ssl, "读取", err);
    }
    luaL_pushresult(&buf);
    lua_pushboolean(L, eof);
    push_out_bio(L, self->out_bio, true);
    return 3;
}

static int tls_write(lua_State *L) {
    AgentTls *self = check_tls(L);
    size_t len = 0;
    const char *data = luaL_optlstring(L, 2, "", &len);
    size_t offset = 0;
    while (offset < len) {
        size_t chunk = len - offset;
        if (chunk > 65536)
            chunk = 65536;
        ERR_clear_error();
        int n = SSL_write(self->ssl, data + offset, (int)chunk);
        if (n > 0) {
            offset += (size_t)n;
            continue;
        }
        int err = SSL_get_error(self->ssl, n);
        return push_tls_error(L, self->ssl, "写入", err);
    }
    push_out_bio(L, self->out_bio, false);
    return 1;
}

static int tls_shutdown(lua_State *L) {
    AgentTls *self = check_tls(L);
    ERR_clear_error();
    (void)SSL_shutdown(self->ssl);
    ERR_clear_error();
    push_out_bio(L, self->out_bio, true);
    return 1;
}

int luaopen_agent_tls(lua_State *L) {
    luaL_newmetatable(L, tls_type);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    const luaL_Reg methods[] = {
        {"handshake", tls_handshake},
        {"finished", tls_finished},
        {"read", tls_read},
        {"write", tls_write},
        {"shutdown", tls_shutdown},
        {"close", close_tls},
        {"__close", close_tls},
        {"__gc", close_tls},
        {NULL, NULL},
    };
    luaL_setfuncs(L, methods, 0);
    lua_pop(L, 1);

    luaL_newmetatable(L, tls_ctx_cache_type);
    const luaL_Reg cache_methods[] = {
        {"__gc", free_cached_ctx},
        {NULL, NULL},
    };
    luaL_setfuncs(L, cache_methods, 0);
    lua_pop(L, 1);

    const luaL_Reg module[] = {
        {"new_client", new_client},
        {"new_server", new_server},
        {NULL, NULL},
    };
    luaL_newlib(L, module);
    return 1;
}
