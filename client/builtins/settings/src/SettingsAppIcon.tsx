import { Avatar, Center, HStack, Icon } from "@astryxdesign/core";
import { CubeIcon } from "@heroicons/react/24/outline";
import type { AppSummary } from "@skynet/contracts";
import { builtinAppArtworkSrc } from "../../../packages/tokens/artwork";

export function SettingsAppIcon({
    app,
    size = 32,
}: {
    app: Pick<AppSummary, "id" | "name" | "source">;
    size?: 32 | 48;
}) {
    const artworkSrc = builtinAppArtworkSrc({
        id: app.id,
        source: app.source,
    });
    if (artworkSrc) {
        return (
            <HStack
                as="span"
                width={size}
                height={size}
                align="center"
                justify="center"
                aria-hidden="true"
                data-settings-app-icon="artwork"
                data-settings-app-icon-id={app.id}
            >
                <Avatar
                    src={artworkSrc}
                    name={app.name}
                    alt=""
                    size={size}
                    shape="square"
                    tooltip={false}
                />
            </HStack>
        );
    }
    return (
        <HStack
            as="span"
            width={size}
            height={size}
            align="center"
            justify="center"
            aria-hidden="true"
            data-settings-app-icon="fallback"
            data-settings-app-icon-id={app.id}
        >
            <Center axis="both" width="100%" height="100%">
                <Icon
                    icon={CubeIcon}
                    size={size >= 48 ? "md" : "sm"}
                    color="secondary"
                />
            </Center>
        </HStack>
    );
}
