import { useCallback, useLayoutEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    AlertDialog,
    Badge,
    Button,
    Divider,
    DropdownMenu,
    Heading,
    HStack,
    Icon,
    IconButton,
    LayerProvider,
    MoreMenu,
    OverflowList,
    Popover,
    SegmentedControl,
    SegmentedControlItem,
    Slider,
    StatusDot,
    Switch,
    Text,
    TextInput,
    Theme,
    Toolbar,
    VStack,
} from "@astryxdesign/core";
import { InternationalizationProvider } from "@astryxdesign/core/i18n";
import chinese from "@astryxdesign/core/locales/zh-CN.generated.js";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";
import {
    AdjustmentsHorizontalIcon,
    ArrowPathIcon,
    Bars3Icon,
    BoltIcon,
    ChevronLeftIcon,
    Cog6ToothIcon,
    FolderIcon,
    PaperAirplaneIcon,
    PlusIcon,
    RectangleStackIcon,
    Squares2X2Icon,
    TrashIcon,
    XMarkIcon,
} from "@heroicons/react/24/outline";
import "@astryxdesign/core/reset.css";
import "@astryxdesign/core/astryx.css";
import "@astryxdesign/theme-neutral/theme.css";
import "../../../packages/tokens/theme.css";
import "../../../packages/app-sdk/src/viewport.css";
import "../../../packages/ui/src/glass.css";
import "../../../packages/ui/src/liquidGlassRegion.css";
import "../../../packages/workspace/src/launcher.css";
import "../../../builtins/settings/src/styles.css";
import "../../../builtins/agent/src/styles.css";
import {
    DEFAULT_GLASS_INTENSITY,
    type Appearance,
    type Preferences,
    type Wallpaper,
} from "@skynet/contracts";
import {
    applyDocumentGlassIntensity,
    InfoPopover,
    resolveHostGlassCssVars,
} from "@skynet/ui";
import { AppearanceSection } from "../../../builtins/settings/src/AppearanceSection";

type SceneId = "settings" | "agent" | "split" | "controls";
type ViewportPreset = "wide" | "split" | "breakpoint" | "narrow";

const VIEWPORT_WIDTHS: Record<ViewportPreset, number> = {
    wide: 1280,
    split: 1180,
    breakpoint: 720,
    narrow: 430,
};

interface EventLogEntry {
    readonly id: number;
    readonly time: string;
    readonly text: string;
}

function formatNow(): string {
    const d = new Date();
    return d.toTimeString().slice(0, 8);
}

/**
 * Exact host PanelToolbar markup (matching Workspace.tsx) so "现状" vs "候选"
 * can be compared live across single-pane, split active/inactive, and narrow widths.
 */
function DemoPaneToolbar({
    appId,
    title,
    isSplit = false,
    isActive = true,
    compact = false,
    extraActions = [],
    onLog,
}: {
    appId: string;
    title: string;
    isSplit?: boolean;
    isActive?: boolean;
    compact?: boolean;
    extraActions?: Array<{
        id: string;
        label: string;
        onClick: () => void;
    }>;
    onLog: (msg: string) => void;
}) {
    const endItems = [
        ...extraActions.map((act) => ({
            id: act.id,
            node: (
                <IconButton
                    label={act.label}
                    tooltip={act.label}
                    variant="ghost"
                    icon={<Icon icon={ArrowPathIcon} />}
                    onClick={act.onClick}
                />
            ),
            menu: { label: act.label, onClick: act.onClick },
        })),
        {
            id: "split",
            node: (
                <IconButton
                    label="分屏或交换位置"
                    tooltip="分屏或交换位置"
                    variant="ghost"
                    icon={<Icon icon={Squares2X2Icon} />}
                    onClick={() => onLog(`${title}工具栏：点击分屏`)}
                />
            ),
            menu: {
                label: "分屏或交换位置",
                onClick: () => onLog(`${title}工具栏溢出菜单：分屏`),
            },
        },
        {
            id: "overview",
            node: (
                <IconButton
                    label="后台应用"
                    tooltip="后台应用（3 个）"
                    variant="ghost"
                    icon={<Icon icon={RectangleStackIcon} />}
                    onClick={() => onLog(`${title}工具栏：打开后台`)}
                />
            ),
            menu: {
                label: "后台应用",
                onClick: () => onLog(`${title}工具栏溢出菜单：打开后台`),
            },
        },
        {
            id: "close",
            node: (
                <IconButton
                    label={`关闭${title}`}
                    tooltip={`关闭${title}`}
                    variant="ghost"
                    icon={<Icon icon={XMarkIcon} />}
                    onClick={() => onLog(`${title}工具栏：关闭应用`)}
                />
            ),
            menu: {
                label: `关闭${title}`,
                description: "退出并关闭应用",
                variant: "destructive" as const,
                onClick: () => onLog(`${title}工具栏溢出菜单：关闭应用`),
            },
        },
    ];

    return (
        <div data-ds-scope="host">
            <Toolbar
                label={`${title}工具栏`}
                className="skynet-pane-toolbar"
                data-pane-toolbar={appId}
                data-single-row-toolbar=""
                data-split-pane={isSplit ? "true" : "false"}
                data-active-pane={isSplit && isActive ? "true" : "false"}
                startContent={
                    <HStack align="center" gap={2} style={{ minWidth: 0 }}>
                        {(!isSplit || isActive) && (
                            <span
                                className="ds-traffic-dots"
                                aria-hidden="true"
                            >
                                <span
                                    className="ds-dot"
                                    style={{ background: "#ff5f57" }}
                                />
                                <span
                                    className="ds-dot"
                                    style={{ background: "#febc2e" }}
                                />
                                <span
                                    className="ds-dot"
                                    style={{ background: "#28c840" }}
                                />
                            </span>
                        )}
                        <HStack
                            data-toolbar-capsule="start"
                            align="center"
                            gap={0.5}
                            style={{ flexShrink: 0 }}
                        >
                            <IconButton
                                label="返回桌面"
                                tooltip="返回桌面"
                                variant="ghost"
                                icon={<Icon icon={ChevronLeftIcon} />}
                                onClick={() =>
                                    onLog(`${title}工具栏：返回桌面`)
                                }
                            />
                            <IconButton
                                label={compact ? "打开侧栏抽屉" : "切换侧栏"}
                                tooltip={compact ? "打开侧栏抽屉" : "切换侧栏"}
                                variant="ghost"
                                icon={<Icon icon={Bars3Icon} />}
                                onClick={() =>
                                    onLog(`${title}工具栏：切换侧栏`)
                                }
                            />
                        </HStack>
                        <HStack
                            align="center"
                            gap={1.5}
                            paddingInlineStart={0.5}
                            style={{ minWidth: 0 }}
                        >
                            {isSplit && isActive && (
                                <StatusDot
                                    variant="accent"
                                    label="当前活动面板"
                                    style={{
                                        backgroundColor: "var(--color-info)",
                                    }}
                                />
                            )}
                            <Text
                                maxLines={1}
                                weight={
                                    !isSplit || isActive ? "semibold" : "medium"
                                }
                                color={
                                    isSplit && !isActive
                                        ? "secondary"
                                        : "primary"
                                }
                            >
                                {title}
                            </Text>
                        </HStack>
                    </HStack>
                }
                endContent={
                    <OverflowList
                        collapseFrom="end"
                        gap={0.5}
                        overflowRenderer={(hidden) => (
                            <MoreMenu
                                label="更多"
                                alignment="end"
                                items={hidden.map(
                                    ({ index }) => endItems[index].menu,
                                )}
                            />
                        )}
                    >
                        {endItems.map((item) => (
                            <HStack
                                key={item.id}
                                width="max-content"
                                style={{ flexShrink: 0 }}
                            >
                                {item.node}
                            </HStack>
                        ))}
                    </OverflowList>
                }
            />
        </div>
    );
}

