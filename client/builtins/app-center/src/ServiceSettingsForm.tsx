import {
    Banner,
    Button,
    Divider,
    FormLayout,
    HStack,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    formatSettingsError,
    missingRequiredSettings,
    validateSettingDefs,
    type SettingDef,
    type SettingValue,
} from "./presentation";

function SettingFieldRow({
    def,
    saved,
    draft,
    cleared,
    disabled,
    allowClear,
    onChange,
    onToggleClear,
}: {
    def: SettingDef;
    saved?: SettingValue;
    draft?: string;
    cleared?: boolean;
    disabled: boolean;
    allowClear: boolean;
    onChange: (value: string) => void;
    onToggleClear?: () => void;
}) {
    const label = def.title.trim();
    const isSecret = Boolean(def.secret);
    const hasSaved = Boolean(saved?.configured);
    const hasDefault =
        def.default_value !== undefined && def.default_value !== "";
    const value =
        draft !== undefined
            ? draft
            : !isSecret && hasSaved && !cleared
              ? (saved?.value ?? "")
              : "";

    const placeholder = isSecret
        ? cleared
            ? "保存后将清除已存储的机密值"
            : hasSaved
              ? "已配置，留空保持不变"
              : "请输入机密参数"
        : cleared
          ? hasDefault
              ? `将恢复默认 ${def.default_value}`
              : "保存后将清除已填值"
          : hasDefault
            ? `默认 ${def.default_value}`
            : "请输入参数值";

    const description = isSecret
        ? cleared
            ? "保存后将清除已存储的机密值。"
            : hasSaved
              ? "已保存机密值，不会回显明文。"
              : "机密参数，保存后不再回显明文。"
        : cleared
          ? hasDefault
              ? "保存后将恢复默认值。"
              : "保存后将清除已填值。"
          : undefined;

    const canClear =
        allowClear &&
        Boolean(onToggleClear) &&
        hasSaved &&
        (!def.required || hasDefault);

    return (
        <VStack gap={1.5} width="100%">
            <TextInput
                label={label}
                type={isSecret ? "password" : "text"}
                autoComplete={isSecret ? "new-password" : "off"}
                autoCapitalize="none"
                hasAutoCorrect={false}
                hasSpellCheck={false}
                isRequired={Boolean(def.required)}
                isDisabled={disabled}
                placeholder={placeholder}
                description={description}
                value={value}
                onChange={onChange}
            />
            {canClear && (
                <HStack hAlign="end" width="100%">
                    <Button
                        size="sm"
                        variant="ghost"
                        label={
                            cleared
                                ? isSecret
                                    ? "取消清除"
                                    : hasDefault
                                      ? "取消恢复"
                                      : "取消清除"
                                : isSecret
                                  ? "清除密钥"
                                  : hasDefault
                                    ? "恢复默认"
                                    : "清除已填值"
                        }
                        isDisabled={disabled}
                        onClick={onToggleClear}
                    />
                </HStack>
            )}
        </VStack>
    );
}

export function ServiceSettingsForm({
    defs,
    saved,
    drafts,
    clears,
    disabled,
    allowClear = true,
    submitError,
    impactText,
    submitLabel,
    submitBusy = false,
    submitDisabled = false,
    hasChanges = false,
    onChangeField,
    onToggleClear,
    onCancel,
    onSubmit,
}: {
    defs: SettingDef[];
    saved: SettingValue[];
    drafts: Record<string, string>;
    clears: Record<string, boolean>;
    disabled: boolean;
    allowClear?: boolean;
    submitError?: string;
    impactText?: string;
    submitLabel?: string;
    submitBusy?: boolean;
    submitDisabled?: boolean;
    hasChanges?: boolean;
    onChangeField: (key: string, value: string) => void;
    onToggleClear?: (key: string) => void;
    onCancel?: () => void;
    onSubmit?: () => void;
}) {
    if (!defs.length) return null;

    const validation = validateSettingDefs(defs);
    if (!validation.valid) {
        return (
            <Banner
                data-selectable="true"
                status="error"
                container="card"
                title="运行参数配置定义异常"
                description={validation.reason}
            />
        );
    }

    const savedByKey = new Map(saved.map((item) => [item.key, item]));
    const missing = missingRequiredSettings(
        { settings: defs },
        saved,
        drafts,
        clears,
    );

    return (
        <VStack gap={3} width="100%">
            {submitError && (
                <Banner
                    data-selectable="true"
                    status="error"
                    container="card"
                    title="运行参数保存未完成"
                    description={formatSettingsError(submitError, defs)}
                />
            )}
            <FormLayout>
                {defs.map((def) => (
                    <SettingFieldRow
                        key={def.key}
                        def={def}
                        saved={savedByKey.get(def.key)}
                        draft={drafts[def.key]}
                        cleared={clears[def.key]}
                        disabled={disabled}
                        allowClear={allowClear}
                        onChange={(value) => onChangeField(def.key, value)}
                        onToggleClear={
                            onToggleClear
                                ? () => onToggleClear(def.key)
                                : undefined
                        }
                    />
                ))}
            </FormLayout>
            {missing.length > 0 && (
                <Banner
                    status="warning"
                    container="card"
                    title="请先填齐必填参数"
                    description={`缺少必填项：${missing.map((item) => item.title.trim()).join("、")}`}
                />
            )}
            {(impactText || (submitLabel && onSubmit)) && <Divider />}
            {impactText && (
                <Text type="supporting" color="secondary">
                    {impactText}
                </Text>
            )}
            {submitLabel && onSubmit && (
                <HStack
                    hAlign="end"
                    gap={2}
                    width="100%"
                    data-service-settings-actions="true"
                >
                    {onCancel && hasChanges && (
                        <Button
                            label="取消"
                            variant="ghost"
                            size="sm"
                            isDisabled={disabled || submitBusy}
                            onClick={onCancel}
                        />
                    )}
                    <Button
                        label={submitLabel}
                        variant="primary"
                        size="sm"
                        isLoading={submitBusy}
                        isDisabled={disabled || submitBusy || submitDisabled}
                        onClick={onSubmit}
                    />
                </HStack>
            )}
        </VStack>
    );
}
