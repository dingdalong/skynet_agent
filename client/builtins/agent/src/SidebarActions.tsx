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
    EllipsisHorizontalIcon,
    FolderOpenIcon,
    PencilIcon,
    PencilSquareIcon,
    TrashIcon,
    BookmarkIcon,
} from "@heroicons/react/24/outline";
import { app, request } from "@skynet/app-sdk";
import type { ChatSession } from "@skynet/agent-client/types";
import type { ProjectGroup } from "./format";
import type { ProjectTarget } from "./SessionSidebar";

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
    const [confirm, setConfirm] = useState(false);
    const title = chat.session.title || "新会话";
    return (
        <>
            <ActionsMenu
                label={`会话「${title}」的操作`}
                items={[
                    {
                        label: "删除会话",
                        icon: TrashIcon,
                        variant: "destructive",
                        isDisabled: !online,
                        onClick: () => setConfirm(true),
                    },
                ]}
            />
            <AlertDialog
                isOpen={confirm}
                onOpenChange={setConfirm}
                title={`删除会话「${title}」？`}
                description="此会话的历史和草稿将永久删除。项目文件会保留。"
                actionLabel="删除会话"
                cancelLabel="取消"
                actionVariant="destructive"
                onAction={() => {
                    setConfirm(false);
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
}: {
    group: ProjectGroup;
    online: boolean;
    onCreate: (project: ProjectTarget) => void;
}) {
    const [dialog, setDialog] = useState<"edit" | "remove" | "error" | null>(
        null,
    );
    const [name, setName] = useState("");
    const [error, setError] = useState("");
    const project = group.metadata;
    const disabled = !online || !project;
    const close = () => setDialog(null);
    const unavailable = !online
        ? "请先连接服务器"
        : group.kind === "remote"
          ? "请在项目所属电脑新建会话"
          : "原目录不可用";
    const createLabel =
        group.project && online ? `在「${group.name}」中新建会话` : unavailable;
    const items: DropdownMenuOption[] = [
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
                setDialog("edit");
            },
        },
    ];
    if (group.kind === "local")
        items.push({
            label: "在 Finder 中打开",
            icon: FolderOpenIcon,
            isDisabled: !group.project,
            description: group.project ? undefined : "原目录不可用",
            onClick: () => {
                void request("agent.directory.open", {
                    id: group.project!.id,
                }).catch((e) => {
                    setError(String(e));
                    setDialog("error");
                });
            },
        });
    items.push(
        { type: "divider" },
        {
            label: "移除项目",
            icon: TrashIcon,
            variant: "destructive",
            isDisabled: disabled,
            onClick: () => setDialog("remove"),
        },
    );
    const cloud = group.kind === "cloud";
    return (
        <>
            <ActionsMenu label={`项目「${group.name}」的操作`} items={items} />
            <IconButton
                label={createLabel}
                tooltip={createLabel}
                variant="ghost"
                size="sm"
                icon={<Icon icon={PencilSquareIcon} size="sm" />}
                isDisabled={!group.project || !online}
                onClick={() => group.project && onCreate(group.project)}
            />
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
                                hasAutoFocus
                                value={name}
                                onChange={setName}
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
                description={`此项目的全部 ${group.sessionCount} 个会话及草稿将永久删除。${cloud ? "云端目录及其中的所有文件也将永久删除。" : "所属 Mac 的目录授权将撤销，电脑上的文件会保留。"}`}
                actionLabel={cloud ? "删除项目及云端文件" : "移除项目"}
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
            <AlertDialog
                isOpen={dialog === "error"}
                title="无法打开目录"
                description={error}
                actionLabel="好"
                onAction={close}
                onOpenChange={close}
            />
        </>
    );
    function save() {
        if (!project || !online || !name.trim()) return;
        void app.command("project.update", {
            project_id: project.id,
            display_name: name.trim(),
        });
        close();
    }
}
