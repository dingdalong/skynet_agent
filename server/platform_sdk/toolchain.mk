LUA_DIR := $(abspath ../skynet_base/3rd/skynet/3rd/lua)
NATIVE_DIR := ../../common/native/agent_runtime
NATIVE_BUILD := $(abspath build/native)
MODULE_FLAGS := -O2 -Wall -fPIC -shared -pthread -I"$(LUA_DIR)"

.PHONY: build native process filesystem archive tls git-sandbox test-native

build: process filesystem archive tls git-sandbox

bin luaclib:
	@mkdir -p "$@"

native: | bin
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" \
		"$(NATIVE_BUILD)/libagent_runtime.a" "$(NATIVE_BUILD)/process_launcher"
	@cp "$(NATIVE_BUILD)/process_launcher" bin/

process filesystem: native | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -I"$(NATIVE_DIR)" "native/$@.c" \
		"$(NATIVE_BUILD)/libagent_runtime.a" -o "luaclib/agent_$@.so"

archive: native | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -Werror -I"$(NATIVE_DIR)" native/archive.c \
		"$(NATIVE_BUILD)/libagent_runtime.a" -o luaclib/agent_archive.so -larchive

tls: | luaclib
	@$(CC) $(MODULE_FLAGS) -Wextra -Werror native/agent_tls.c -o luaclib/agent_tls.so -lssl -lcrypto

git-sandbox: | bin
	@$(CC) -O2 -Wall -Wextra -Werror native/git_sandbox.c -o bin/git-sandbox

test-native:
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" test
