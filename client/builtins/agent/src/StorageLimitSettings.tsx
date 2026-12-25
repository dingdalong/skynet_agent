import { useRef, useState, type SubmitEvent } from "react";
import {
    Badge,
    Button,
    Divider,
    HStack,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import type { CloudStorageLimit } from "@skynet/agent-client/types";
import { InfoPopover } from "@skynet/ui";
import { AgentSectionGroup } from "./AgentSurface";
import type { Send } from "./Composer";

export function StorageLimitSettings({
    policy,
    busy,
    send,
}: {
    policy: CloudStorageLimit;
    busy: boolean;
    send: Send;
}) {
    const [edited, setEdited] = useState<string>();
    const [validation, setValidation] = useState("");
    const input = useRef<HTMLInputElement>(null);
    const value = edited ?? String(policy.limit_mib);

    const save = async (
        change: { limit_mib: number } | { use_default: true },
    ) => {
        if (busy) return;
        setValidation("");
        await send("storage.limit.set", change);
    };

    const submit = (event: SubmitEvent<HTMLElement>) => {
        event.preventDefault();
        const trimmed = value.trim();
        const mib = Number(trimmed);
        if (!/^\d+$/.test(trimmed) || mib < 1 || mib > 0xffffffff) {
            setValidation("请输入大于 0 且不超过 4294967295 的整数");
            input.current?.focus();
            return;
        }
        void save({ limit_mib: mib });
    };

    return (
        <AgentSectionGroup
            title="管理员上限"
            badge={<Badge variant="info" label="管理员配置" />}
            info={
                <InfoPopover label="管理员上限说明">
                    每个账号分别使用此上限，达到后只禁止新建云端项目。
                </InfoPopover>
            }
        >
            <VStack as="form" onSubmit={submit} gap={3} width="100%">
                <TextInput
                    ref={input}
                    label="个人存储上限（MiB）"
                    inputMode="numeric"
                    enterKeyHint="done"
                    isRequired
                    description={`部署默认值为 ${policy.default_limit_mib.toLocaleString("zh-CN")} MiB`}
                    value={value}
                    isReadOnly={busy}
                    onChange={(next) => {
                        setEdited(next);
                        setValidation("");
                    }}
                    status={
                        validation
                            ? { type: "error", message: validation }
                            : undefined
                    }
                />
                <Divider variant="subtle" />
                <HStack gap={2} wrap="wrap">
                    <Button
                        type="submit"
                        label="保存上限"
                        variant="primary"
                        isLoading={busy}
                    />
                    {policy.overridden && (
                        <Button
                            label="恢复部署默认值"
                            variant="secondary"
                            isDisabled={busy}
                            onClick={() => void save({ use_default: true })}
                        />
                    )}
                </HStack>
            </VStack>
        </AgentSectionGroup>
    );
}
