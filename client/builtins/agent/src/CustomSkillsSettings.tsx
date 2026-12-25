import { useEffect, useMemo, useState } from "react";
import {
    AlertDialog,
    Badge,
    Banner,
    Button,
    Dialog,
    DialogHeader,
    Divider,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    List,
    ListItem,
    Text,
    TextArea,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    PencilIcon,
    PlusIcon,
    TrashIcon,
} from "@heroicons/react/24/outline";
import type { AgentState, CustomSkill } from "@skynet/agent-client/types";
import { InfoPopover } from "@skynet/ui";
import { AgentSectionGroup } from "./AgentSurface";
import type { Send } from "./Composer";

const SKILL_NAME_RE = /^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$/;
const MAX_SKILL_BYTES = 64 * 1024;
const MAX_USER_SKILLS = 24;

function utf8Length(value: string): number {
    return new TextEncoder().encode(value).length;
}

export function validateCustomSkillDraft(
    draft: { name: string; description: string; content: string },
    builtinNames: ReadonlySet<string>,
    existingNames: ReadonlySet<string>,
    originalName: string,
): { nameError?: string; descriptionError?: string; contentError?: string } {
    const errors: {
        nameError?: string;
        descriptionError?: string;
        contentError?: string;
    } = {};
    const name = draft.name.trim();
    if (!SKILL_NAME_RE.test(name)) {
        errors.nameError =
            "须为 1–64 位小写字母、数字或连字符（首尾须为字母或数字）";
    } else if (builtinNames.has(name)) {
        errors.nameError = "该名称为平台内置保留技能，不可覆盖，请更换名称";
    } else if (name !== originalName && existingNames.has(name)) {
        errors.nameError = "已存在同名个人技能，请更换名称";
    }
    const desc = draft.description.trim();
    const descChars = Array.from(desc).length;
    if (!desc || descChars > 256 || /[\r\n]/.test(desc)) {
        errors.descriptionError = "简介须为 1–256 个字符的单行纯文本";
    }
    if (!draft.content.trim()) {
        errors.contentError = "正文不能为空（纯 Markdown 文本）";
    } else if (
        utf8Length(name) + utf8Length(desc) + utf8Length(draft.content) >
        MAX_SKILL_BYTES
    ) {
        errors.contentError = "单条技能总大小不能超过 64 KiB";
    }
    return errors;
}

