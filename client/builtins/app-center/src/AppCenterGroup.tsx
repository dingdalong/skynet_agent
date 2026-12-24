import type { ReactNode } from "react";
import { Badge, Heading, HStack, Text, VStack } from "@astryxdesign/core";

export function AppCenterGroup({
    section,
    title,
    count,
    badge,
    headerEnd,
    description,
    emptyText,
    paddingBlock,
    paddingInline = 4,
    gap = 3,
    children,
}: {
    section: string;
    title: string;
    count?: number;
    badge?: {
        label: string;
        variant?: "neutral" | "success" | "warning" | "error" | "info";
    };
    headerEnd?: ReactNode;
    description?: string;
    emptyText?: string;
    paddingBlock?: 0 | 1 | 2 | 3 | 4;
    paddingInline?: 0 | 2 | 3 | 4;
    gap?: 0 | 1 | 2 | 3 | 4;
    children?: ReactNode;
}) {
    const hasContent = count === undefined || count > 0;
    return (
        <VStack gap={1.5} width="100%" data-app-center-section={section}>
            <HStack
                data-macos-section-label="true"
                hAlign="between"
                vAlign="center"
                gap={2}
                wrap="wrap"
                width="100%"
            >
                <HStack gap={2} vAlign="center" wrap="wrap">
                    <Heading level={3} accessibilityLevel={2}>
                        {title}
                    </Heading>
                    {count !== undefined && count > 0 && (
                        <Badge
                            variant="neutral"
                            label={count.toLocaleString("zh-CN")}
                            style={{
                                flexShrink: 0,
                                fontVariantNumeric: "tabular-nums",
                            }}
                        />
                    )}
                    {badge && (
                        <Badge
                            variant={badge.variant ?? "neutral"}
                            label={badge.label}
                            style={{ flexShrink: 0 }}
                        />
                    )}
                </HStack>
                {headerEnd}
            </HStack>
            <VStack
                data-macos-group="true"
                paddingInline={paddingInline}
                paddingBlock={paddingBlock ?? (hasContent ? 3 : 2)}
                gap={gap}
                width="100%"
            >
                {description && (
                    <Text type="supporting" color="secondary">
                        {description}
                    </Text>
                )}
                {hasContent ? (
                    children
                ) : (
                    <Text color="secondary">{emptyText}</Text>
                )}
            </VStack>
        </VStack>
    );
}
