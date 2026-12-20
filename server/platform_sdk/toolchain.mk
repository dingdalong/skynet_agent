LUA_DIR := $(abspath ../skynet_base/3rd/skynet/3rd/lua)
NATIVE_DIR := ../../common/native/agent_runtime
NATIVE_BUILD := $(abspath build/native)
MODULE_FLAGS := -O2 -Wall -fPIC -shared -pthread -I"$(LUA_DIR)"

.PHONY: build native process filesystem archive test-native

build: process filesystem archive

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

test-native:
	@$(MAKE) -C "$(NATIVE_DIR)" BUILD_DIR="$(NATIVE_BUILD)" CC="$(CC)" test
