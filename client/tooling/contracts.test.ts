import { expect, it } from "vitest";
import {
    appSourceLabel,
    formatPackageSize,
    formatReleaseVersion,
    isStoreCategory,
    permissionLabel,
    STORE_CATEGORIES,
    storeCategoryLabel,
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

it("strips only stamped 12-hex build suffixes while preserving prerelease and custom metadata", () => {
    expect(formatReleaseVersion("1.19.0+012345abcdef")).toBe("1.19.0");
    expect(formatReleaseVersion("1.2.3-rc.1+012345abcdef")).toBe("1.2.3-rc.1");
    expect(formatReleaseVersion("1.2.3-beta.2+ABCDEF012345")).toBe(
        "1.2.3-beta.2",
    );
    expect(formatReleaseVersion("1.2.3+custom")).toBe("1.2.3+custom");
    expect(formatReleaseVersion("1.2.3+20260101")).toBe("1.2.3+20260101");
    expect(formatReleaseVersion(" 1.2.3 ")).toBe("1.2.3");
    expect(formatReleaseVersion("+012345abcdef")).toBe("+012345abcdef");
    expect(formatReleaseVersion("   ")).toBe("");
    expect(formatReleaseVersion(undefined)).toBe("");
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

it("maps fixed store categories to readable Chinese labels", () => {
    expect(STORE_CATEGORIES).toHaveLength(7);
    expect(isStoreCategory("productivity")).toBe(true);
    expect(isStoreCategory("developer")).toBe(true);
    expect(isStoreCategory("unknown")).toBe(false);
    expect(storeCategoryLabel("productivity")).toBe("效率工具");
    expect(storeCategoryLabel("lifestyle")).toBe("生活与娱乐");
    expect(storeCategoryLabel(undefined)).toBe("未分类");
});
