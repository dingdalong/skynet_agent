import { useCallback, useRef, type ReactNode } from "react";
import { HStack, Text, VStack } from "@astryxdesign/core";

/**
 * Shared IME composition guard for WebKit/Safari and Chromium text inputs.
 * Prevents Chinese/CJK candidate confirmation `Enter` from submitting,
 * including WebKit's same-tick `keydown(Enter, isComposing: false)` fired
 * immediately after `compositionend`.
 */
export function useImeCompositionGuard() {
    const compositionEndAtRef = useRef(0);
    const onCompositionStartCapture = useCallback(() => {
        compositionEndAtRef.current = 0;
    }, []);
    const onCompositionEndCapture = useCallback(() => {
        compositionEndAtRef.current = performance.now();
    }, []);
    const isImeComposingEvent = useCallback(
        (event: { nativeEvent: { isComposing: boolean }; keyCode: number }) =>
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            (compositionEndAtRef.current > 0 &&
                performance.now() - compositionEndAtRef.current < 40),
        [],
    );
    return {
        onCompositionStartCapture,
        onCompositionEndCapture,
        isImeComposingEvent,
    };
}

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
    info,
    endContent,
    padding = 4,
    gap = 3,
    children,
}: {
    title?: string;
    badge?: ReactNode;
    info?: ReactNode;
    endContent?: ReactNode;
    padding?: 0 | 2 | 3 | 4;
    gap?: 0 | 1 | 2 | 3 | 4;
    children: ReactNode;
}) {
    const hasHeader = Boolean(title || badge || info || endContent);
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
                    <HStack gap={1.5} vAlign="center" wrap="wrap">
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
                        {info}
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
