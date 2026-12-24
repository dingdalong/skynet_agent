import type { ReactNode } from "react";
import { HStack, Text, VStack } from "@astryxdesign/core";

/**
 * Waits for any open modal `<dialog>` (e.g. narrow SessionDrawer) to finish
 * closing via its native `close` event before focusing the target element.
 * Returns a cleanup callback so unmounting cancels any pending listener.
 */
export function focusAfterModalClose(
    resolveTarget: () => HTMLElement | null,
): () => void {
    const openDialog =
        document.querySelector<HTMLDialogElement>("dialog[open]");
    if (openDialog) {
        const handleClose = () => {
            resolveTarget()?.focus();
        };
        openDialog.addEventListener("close", handleClose, { once: true });
        return () => openDialog.removeEventListener("close", handleClose);
    }
    resolveTarget()?.focus();
    return () => {};
}

export function AgentSectionGroup({
    title,
    badge,
    endContent,
    padding = 4,
    gap = 3,
    children,
}: {
    title?: string;
    badge?: ReactNode;
    endContent?: ReactNode;
    padding?: 0 | 2 | 3 | 4;
    gap?: 0 | 1 | 2 | 3 | 4;
    children: ReactNode;
}) {
    const hasHeader = Boolean(title || badge || endContent);
    return (
        <VStack gap={2} width="100%">
            {hasHeader && (
                <HStack
                    hAlign="between"
                    vAlign="center"
                    gap={2}
                    wrap="wrap"
                    width="100%"
                    data-macos-section-label="true"
                >
                    <HStack gap={2} vAlign="center" wrap="wrap">
                        {title && (
                            <Text
                                as="h2"
                                type="supporting"
                                weight="semibold"
                                color="secondary"
                            >
                                {title}
                            </Text>
                        )}
                        {badge}
                    </HStack>
                    {endContent}
                </HStack>
            )}
            <VStack
                data-macos-group="true"
                width="100%"
                padding={padding}
                gap={gap}
            >
                {children}
            </VStack>
        </VStack>
    );
}
