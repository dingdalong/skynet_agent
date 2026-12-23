export type ExpandTrajectorySample = {
    tMs: number;
    tFromStartMs: number;
    dockW: number;
};

export type ExpandTimingMeta = {
    preInputWaitMs: number;
    firstInputAtMs: number;
    lastEffectiveInputAtMs: number;
};

export type ExpandCurveOptions = {
    /**
     * Separate a brief initial drag-in wiggle (<= lastEffectiveInputAtMs) from
     * the final effective expansion (> lastEffectiveInputAtMs). Enabled ONLY for
     * `edgeWiggle`; direct drag-in and lateral sweeps keep original onset semantics.
     */
    separateInitialWiggle?: boolean;
};

export type ExpandCurveMetrics = {
    preInputWaitMs: number;
    firstInputAtMs: number;
    lastEffectiveInputAtMs: number;
    onsetAtMs: number | null;
    t98AtMs: number | null;
    settleAtMs: number | null;
    onsetMs: number | null;
    onsetFromLastInputMs: number | null;
    t98FromInputMs: number | null;
    t98FromLastInputMs: number | null;
    t98FromOnsetMs: number | null;
    settleMs: number | null;
    intermediateFrames: number;
    wrongWayFramesAfterOnset: number;
    // Populated when separateInitialWiggle is true (edgeWiggle)
    initialOnsetAtMs?: number | null;
    initialWiggleExceededHalfPt?: boolean;
    initialPeakDeltaPt?: number;
    widthAtLastEffectiveInputPt?: number;
    finalOnsetBaseWidthPt?: number | null;
};

function findLastEffectiveInputIndex(
    samples: readonly ExpandTrajectorySample[],
    lastEffectiveInputAtMs: number,
): number {
    if (samples.length === 0) return -1;
    let bestIdx = 0;
    let bestDist = Infinity;
    for (let i = 0; i < samples.length; i += 1) {
        const dist = Math.abs(samples[i].tFromStartMs - lastEffectiveInputAtMs);
        if (dist <= 0.05) return i;
        if (samples[i].tFromStartMs <= lastEffectiveInputAtMs + 0.05) {
            bestIdx = i;
            bestDist = dist;
        } else if (dist < bestDist && bestIdx === 0) {
            bestIdx = i;
            bestDist = dist;
        }
    }
    return bestIdx;
}

