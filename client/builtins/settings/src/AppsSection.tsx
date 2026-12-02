import { useEffect, useState } from "react";
import {
    EmptyState,
    Heading,
    HStack,
    Icon,
    List,
    ListItem,
    StatusDot,
    Text,
    VStack,
} from "@astryxdesign/core";
import {
    ChevronRightIcon,
    Cog6ToothIcon,
    CubeIcon,
    SparklesIcon,
    Squares2X2Icon,
} from "@heroicons/react/24/outline";
import { appSourceLabel, type AppSummary } from "@skynet/contracts";
import { AppDetail } from "./AppDetail";
import { groupApps } from "./presentation";

// Map 只按自身键查找，开发包 ID 与对象原型属性同名时也回落到立方体图标。
const icons = new Map([
    ["agent", SparklesIcon],
    ["settings", Cog6ToothIcon],
    ["app-center", Squares2X2Icon],
]);

export function AppsSection({ apps }: { apps: AppSummary[] }) {
    const [selected, setSelected] = useState<string>();
    const entry = apps.find((app) => app.id === selected);
    useEffect(() => {
        if (selected && !entry) setSelected(undefined);
    }, [selected, entry]);
    if (entry)
        return (
            <AppDetail entry={entry} onBack={() => setSelected(undefined)} />
        );
    const { builtin, installed } = groupApps(apps);
    const groups = [
        { label: "内置", items: builtin },
        { label: "已安装", items: installed },
    ];
    return (
        <VStack gap={4} width="100%">
            {groups.map((group) => (
                <VStack key={group.label} gap={2}>
                    <Heading level={2}>{group.label}</Heading>
                    {group.items.length > 0 ? (
                        <List aria-label={group.label}>
                            {group.items.map((item) => (
                                <ListItem
                                    key={item.id}
                                    label={item.name}
                                    description={
                                        item.version +
                                        " · " +
                                        appSourceLabel(item.source)
                                    }
                                    startContent={
                                        <Icon
                                            icon={
                                                icons.get(item.id) ?? CubeIcon
                                            }
                                        />
                                    }
                                    endContent={
                                        <HStack gap={1.5} vAlign="center">
                                            {item.status === "failed" && (
                                                <StatusDot
                                                    label="运行异常"
                                                    variant="error"
                                                />
                                            )}
                                            <Icon
                                                icon={ChevronRightIcon}
                                                size="sm"
                                            />
                                        </HStack>
                                    }
                                    onClick={() => setSelected(item.id)}
                                />
                            ))}
                        </List>
                    ) : (
                        <EmptyState
                            title={
                                group.label === "内置"
                                    ? "暂无内置应用"
                                    : "暂无额外安装的应用"
                            }
                        />
                    )}
                </VStack>
            ))}
            <Text color="secondary" type="supporting">
                安装、更新与卸载在应用中心进行。
            </Text>
        </VStack>
    );
}