export function CustomSkillsSettings({
    state,
    send,
}: {
    state: AgentState;
    send: Send;
}) {
    const online = state.connection.status === "online";
    const data = state.customSkills;
    const skills = data?.skills ?? [];
    const builtinSkills = data?.builtin_skills ?? [];
    const loading = data?.status === "loading";
    const saving = data?.saving === true;

    const [editorOpen, setEditorOpen] = useState(false);
    const [originalName, setOriginalName] = useState("");
    const [name, setName] = useState("");
    const [description, setDescription] = useState("");
    const [content, setContent] = useState("");
    const [nameBlurred, setNameBlurred] = useState(false);
    const [submitted, setSubmitted] = useState(false);
    const [deleteTarget, setDeleteTarget] = useState<CustomSkill | null>(null);

    useEffect(() => {
        if (!online) return;
        if (!data || data.status === "idle") {
            void send("skills.load");
        }
    }, [data, online, send]);

    const builtinNames = useMemo(
        () => new Set(builtinSkills.map((item) => item.name)),
        [builtinSkills],
    );
    const existingNames = useMemo(
        () => new Set(skills.map((item) => item.name)),
        [skills],
    );

    const validation = useMemo(
        () =>
            validateCustomSkillDraft(
                { name, description, content },
                builtinNames,
                existingNames,
                originalName,
            ),
        [name, description, content, builtinNames, existingNames, originalName],
    );
    const hasValidationError = Boolean(
        validation.nameError ||
        validation.descriptionError ||
        validation.contentError,
    );
    const totalBytes = useMemo(
        () =>
            utf8Length(name.trim()) +
            utf8Length(description.trim()) +
            utf8Length(content),
        [name, description, content],
    );

    const openCreate = () => {
        setOriginalName("");
        setName("");
        setDescription("");
        setContent("");
        setNameBlurred(false);
        setSubmitted(false);
        setEditorOpen(true);
    };

    const openEdit = (skill: CustomSkill) => {
        setOriginalName(skill.name);
        setName(skill.name);
        setDescription(skill.description);
        setContent(skill.content);
        setNameBlurred(false);
        setSubmitted(false);
        setEditorOpen(true);
    };

    const handleSave = () => {
        setSubmitted(true);
        if (hasValidationError) return;
        void send("skills.save", {
            name: name.trim(),
            description: description.trim(),
            content,
            original_name: originalName,
        });
        setEditorOpen(false);
    };

    return (
        <VStack gap={5} width="100%" data-agent-custom-skills="true">
            <AgentSectionGroup
                title="个人纯文本技能"
                badge={
                    <Badge
                        variant="neutral"
                        label={`${skills.length} / ${MAX_USER_SKILLS}`}
                        style={{ fontVariantNumeric: "tabular-nums" }}
                    />
                }
                info={
                    <InfoPopover label="个人纯文本技能说明">
                        仅支持纯 Markdown
                        规范文本，不支持执行脚本。也可在项目目录放入
                        .agents/skills/&lt;name&gt;/SKILL.md；优先级固定为「平台内置
                        &gt; 个人全局 &gt; 项目级」，修改后在新开会话生效。
                    </InfoPopover>
                }
                endContent={
                    <HStack gap={1.5} vAlign="center">
                        <IconButton
                            label="刷新技能列表"
                            tooltip="刷新技能列表"
                            size="sm"
                            variant="ghost"
                            icon={
                                <Icon
                                    icon={ArrowPathIcon}
                                    size="sm"
                                    className={
                                        loading ? "skynet-spin" : undefined
                                    }
                                />
                            }
                            isDisabled={!online || loading || saving}
                            onClick={() => void send("skills.load")}
                        />
                        <Button
                            label="新建技能"
                            size="sm"
                            variant="primary"
                            icon={<Icon icon={PlusIcon} size="sm" />}
                            isDisabled={
                                !online ||
                                saving ||
                                skills.length >= MAX_USER_SKILLS
                            }
                            onClick={openCreate}
                        />
                    </HStack>
                }
            >
                <VStack gap={3} width="100%">
                    {data?.error && (
                        <Banner
                            status="error"
                            title="技能操作未完成"
                            description={data.error}
                            data-selectable="true"
                        />
                    )}
                    {data?.notice && (
                        <Text role="status" type="supporting" color="secondary">
                            {data.notice}
                        </Text>
                    )}

                    {skills.length > 0 ? (
                        <List hasDividers edge="flush">
                            {skills.map((skill) => (
                                <ListItem
                                    key={skill.name}
                                    data-custom-skill-item={skill.name}
                                    label={
                                        <VStack gap={0.5}>
                                            <HStack gap={1.5} vAlign="center">
                                                <Text
                                                    type="code"
                                                    weight="semibold"
                                                    maxLines={1}
                                                >
                                                    {skill.name}
                                                </Text>
                                                <Badge
                                                    variant="info"
                                                    label="个人"
                                                />
                                            </HStack>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                maxLines={2}
                                            >
                                                {skill.description}
                                            </Text>
                                        </VStack>
                                    }
                                    endContent={
                                        <HStack gap={1} vAlign="center">
                                            <IconButton
                                                label={`编辑技能「${skill.name}」`}
                                                tooltip="编辑"
                                                size="sm"
                                                variant="ghost"
                                                isDisabled={!online || saving}
                                                icon={
                                                    <Icon
                                                        icon={PencilIcon}
                                                        size="sm"
                                                    />
                                                }
                                                onClick={() => openEdit(skill)}
                                            />
                                            <IconButton
                                                label={`删除技能「${skill.name}」`}
                                                tooltip="删除"
                                                size="sm"
                                                variant="ghost"
                                                isDisabled={!online || saving}
                                                icon={
                                                    <Icon
                                                        icon={TrashIcon}
                                                        size="sm"
                                                    />
                                                }
                                                onClick={() =>
                                                    setDeleteTarget(skill)
                                                }
                                            />
                                        </HStack>
                                    }
                                />
                            ))}
                        </List>
                    ) : (
                        <Text type="supporting" color="secondary">
                            {loading
                                ? "正在加载个人技能…"
                                : "暂无个人自定义技能，点击「新建技能」添加常用开发或写作规范。"}
                        </Text>
                    )}

                    {builtinSkills.length > 0 && (
                        <>
                            <Divider />
                            <VStack gap={2} width="100%">
                                <HStack gap={1.5} vAlign="center">
                                    <Text type="supporting" weight="semibold">
                                        平台内置技能
                                    </Text>
                                    <Badge variant="neutral" label="只读" />
                                    <Badge
                                        variant="neutral"
                                        label={`${builtinSkills.length} 项`}
                                    />
                                </HStack>
                                <List
                                    hasDividers
                                    edge="flush"
                                    density="compact"
                                >
                                    {builtinSkills.map((item) => (
                                        <ListItem
                                            key={item.name}
                                            data-builtin-skill-item={item.name}
                                            label={
                                                <VStack gap={0.5}>
                                                    <Text
                                                        type="code"
                                                        weight="medium"
                                                    >
                                                        {item.name}
                                                    </Text>
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        {item.description}
                                                    </Text>
                                                </VStack>
                                            }
                                        />
                                    ))}
                                </List>
                            </VStack>
                        </>
                    )}
                </VStack>
            </AgentSectionGroup>

            <Dialog
                purpose="form"
                isOpen={editorOpen}
                onOpenChange={(open) => {
                    if (!open) setEditorOpen(false);
                }}
            >
                <Layout
                    header={
                        <DialogHeader
                            title={
                                originalName
                                    ? `编辑技能：${originalName}`
                                    : "新建个人技能"
                            }
                            onOpenChange={() => setEditorOpen(false)}
                        />
                    }
                    content={
                        <LayoutContent isScrollable>
                            <VStack gap={3} width="100%">
                                <VStack
                                    width="100%"
                                    onBlurCapture={() => setNameBlurred(true)}
                                >
                                    <TextInput
                                        label="技能名称"
                                        description="小写字母、数字和连字符（如 code-review）"
                                        placeholder="例如 my-coding-style"
                                        value={name}
                                        hasAutoFocus
                                        onChange={(next) => {
                                            setName(next);
                                            if (nameBlurred)
                                                setNameBlurred(false);
                                        }}
                                        status={
                                            (submitted || nameBlurred) &&
                                            validation.nameError
                                                ? {
                                                      type: "error",
                                                      message:
                                                          validation.nameError,
                                                  }
                                                : undefined
                                        }
                                    />
                                </VStack>
                                <TextInput
                                    label="一句话简介"
                                    description="简述适用场景，帮助 Agent 决定何时启用"
                                    placeholder="说明此技能适用的任务与规范要点"
                                    value={description}
                                    onChange={setDescription}
                                    status={
                                        submitted && validation.descriptionError
                                            ? {
                                                  type: "error",
                                                  message:
                                                      validation.descriptionError,
                                              }
                                            : undefined
                                    }
                                />
                                <TextArea
                                    label="规范正文（纯 Markdown）"
                                    description={`单条上限 64 KiB，当前 ${totalBytes.toLocaleString("zh-CN")} B`}
                                    placeholder="在此填写完整步骤、检查清单或输出格式要求…"
                                    rows={10}
                                    value={content}
                                    onChange={setContent}
                                    status={
                                        submitted && validation.contentError
                                            ? {
                                                  type: "error",
                                                  message:
                                                      validation.contentError,
                                              }
                                            : undefined
                                    }
                                />
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter>
                            <HStack gap={2} hAlign="end">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={() => setEditorOpen(false)}
                                />
                                <Button
                                    label="保存技能"
                                    variant="primary"
                                    isDisabled={
                                        !online ||
                                        saving ||
                                        !name.trim() ||
                                        !description.trim() ||
                                        !content.trim() ||
                                        hasValidationError
                                    }
                                    onClick={handleSave}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>

            <AlertDialog
                isOpen={deleteTarget !== null}
                onOpenChange={(open) => {
                    if (!open) setDeleteTarget(null);
                }}
                title={deleteTarget ? `删除技能「${deleteTarget.name}」？` : ""}
                description="删除后不再注入新开会话的技能目录；已打开的旧会话不受影响。"
                actionLabel="删除技能"
                cancelLabel="取消"
                actionVariant="destructive"
                onAction={() => {
                    if (deleteTarget) {
                        void send("skills.delete", { name: deleteTarget.name });
                    }
                    setDeleteTarget(null);
                }}
            />
        </VStack>
    );
}
