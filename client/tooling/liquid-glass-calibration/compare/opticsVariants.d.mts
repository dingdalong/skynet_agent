export interface OpticsVariantSpec {
    readonly id: string;
    readonly stage: "control" | "2A" | "2B" | "2C" | "2D" | "combo";
    readonly label: string;
    readonly description: string;
    readonly factors: readonly string[];
}

export interface PatchedCoreResult {
    readonly variant: OpticsVariantSpec;
    readonly sourceSha256: string;
    readonly patchedSha256: string;
    readonly contents: string;
    readonly appliedPatches: Array<{
        readonly factor: string;
        readonly label: string;
        readonly targetLines: number;
        readonly replacementLines: number;
    }>;
}

export declare const OPTICS_VARIANTS: Record<string, OpticsVariantSpec>;
export declare function registerComboVariant(spec: OpticsVariantSpec): void;
export declare function getOpticsVariant(variantId: string): OpticsVariantSpec;
export declare function applyOpticsVariantToCoreSource(
    formalSource: string,
    variantIdOrFactors: string | readonly string[],
    customSpec?: OpticsVariantSpec,
): PatchedCoreResult;
