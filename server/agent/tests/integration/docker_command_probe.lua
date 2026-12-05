local run = require("docker.command").run
local literal = [[带 空格 ' " $HOME $(echo expanded) `echo expanded` ; | *]]
assert(run({ "printf", "%s", literal }) == literal)
assert(run({ "printf", "[%s]", "" }) == "[]")
assert(run({ "printenv", "DOCKER_COMMAND_PROBE_VALUE" }, nil, { DOCKER_COMMAND_PROBE_VALUE = literal }) ==
    literal .. "\n")
assert(os.getenv("DOCKER_COMMAND_PROBE_VALUE") ~= literal)
assert(run({ "cat" }, "") == "")

-- 被测子进程先写满 stdout，再读取 64 KiB 上限的 stdin，不能死锁。
local input = ("a\0b\n"):rep(16384)
assert(#input == 65536)
local program = [[io.write(("z"):rep(1048576)); io.flush(); io.write(io.read("a"))]]
assert(run({ arg[-1], "-e", program }, input) == ("z"):rep(1048576) .. input)
-- 超过 64 KiB 标准输入上限直接拒绝。
assert(not pcall(run, { "cat" }, input .. "x"))
-- 即使父进程读取输出时收到信号，也要保留信号前后的数据。
local signal = require("posix.signal")
local interrupted = false
local previous = assert(signal.signal(signal.SIGUSR1, function() interrupted = true end))
local interrupt = [[io.write("before"); io.flush()
    local sig = require("posix.signal")
    assert(sig.kill(require("posix.unistd").getppid(), sig.SIGUSR1))
    io.write("after")]]
assert(run({ arg[-1], "-e", interrupt }) == "beforeafter" and interrupted)
assert(signal.signal(signal.SIGUSR1, previous))
local output, code = run({ arg[-1], "-e", "io.write('partial'); os.exit(23)" }, input)
assert(output == nil and code == 23)
-- 执行器可能还有已结束的会话转发进程，它的退出状态由执行器自己消费。
local unistd = require("posix.unistd")
local wait = require("posix.sys.wait").wait
local other = assert(unistd.fork())
if other == 0 then unistd._exit(42) end
assert(run({ "printf", "still-running" }) == "still-running")
local child, reason, status = wait(other)
assert(child == other and reason == "exited" and status == 42)
-- 不应残留任何未回收子进程。
local leftover, _, err = wait(-1, require("posix.sys.wait").WNOHANG)
assert(leftover == nil and err == require("posix.errno").ECHILD)
print("Docker 命令参数、环境覆盖、64 KiB 输入上限、大块输出和失败退出均已通过")
