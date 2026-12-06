import { createCodec, packFrame, unpackFrame } from "./protocol";
import schema from "./platform.json";
export { packFrame, unpackFrame };
export const platform = ["user-management", "app-center"].map((id) => ({
    id,
    schema,
    namespace: "skynet.agent.v1",
}));
export const { encodePacket, decodePacket, encodeBody, decodeBody, ownerOf } =
    createCodec(platform);
