import { useCallback, useEffect, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    Divider,
    Heading,
    HStack,
    MetadataList,
    MetadataListItem,
    Skeleton,
    Text,
    TextInput,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { request } from "@skynet/app-sdk";
import {
    formatCredentialSourceLabel,
    formatDeployModeLabel,
    formatInfraModeLabel,
    validateGiteaRotationDraft,
    type InfraSnapshot,
    type InfraTestResult,
} from "./presentation";

export function InfrastructureSection() {
    const showToast = useToast();
    const [loading, setLoading] = useState(true);
    const [loadError, setLoadError] = useState("");
    const [infra, setInfra] = useState<InfraSnapshot | null>(null);

    const [mongoTesting, setMongoTesting] = useState(false);
    const [mongoResult, setMongoResult] = useState<InfraTestResult | null>(
        null,
    );

    const [giteaTesting, setGiteaTesting] = useState(false);
    const [giteaResult, setGiteaResult] = useState<InfraTestResult | null>(
        null,
    );

    const [draftUser, setDraftUser] = useState("");
    const [draftPassword, setDraftPassword] = useState("");
    const [draftToken, setDraftToken] = useState("");
    const [draftError, setDraftError] = useState("");
    const [draftTesting, setDraftTesting] = useState(false);
    const [draftSaving, setDraftSaving] = useState(false);

    const fetchInfra = useCallback(
        async (notify = false) => {
            setLoading(true);
            setLoadError("");
            try {
                const res = await request("infrastructure.get");
                setInfra({
                    deploy_mode: String(res.deploy_mode ?? "local"),
                    mongo: res.mongo as unknown as InfraSnapshot["mongo"],
                    gitea: res.gitea as unknown as InfraSnapshot["gitea"],
                });
                if (notify) {
                    showToast({
                        uniqueID: "settings-infra-refreshed",
                        body: "基础设施信息已刷新",
                        type: "info",
                        autoHideDuration: 2200,
                    });
                }
            } catch (failure) {
                setLoadError(
                    failure instanceof Error
                        ? failure.message
                        : String(failure),
                );
            } finally {
                setLoading(false);
            }
        },
        [showToast],
    );

    useEffect(() => {
        void fetchInfra(false);
    }, [fetchInfra]);

    const handleTestMongo = async () => {
        setMongoTesting(true);
        setMongoResult(null);
        try {
            const res = await request("infrastructure.test", {
                target: "mongodb",
            });
            setMongoResult({
                target: "mongodb",
                ok: Boolean(res.ok),
                latency_ms: Number(res.latency_ms ?? 0),
                message: String(res.message ?? ""),
            });
        } catch (failure) {
            setMongoResult({
                target: "mongodb",
                ok: false,
                latency_ms: 0,
                message:
                    failure instanceof Error
                        ? failure.message
                        : String(failure),
            });
        } finally {
            setMongoTesting(false);
        }
    };

    const handleTestCurrentGitea = async () => {
        setGiteaTesting(true);
        setGiteaResult(null);
        try {
            const res = await request("infrastructure.test", {
                target: "gitea",
            });
            setGiteaResult({
                target: "gitea",
                ok: Boolean(res.ok),
                latency_ms: Number(res.latency_ms ?? 0),
                message: String(res.message ?? ""),
            });
        } catch (failure) {
            setGiteaResult({
                target: "gitea",
                ok: false,
                latency_ms: 0,
                message:
                    failure instanceof Error
                        ? failure.message
                        : String(failure),
            });
        } finally {
            setGiteaTesting(false);
        }
    };

    const handleTestDraftGitea = async () => {
        setDraftError("");
        const check = validateGiteaRotationDraft({
            username: draftUser,
            password: draftPassword,
            token: draftToken,
        });
        if (!check.ok) {
            setDraftError(check.message);
            return;
        }
        setDraftTesting(true);
        setGiteaResult(null);
        try {
            const res = await request("infrastructure.test", {
                target: "gitea",
                gitea_username: draftUser.trim(),
                gitea_password: draftPassword,
                gitea_token: draftToken.trim(),
            });
            setGiteaResult({
                target: "gitea",
                ok: Boolean(res.ok),
                latency_ms: Number(res.latency_ms ?? 0),
                message: String(res.message ?? ""),
            });
        } catch (failure) {
            setDraftError(
                failure instanceof Error ? failure.message : String(failure),
            );
        } finally {
            setDraftTesting(false);
        }
    };

    const handleSaveGitea = async () => {
        setDraftError("");
        const check = validateGiteaRotationDraft({
            username: draftUser,
            password: draftPassword,
            token: draftToken,
        });
        if (!check.ok) {
            setDraftError(check.message);
            return;
        }
        setDraftSaving(true);
        try {
            const res = await request("infrastructure.saveGitea", {
                username: draftUser.trim(),
                password: draftPassword,
                token: draftToken.trim(),
            });
            setInfra((prev) =>
                prev
                    ? {
                          ...prev,
                          gitea: res.gitea as unknown as InfraSnapshot["gitea"],
                      }
                    : prev,
            );
            setDraftUser("");
            setDraftPassword("");
            setDraftToken("");
            setGiteaResult({
                target: "gitea",
                ok: true,
                latency_ms: 0,
                message:
                    "外部 Gitea 管理员凭据已保存并热生效，拉镜凭据 Secret 已同步刷新。",
            });
            showToast({
                uniqueID: "settings-infra-gitea-saved",
                body: "外部 Gitea 管理员凭据已更新并立即生效",
                type: "info",
            });
        } catch (failure) {
            setDraftError(
                failure instanceof Error ? failure.message : String(failure),
            );
        } finally {
            setDraftSaving(false);
        }
    };

    if (loading && !infra) {
        return (
            <VStack
                gap={4}
                role="status"
                aria-label="正在载入基础设施信息…"
                width="100%"
            >
                {[0, 1].map((index) => (
                    <Card key={index} padding={4} width="100%">
                        <VStack gap={3}>
                            <Skeleton
                                width="36%"
                                height={22}
                                radius={1}
                                index={index}
                            />
                            <Skeleton
                                width="80%"
                                height={16}
                                radius={1}
                                index={index}
                            />
                        </VStack>
                    </Card>
                ))}
            </VStack>
        );
    }

    const isExternal = infra?.deploy_mode === "external-local";
    const mongo = infra?.mongo;
    const gitea = infra?.gitea;

    return (
        <VStack gap={4} width="100%" data-settings-infrastructure="true">
            {loadError && (
                <Banner
                    status="error"
                    title="无法读取基础设施配置"
                    description={loadError}
                />
            )}

            <Card padding={4} width="100%">
                <HStack hAlign="between" vAlign="center" gap={3} wrap="wrap">
                    <VStack gap={1}>
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            <Heading level={2}>部署模式</Heading>
                            <Badge
                                variant={isExternal ? "info" : "neutral"}
                                label={formatDeployModeLabel(
                                    infra?.deploy_mode,
                                )}
                            />
                        </HStack>
                        <Text type="supporting" color="secondary">
                            切换部署模式或修改数据库、Gitea
                            地址与网段，请在宿主机运行一次性安装向导{" "}
                            ./server/setup-ui.sh。
                        </Text>
                    </VStack>
                    <Button
                        label="刷新"
                        variant="secondary"
                        size="sm"
                        isLoading={loading}
                        isDisabled={loading}
                        onClick={() => void fetchInfra(true)}
                    />
                </HStack>
            </Card>

            <Card padding={4} width="100%" data-infra-card="mongodb">
                <VStack gap={3} width="100%">
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={3}
                        wrap="wrap"
                    >
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            <Heading level={2}>MongoDB 数据库</Heading>
                            <Badge
                                variant="neutral"
                                label={formatInfraModeLabel(mongo?.mode)}
                            />
                        </HStack>
                        <Button
                            label="测试连接"
                            variant="secondary"
                            size="sm"
                            isLoading={mongoTesting}
                            isDisabled={mongoTesting || !mongo}
                            onClick={() => void handleTestMongo()}
                        />
                    </HStack>

                    <MetadataList
                        data-selectable="true"
                        label={{ position: "start", width: "7.5rem" }}
                    >
                        <MetadataListItem label="服务地址">
                            <Text hasTabularNumbers>
                                {mongo?.host
                                    ? `${mongo.host}:${mongo.port || 27017}`
                                    : "未配置"}
                            </Text>
                        </MetadataListItem>
                        <MetadataListItem label="平台数据库">
                            {mongo?.name || "—"}
                        </MetadataListItem>
                        <MetadataListItem label="认证库">
                            {mongo?.authdb || "—"}
                        </MetadataListItem>
                        <MetadataListItem label="管理员账号">
                            {mongo?.username || "未配置"}
                        </MetadataListItem>
                        <MetadataListItem label="密码状态">
                            {mongo?.password_configured ? "已配置" : "未配置"}
                        </MetadataListItem>
                        {isExternal && (
                            <MetadataListItem label="出网白名单网段">
                                {(mongo?.egress_cidrs ?? []).join("、") ||
                                    "未配置"}
                            </MetadataListItem>
                        )}
                    </MetadataList>

                    {mongoResult && (
                        <Banner
                            status={mongoResult.ok ? "success" : "error"}
                            title={
                                mongoResult.ok
                                    ? "MongoDB 连接检测通过"
                                    : "MongoDB 连接检测失败"
                            }
                            description={mongoResult.message}
                        />
                    )}

                    <Text type="supporting" color="secondary">
                        此处「测试连接」仅执行轻量 ping
                        检测；当前版本暂不支持强制 TLS / mongodb+srv://
                        外部连接，修改数据库连接请运行宿主机向导
                        ./server/setup-ui.sh。
                    </Text>
                </VStack>
            </Card>

            <Card padding={4} width="100%" data-infra-card="gitea">
                <VStack gap={3} width="100%">
                    <HStack
                        hAlign="between"
                        vAlign="center"
                        gap={3}
                        wrap="wrap"
                    >
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            <Heading level={2}>
                                Gitea 源码仓库与 OCI 镜像仓
                            </Heading>
                            <Badge
                                variant="neutral"
                                label={formatInfraModeLabel(gitea?.mode)}
                            />
                        </HStack>
                        <Button
                            label="测试当前连接"
                            variant="secondary"
                            size="sm"
                            isLoading={giteaTesting}
                            isDisabled={giteaTesting || !gitea?.url}
                            onClick={() => void handleTestCurrentGitea()}
                        />
                    </HStack>

                    <MetadataList
                        data-selectable="true"
                        label={{ position: "start", width: "7.5rem" }}
                    >
                        <MetadataListItem label="服务地址">
                            {gitea?.url || "未配置"}
                        </MetadataListItem>
                        <MetadataListItem label="专属私有组织">
                            {gitea?.org || "—"}
                        </MetadataListItem>
                        <MetadataListItem label="OCI 镜像仓">
                            {gitea?.registry_host || "—"}
                        </MetadataListItem>
                        <MetadataListItem label="TLS 证书校验">
                            {gitea?.insecure
                                ? "已关闭（仅本地内网 HTTP）"
                                : "严格 HTTPS 校验"}
                        </MetadataListItem>
                        <MetadataListItem label="当前凭据来源">
                            {formatCredentialSourceLabel(
                                gitea?.credential_source,
                            )}
                        </MetadataListItem>
                        <MetadataListItem label="管理员账号">
                            {gitea?.username || "未配置"}
                        </MetadataListItem>
                        <MetadataListItem label="密码 / 令牌状态">
                            {`${gitea?.password_configured ? "密码已配置" : "未配密码"} · ${gitea?.token_configured ? "令牌已配置" : "未配令牌"}`}
                        </MetadataListItem>
                        {isExternal && (
                            <MetadataListItem label="出网白名单网段">
                                {(gitea?.egress_cidrs ?? []).join("、") ||
                                    "未配置"}
                            </MetadataListItem>
                        )}
                    </MetadataList>

                    {giteaResult && (
                        <Banner
                            status={giteaResult.ok ? "success" : "error"}
                            title={
                                giteaResult.ok
                                    ? "Gitea 连接校验通过"
                                    : "Gitea 连接校验失败"
                            }
                            description={giteaResult.message}
                        />
                    )}

                    {isExternal ? (
                        <>
                            <Divider />
                            <VStack gap={3} width="100%">
                                <VStack gap={1}>
                                    <Heading level={3}>
                                        轮换外部 Gitea 管理员凭据
                                    </Heading>
                                    <Text type="supporting" color="secondary">
                                        仅允许更新当前外部 Gitea
                                        的管理员账号密码或令牌并立即热生效（自动刷新拉镜
                                        Secret）。地址、组织、镜像仓与网段不可在此修改，变更请运行宿主机向导
                                        ./server/setup-ui.sh。
                                    </Text>
                                </VStack>

                                <TextInput
                                    label="管理员用户名"
                                    placeholder="推荐填写本地管理员用户名，与密码配合校验 Basic Auth"
                                    value={draftUser}
                                    onChange={(val) => {
                                        setDraftError("");
                                        setDraftUser(val);
                                    }}
                                    width="100%"
                                    autoComplete="off"
                                    isDisabled={draftTesting || draftSaving}
                                />
                                <TextInput
                                    type="password"
                                    label="管理员密码"
                                    placeholder="输入新管理员密码"
                                    value={draftPassword}
                                    onChange={(val) => {
                                        setDraftError("");
                                        setDraftPassword(val);
                                    }}
                                    width="100%"
                                    autoComplete="new-password"
                                    isDisabled={draftTesting || draftSaving}
                                />
                                <TextInput
                                    type="password"
                                    label="管理员 API 令牌（可选）"
                                    isOptional
                                    placeholder="也可仅填写站点管理员个人访问令牌"
                                    value={draftToken}
                                    onChange={(val) => {
                                        setDraftError("");
                                        setDraftToken(val);
                                    }}
                                    width="100%"
                                    autoComplete="new-password"
                                    isDisabled={draftTesting || draftSaving}
                                />

                                {draftError && (
                                    <Banner
                                        status="error"
                                        title="凭据校验或保存失败"
                                        description={draftError}
                                    />
                                )}

                                <HStack gap={2} hAlign="end" width="100%">
                                    <Button
                                        label="测试新凭据"
                                        variant="secondary"
                                        size="sm"
                                        isLoading={draftTesting}
                                        isDisabled={draftTesting || draftSaving}
                                        onClick={() =>
                                            void handleTestDraftGitea()
                                        }
                                    />
                                    <Button
                                        label="保存并立即生效"
                                        variant="primary"
                                        size="sm"
                                        isLoading={draftSaving}
                                        isDisabled={draftTesting || draftSaving}
                                        onClick={() => void handleSaveGitea()}
                                    />
                                </HStack>
                            </VStack>
                        </>
                    ) : (
                        <Text type="supporting" color="secondary">
                            当前为全套内置模式，内置 Gitea 管理员凭据由集群
                            Secret
                            自动管理；如需接入外部托管实例，请运行宿主机安装向导
                            ./server/setup-ui.sh。
                        </Text>
                    )}
                </VStack>
            </Card>
        </VStack>
    );
}
