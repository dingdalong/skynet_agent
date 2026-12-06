// Independent wire peer for real Gateway integration tests (fixed-limit fragmentation from common/proto/wire.json).
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const wire = JSON.parse(
    readFileSync(
        fileURLToPath(new URL("../../common/proto/wire.json", import.meta.url)),
        "utf8",
    ),
);

export const maxFrameBytes = wire.max_frame_bytes;
export const fragmentChunkBytes = wire.fragment_chunk_bytes;
export const maxMessageBytes = wire.max_message_bytes;
export const fragmentMarker = 5;
export const fragmentHeaderBytes = 9;

export function sendGateway(socket, packet, maximum = maxMessageBytes) {
    assert.ok(
        packet.length > 0 && packet.length <= maximum,
        "packet exceeds message limit",
    );
    if (packet.length <= fragmentChunkBytes) {
        socket.send(packet);
        return;
    }
    for (let offset = 0; offset < packet.length; offset += fragmentChunkBytes) {
        const chunk = packet.subarray(
            offset,
            Math.min(offset + fragmentChunkBytes, packet.length),
        );
        const frame = Buffer.allocUnsafe(fragmentHeaderBytes + chunk.length);
        frame[0] = fragmentMarker;
        frame.writeUInt32BE(packet.length, 1);
        frame.writeUInt32BE(offset, 5);
        chunk.copy(frame, fragmentHeaderBytes);
        socket.send(frame);
    }
}

export function receiver() {
    let total;
    let received = 0;
    let parts = [];
    return (data, maximum = maxMessageBytes) => {
        const frame = Buffer.isBuffer(data) ? data : Buffer.from(data);
        assert.ok(frame.length > 0 && frame.length <= maxFrameBytes);
        if (frame[0] !== fragmentMarker) {
            assert.equal(total, undefined, "unexpected raw frame mid-fragment");
            assert.ok(frame.length <= maximum);
            return frame;
        }
        assert.ok(frame.length > fragmentHeaderBytes, "truncated fragment");
        const declaredTotal = frame.readUInt32BE(1);
        const offset = frame.readUInt32BE(5);
        const chunk = frame.subarray(fragmentHeaderBytes);
        assert.ok(
            declaredTotal > fragmentChunkBytes && declaredTotal <= maximum,
            "invalid fragment total",
        );
        assert.ok(chunk.length <= fragmentChunkBytes, "oversized chunk");
        assert.ok(offset + chunk.length <= declaredTotal, "offset overflow");
        if (offset + chunk.length < declaredTotal) {
            assert.equal(
                chunk.length,
                fragmentChunkBytes,
                "invalid non-final chunk length",
            );
        }
        if (total === undefined) {
            assert.equal(offset, 0, "first fragment offset must be 0");
            total = declaredTotal;
            received = chunk.length;
            parts = [chunk];
            return undefined;
        }
        assert.equal(declaredTotal, total, "mismatched fragment total");
        assert.equal(offset, received, "non-sequential fragment offset");
        parts.push(chunk);
        received = offset + chunk.length;
        if (received < total) return undefined;
        const complete = Buffer.concat(parts, total);
        total = undefined;
        received = 0;
        parts = [];
        return complete;
    };
}
