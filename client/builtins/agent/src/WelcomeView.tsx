import {
    Button,
    DropdownMenu,
    EmptyState,
    Heading,
    HStack,
    Icon,
    StatusDot,
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import {
    BeakerIcon,
    BugAntIcon,
    SparklesIcon,
    Squares2X2Icon,
    WrenchScrewdriverIcon,
} from "@heroicons/react/24/outline";
import type { AgentState } from "@skynet/agent-client/types";
import {
    connectionStatusMeta,
    STARTER_PROMPTS,
    type StarterPrompt,
} from "./format";

const PROMPT_ICONS = {
    debug: BugAntIcon,
    architecture: Squares2X2Icon,
    test: BeakerIcon,
    refactor: WrenchScrewdriverIcon,
} as const;

export function WelcomeView({
    state,
    wide,
    onPickPrompt,
    onReconnect,
}: {
    state: AgentState;
    wide: boolean;
    onPickPrompt: (prompt: string) => void;
    onReconnect: () => void;
}) {
    const status = state.connection.status;
    const online = status === "online";
    const canReconnect =
        status === "offline" || status === "error" || status === "unavailable";
    const connection = connectionStatusMeta(status, state.syncing);
    const compactHeight = useMediaQuery("(max-height: 460px)");
    const compactWidth = useMediaQuery("(max-width: 440px)");
    const collapseExamples = compactHeight || compactWidth;

    if (!online) {
        const title =
            status === "unavailable"
                ? "Agent 服务已下线"
                : status === "error"
                  ? "连接 Agent 失败"
                  : status === "retrying"
                    ? "正在重新连接 Agent"
                    : status === "offline"
                      ? "未连接到 Agent"
                      : "正在连接 Agent";
        return (
            <EmptyState
                isCompact={!wide}
                role="status"
                style={{ width: "100%", overflowWrap: "anywhere" }}
                icon={
                    <StatusDot
                        variant={connection.dotVariant}
                        isPulsing={connection.pulsing}
                        label={connection.label}
                    />
                }
                title={title}
                description={connection.description}
                actions={
                    canReconnect ? (
                        <Button label="重新连接" onClick={onReconnect} />
                    ) : undefined
                }
            />
        );
    }

    const featured = STARTER_PROMPTS.slice(0, 2);
    const remaining = STARTER_PROMPTS.slice(2);
    const toMenuItem = (item: StarterPrompt) => ({
        id: item.id,
        label: item.title,
        description: item.description,
        icon: PROMPT_ICONS[item.icon],
        onClick: () => onPickPrompt(item.prompt),
    });

    return (
        <VStack
            gap={wide ? 4 : 3}
            hAlign="center"
            width="100%"
            style={{ maxWidth: 640, marginInline: "auto" }}
            padding={wide ? 4 : 2}
        >
            <Heading
                level={1}
                justify="center"
                style={{ maxWidth: "100%", overflowWrap: "anywhere" }}
            >
                想完成什么任务？
            </Heading>

            <HStack
                className="agent-welcome-examples"
                gap={2}
                hAlign="center"
                vAlign="center"
                wrap="wrap"
                width="100%"
            >
                {collapseExamples ? (
                    <DropdownMenu
                        presentation="adaptive"
                        button={{
                            label: "示例提示",
                            variant: "secondary",
                            size: "sm",
                            icon: (
                                <Icon
                                    icon={SparklesIcon}
                                    size="sm"
                                    color="secondary"
                                />
                            ),
                        }}
                        items={STARTER_PROMPTS.map(toMenuItem)}
                    />
                ) : (
                    <>
                        {featured.map((item) => (
                            <Button
                                key={item.id}
                                label={item.shortTitle}
                                tooltip={item.description}
                                variant="secondary"
                                size="sm"
                                icon={
                                    <Icon
                                        icon={PROMPT_ICONS[item.icon]}
                                        size="sm"
                                        color="secondary"
                                    />
                                }
                                onClick={() => onPickPrompt(item.prompt)}
                            />
                        ))}
                        {remaining.length > 0 && (
                            <DropdownMenu
                                presentation="adaptive"
                                button={{
                                    label: "更多示例",
                                    variant: "ghost",
                                    size: "sm",
                                }}
                                items={remaining.map(toMenuItem)}
                            />
                        )}
                    </>
                )}
            </HStack>
        </VStack>
    );
}
