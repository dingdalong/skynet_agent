import { Button, Heading, VStack } from "@astryxdesign/core";
import "@astryxdesign/core/reset.css";
import "@astryxdesign/core/astryx.css";
import { app } from "@skynet/app-sdk";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import { createRoot } from "react-dom/client";

function Echo() {
    const snapshot = useAppSnapshot<{ count: number }>();
    return (
        <VStack gap={3} padding={4}>
            <Heading level={1}>Echo</Heading>
            <Button
                label={`计数 ${snapshot?.state?.count ?? 0}`}
                onClick={() => void app.command("increment")}
            />
        </VStack>
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <Echo />
    </AppBoundary>,
);