function SettingsScene({
    preferences,
    compact,
    onChangeAppearance,
    onChangeGlassIntensity,
    onChangeWallpaper,
    onChangeReduceMotion,
    onLog,
}: {
    preferences: Preferences;
    compact: boolean;
    onChangeAppearance: (a: Appearance) => void;
    onChangeGlassIntensity: (v: number) => Promise<boolean>;
    onChangeWallpaper: (w: Wallpaper) => void;
    onChangeReduceMotion: (r: boolean) => void;
    onLog: (msg: string) => void;
}) {
    const [activeNav, setActiveNav] = useState("appearance");
    return (
        <VStack width="100%" gap={0}>
            <DemoPaneToolbar
                appId="settings"
                title="设置"
                compact={compact}
                onLog={onLog}
            />
            <div
                data-ds-scope="subapp"
                style={{
                    display: "grid",
                    gridTemplateColumns: compact ? "1fr" : "236px 1fr",
                    minHeight: 640,
                    background: "var(--color-background-surface)",
                }}
            >
                {!compact && (
                    <VStack
                        className="astryx-app-shell-sidenav"
                        data-variant="elevated"
                        padding={3}
                        gap={3}
                        style={{
                            background: "var(--color-background-body)",
                        }}
                    >
                        <TextInput
                            type="search"
                            label="搜索设置"
                            isLabelHidden
                            placeholder="搜索设置…"
                            value=""
                            onChange={() => {}}
                        />
                        <VStack gap={1} width="100%">
                            {[
                                ["appearance", "外观与显示"],
                                ["apps", "应用"],
                                ["users", "用户管理"],
                                ["about", "关于"],
                            ].map(([id, label]) => (
                                <button
                                    key={id}
                                    type="button"
                                    className="astryx-side-nav-item"
                                    data-selected={
                                        activeNav === id
                                            ? "selected"
                                            : undefined
                                    }
                                    onClick={() => {
                                        setActiveNav(id);
                                        onLog(`设置侧栏：切换「${label}」`);
                                    }}
                                    style={{
                                        border: 0,
                                        background:
                                            activeNav === id
                                                ? undefined
                                                : "transparent",
                                        textAlign: "left",
                                        padding: "7px 12px",
                                        borderRadius: "var(--radius-element)",
                                        font: "inherit",
                                        fontSize: 14,
                                        cursor: "pointer",
                                        color: "inherit",
                                    }}
                                >
                                    {label}
                                </button>
                            ))}
                        </VStack>
                        <Divider />
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Text type="supporting" color="secondary">
                                子应用菜单对比
                            </Text>
                            <DropdownMenu
                                alignment="end"
                                button={{
                                    label: "操作",
                                    variant: "ghost",
                                    size: "sm",
                                }}
                                items={[
                                    {
                                        label: "复制版本信息",
                                        onClick: () =>
                                            onLog("设置子应用菜单：复制版本"),
                                    },
                                    {
                                        label: "重置工作区排序",
                                        onClick: () =>
                                            onLog("设置子应用菜单：重置排序"),
                                    },
                                    {
                                        label: "退出当前账号",
                                        variant: "destructive",
                                        onClick: () =>
                                            onLog("设置子应用菜单：退出账号"),
                                    },
                                ]}
                            />
                        </HStack>
                    </VStack>
                )}

                <VStack
                    padding={compact ? 4 : 6}
                    gap={4}
                    style={{
                        maxWidth: 760,
                        width: "100%",
                        marginInline: "auto",
                        boxSizing: "border-box",
                    }}
                >
                    <HStack hAlign="between" vAlign="center" width="100%">
                        <Heading level={1}>外观与显示</Heading>
                        <HStack gap={1.5} vAlign="center">
                            <InfoPopover
                                label="跨文档浮层对照说明"
                                title="测试共享磨砂浮层"
                            >
                                切换顶部「现状 /
                                候选」并拖动质感滑块，可以直接对比子应用内
                                InfoPopover 与菜单的磨砂联动效果。
                            </InfoPopover>
                            <DropdownMenu
                                alignment="end"
                                button={{
                                    label: "预设快捷切",
                                    variant: "secondary",
                                    size: "sm",
                                }}
                                items={[
                                    {
                                        label: "切到最通透 (0)",
                                        onClick: () =>
                                            void onChangeGlassIntensity(0),
                                    },
                                    {
                                        label: "切到默认 (35)",
                                        onClick: () =>
                                            void onChangeGlassIntensity(35),
                                    },
                                    {
                                        label: "切到厚重磨砂 (85)",
                                        onClick: () =>
                                            void onChangeGlassIntensity(85),
                                    },
                                ]}
                            />
                        </HStack>
                    </HStack>
                    <AppearanceSection
                        preferences={preferences}
                        compact={compact}
                        onChangeAppearance={onChangeAppearance}
                        onChangeGlassIntensity={onChangeGlassIntensity}
                        onChangeWallpaper={onChangeWallpaper}
                        onChangeReduceMotion={onChangeReduceMotion}
                    />
                </VStack>
            </div>
        </VStack>
    );
}

