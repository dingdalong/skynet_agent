import { expect, it } from "vitest";
import {
    appSourceLabel,
    formatPackageSize,
    permissionLabel,
    validateUsername,
} from "@skynet/contracts";

it("uses the same permission and package metadata labels in store and settings", () => {
    expect(permissionLabel("apps.call:calendar:create")).toBe(
        "调用 calendar 的 create 动作",
    );
    expect(permissionLabel("unknown")).toBe("unknown");
    expect(formatPackageSize(0)).toBe("0 B");
    expect(formatPackageSize(1536)).toBe("1.5 KiB");
    expect(formatPackageSize(2 * 1024 * 1024)).toBe("2 MiB");
    expect(formatPackageSize(-1)).toBe("—");
    expect(appSourceLabel("builtin")).toBe("内置");
    expect(appSourceLabel("catalog")).toBe("应用中心");
});

it("validates shared usernames consistently across login and user management", () => {
    expect(validateUsername("")).toBe("请输入用户名");
    expect(validateUsername("   ")).toBe("请输入用户名");
    expect(validateUsername("a".repeat(32))).toBeUndefined();
    expect(validateUsername("🦊".repeat(32))).toBeUndefined();
    expect(validateUsername("  alice  ")).toBeUndefined();
    expect(validateUsername("a".repeat(33))).toBe(
        "用户名长度不能超过 32 个字符",
    );
    expect(validateUsername("🦊".repeat(33))).toBe(
        "用户名长度不能超过 32 个字符",
    );
    expect(validateUsername("bad\u0000name")).toBe("用户名不能包含控制字符");
    expect(validateUsername("bad\u001fname")).toBe("用户名不能包含控制字符");
    expect(validateUsername("bad\u007fname")).toBe("用户名不能包含控制字符");
    expect(validateUsername("bad\nname")).toBe("用户名不能包含控制字符");
});
