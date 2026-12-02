import { expect, it } from "vitest";
import {
    appSourceLabel,
    formatPackageSize,
    permissionLabel,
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
    expect(appSourceLabel("local")).toBe("开发包");
});
