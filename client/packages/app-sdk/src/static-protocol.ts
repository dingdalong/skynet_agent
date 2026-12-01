import type protobuf from "protobufjs/light.js";

// Web builds replace this module with codecs generated from the same descriptors.
// The native JSC build keeps its existing reflection-based codecs.
export function prepareStaticProtocol(
    _root: protobuf.Root,
    _schema: protobuf.INamespace,
) {}
