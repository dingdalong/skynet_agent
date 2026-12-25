import { useState } from "react";
import {
    AlertDialog,
    Button,
    Dialog,
    DialogHeader,
    DropdownMenu,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    TextInput,
    type DropdownMenuOption,
} from "@astryxdesign/core";
import {
    ArrowDownTrayIcon,
    EllipsisHorizontalIcon,
    FolderOpenIcon,
    PencilIcon,
    PencilSquareIcon,
    TrashIcon,
    BookmarkIcon,
} from "@heroicons/react/24/outline";
import { app, http } from "@skynet/app-sdk";
import type { ChatSession } from "@skynet/agent-client/types";
import {
    buildSessionExportUrl,
    validateProjectDisplayName,
    validateSessionTitle,
    type ProjectGroup,
} from "./format";

function ActionsMenu({
    label,
    items,
}: {
    label: string;
    items: DropdownMenuOption[];
}) {
    return (
        <DropdownMenu
            presentation="adaptive"
            renderTrigger={(props) => (
                <IconButton
                    {...props}
                    data-sidebar-row-action="true"
                    label={label}
                    tooltip={label}
                    size="sm"
                    variant="ghost"
                    icon={<Icon icon={EllipsisHorizontalIcon} size="sm" />}
                />
            )}
            items={items}
        />
    );
}

