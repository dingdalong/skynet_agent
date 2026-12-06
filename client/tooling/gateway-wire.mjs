// Independent wire peer for real Gateway integration tests (single-frame ≤ 256 KiB).
import assert from "node:assert/strict";

export const maxMessageBytes = 256 * 1024;

export function sendGateway(socket, packet, maximum = maxMessageBytes) {
    assert.ok(packet.length <= maximum, "packet exceeds single-frame limit");
    socket.send(packet);
}

export function receiver() {
    return (data, maximum = maxMessageBytes) => {
        assert.ok(data.length > 0 && data.length <= maximum);
        return data;
    };
}
