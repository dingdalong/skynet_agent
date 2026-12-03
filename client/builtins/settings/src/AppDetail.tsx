import {
    Banner,
    Button,
    Heading,
    HStack,
    List,
    ListItem,
    MetadataList,
    MetadataListItem,
    Section,
    Text,
    Token,
    VStack,
} from "@astryxdesign/core";
import {
    appSourceLabel,
    formatPackageSize,
    permissionLabel,
    type AppSummary,
} from "@skynet/contracts";
import { appStatusMeta } from "./presentation";

export function AppDetail({
    entry,
    onBack,
}: {
    entry: AppSummary;
    onBack: () => void;
}) {
    const actions = Object.entries(entry.actions ?? {});
    return (
        <VStack gap={4} width="100%">
            <HStack gap={3} vAlign="center" wrap="wrap">
                <Button label="返回应用" variant="ghost" onClick={onBack} />
                <Heading level={2}>{entry.name}</Heading>
            </HStack>
            {entry.status === "failed" && (
                <Banner
                    data-selectable="true"
                    status="error"
                    title="应用运行异常"
                    description={[entry.error, "在后台列表关闭应用后重新打开。"]
                        .filter(Boolean)
                        .join(" ")}
                />
            )}
            <Section padding={4}>
                <VStack gap={3}>
                    <Heading level={3}>权限</Heading>
                    {entry.permissions.length > 0 ? (
                        <List aria-label="权限">
                            {entry.permissions.map((permission) => (
                                <ListItem
                                    key={permission}
                                    label={permissionLabel(permission)}
                                    description={permission}
                                />
                            ))}
                        </List>
                    ) : (
                        <Text color="secondary">没有声明权限</Text>
                    )}
                </VStack>
            </Section>
            <Section padding={4}>
                <VStack gap={3}>
                    <Heading level={3}>网络访问</Heading>
                    {entry.networkOrigins.length > 0 ? (
                        <HStack gap={1.5} wrap="wrap">
                            {entry.networkOrigins.map((origin) => (
                                <Token key={origin} label={origin} />
                            ))}
                        </HStack>
                    ) : (
                        <Text color="secondary">没有声明网络来源</Text>
                    )}
                </VStack>
            </Section>
            <Section padding={4}>
                <VStack gap={3}>
                    <Heading level={3}>共享动作</Heading>
                    {actions.length > 0 ? (
                        <List aria-label="共享动作">
                            {actions.map(([name, action]) => (
                                <ListItem
                                    key={name}
                                    label={action.title}
                                    description={name}
                                />
                            ))}
                        </List>
                    ) : (
                        <Text color="secondary">没有共享动作</Text>
                    )}
                </VStack>
            </Section>
            <MetadataList title="信息" data-selectable="true">
                <MetadataListItem label="应用标识">{entry.id}</MetadataListItem>
                <MetadataListItem label="版本">
                    {entry.version}
                </MetadataListItem>
                <MetadataListItem label="构建">
                    {entry.build || "—"}
                </MetadataListItem>
                <MetadataListItem label="来源">
                    {appSourceLabel(entry.source)}
                </MetadataListItem>
                {entry.distributor && (
                    <MetadataListItem label="分发服务器">
                        {entry.distributor}
                    </MetadataListItem>
                )}
                <MetadataListItem label="应用包大小">
                    {formatPackageSize(entry.size)}
                </MetadataListItem>
                <MetadataListItem label="运行状态">
                    {appStatusMeta(entry.status).label}
                </MetadataListItem>
                {entry.pid > 0 && (
                    <MetadataListItem label="进程编号">
                        {entry.pid}
                    </MetadataListItem>
                )}
            </MetadataList>
        </VStack>
    );
}