function AgentScene({
    compact,
    onLog,
}: {
    compact: boolean;
    onLog: (msg: string) => void;
}) {
    const [modelPopoverOpen, setModelPopoverOpen] = useState(false);
    const [effortIdx, setEffortIdx] = useState(2);
    const [draftText, setDraftText] = useState("");
    const effortLabels = ["关闭", "低", "中", "高", "极高"];

    return (
        <VStack width="100%" gap={0}>
            <DemoPaneToolbar
                appId="agent"
                title="Agent"
                compact={compact}
                extraActions={[
                    {
                        id: "new-chat",
                        label: "新建会话",
                        onClick: () => onLog("Agent 工具栏：新建会话"),
                    },
                ]}
                onLog={onLog}
            />
            <div
                data-ds-scope="subapp"
                style={{
                    display: "grid",
                    gridTemplateColumns: compact ? "1fr" : "248px 1fr",
                    height: 640,
                    background: "var(--color-background-surface)",
                }}
            >
                {!compact && (
                    <VStack
                        className="astryx-app-shell-sidenav"
                        data-variant="elevated"
                        padding={3}
                        gap={3}
                        style={{ background: "var(--color-background-body)" }}
                    >
                        <TextInput
                            type="search"
                            label="搜索会话"
                            isLabelHidden
                            placeholder="搜索项目或会话…"
                            value=""
                            onChange={() => {}}
                        />
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Text
                                type="supporting"
                                weight="semibold"
                                color="secondary"
                            >
                                skynet_agent
                            </Text>
                            <MoreMenu
                                label="项目更多操作"
                                alignment="end"
                                items={[
                                    {
                                        label: "在此项目新建会话",
                                        onClick: () =>
                                            onLog("Agent 侧栏菜单：新建会话"),
                                    },
                                    {
                                        label: "查看项目文件",
                                        onClick: () =>
                                            onLog("Agent 侧栏菜单：查看文件"),
                                    },
                                    {
                                        label: "置顶项目",
                                        onClick: () =>
                                            onLog("Agent 侧栏菜单：置顶"),
                                    },
                                    {
                                        label: "移除项目",
                                        variant: "destructive",
                                        onClick: () =>
                                            onLog("Agent 侧栏菜单：移除项目"),
                                    },
                                ]}
                            />
                        </HStack>
                        <VStack gap={1} width="100%">
                            <div
                                className="astryx-side-nav-item"
                                data-selected="selected"
                                style={{
                                    padding: "7px 12px",
                                    borderRadius: "var(--radius-element)",
                                    fontSize: 14,
                                }}
                            >
                                液态玻璃设计系统评审
                            </div>
                            <div
                                style={{
                                    padding: "7px 12px",
                                    fontSize: 14,
                                    color: "var(--color-text-secondary)",
                                }}
                            >
                                顶栏与 Dock 统一 E2 移植
                            </div>
                        </VStack>
                    </VStack>
                )}

                <VStack
                    height="100%"
                    gap={0}
                    style={{ minWidth: 0, overflow: "hidden" }}
                >
                    {/* Fixed 88% backdrop-blur project strip (intentionally NOT tracking low slider values) */}
                    <HStack
                        data-agent-project-bar="true"
                        width="100%"
                        paddingInline={4}
                        paddingBlock={2}
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                    >
                        <HStack gap={2} vAlign="center" style={{ minWidth: 0 }}>
                            <Icon
                                icon={FolderIcon}
                                size="sm"
                                color="secondary"
                            />
                            <Text weight="semibold" maxLines={1}>
                                skynet_agent · ui-liquid-glass-design-system
                            </Text>
                            <InfoPopover
                                label="项目栏材质说明"
                                title="固定 88% 高不透明度"
                            >
                                下方会滚过长对话与代码，因此项目栏保持固定 88%
                                底色与 12px
                                模糊（无障碍实底降级已齐全），不随质感滑块降到低不透明度。
                            </InfoPopover>
                        </HStack>
                        <div style={{ flexShrink: 0 }}>
                            <Button
                                label="项目文件"
                                size="sm"
                                variant="ghost"
                                onClick={() => onLog("Agent：打开项目文件")}
                            />
                        </div>
                    </HStack>

                    {/* Scrollable reading area (strictly solid background) */}
                    <VStack
                        padding={5}
                        gap={4}
                        style={{
                            flex: 1,
                            overflowY: "auto",
                            maxWidth: "48rem",
                            width: "100%",
                            marginInline: "auto",
                            boxSizing: "border-box",
                        }}
                    >
                        <VStack
                            padding={3}
                            gap={1.5}
                            style={{
                                alignSelf: "flex-end",
                                maxWidth: "82%",
                                borderRadius: "var(--radius-container)",
                                background: "var(--color-background-muted)",
                            }}
                        >
                            <Text>
                                请核对打开 Agent
                                菜单与模型思考深度浮层时，下方文字和代码是否清晰、两者材质边界是否合理。
                            </Text>
                        </VStack>

                        <VStack gap={2} width="100%">
                            <HStack gap={2} vAlign="center">
                                <Badge label="阅读层 · 实底" />
                                <Text type="supporting" color="secondary">
                                    长文与代码块始终保持高对比实底，不受滑块影响
                                </Text>
                            </HStack>
                            <Text style={{ lineHeight: 1.65 }}>
                                1. 左侧项目的「…」菜单与顶部「ⓘ」帮助气泡属于
                                <strong>短浮动操作层</strong>
                                ，切换至候选态后会自动获得与宿主一致的共享磨砂，并跟随设置里的液态玻璃质感滑块连续变化。
                            </Text>
                            <Text style={{ lineHeight: 1.65 }}>
                                2. 右下角的<strong>「模型与思考深度」</strong>
                                浮层内含复杂滑块与列表，属于操作表单型弹层——即便切到候选态也
                                <strong>严格保持实底</strong>
                                ，不被菜单磨砂规则误伤。
                            </Text>
                            <pre
                                data-selectable="true"
                                style={{
                                    margin: 0,
                                    width: "100%",
                                    boxSizing: "border-box",
                                    padding: "12px 14px",
                                    borderRadius: "var(--radius-element)",
                                    background: "var(--color-background-body)",
                                    border: "1px solid var(--color-border)",
                                    fontFamily:
                                        "ui-monospace, SFMono-Regular, Menlo, monospace",
                                    fontSize: 13,
                                    lineHeight: 1.5,
                                    whiteSpace: "pre-wrap",
                                    overflowWrap: "anywhere",
                                }}
                            >
                                {`/* 精准命中菜单与短帮助，绝不误伤模型 Popover / Dialog */
[popover]:popover-open > .astryx-popover:has([role="menu"]),
[popover]:popover-open
  > .astryx-popover:has([data-info-popover-content="true"]) {
  backdrop-filter: blur(var(--skynet-menu-blur, 36px)) saturate(1.5);
}`}
                            </pre>
                        </VStack>
                    </VStack>

                    {/* Composer footer with solid model Popover counterexample */}
                    <VStack
                        paddingInline={4}
                        paddingBlock={3}
                        gap={2}
                        style={{
                            maxWidth: "48rem",
                            width: "100%",
                            marginInline: "auto",
                            boxSizing: "border-box",
                            borderTop: "1px solid var(--color-border)",
                        }}
                    >
                        <HStack gap={2} vAlign="center" width="100%">
                            <div style={{ flex: 1, minWidth: 0 }}>
                                <TextInput
                                    label="输入消息"
                                    isLabelHidden
                                    placeholder="输入消息测试输入区焦点与浮层关闭恢复…"
                                    value={draftText}
                                    onChange={(val) => setDraftText(val)}
                                />
                            </div>
                            {/* Intentional solid-surface counterexample: complex model + effort Popover */}
                            <Popover
                                presentation="adaptive"
                                placement="above"
                                alignment="end"
                                label="模型与思考深度"
                                width={300}
                                padding={3}
                                isOpen={modelPopoverOpen}
                                onOpenChange={(next) => {
                                    setModelPopoverOpen(next);
                                    onLog(
                                        `Agent 模型浮层（实底反例）：${next ? "打开" : "关闭"}`,
                                    );
                                }}
                                content={
                                    <VStack
                                        gap={3}
                                        width="100%"
                                        data-agent-model-popover="effort"
                                    >
                                        <HStack
                                            hAlign="between"
                                            vAlign="center"
                                            width="100%"
                                        >
                                            <Text
                                                size="sm"
                                                weight="semibold"
                                                color="accent"
                                            >
                                                思考深度：
                                                {effortLabels[effortIdx]}
                                            </Text>
                                            <Badge label="反例：保持实底" />
                                        </HStack>
                                        <div
                                            data-agent-effort-slider-wrap="true"
                                            data-effort-index={String(
                                                effortIdx,
                                            )}
                                            style={{ width: "100%" }}
                                        >
                                            <Slider
                                                containerClassName="agent-effort-slider"
                                                label="思考深度"
                                                isLabelHidden
                                                width="100%"
                                                min={0}
                                                max={4}
                                                step={1}
                                                value={effortIdx}
                                                valueDisplay="none"
                                                marks={[0, 1, 2, 3, 4].map(
                                                    (value) => ({ value }),
                                                )}
                                                onChange={(v: number) => {
                                                    setEffortIdx(v);
                                                    onLog(
                                                        `Agent 24px 离散滑块：${effortLabels[v]}`,
                                                    );
                                                }}
                                            />
                                        </div>
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            因为没有 [role=&quot;menu&quot;] 或
                                            data-info-popover-content，本浮层在「候选」态下也稳妥保持实底。
                                        </Text>
                                    </VStack>
                                }
                            >
                                <Button
                                    label={`Gemini · ${effortLabels[effortIdx]}`}
                                    size="sm"
                                    variant="secondary"
                                    icon={<Icon icon={BoltIcon} size="sm" />}
                                />
                            </Popover>
                            <IconButton
                                label="发送"
                                variant="primary"
                                icon={<Icon icon={PaperAirplaneIcon} />}
                                onClick={() => {
                                    onLog(
                                        `Agent：发送测试消息（字数=${draftText.length}）`,
                                    );
                                    setDraftText("");
                                }}
                            />
                        </HStack>
                    </VStack>
                </VStack>
            </div>
        </VStack>
    );
}

