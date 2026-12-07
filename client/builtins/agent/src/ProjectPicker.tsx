import { useEffect, useMemo, useState, type FormEvent } from "react";
import {
    Button,
    Dialog,
    DialogHeader,
    DropdownMenu,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    LayoutFooter,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import { FolderIcon, PlusIcon } from "@heroicons/react/24/outline";
import { app } from "@skynet/app-sdk";
import {
    activeCloudProjects,
    creatingProject,
    draftProject,
} from "@skynet/agent-client/selectors";
import type { AgentState } from "@skynet/agent-client/types";
import type { Send } from "./Composer";
import { projectDisplayName, validateCloudProjectName } from "./format";

export function ProjectPicker({
    state,
    send,
    disabled,
}: {
    state: AgentState;
    send: Send;
    disabled: boolean;
}) {
    const [open, setOpen] = useState(false);
    const [name, setName] = useState("");
    const [error, setError] = useState("");
    const [pendingCreate, setPendingCreate] = useState<{
        name: string;
        sawRequest: boolean;
        dispatched: boolean;
        initialError: string;
        draftVersion: number;
    } | null>(null);
    const id = draftProject(state);
    const creating = creatingProject(state);
    const submitting = Boolean(pendingCreate);
    const cloudProjects = useMemo(
        () => activeCloudProjects(state),
        [state.projects],
    );
    const options = cloudProjects
        .slice()
        .sort((left, right) => left.localeCompare(right))
        .map((projectName) => ({
            id: projectName,
            label: projectDisplayName(state.projects, projectName),
        }));
    const draftVersion = state.draftVersion;
    function resetDialogState() {
        setName("");
        setError("");
        setPendingCreate(null);
    }
    function handleOpenChange(nextOpen: boolean) {
        setOpen(nextOpen);
        if (!nextOpen) resetDialogState();
    }
    useEffect(() => {
        if (!open || !pendingCreate) return;
        if (creating) {
            if (!pendingCreate.sawRequest) {
                setPendingCreate((previous) =>
                    previous ? { ...previous, sawRequest: true } : null,
                );
            }
            return;
        }
        if (cloudProjects.includes(pendingCreate.name)) {
            resetDialogState();
            setOpen(false);
            return;
        }
        if (pendingCreate.sawRequest) {
            setError(state.error || "云端项目创建失败，请稍后重试。");
            setPendingCreate(null);
            if (state.error) void send("error.dismiss");
            return;
        }
        if (pendingCreate.dispatched) {
            if (state.error && state.error !== pendingCreate.initialError) {
                setError(state.error);
                setPendingCreate(null);
                void send("error.dismiss");
            } else if (state.connection.status !== "online") {
                setError("当前未连接服务器，请稍后重试。");
                setPendingCreate(null);
            } else if (state.syncing) {
                setError("正在恢复会话，请稍后重试。");
                setPendingCreate(null);
            } else if (state.draftVersion !== pendingCreate.draftVersion) {
                setError("当前项目选择已变更，请重新提交。");
                setPendingCreate(null);
            }
        }
    }, [
        open,
        pendingCreate,
        creating,
        cloudProjects,
        state.error,
        state.connection.status,
        state.syncing,
        state.draftVersion,
        send,
    ]);
    async function handleCreateSubmit(event: FormEvent) {
        event.preventDefault();
        event.stopPropagation();
        if (submitting) return;
        const checked = validateCloudProjectName(name, cloudProjects);
        if (checked.error) {
            setError(checked.error);
            return;
        }
        setError("");
        setPendingCreate({
            name: checked.value,
            sawRequest: false,
            dispatched: false,
            initialError: state.error,
            draftVersion,
        });
        try {
            await app.command("project.create", {
                id: checked.value,
                draftVersion,
            });
            setPendingCreate((previous) =>
                previous ? { ...previous, dispatched: true } : null,
            );
        } catch (failure) {
            setError(
                failure instanceof Error ? failure.message : String(failure),
            );
            setPendingCreate(null);
        }
    }
    const selectedLabel =
        options.find((item) => item.id === id)?.label ?? "选择项目";
    return (
        <HStack
            gap={1}
            wrap="wrap"
            vAlign="center"
            style={{ minWidth: 0, maxWidth: "100%" }}
        >
            <DropdownMenu
                presentation="adaptive"
                placement="above"
                button={{
                    label: selectedLabel,
                    tooltip: id ? selectedLabel : undefined,
                    icon: (
                        <Icon icon={FolderIcon} size="sm" color="secondary" />
                    ),
                    endContent: (
                        <Icon icon="chevronDown" size="sm" color="secondary" />
                    ),
                    size: "sm",
                    variant: "ghost",
                    isLoading: creating && !open,
                    isDisabled: disabled,
                }}
                items={[
                    ...options.map((item) => ({
                        ...item,
                        endContent:
                            item.id === id ? (
                                <Icon icon="check" size="sm" color="accent" />
                            ) : undefined,
                        onClick: () =>
                            void send("project.select", {
                                id: item.id,
                                draftVersion,
                            }),
                    })),
                    ...(options.length ? [{ type: "divider" as const }] : []),
                    {
                        label: "新建项目…",
                        icon: PlusIcon,
                        onClick: () => {
                            resetDialogState();
                            setOpen(true);
                        },
                    },
                ]}
            />
            <Dialog
                purpose="form"
                width={420}
                isOpen={open}
                onOpenChange={handleOpenChange}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="新建云端项目"
                            subtitle="在服务器工作区中创建独立的项目目录"
                            hasDivider
                            onOpenChange={handleOpenChange}
                        />
                    }
                    content={
                        <LayoutContent>
                            <VStack
                                as="form"
                                gap={0}
                                id="agent-create-project"
                                onSubmit={(event) =>
                                    void handleCreateSubmit(event)
                                }
                            >
                                <TextInput
                                    label="项目名称"
                                    placeholder="例如：演示项目"
                                    enterKeyHint="done"
                                    hasAutoFocus
                                    isDisabled={submitting}
                                    value={name}
                                    onChange={(value) => {
                                        setName(value);
                                        if (error) setError("");
                                    }}
                                    status={
                                        error
                                            ? { type: "error", message: error }
                                            : undefined
                                    }
                                />
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack gap={2} hAlign="end">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    onClick={() => handleOpenChange(false)}
                                />
                                <Button
                                    label="创建项目"
                                    type="submit"
                                    form="agent-create-project"
                                    variant="primary"
                                    isLoading={submitting}
                                    isDisabled={disabled && !submitting}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>
        </HStack>
    );
}