export function SessionActions({
    chat,
    online,
}: {
    chat: ChatSession;
    online: boolean;
}) {
    const [dialog, setDialog] = useState<"rename" | "delete" | null>(null);
    const [titleInput, setTitleInput] = useState("");
    const [titleError, setTitleError] = useState("");
    const title = chat.session.title || "新会话";
    const pinned = Boolean(chat.session.pinned);
    const close = () => {
        setDialog(null);
        setTitleError("");
    };
    const saveRename = () => {
        const checked = validateSessionTitle(titleInput);
        if (checked.error) {
            setTitleError(checked.error);
            return;
        }
        close();
        void app.command("session.update", {
            session_id: chat.session.id,
            title: checked.value,
        });
    };
    const exportMarkdown = () => {
        const safeName = title.replace(/[/\\:*?"<>|\r\n]+/g, "_").trim();
        void http.download({
            path: buildSessionExportUrl(chat.session.id),
            filename: `${safeName || "session"}.md`,
        });
    };
    return (
        <>
            <ActionsMenu
                label={`会话「${title}」的操作`}
                items={[
                    {
                        label: "重命名",
                        icon: PencilIcon,
                        isDisabled: !online,
                        onClick: () => {
                            setTitleInput(title);
                            setTitleError("");
                            setDialog("rename");
                        },
                    },
                    {
                        label: pinned ? "取消置顶" : "置顶",
                        icon: BookmarkIcon,
                        isDisabled: !online,
                        onClick: () =>
                            void app.command("session.update", {
                                session_id: chat.session.id,
                                pinned: !pinned,
                            }),
                    },
                    {
                        label: "导出 Markdown",
                        icon: ArrowDownTrayIcon,
                        isDisabled: !online,
                        onClick: exportMarkdown,
                    },
                    { type: "divider" },
                    {
                        label: "删除会话",
                        icon: TrashIcon,
                        variant: "destructive",
                        isDisabled: !online,
                        onClick: () => setDialog("delete"),
                    },
                ]}
            />
            <Dialog
                purpose="form"
                isOpen={dialog === "rename"}
                onOpenChange={(open) => {
                    if (!open) close();
                }}
            >
                <Layout
                    header={
                        <DialogHeader title="重命名会话" onOpenChange={close} />
                    }
                    content={
                        <LayoutContent>
                            <TextInput
                                label="会话标题"
                                enterKeyHint="done"
                                hasAutoFocus
                                value={titleInput}
                                onChange={(value) => {
                                    setTitleInput(value);
                                    if (titleError) setTitleError("");
                                }}
                                status={
                                    titleError
                                        ? { type: "error", message: titleError }
                                        : undefined
                                }
                                onKeyDown={(e) => {
                                    if (
                                        e.key === "Enter" &&
                                        !e.nativeEvent.isComposing
                                    )
                                        saveRename();
                                }}
                            />
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter>
                            <HStack gap={2} hAlign="end">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={close}
                                />
                                <Button
                                    label="保存"
                                    variant="primary"
                                    isDisabled={!titleInput.trim() || !online}
                                    onClick={saveRename}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>
            <AlertDialog
                isOpen={dialog === "delete"}
                onOpenChange={(open) => {
                    if (!open) close();
                }}
                title={`删除会话「${title}」？`}
                description="此会话的历史和草稿将永久删除。项目文件会保留。"
                actionLabel="删除会话"
                cancelLabel="取消"
                actionVariant="destructive"
                onAction={() => {
                    close();
                    void app.command("session.delete", {
                        session_id: chat.session.id,
                    });
                }}
            />
        </>
    );
}

export function ProjectActions({
    group,
    online,
    onCreate,
    onOpenFiles,
}: {
    group: ProjectGroup;
    online: boolean;
    onCreate: (project: string) => void;
    onOpenFiles?: (projectId: string, projectName: string) => void;
}) {
    const [dialog, setDialog] = useState<"edit" | "remove" | null>(null);
    const [name, setName] = useState("");
    const [nameError, setNameError] = useState("");
    const project = group.metadata;
    const disabled = !online || !project;
    const close = () => {
        setDialog(null);
        setNameError("");
    };
    const items: DropdownMenuOption[] = [
        {
            label: "在此项目新建会话",
            icon: PencilSquareIcon,
            isDisabled: !group.project || !online,
            onClick: () => {
                if (group.project) onCreate(group.project);
            },
        },
        {
            label: "查看项目文件",
            icon: FolderOpenIcon,
            isDisabled: disabled || !onOpenFiles,
            onClick: () => {
                if (project && onOpenFiles) {
                    onOpenFiles(project.id, group.name);
                }
            },
        },
        { type: "divider" },
        {
            label: project?.pinned ? "取消置顶" : "置顶",
            icon: BookmarkIcon,
            isDisabled: disabled,
            onClick: () =>
                void app.command("project.update", {
                    project_id: project!.id,
                    pinned: !project!.pinned,
                }),
        },
        {
            label: "编辑",
            icon: PencilIcon,
            isDisabled: disabled,
            onClick: () => {
                setName(group.displayName);
                setNameError("");
                setDialog("edit");
            },
        },
        { type: "divider" },
        {
            label: "移除项目",
            icon: TrashIcon,
            variant: "destructive",
            isDisabled: disabled,
            onClick: () => setDialog("remove"),
        },
    ];
    return (
        <>
            <ActionsMenu label={`项目「${group.name}」的操作`} items={items} />
            <Dialog
                purpose="form"
                isOpen={dialog === "edit"}
                onOpenChange={(open) => {
                    if (!open) close();
                }}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="编辑项目名称"
                            onOpenChange={close}
                        />
                    }
                    content={
                        <LayoutContent>
                            <TextInput
                                label="项目名称"
                                enterKeyHint="done"
                                hasAutoFocus
                                value={name}
                                onChange={(value) => {
                                    setName(value);
                                    if (nameError) setNameError("");
                                }}
                                status={
                                    nameError
                                        ? { type: "error", message: nameError }
                                        : undefined
                                }
                                onKeyDown={(e) => {
                                    if (
                                        e.key === "Enter" &&
                                        !e.nativeEvent.isComposing
                                    )
                                        save();
                                }}
                            />
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter>
                            <HStack gap={2} hAlign="end">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={close}
                                />
                                <Button
                                    label="保存"
                                    variant="primary"
                                    isDisabled={!name.trim() || disabled}
                                    onClick={save}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>
            <AlertDialog
                isOpen={dialog === "remove"}
                title={`移除项目「${group.name}」？`}
                description={
                    group.sessionCount > 0
                        ? `此项目的全部 ${group.sessionCount.toLocaleString("zh-CN")} 个会话及草稿将永久删除。云端目录及其中的所有文件也将永久删除。`
                        : "此项目的云端目录及其中的所有文件将永久删除。"
                }
                actionLabel="删除项目及云端文件"
                cancelLabel="取消"
                actionVariant="destructive"
                onOpenChange={(open) => {
                    if (!open) close();
                }}
                onAction={() => {
                    close();
                    if (project)
                        void app.command("project.delete", {
                            project_id: project.id,
                            session_count: group.sessionCount,
                        });
                }}
            />
        </>
    );
    function save() {
        if (!project || !online) return;
        const checked = validateProjectDisplayName(name);
        if (checked.error) {
            setNameError(checked.error);
            return;
        }
        void app.command("project.update", {
            project_id: project.id,
            display_name: checked.value,
        });
        close();
    }
}
