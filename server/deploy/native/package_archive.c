#include <archive.h>
#include <archive_entry.h>
#include <lauxlib.h>
#include <lua.h>

typedef struct {
    struct archive *reader;
    la_int64_t remaining;
} PackageArchive;

static const char *const archive_type = "app-center.package-archive";

static PackageArchive *check(lua_State *L) {
    PackageArchive *package = luaL_checkudata(L, 1, archive_type);
    if (!package->reader)
        luaL_error(L, "归档已关闭");
    return package;
}

static int close_archive(lua_State *L) {
    PackageArchive *package = luaL_checkudata(L, 1, archive_type);
    if (package->reader) {
        archive_read_free(package->reader);
        package->reader = NULL;
    }
    return 0;
}

static int next_entry(lua_State *L) {
    PackageArchive *package = check(L);
    struct archive_entry *entry;
    if (package->remaining)
        return luaL_error(L, "上一归档条目未读完");
    int status = archive_read_next_header(package->reader, &entry);
    if (status == ARCHIVE_EOF)
        return 0;
    if (status != ARCHIVE_OK)
        return luaL_error(L, "归档条目损坏: %s", archive_error_string(package->reader));
    const char *path = archive_entry_pathname(entry);
    unsigned int type = archive_entry_filetype(entry);
    la_int64_t size = archive_entry_size(entry);
    if (!path || (type != AE_IFREG && type != AE_IFDIR) || !archive_entry_size_is_set(entry) ||
        archive_entry_hardlink(entry) || archive_entry_symlink(entry) || archive_entry_sparse_count(entry) ||
        size < 0 || (type == AE_IFDIR && size != 0))
        return luaL_error(L, "归档包含链接、稀疏文件或不支持的条目");
    package->remaining = size;
    lua_pushstring(L, path);
    lua_pushboolean(L, type == AE_IFDIR);
    lua_pushinteger(L, size);
    return 3;
}

static int read_entry(lua_State *L) {
    PackageArchive *package = check(L);
    lua_Integer limit = luaL_checkinteger(L, 2);
    char buffer[65536];
    if (limit < 1 || limit > (lua_Integer)sizeof(buffer))
        return luaL_argerror(L, 2, "归档读取量无效");
    if (limit > package->remaining)
        limit = package->remaining;
    if (limit == 0) {
        lua_pushliteral(L, "");
        return 1;
    }
    la_ssize_t n = archive_read_data(package->reader, buffer, (size_t)limit);
    if (n <= 0 || n > limit)
        return luaL_error(L, "归档条目提前结束");
    package->remaining -= n;
    lua_pushlstring(L, buffer, (size_t)n);
    return 1;
}

static int open_archive(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    PackageArchive *package = lua_newuserdatauv(L, sizeof(*package), 0);
    *package = (PackageArchive){.reader = archive_read_new()};
    luaL_setmetatable(L, archive_type);
    if (!package->reader || archive_read_support_format_tar(package->reader) != ARCHIVE_OK ||
        archive_read_open_filename(package->reader, path, 65536) != ARCHIVE_OK)
        return luaL_error(L, "无法读取容器归档");
    return 1;
}

int luaopen_package_archive(lua_State *L) {
    luaL_newmetatable(L, archive_type);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    const luaL_Reg methods[] = {
        {"next", next_entry}, {"read", read_entry}, {"__close", close_archive}, {"__gc", close_archive}, {NULL, NULL}};
    luaL_setfuncs(L, methods, 0);
    lua_pop(L, 1);
    lua_pushcfunction(L, open_archive);
    return 1;
}