export function analyzeExpandTrajectory(
    samples: readonly ExpandTrajectorySample[],
    startW: number,
    targetW: number,
    timing: ExpandTimingMeta = {
        preInputWaitMs: 0,
        firstInputAtMs: 0,
        lastEffectiveInputAtMs: 0,
    },
    options: ExpandCurveOptions = {},
): ExpandCurveMetrics {
    const delta = targetW - startW;
    const dir = Math.sign(delta);
    const thresh98 = Math.abs(delta) * 0.98;

    let onsetAtMs: number | null = null;
    let t98AtMs: number | null = null;
    let settleAtMs: number | null = null;
    let wrongWayFramesAfterOnset = 0;

    if (options.separateInitialWiggle) {
        const lastIdx = findLastEffectiveInputIndex(
            samples,
            timing.lastEffectiveInputAtMs,
        );
        const widthAtLastEffectiveInputPt =
            lastIdx >= 0 ? samples[lastIdx].dockW : startW;

        let initialOnsetAtMs: number | null = null;
        let initialPeakDeltaPt = 0;
        for (let i = 0; i <= lastIdx && i < samples.length; i += 1) {
            const progressed = (samples[i].dockW - startW) * dir;
            if (progressed > initialPeakDeltaPt) {
                initialPeakDeltaPt = progressed;
            }
            if (initialOnsetAtMs === null && progressed >= 0.5) {
                initialOnsetAtMs = samples[i].tFromStartMs;
            }
        }

        let troughW = widthAtLastEffectiveInputPt;
        let finalOnsetBaseWidthPt: number | null = null;
        let onsetIdx = -1;

        for (let i = Math.max(0, lastIdx) + 1; i < samples.length; i += 1) {
            const w = samples[i].dockW;
            if (onsetAtMs === null) {
                const fromTrough = (w - troughW) * dir;
                if (fromTrough < 0) {
                    // Residual retraction from drag-out before re-entry expansion begins.
                    troughW = w;
                } else if (fromTrough >= 0.5) {
                    onsetAtMs = samples[i].tFromStartMs;
                    finalOnsetBaseWidthPt = +troughW.toFixed(2);
                    onsetIdx = i;
                }
            }
            const progressedFromStart = (w - startW) * dir;
            if (t98AtMs === null && progressedFromStart >= thresh98) {
                t98AtMs = samples[i].tFromStartMs;
            }
            if (settleAtMs === null && Math.abs(w - targetW) <= 0.35) {
                settleAtMs = samples[i].tFromStartMs;
            }
            if (onsetIdx >= 0 && i > onsetIdx && t98AtMs === null) {
                const step = w - samples[i - 1].dockW;
                if (step * dir < -0.5) {
                    wrongWayFramesAfterOnset += 1;
                }
            }
        }

        return {
            preInputWaitMs: timing.preInputWaitMs,
            firstInputAtMs: timing.firstInputAtMs,
            lastEffectiveInputAtMs: timing.lastEffectiveInputAtMs,
            initialOnsetAtMs:
                initialOnsetAtMs !== null ? +initialOnsetAtMs.toFixed(1) : null,
            initialWiggleExceededHalfPt: initialOnsetAtMs !== null,
            initialPeakDeltaPt: +Math.max(0, initialPeakDeltaPt).toFixed(2),
            widthAtLastEffectiveInputPt:
                +widthAtLastEffectiveInputPt.toFixed(2),
            finalOnsetBaseWidthPt,
            onsetAtMs: onsetAtMs !== null ? +onsetAtMs.toFixed(1) : null,
            t98AtMs: t98AtMs !== null ? +t98AtMs.toFixed(1) : null,
            settleAtMs: settleAtMs !== null ? +settleAtMs.toFixed(1) : null,
            onsetMs:
                onsetAtMs !== null
                    ? +(onsetAtMs - timing.firstInputAtMs).toFixed(1)
                    : null,
            onsetFromLastInputMs:
                onsetAtMs !== null
                    ? +(onsetAtMs - timing.lastEffectiveInputAtMs).toFixed(1)
                    : null,
            t98FromInputMs:
                t98AtMs !== null
                    ? +(t98AtMs - timing.firstInputAtMs).toFixed(1)
                    : null,
            t98FromLastInputMs:
                t98AtMs !== null
                    ? +(t98AtMs - timing.lastEffectiveInputAtMs).toFixed(1)
                    : null,
            t98FromOnsetMs:
                onsetAtMs !== null && t98AtMs !== null
                    ? +(t98AtMs - onsetAtMs).toFixed(1)
                    : null,
            settleMs:
                settleAtMs !== null
                    ? +(settleAtMs - timing.firstInputAtMs).toFixed(1)
                    : null,
            intermediateFrames: samples.filter(
                (s) =>
                    s.tFromStartMs >= timing.lastEffectiveInputAtMs &&
                    (s.dockW - startW) * dir > 3 &&
                    (targetW - s.dockW) * dir > 3,
            ).length,
            wrongWayFramesAfterOnset,
        };
    }

    for (let i = 0; i < samples.length; i += 1) {
        const progressed = (samples[i].dockW - startW) * dir;
        if (onsetAtMs === null && progressed >= 0.5) {
            onsetAtMs = samples[i].tFromStartMs;
        }
        if (t98AtMs === null && progressed >= thresh98) {
            t98AtMs = samples[i].tFromStartMs;
        }
        if (
            settleAtMs === null &&
            Math.abs(samples[i].dockW - targetW) <= 0.35
        ) {
            settleAtMs = samples[i].tFromStartMs;
        }
        if (i > 0) {
            const step = samples[i].dockW - samples[i - 1].dockW;
            if (onsetAtMs !== null && t98AtMs === null && step * dir < -0.5) {
                wrongWayFramesAfterOnset += 1;
            }
        }
    }

    return {
        preInputWaitMs: timing.preInputWaitMs,
        firstInputAtMs: timing.firstInputAtMs,
        lastEffectiveInputAtMs: timing.lastEffectiveInputAtMs,
        onsetAtMs: onsetAtMs !== null ? +onsetAtMs.toFixed(1) : null,
        t98AtMs: t98AtMs !== null ? +t98AtMs.toFixed(1) : null,
        settleAtMs: settleAtMs !== null ? +settleAtMs.toFixed(1) : null,
        onsetMs:
            onsetAtMs !== null
                ? +(onsetAtMs - timing.firstInputAtMs).toFixed(1)
                : null,
        onsetFromLastInputMs:
            onsetAtMs !== null
                ? +(onsetAtMs - timing.lastEffectiveInputAtMs).toFixed(1)
                : null,
        t98FromInputMs:
            t98AtMs !== null
                ? +(t98AtMs - timing.firstInputAtMs).toFixed(1)
                : null,
        t98FromLastInputMs:
            t98AtMs !== null
                ? +(t98AtMs - timing.lastEffectiveInputAtMs).toFixed(1)
                : null,
        t98FromOnsetMs:
            onsetAtMs !== null && t98AtMs !== null
                ? +(t98AtMs - onsetAtMs).toFixed(1)
                : null,
        settleMs:
            settleAtMs !== null
                ? +(settleAtMs - timing.firstInputAtMs).toFixed(1)
                : null,
        intermediateFrames: samples.filter(
            (s) =>
                (s.dockW - startW) * dir > 3 && (targetW - s.dockW) * dir > 3,
        ).length,
        wrongWayFramesAfterOnset,
    };
}