function SplitAppCenterScene({
    compact,
    onLog,
}: {
    compact: boolean;
    onLog: (msg: string) => void;
}) {
    const [activeSide, setActiveSide] = useState<"left" | "right">("left");
    const [category, setCategory] = useState("all");
    const [dangerOpen, setDangerOpen] = useState(false);

    const leftPane = (
        <VStack
            width="100%"
            gap={0}
            style={{
                minWidth: 0,
                background: "var(--color-background-surface)",
            }}
            onPointerDownCapture={() => setActiveSide("left")}
        >
            <DemoPaneToolbar
                appId="app-center"
                title="应用中心"
                isSplit={!compact}
                isActive={activeSide === "left"}
                compact={compact}
                extraActions={[
                    {
                        id: "refresh",
                        label: "刷新目录",
                        onClick: () => onLog("应用中心工具栏：刷新目录"),
                    },
                ]}
                onLog={onLog}
            />
            <div data-ds-scope="subapp" style={{ padding: 20 }}>
                <VStack gap={4} width="100%">
                    <HStack hAlign="between" vAlign="center" width="100%">
                        <Heading level={1}>探索</Heading>
                        <HStack gap={2} vAlign="center">
                            <DropdownMenu
                                alignment="end"
                                button={{
                                    label: "筛选与排序",
                                    variant: "secondary",
                                    size: "sm",
                                    icon: (
                                        <Icon
                                            icon={AdjustmentsHorizontalIcon}
                                            size="sm"
                                        />
                                    ),
                                }}
                                items={[
                                    {
                                        label: "按更新时间排序",
                                        onClick: () =>
                                            onLog("应用中心菜单：按更新时间"),
                                    },
                                    {
                                        label: "仅看已安装更新",
                                        onClick: () =>
                                            onLog("应用中心菜单：仅看更新"),
                                    },
                                    {
                                        label: "管理测试槽权限",
                                        onClick: () =>
                                            onLog("应用中心菜单：测试槽权限"),
                                    },
                                ]}
                            />
                            <InfoPopover
                                label="探索说明"
                                title="分屏工具栏对比"
                            >
                                点击左右两块面板可切换「活动窗 /
                                非活动窗」，观察顶部胶囊工具栏的层次变化。
                            </InfoPopover>
                        </HStack>
                    </HStack>

                    <SegmentedControl
                        label="应用分类"
                        value={category}
                        onChange={(v) => {
                            setCategory(v);
                            onLog(`应用中心分段选择：${v}`);
                        }}
                    >
                        <SegmentedControlItem value="all" label="全部" />
                        <SegmentedControlItem value="tools" label="效率工具" />
                        <SegmentedControlItem
                            value="utilities"
                            label="实用工具"
                        />
                    </SegmentedControl>

                    <VStack data-macos-group="true" padding={4} gap={3}>
                        {[
                            {
                                name: "Agent 智能助手",
                                desc: "连接 Gateway，与 Agent 对话、编辑项目并发布独立应用。",
                                ver: "v1.23.0",
                            },
                            {
                                name: "数据看板示例应用",
                                desc: "由 AI 基于统一模板生成的目录业务应用，自动继承菜单与帮助磨砂。",
                                ver: "v0.4.2",
                            },
                        ].map((app, i) => (
                            <VStack key={app.name} gap={3} width="100%">
                                {i > 0 && <Divider />}
                                <HStack
                                    hAlign="between"
                                    vAlign="center"
                                    gap={3}
                                    width="100%"
                                >
                                    <VStack gap={0.5} style={{ minWidth: 0 }}>
                                        <HStack gap={2} vAlign="center">
                                            <Text weight="semibold">
                                                {app.name}
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                {app.ver}
                                            </Text>
                                        </HStack>
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            {app.desc}
                                        </Text>
                                    </VStack>
                                    <HStack
                                        gap={1}
                                        vAlign="center"
                                        style={{ flexShrink: 0 }}
                                    >
                                        <Button
                                            label="打开"
                                            size="sm"
                                            variant="secondary"
                                            onClick={() =>
                                                onLog(
                                                    `应用中心：打开 ${app.name}`,
                                                )
                                            }
                                        />
                                        <IconButton
                                            label={`卸载 ${app.name}`}
                                            tooltip="触发实底危险确认框反例"
                                            variant="ghost"
                                            icon={<Icon icon={TrashIcon} />}
                                            onClick={() => {
                                                setDangerOpen(true);
                                                onLog(
                                                    "应用中心：打开实底危险确认 AlertDialog",
                                                );
                                            }}
                                        />
                                    </HStack>
                                </HStack>
                            </VStack>
                        ))}
                    </VStack>

                    <AlertDialog
                        isOpen={dangerOpen}
                        onOpenChange={setDangerOpen}
                        title="确认卸载此应用？（实底反例）"
                        description="危险确认对话框始终保持稳定实底与高对比度，不受液态玻璃滑块或磨砂菜单规则影响。"
                        cancelLabel="取消"
                        actionLabel="确认卸载"
                        actionVariant="destructive"
                        onAction={() => {
                            setDangerOpen(false);
                            onLog("危险确认对话框：确认动作（演示未真实删除）");
                        }}
                    />
                </VStack>
            </div>
        </VStack>
    );

    if (compact) return leftPane;

    return (
        <div className="ds-split-grid">
            {leftPane}
            <div className="ds-split-divider" />
            <VStack
                width="100%"
                gap={0}
                style={{
                    minWidth: 0,
                    background: "var(--color-background-surface)",
                }}
                onPointerDownCapture={() => setActiveSide("right")}
            >
                <DemoPaneToolbar
                    appId="settings-split"
                    title="设置（分屏对比窗）"
                    isSplit
                    isActive={activeSide === "right"}
                    onLog={onLog}
                />
                <div data-ds-scope="subapp" style={{ padding: 20 }}>
                    <VStack gap={3} width="100%">
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Heading level={2}>非活动窗层次对比</Heading>
                            <Badge
                                label={
                                    activeSide === "right"
                                        ? "当前活动"
                                        : "非活动态"
                                }
                            />
                        </HStack>
                        <Text type="supporting" color="secondary">
                            点击本侧任意位置可将其切换为活动窗，重点观察左右两块顶栏胶囊在「现状」与「候选」下的明暗层次、高光微边与可读性。
                        </Text>
                        <VStack data-macos-group="true" padding={4} gap={3}>
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                width="100%"
                            >
                                <Text weight="medium">右侧窗口内菜单测试</Text>
                                <DropdownMenu
                                    alignment="end"
                                    button={{
                                        label: "更多选项",
                                        variant: "ghost",
                                        size: "sm",
                                    }}
                                    items={[
                                        {
                                            label: "检查更新",
                                            onClick: () =>
                                                onLog("分屏右窗菜单：检查更新"),
                                        },
                                        {
                                            label: "查看本地日志",
                                            onClick: () =>
                                                onLog("分屏右窗菜单：查看日志"),
                                        },
                                    ]}
                                />
                            </HStack>
                            <Divider />
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                width="100%"
                            >
                                <Text weight="medium">右侧短帮助气泡测试</Text>
                                <InfoPopover
                                    label="右窗短帮助"
                                    title="贴边自动翻转"
                                >
                                    靠窗边缘打开时会自动调整锚点位置，Esc
                                    或点外部关闭后焦点回到触发按钮。
                                </InfoPopover>
                            </HStack>
                        </VStack>
                    </VStack>
                </div>
            </VStack>
        </div>
    );
}

