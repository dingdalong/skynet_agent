import {
    Button,
    Card,
    Center,
    Heading,
    Text,
    Theme,
    VStack,
} from "@astryxdesign/core";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";

type State = "occupied" | "unsupported" | "failed";
const labels: Record<State, { title: string; body: string }> = {
    occupied: {
        title: "已在其他标签页打开",
        body: "关闭另一个 Skynet Agent 标签页后重试。",
    },
    unsupported: {
        title: "当前浏览器无法运行宿主",
        body: "请用 Chromium 打开本机回环地址。",
    },
    failed: { title: "宿主已停止", body: "请重新载入页面。" },
};
export function HostUnavailable({
    state,
    retry,
}: {
    state: State;
    retry: () => void;
}) {
    const label = labels[state];
    return (
        <Theme theme={neutralTheme} mode="system">
            <VStack
                as="main"
                height="100dvh"
                width="100%"
                isScrollable
                style={{
                    minHeight: 0,
                    overscrollBehavior: "contain",
                    backgroundColor: "var(--color-background-body)",
                }}
            >
                <Center
                    axis="both"
                    width="100%"
                    padding={4}
                    style={{
                        flex: "1 0 auto",
                        paddingTop:
                            "max(var(--spacing-4), env(safe-area-inset-top, 0px))",
                        paddingBottom:
                            "max(var(--spacing-4), env(safe-area-inset-bottom, 0px))",
                        paddingInlineStart:
                            "max(var(--spacing-4), env(safe-area-inset-left, 0px))",
                        paddingInlineEnd:
                            "max(var(--spacing-4), env(safe-area-inset-right, 0px))",
                    }}
                >
                    <Card
                        data-macos-login-card="true"
                        padding={5}
                        width="100%"
                        elevation="low"
                        style={{ maxWidth: 420 }}
                    >
                        <VStack gap={4}>
                            <Heading level={1}>{label.title}</Heading>
                            <Text>{label.body}</Text>
                            {state !== "unsupported" && (
                                <Button
                                    label={
                                        state === "occupied"
                                            ? "重试"
                                            : "重新载入"
                                    }
                                    onClick={retry}
                                />
                            )}
                        </VStack>
                    </Card>
                </Center>
            </VStack>
        </Theme>
    );
}
