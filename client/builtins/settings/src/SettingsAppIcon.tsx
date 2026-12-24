import { useEffect, useState } from "react";
import { Avatar, Center, HStack, Icon } from "@astryxdesign/core";
import { CubeIcon } from "@heroicons/react/24/outline";
import { requestRaw } from "@skynet/app-sdk";
import type { AppSummary } from "@skynet/contracts";
import { builtinAppArtworkSrc } from "../../../packages/tokens/artwork";

export function SettingsAppIcon({
    app,
    size = 32,
}: {
    app: Pick<AppSummary, "id" | "name" | "source" | "digest" | "icon">;
    size?: 32 | 48;
}) {
    const builtinSrc = builtinAppArtworkSrc({
        id: app.id,
        source: app.source,
    });
    const shouldFetchCatalogIcon =
        !builtinSrc &&
        app.source === "catalog" &&
        Boolean(app.icon) &&
        Boolean(app.digest);
    const [fetched, setFetched] = useState<{
        key: string;
        src: string;
    } | null>(null);
    const [failedSrc, setFailedSrc] = useState<string | null>(null);
    const requestKey = shouldFetchCatalogIcon
        ? `${app.id}:${app.digest}:${app.icon}`
        : "";

    useEffect(() => {
        if (!shouldFetchCatalogIcon || !requestKey) return;
        let active = true;
        let objectUrl: string | null = null;
        void requestRaw("host.appIcon", {
            appId: app.id,
            digest: app.digest ?? "",
        })
            .then((res) => {
                if (!active) return;
                if (res.blob instanceof Blob) {
                    objectUrl = URL.createObjectURL(res.blob);
                    setFetched({ key: requestKey, src: objectUrl });
                } else if (typeof res.url === "string" && res.url) {
                    setFetched({ key: requestKey, src: res.url });
                }
            })
            .catch(() => {
                // 加载失败时静默回退到中性默认图标。
            });
        return () => {
            active = false;
            if (objectUrl) {
                URL.revokeObjectURL(objectUrl);
            }
        };
    }, [app.digest, app.id, requestKey, shouldFetchCatalogIcon]);

    const resolvedSrc =
        builtinSrc ?? (fetched?.key === requestKey ? fetched.src : undefined);
    const artworkSrc =
        resolvedSrc && failedSrc !== resolvedSrc ? resolvedSrc : undefined;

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
                onErrorCapture={() => setFailedSrc(artworkSrc)}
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