function ControlsDeckScene({
    compact,
    intensity,
    onChangeIntensity,
    onLog,
}: {
    compact: boolean;
    intensity: number;
    onChangeIntensity: (v: number) => void;
    onLog: (msg: string) => void;
}) {
    const [sw1, setSw1] = useState(true);
    const [sw2, setSw2] = useState(false);
    const [seg1, setSeg1] = useState("system");
    const [seg2, setSeg2] = useState("prod");
    const [discreteVal, setDiscreteVal] = useState(2);
    const [alertOpen, setAlertOpen] = useState(false);

    return (
        <div data-ds-scope="subapp" style={{ padding: 24 }}>
            <VStack
                gap={5}
                width="100%"
                style={{ maxWidth: 1080, marginInline: "auto" }}
            >
                <VStack gap={1}>
                    <Heading level={1}>
                        基础控件 Astryx 0.7.17 官方原样核验
                    </Heading>
                    <Text type="supporting" color="secondary">
                        这里直接挂载未做私改的官方 Astryx
                        控件，用于核实触摸/拖动/键盘反馈是否已足够好、是否直接采用官方默认（附对应
                        LiquidUI 官网参考链接）。
                    </Text>
                </VStack>

                <div
                    style={{
                        display: "grid",
                        gridTemplateColumns: compact
                            ? "1fr"
                            : "repeat(2, minmax(0, 1fr))",
                        gap: 16,
                        width: "100%",
                    }}
                >
                    {/* Switch */}
                    <VStack data-macos-group="true" padding={4} gap={3}>
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Heading level={3}>Switch 开关</Heading>
                            <a
                                href="https://liquidui.pages.dev/#/switch"
                                target="_blank"
                                rel="noreferrer"
                                style={{
                                    fontSize: 12,
                                    color: "var(--color-info)",
                                }}
                            >
                                LiquidUI 参考 ↗
                            </a>
                        </HStack>
                        <Switch
                            label="启用功能开关"
                            description="可测试鼠标点击、按住拖动与空格键切换"
                            labelPosition="start"
                            labelSpacing="spread"
                            value={sw1}
                            onChange={(v) => {
                                setSw1(v);
                                onLog(`Switch 1 -> ${v}`);
                            }}
                        />
                        <Divider />
                        <Switch
                            label="关闭态与禁用态对照"
                            description="仅演示禁用不可交互状态"
                            labelPosition="start"
                            labelSpacing="spread"
                            value={sw2}
                            isDisabled
                            onChange={setSw2}
                        />
                        <Text type="supporting" color="secondary">
                            评估：全仓仅 2
                            处使用，官方已带触摸按压与弹性，建议直接保留默认。
                        </Text>
                    </VStack>

                    {/* Slider */}
                    <VStack data-macos-group="true" padding={4} gap={3}>
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Heading level={3}>Slider 滑块</Heading>
                            <a
                                href="https://liquidui.pages.dev/#/slider"
                                target="_blank"
                                rel="noreferrer"
                                style={{
                                    fontSize: 12,
                                    color: "var(--color-info)",
                                }}
                            >
                                LiquidUI 参考 ↗
                            </a>
                        </HStack>
                        <VStack gap={1} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                width="100%"
                            >
                                <Text size="sm" weight="medium">
                                    连续滑块（联动页面质感）
                                </Text>
                                <Text type="supporting" color="secondary">
                                    {intensity}
                                </Text>
                            </HStack>
                            <Slider
                                label="连续滑块"
                                isLabelHidden
                                min={0}
                                max={100}
                                step={1}
                                value={intensity}
                                onChange={(v: number) => onChangeIntensity(v)}
                                onChangeEnd={(v: number) =>
                                    onLog(`Slider 连续提交 -> ${v}`)
                                }
                            />
                        </VStack>
                        <Divider />
                        <VStack gap={1} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                width="100%"
                            >
                                <Text size="sm" weight="medium">
                                    Agent 离散 24px 胶囊轨道
                                </Text>
                                <Text type="supporting" color="secondary">
                                    档位 {discreteVal + 1} / 5
                                </Text>
                            </HStack>
                            <div
                                data-agent-effort-slider-wrap="true"
                                data-effort-index={String(discreteVal)}
                                style={{ width: "100%" }}
                            >
                                <Slider
                                    containerClassName="agent-effort-slider"
                                    label="离散滑块"
                                    isLabelHidden
                                    width="100%"
                                    min={0}
                                    max={4}
                                    step={1}
                                    value={discreteVal}
                                    valueDisplay="none"
                                    marks={[0, 1, 2, 3, 4].map((value) => ({
                                        value,
                                    }))}
                                    onChange={(v: number) => {
                                        setDiscreteVal(v);
                                        onLog(`Slider 离散 -> ${v}`);
                                    }}
                                />
                            </div>
                        </VStack>
                    </VStack>

                    {/* SegmentedControl */}
                    <VStack data-macos-group="true" padding={4} gap={3}>
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Heading level={3}>Segmented 分段选择</Heading>
                            <a
                                href="https://liquidui.pages.dev/#/segmented"
                                target="_blank"
                                rel="noreferrer"
                                style={{
                                    fontSize: 12,
                                    color: "var(--color-info)",
                                }}
                            >
                                LiquidUI 参考 ↗
                            </a>
                        </HStack>
                        <SegmentedControl
                            label="外观模式示例"
                            value={seg1}
                            onChange={(v) => {
                                setSeg1(v);
                                onLog(`Segmented 外观 -> ${v}`);
                            }}
                        >
                            <SegmentedControlItem value="light" label="浅色" />
                            <SegmentedControlItem value="dark" label="深色" />
                            <SegmentedControlItem
                                value="system"
                                label="跟随系统"
                            />
                        </SegmentedControl>
                        <SegmentedControl
                            label="长中文环境切换"
                            value={seg2}
                            onChange={(v) => {
                                setSeg2(v);
                                onLog(`Segmented 服务 -> ${v}`);
                            }}
                        >
                            <SegmentedControlItem
                                value="prod"
                                label="正式服务"
                            />
                            <SegmentedControlItem
                                value="test"
                                label="隔离测试槽"
                            />
                            <SegmentedControlItem
                                value="pending"
                                label="待审申请"
                            />
                        </SegmentedControl>
                        <Text type="supporting" color="secondary">
                            评估：官方已带弹簧滑块动效与方向键单选，快速反向切换文字不跳动。
                        </Text>
                    </VStack>

                    {/* Menu & InfoPopover vs AlertDialog */}
                    <VStack data-macos-group="true" padding={4} gap={3}>
                        <HStack hAlign="between" vAlign="center" width="100%">
                            <Heading level={3}>Menu / Popover / Alert</Heading>
                            <a
                                href="https://liquidui.pages.dev/#/menu"
                                target="_blank"
                                rel="noreferrer"
                                style={{
                                    fontSize: 12,
                                    color: "var(--color-info)",
                                }}
                            >
                                LiquidUI 参考 ↗
                            </a>
                        </HStack>
                        <HStack
                            gap={2}
                            vAlign="center"
                            style={{ flexWrap: "wrap" }}
                        >
                            <DropdownMenu
                                button={{
                                    label: "打开菜单（随候选磨砂）",
                                    variant: "secondary",
                                    size: "sm",
                                }}
                                items={[
                                    {
                                        label: "新建项目",
                                        icon: (
                                            <Icon icon={PlusIcon} size="sm" />
                                        ),
                                        onClick: () =>
                                            onLog("控件台菜单：新建项目"),
                                    },
                                    {
                                        label: "打开设置",
                                        icon: (
                                            <Icon
                                                icon={Cog6ToothIcon}
                                                size="sm"
                                            />
                                        ),
                                        onClick: () =>
                                            onLog("控件台菜单：打开设置"),
                                    },
                                    {
                                        label: "删除数据",
                                        variant: "destructive",
                                        onClick: () =>
                                            onLog("控件台菜单：删除数据"),
                                    },
                                ]}
                            />
                            <InfoPopover
                                label="短帮助（随候选磨砂）"
                                title="短帮助气泡"
                            >
                                切到「候选」态后自动获得与菜单同源的轻量磨砂，开启降低透明度或增强对比度立刻退回实底。
                            </InfoPopover>
                            <Button
                                label="危险弹窗（始终实底）"
                                size="sm"
                                variant="secondary"
                                onClick={() => setAlertOpen(true)}
                            />
                        </HStack>
                        <AlertDialog
                            isOpen={alertOpen}
                            onOpenChange={setAlertOpen}
                            title="确认执行敏感操作？"
                            description="破坏性确认对话框永远保持实底高对比，不透明化。"
                            cancelLabel="取消"
                            actionLabel="确认"
                            actionVariant="destructive"
                            onAction={() => {
                                setAlertOpen(false);
                                onLog("控件台 AlertDialog：确认");
                            }}
                        />
                        <Text type="supporting" color="secondary">
                            评估：这是跨文档感知落差最大的一项，推荐作为本轮第一优先正式落地。
                        </Text>
                    </VStack>
                </div>
            </VStack>
        </div>
    );
}

