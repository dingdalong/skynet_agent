import { useState, type ReactNode } from "react";
import { Icon, IconButton, Popover, Text, VStack } from "@astryxdesign/core";
import { InformationCircleIcon } from "@heroicons/react/24/outline";

export interface InfoPopoverProps {
    /** Descriptive accessible name for the ⓘ trigger and popover dialog. */
    label: string;
    /** Explanation shown on click, tap, or keyboard activation. */
    children: ReactNode;
    /** Optional short heading shown above the explanation inside the popover. */
    title?: string;
    placement?: "above" | "below" | "start" | "end";
    alignment?: "start" | "center" | "end";
    width?: number | string;
}

/**
 * Shared ⓘ toggletip built directly on Astryx `Popover` + `IconButton`.
 * Click/tap/keyboard triggered so rules and scope details stay reachable on
 * both desktop and touch screens without adding permanent copy or layout shift.
 */
export function InfoPopover({
    label,
    children,
    title,
    placement = "below",
    alignment = "start",
    width = 264,
}: InfoPopoverProps) {
    const [open, setOpen] = useState(false);
    return (
        <Popover
            presentation="adaptive"
            placement={placement}
            alignment={alignment}
            label={label}
            width={width}
            padding={3}
            isOpen={open}
            onOpenChange={setOpen}
            content={
                <VStack gap={1} width="100%" data-info-popover-content="true">
                    {title && (
                        <Text size="sm" weight="semibold" color="primary">
                            {title}
                        </Text>
                    )}
                    {typeof children === "string" ? (
                        <Text type="supporting" color="secondary">
                            {children}
                        </Text>
                    ) : (
                        children
                    )}
                </VStack>
            }
        >
            <IconButton
                type="button"
                label={label}
                variant="ghost"
                size="sm"
                data-info-popover-trigger="true"
                icon={
                    <Icon
                        icon={InformationCircleIcon}
                        size="sm"
                        color="secondary"
                    />
                }
            />
        </Popover>
    );
}
