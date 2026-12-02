import { readFileSync } from "node:fs";
import { expect, it } from "vitest";
import { decodePacket } from "../packages/app-sdk/src/platform.ts";

it("bridges package bytes to JSC without interpreting them as text", () => {
    const vectors = JSON.parse(
        readFileSync(
            new URL(
                "../../common/proto/testdata/protocol_vectors.json",
                import.meta.url,
            ),
            "utf8",
        ),
    );
    const frame = Buffer.from(vectors.frames.client_package_bytes, "hex");
    expect(decodePacket(frame.toString("base64"))).toMatchObject({
        app: "app-center",
        name: "AppCenterClientPackageFileRes",
        id: 7,
        body: { size: 4, data: "AP8AQQ==" },
    });
});