function WorkbenchApp() {
    const [scene, setScene] = useState<SceneId>("settings");
    const [candidatePopovers, setCandidatePopovers] = useState(true);
    const [candidateToolbar, setCandidateToolbar] = useState(true);
    const [viewport, setViewport] = useState<ViewportPreset>("wide");
    const [reduceTransparency, setReduceTransparency] = useState(false);
    const [highContrast, setHighContrast] = useState(false);
    const [hideContainers, setHideContainers] = useState(false);
    const [logs, setLogs] = useState<EventLogEntry[]>([
        {
            id: 1,
            time: formatNow(),
            text: "展示台已就绪（基于 main@8673f69e，含统一 E2 光学与 Astryx 0.7.17）",
        },
    ]);

    const [preferences, setPreferences] = useState<Preferences>({
        appearance: "light",
        wallpaper: "coast",
        glassIntensity: DEFAULT_GLASS_INTENSITY,
        reduceMotion: false,
    });

    const appendLog = useCallback((text: string) => {
        setLogs((prev) => [
            { id: Date.now() + Math.random(), time: formatNow(), text },
            ...prev.slice(0, 9),
        ]);
    }, []);

    const effectiveDark =
        preferences.appearance === "dark" ||
        (preferences.appearance === "system" &&
            typeof window !== "undefined" &&
            window.matchMedia?.("(prefers-color-scheme: dark)").matches);
    const compact = viewport === "narrow";
    const candidateModeOn = candidatePopovers || candidateToolbar;

    useLayoutEffect(() => {
        const root = document.documentElement;
        root.dataset.theme = effectiveDark ? "dark" : "light";
        root.dataset.reduceTransparency = String(reduceTransparency);
        root.dataset.reduceMotion = String(preferences.reduceMotion);
        root.toggleAttribute(
            "data-astryx-reduced-motion",
            preferences.reduceMotion,
        );
        root.dataset.dsCandidatePopovers = candidatePopovers ? "on" : "off";
        root.dataset.dsCandidateToolbar = candidateToolbar ? "on" : "off";
        root.dataset.dsHideContainers = String(hideContainers);
        root.dataset.dsForceContrast = String(highContrast);
        applyDocumentGlassIntensity(preferences.glassIntensity, true);
    }, [
        effectiveDark,
        reduceTransparency,
        preferences.reduceMotion,
        preferences.glassIntensity,
        candidatePopovers,
        candidateToolbar,
        hideContainers,
        highContrast,
    ]);

    const currentVars = resolveHostGlassCssVars(preferences.glassIntensity);

    return (
        <Theme theme={neutralTheme} mode={effectiveDark ? "dark" : "light"}>
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider>
                    {/* Top review control bar */}
                    <header className="ds-chrome">
                        <div className="ds-chrome-row">
                            <span className="ds-badge">
                                Skynet 设计系统评审台 · 任务 1
                            </span>

                            {/* Master Baseline vs Candidate switch */}
                            <div
                                className="ds-pill-group"
                                role="group"
                                aria-label="方案对比"
                            >
                                <button
                                    type="button"
                                    className="ds-pill-btn"
                                    aria-pressed={!candidateModeOn}
                                    onClick={() => {
                                        setCandidatePopovers(false);
                                        setCandidateToolbar(false);
                                        appendLog("切换至：现状（当前 main）");
                                    }}
                                >
                                    现状（当前 main）
                                </button>
                                <button
                                    type="button"
                                    className="ds-pill-btn"
                                    aria-pressed={
                                        candidatePopovers && candidateToolbar
                                    }
                                    onClick={() => {
                                        setCandidatePopovers(true);
                                        setCandidateToolbar(true);
                                        appendLog(
                                            "切换至：候选（共享浮层 + 工具栏打磨）",
                                        );
                                    }}
                                >
                                    候选（两项全开）
                                </button>
                            </div>

                            <label className="ds-toggle-label">
                                <input
                                    type="checkbox"
                                    checked={candidatePopovers}
                                    onChange={(e) => {
                                        setCandidatePopovers(e.target.checked);
                                        appendLog(
                                            `独立开关·共享浮层磨砂 -> ${e.target.checked ? "开" : "关"}`,
                                        );
                                    }}
                                />
                                共享菜单/帮助磨砂
                            </label>

                            <label className="ds-toggle-label">
                                <input
                                    type="checkbox"
                                    checked={candidateToolbar}
                                    onChange={(e) => {
                                        setCandidateToolbar(e.target.checked);
                                        appendLog(
                                            `独立开关·工具栏胶囊微调 -> ${e.target.checked ? "开" : "关"}`,
                                        );
                                    }}
                                />
                                工具栏胶囊微调
                            </label>

                            {/* Scene switcher */}
                            <div
                                className="ds-pill-group"
                                role="group"
                                aria-label="场景选择"
                            >
                                {(
                                    [
                                        ["settings", "1 设置外观"],
                                        ["agent", "2 Agent 浮层"],
                                        ["split", "3 应用中心分屏"],
                                        ["controls", "4 控件原样核验"],
                                    ] as const
                                ).map(([id, label]) => (
                                    <button
                                        key={id}
                                        type="button"
                                        className="ds-pill-btn"
                                        aria-pressed={scene === id}
                                        onClick={() => {
                                            setScene(id);
                                            if (
                                                id === "split" &&
                                                viewport === "wide"
                                            ) {
                                                setViewport("split");
                                            }
                                            appendLog(`切换场景：${label}`);
                                        }}
                                    >
                                        {label}
                                    </button>
                                ))}
                            </div>
                        </div>

                        <div className="ds-chrome-row">
                            {/* Light / Dark */}
                            <div
                                className="ds-pill-group"
                                role="group"
                                aria-label="外观模式"
                            >
                                {(
                                    [
                                        ["light", "浅色"],
                                        ["dark", "深色"],
                                    ] as const
                                ).map(([mode, label]) => (
                                    <button
                                        key={mode}
                                        type="button"
                                        className="ds-pill-btn"
                                        aria-pressed={
                                            preferences.appearance === mode
                                        }
                                        onClick={() =>
                                            setPreferences((p) => ({
                                                ...p,
                                                appearance: mode,
                                            }))
                                        }
                                    >
                                        {label}
                                    </button>
                                ))}
                            </div>

                            {/* Viewport width */}
                            <div
                                className="ds-pill-group"
                                role="group"
                                aria-label="视口宽度"
                            >
                                {(
                                    [
                                        ["wide", "1280 宽屏"],
                                        ["split", "1180 分屏"],
                                        ["breakpoint", "720 临界"],
                                        ["narrow", "430 窄屏"],
                                    ] as const
                                ).map(([vp, label]) => (
                                    <button
                                        key={vp}
                                        type="button"
                                        className="ds-pill-btn"
                                        aria-pressed={viewport === vp}
                                        onClick={() => {
                                            setViewport(vp);
                                            appendLog(
                                                `切换视口宽度：${VIEWPORT_WIDTHS[vp]}px`,
                                            );
                                        }}
                                    >
                                        {label}
                                    </button>
                                ))}
                            </div>

                            {/* Glass intensity slider */}
                            <label className="ds-toggle-label">
                                质感：
                                <input
                                    type="range"
                                    min={0}
                                    max={100}
                                    step={1}
                                    value={preferences.glassIntensity ?? 35}
                                    onChange={(e) => {
                                        const val = Number(e.target.value);
                                        setPreferences((p) => ({
                                            ...p,
                                            glassIntensity: val,
                                        }));
                                    }}
                                    style={{ width: 110 }}
                                />
                                <span className="ds-code-pill">
                                    {preferences.glassIntensity}
                                </span>
                            </label>

                            {/* A11y & hierarchy switches */}
                            <label className="ds-toggle-label">
                                <input
                                    type="checkbox"
                                    checked={reduceTransparency}
                                    onChange={(e) => {
                                        setReduceTransparency(e.target.checked);
                                        appendLog(
                                            `无障碍·降低透明度 -> ${e.target.checked ? "开" : "关"}`,
                                        );
                                    }}
                                />
                                降低透明度
                            </label>
                            <label className="ds-toggle-label">
                                <input
                                    type="checkbox"
                                    checked={highContrast}
                                    onChange={(e) => {
                                        setHighContrast(e.target.checked);
                                        appendLog(
                                            `无障碍·增强对比度 -> ${e.target.checked ? "开" : "关"}`,
                                        );
                                    }}
                                />
                                增强对比度
                            </label>
                            <label className="ds-toggle-label">
                                <input
                                    type="checkbox"
                                    checked={preferences.reduceMotion}
                                    onChange={(e) =>
                                        setPreferences((p) => ({
                                            ...p,
                                            reduceMotion: e.target.checked,
                                        }))
                                    }
                                />
                                减少动态
                            </label>
                            <label className="ds-toggle-label">
                                <input
                                    type="checkbox"
                                    checked={hideContainers}
                                    onChange={(e) => {
                                        setHideContainers(e.target.checked);
                                        appendLog(
                                            `层级检查·隐藏分组装饰 -> ${e.target.checked ? "开" : "关"}`,
                                        );
                                    }}
                                />
                                隐藏容器装饰
                            </label>
                        </div>
                    </header>

                    {/* Main live stage */}
                    <main className="ds-stage-wrap">
                        <div
                            className="ds-device-frame"
                            style={{ maxWidth: VIEWPORT_WIDTHS[viewport] }}
                        >
                            {scene === "settings" && (
                                <SettingsScene
                                    preferences={preferences}
                                    compact={compact}
                                    onChangeAppearance={(appearance) => {
                                        setPreferences((p) => ({
                                            ...p,
                                            appearance,
                                        }));
                                        appendLog(
                                            `设置：外观 -> ${appearance}`,
                                        );
                                    }}
                                    onChangeGlassIntensity={async (
                                        glassIntensity,
                                    ) => {
                                        setPreferences((p) => ({
                                            ...p,
                                            glassIntensity,
                                        }));
                                        appendLog(
                                            `设置：质感提交 -> ${glassIntensity}`,
                                        );
                                        return true;
                                    }}
                                    onChangeWallpaper={(wallpaper) => {
                                        setPreferences((p) => ({
                                            ...p,
                                            wallpaper,
                                        }));
                                        appendLog(`设置：壁纸 -> ${wallpaper}`);
                                    }}
                                    onChangeReduceMotion={(reduceMotion) => {
                                        setPreferences((p) => ({
                                            ...p,
                                            reduceMotion,
                                        }));
                                        appendLog(
                                            `设置：减少动态效果 -> ${reduceMotion}`,
                                        );
                                    }}
                                    onLog={appendLog}
                                />
                            )}

                            {scene === "agent" && (
                                <AgentScene
                                    compact={compact}
                                    onLog={appendLog}
                                />
                            )}

                            {scene === "split" && (
                                <SplitAppCenterScene
                                    compact={compact}
                                    onLog={appendLog}
                                />
                            )}

                            {scene === "controls" && (
                                <ControlsDeckScene
                                    compact={compact}
                                    intensity={preferences.glassIntensity ?? 35}
                                    onChangeIntensity={(glassIntensity) =>
                                        setPreferences((p) => ({
                                            ...p,
                                            glassIntensity,
                                        }))
                                    }
                                    onLog={appendLog}
                                />
                            )}
                        </div>

                        {/* Collapsible diagnostics footer */}
                        <details className="ds-diag-panel">
                            <summary>
                                实时诊断：当前模式{" "}
                                {candidatePopovers || candidateToolbar
                                    ? `候选（浮层=${candidatePopovers ? "开" : "关"} / 工具栏=${candidateToolbar ? "开" : "关"}）`
                                    : "现状（当前 main）"}{" "}
                                · 质感 {preferences.glassIntensity} · 菜单模糊{" "}
                                {currentVars["--skynet-menu-blur"]}
                            </summary>
                            <div className="ds-diag-grid">
                                <div>
                                    <strong>当前计算 CSS 令牌：</strong>
                                    <div
                                        style={{
                                            marginTop: 6,
                                            lineHeight: 1.8,
                                        }}
                                    >
                                        <div>
                                            <span className="ds-code-pill">
                                                --skynet-menu-alpha-light
                                            </span>{" "}
                                            {
                                                currentVars[
                                                    "--skynet-menu-alpha-light"
                                                ]
                                            }
                                            {" · "}
                                            <span className="ds-code-pill">
                                                dark
                                            </span>{" "}
                                            {
                                                currentVars[
                                                    "--skynet-menu-alpha-dark"
                                                ]
                                            }
                                        </div>
                                        <div>
                                            <span className="ds-code-pill">
                                                --skynet-popover-alpha-dark
                                            </span>{" "}
                                            {
                                                currentVars[
                                                    "--skynet-popover-alpha-dark"
                                                ]
                                            }
                                        </div>
                                        <div>
                                            <span className="ds-code-pill">
                                                --skynet-menu-blur
                                            </span>{" "}
                                            {currentVars["--skynet-menu-blur"]}
                                            {" · "}
                                            <span className="ds-code-pill">
                                                --skynet-pill-blur
                                            </span>{" "}
                                            {currentVars["--skynet-pill-blur"]}
                                        </div>
                                    </div>
                                </div>
                                <div>
                                    <strong>最近交互记录：</strong>
                                    <ul
                                        style={{
                                            margin: "6px 0 0",
                                            paddingLeft: 18,
                                            lineHeight: 1.6,
                                        }}
                                    >
                                        {logs.slice(0, 6).map((entry) => (
                                            <li key={entry.id}>
                                                [{entry.time}] {entry.text}
                                            </li>
                                        ))}
                                    </ul>
                                </div>
                            </div>
                        </details>
                    </main>
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>
    );
}

const mount = document.getElementById("root");
if (mount) {
    createRoot(mount).render(<WorkbenchApp />);
}
