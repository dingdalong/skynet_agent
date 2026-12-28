#!/usr/bin/env node
/**
 * Fail-closed assertions + targeted negative-mutation self-test for shared S1 Liquid Glass verification.
 *
 * Usage:
 *   node assert-shared-glass.mjs <wk.json> [--chromium <chr.json>] [--sandbox <sandbox.json>]
 *                                [--toolchain <toolchain.json>] [--negative-test]
 */
import fs from "node:fs";

function assert(cond, msg, errs) {
    if (!cond) errs.push(msg);
}

export function validateSharedResult(data, label) {
    const errs = [];
    const r1 = data.initialLoad?.[0];
    assert(Boolean(r1), `${label}: missing initialLoad[0]`, errs);
    if (r1) {
        assert(
            r1.contextsDelta.total === 2,
            `${label}: expected 2 desktop contexts, got ${r1.contextsDelta.total}`,
            errs,
        );
        assert(
            r1.programsDelta.dock === 1 && r1.programsDelta.topbar === 1,
            `${label}: expected 1 program per area`,
            errs,
        );
        assert(
            r1.texUploadsDelta.dock === 1 && r1.texUploadsDelta.topbar === 1,
            `${label}: expected 1 tex upload per area`,
            errs,
        );
    }

    assert(
        data.intensityScrub?.texUploadsDelta?.dock === 0 &&
            data.intensityScrub?.texUploadsDelta?.topbar === 0,
        `${label}: intensity scrub re-uploaded texture`,
        errs,
    );
    assert(
        data.intensityScrub?.programsDelta?.dock === 0 &&
            data.intensityScrub?.programsDelta?.topbar === 0,
        `${label}: intensity scrub recompiled shader`,
        errs,
    );
    assert(
        data.dockMotion?.expand?.topbarDraws === 0 &&
            data.dockMotion?.shrink?.topbarDraws === 0,
        `${label}: topbar redrew during dock motion`,
        errs,
    );
    assert(
        data.idle2s?.dockDraws === 0 && data.idle2s?.topbarDraws === 0,
        `${label}: idle 2s draws > 0`,
        errs,
    );

    const m = data.mountUnmount10x;
    assert(m?.canvasesDelta === 0, `${label}: canvas leak`, errs);
    assert(
        m?.netProgramsDock === 0 && m?.netProgramsTopbar === 0,
        `${label}: program leak`,
        errs,
    );
    assert(
        m?.netTexturesDock === 0 && m?.netTexturesTopbar === 0,
        `${label}: texture leak`,
        errs,
    );
    assert(
        m?.resizeObserversDelta === 0 && m?.mutationObserversDelta === 0,
        `${label}: observer leak`,
        errs,
    );
    assert(
        m?.retainedImagesAfterDesktopUnmount === 0,
        `${label}: retained image leak after desktop unmount (${m?.retainedImagesAfterDesktopUnmount})`,
        errs,
    );

    // Desktop lifecycle fixes
    const f = data.fixes;
    assert(
        f?.fix1_initialSolidA11y?.getContextCallsDock === 0 &&
            f?.fix1_initialSolidA11y?.getContextCallsTopbar === 0 &&
            f?.fix1_initialSolidA11y?.recoveredTopbarPills >= 2,
        `${label}: solid a11y lazy init / recovery failed`,
        errs,
    );
    assert(
        f?.fix2_hiddenUpdateDraws?.dockDrawsWhileHidden === 0 &&
            f?.fix2_hiddenUpdateDraws?.topbarDrawsWhileHidden === 0 &&
            f?.fix2_hiddenUpdateDraws?.dockDrawsAfterVisible >= 1 &&
            f?.fix2_hiddenUpdateDraws?.topbarDrawsAfterVisible >= 1,
        `${label}: hidden document gating failed`,
        errs,
    );
    assert(
        f?.fix3_positionOnlyShift?.lagPx < 0.5,
        `${label}: topbar position-only shift lag ${f?.fix3_positionOnlyShift?.lagPx}px`,
        errs,
    );
    assert(
        f?.fix4_dockGetContextThrow?.dockStillMounted === true &&
            f?.fix4_dockGetContextThrow?.uncaughtError === "",
        `${label}: dock getContext throw crashed`,
        errs,
    );

    // Real refraction negative control
    const ref = data.refractionProof;
    assert(
        ref?.firstPillSurface === "webgl" &&
            ref?.topEdgeShiftCssPx > 4.0 &&
            ref?.botEdgeShiftCssPx < -4.0 &&
            Math.abs(ref?.centerShiftCssPx) < 1.0,
        `${label}: real refraction proof failed ${JSON.stringify(ref)}`,
        errs,
    );

    // Dynamic 1 -> 2 -> 3 -> 2
    const dyn = data.dynamicPills1232;
    assert(
        dyn?.pillsAt2 === 2 &&
            dyn?.pillsAt3 === 3 &&
            dyn?.pillsBackAt2 === 2 &&
            dyn?.thirdLagPx < 0.5 &&
            dyn?.thirdSurfaceAt3 === "webgl" &&
            dyn?.thirdAlphaWhileMounted > 200 &&
            dyn?.thirdAlphaAfterUnmount === 0 &&
            dyn?.newContexts === 0 &&
            dyn?.newPrograms === 0 &&
            dyn?.newTexUploads === 0 &&
            dyn?.newResizeObservers === 0 &&
            dyn?.newMutationObservers === 0,
        `${label}: dynamic 1->2->3->2 failed ${JSON.stringify(dyn)}`,
        errs,
    );

    // Public region position-only changes (hAlign, vAlign, gap, same-size swap, unrelated re-render)
    const pos = data.regionPositionChanges;
    assert(
        pos?.hEnd?.domX > 400 &&
            pos?.hEnd?.lagX < 0.5 &&
            pos?.hEnd?.drawsDelta >= 1 &&
            pos?.hEnd?.surface === "webgl",
        `${label}: hAlign start->end misaligned ${JSON.stringify(pos?.hEnd)}`,
        errs,
    );
    assert(
        pos?.hCenter?.lagX < 0.5 && pos?.hCenter?.drawsDelta >= 1,
        `${label}: hAlign end->center misaligned ${JSON.stringify(pos?.hCenter)}`,
        errs,
    );
    assert(
        pos?.vStart?.lagY < 0.5 &&
            pos?.vEnd?.lagY < 0.5 &&
            pos?.vEnd?.domY > pos?.vStart?.domY + 40 &&
            pos?.vEnd?.drawsDelta >= 1,
        `${label}: vAlign start->end misaligned ${JSON.stringify({ vStart: pos?.vStart, vEnd: pos?.vEnd })}`,
        errs,
    );
    assert(
        pos?.gapChange?.afterDomX > pos?.gapChange?.beforeDomX + 20 &&
            pos?.gapChange?.lagX < 0.5 &&
            pos?.gapChange?.drawsDelta >= 1,
        `${label}: gap change misaligned ${JSON.stringify(pos?.gapChange)}`,
        errs,
    );
    assert(
        pos?.sameSizeSwap?.key === "pill-b" &&
            pos?.sameSizeSwap?.surface === "webgl" &&
            pos?.sameSizeSwap?.lagX < 0.5 &&
            pos?.sameSizeSwap?.lagY < 0.5,
        `${label}: same-size node replacement failed ${JSON.stringify(pos?.sameSizeSwap)}`,
        errs,
    );
    assert(
        pos?.drawsOnUnrelatedRerender === 0,
        `${label}: unrelated rerender caused ${pos?.drawsOnUnrelatedRerender} redundant draws`,
        errs,
    );

    // Bounded image cache lifecycle & unmount release
    const cache = data.imageCacheRelease;
    assert(
        cache?.distinctImagesSwitched === 20 &&
            cache?.maxRetainedDuringSwitches <= 1 &&
            cache?.retainedAfterUnmount === 0,
        `${label}: image cache retention/release failed ${JSON.stringify(cache)}`,
        errs,
    );

    // Document preference sync + tainted recovery + outside/offscreen
    assert(
        data.documentPreferenceSync?.texUploadsDelta === 0 &&
            data.documentPreferenceSync?.programsDelta === 0 &&
            data.documentPreferenceSync?.trace?.[1]?.cssBlur === "40px" &&
            data.documentPreferenceSync?.trace?.[2]?.cssBlur === "18px" &&
            data.documentPreferenceSync?.trace?.[1]?.optTone3 > 0.45 &&
            data.documentPreferenceSync?.trace?.[2]?.optTone3 === 0,
        `${label}: document preference sync failed`,
        errs,
    );
    assert(
        data.taintedUploadRecovery?.surfaceDuringFail === null &&
            data.taintedUploadRecovery?.retryUploadsWhileFailed === 0 &&
            data.taintedUploadRecovery?.surfaceAfterRecover === "webgl",
        `${label}: tainted upload recovery failed`,
        errs,
    );
    assert(
        data.outsideAndOffscreen?.outsideHasLiquidGlassAttr === true &&
            data.outsideAndOffscreen?.outsideSurfaceAttr === null &&
            data.outsideAndOffscreen?.outsideButtonClicked === true &&
            data.outsideAndOffscreen?.contextsWhileOffscreen === 0 &&
            data.outsideAndOffscreen?.drawsWhileOffscreen === 0 &&
            data.outsideAndOffscreen?.contextsAfterScrollIntoView === 1,
        `${label}: outside/offscreen check failed`,
        errs,
    );

    // Settings 6 WebP + Slider cancel, fast revert, rapid coalesce & rollback
    assert(
        data.settingsPreview?.contextsCreated === 1 &&
            data.settingsPreview?.programsCreated === 1 &&
            data.settingsPreview?.previewPillsActive === 2 &&
            data.settingsPreview?.midBlankGapAlpha === 0 &&
            data.settingsPreview?.idle2sDraws === 0,
        `${label}: settings preview failed`,
        errs,
    );
    const s = f?.fix5_sliderCancelAndCommit;
    assert(
        s?.trackCancel?.writes?.length === 0 &&
            s?.thumbCancel?.writes?.length === 0 &&
            s?.escapeCancel?.writes?.length === 0 &&
            s?.blurCancel?.writes?.length === 0 &&
            s?.unmountCancel?.writes?.length === 0 &&
            s?.unmountCancel?.retainedImagesAfterSettingsUnmount === 0,
        `${label}: slider cancel / unmount leaked write or image`,
        errs,
    );
    assert(
        s?.normalCommit?.writesDuringDrag === 0 &&
            s?.normalCommit?.writes?.length === 1 &&
            s?.normalCommit?.scrubTexUploads === 0 &&
            s?.keyboardCommit?.writes?.length === 1 &&
            s?.failRollback?.draftAfterFailure === "35（默认）",
        `${label}: slider normal/keyboard/rollback check failed`,
        errs,
    );
    assert(
        JSON.stringify(s?.revert35_36_35?.writes) === "[36,35]" &&
            s?.revert35_36_35?.persistedVal === 35 &&
            s?.revert35_36_35?.draftAfterFirstResolves === "35（默认）" &&
            s?.revert35_36_35?.finalDraft === "35（默认）",
        `${label}: 35->36->35 fast revert failed ${JSON.stringify(s?.revert35_36_35)}`,
        errs,
    );
    assert(
        JSON.stringify(s?.revert35_100_35?.writes) === "[100,35]" &&
            s?.revert35_100_35?.persistedVal === 35 &&
            s?.revert35_100_35?.finalDraft === "35（默认）",
        `${label}: 35->100->35 fast revert failed ${JSON.stringify(s?.revert35_100_35)}`,
        errs,
    );
    assert(
        JSON.stringify(s?.rapidCoalesce?.writes) === "[36,100]" &&
            s?.rapidCoalesce?.persistedVal === 100 &&
            s?.rapidCoalesce?.finalDraft === "100（偏厚重）",
        `${label}: rapid coalesce failed ${JSON.stringify(s?.rapidCoalesce)}`,
        errs,
    );
    assert(
        s?.failThenQueuedOk?.persistedVal === 100 &&
            s?.failThenQueuedOk?.finalDraft === "100（偏厚重）",
        `${label}: fail-then-queued-ok failed ${JSON.stringify(s?.failThenQueuedOk)}`,
        errs,
    );
    assert(
        s?.okThenQueuedFail?.persistedVal === 36 &&
            s?.okThenQueuedFail?.finalDraft === "36",
        `${label}: ok-then-queued-fail rollback failed ${JSON.stringify(s?.okThenQueuedFail)}`,
        errs,
    );
    assert(
        JSON.stringify(s?.revert35_36_35_unmount?.writes) === "[36,35]" &&
            s?.revert35_36_35_unmount?.pendingAfterFirstOnUnmount === 1 &&
            s?.revert35_36_35_unmount?.persistedVal === 35 &&
            s?.revert35_36_35_unmount?.labelAfterReturn === "35（默认）",
        `${label}: 35->36->35 unmount flush failed ${JSON.stringify(s?.revert35_36_35_unmount)}`,
        errs,
    );
    assert(
        Array.isArray(s?.pointerCommitThenUnmount?.writes) &&
            s.pointerCommitThenUnmount.writes.length === 2 &&
            s.pointerCommitThenUnmount.writes[0] === 36 &&
            s.pointerCommitThenUnmount.writes[1] >= 70 &&
            s.pointerCommitThenUnmount.pendingAfterFirstPointerUnmount === 1 &&
            s.pointerCommitThenUnmount.persistedVal ===
                s.pointerCommitThenUnmount.writes[1] &&
            String(s.pointerCommitThenUnmount.labelAfterReturn).startsWith(
                String(s.pointerCommitThenUnmount.persistedVal),
            ),
        `${label}: pointer commit + same-tick unmount flush failed ${JSON.stringify(s?.pointerCommitThenUnmount)}`,
        errs,
    );
    assert(
        JSON.stringify(s?.unfinishedDragDuringPendingUnmount?.writes) ===
            "[36]" &&
            s?.unfinishedDragDuringPendingUnmount?.remainingPending === 0 &&
            s?.unfinishedDragDuringPendingUnmount?.persistedVal === 36 &&
            s?.unfinishedDragDuringPendingUnmount
                ?.retainedImagesAfterSettingsUnmount === 0,
        `${label}: unfinished drag during pending unmount leaked write ${JSON.stringify(s?.unfinishedDragDuringPendingUnmount)}`,
        errs,
    );

    return errs;
}

export function validateSandboxResult(data) {
    const errs = [];
    assert(
        data.opaqueOrigin === "null",
        `sandbox: expected opaque origin "null", got ${data.opaqueOrigin}`,
        errs,
    );
    assert(
        data.consoleErrors?.length === 0,
        `sandbox: console errors: ${JSON.stringify(data.consoleErrors)}`,
        errs,
    );
    assert(
        data.syncUploadsDelta === 0,
        `sandbox: snapshot sync re-uploaded texture (${data.syncUploadsDelta})`,
        errs,
    );
    const expected = [
        [35, "28px", 1.0, 0],
        [100, "40px", 0.52, 0.62],
        [0, "18px", 1.12, 0],
        [35, "28px", 1.0, 0],
    ];
    for (let i = 0; i < expected.length; i++) {
        const [val, blur, sc0, t3] = expected[i];
        const row = data.snapshotSyncTrace?.[i];
        assert(
            row?.dataGlassIntensity === String(val) &&
                row?.cssPillBlur === blur &&
                String(row?.computedBackdropFilter).includes(`blur(${blur})`) &&
                Math.abs((row?.s1OptScale0 ?? -1) - sc0) < 0.02 &&
                Math.abs((row?.s1OptTone3 ?? -1) - t3) < 0.02,
            `sandbox: snapshot step ${i} (${val}) failed: ${JSON.stringify(row)}`,
            errs,
        );
    }
    assert(
        data.refraction?.topEdgeShiftCssPx > 4.0 &&
            data.refraction?.botEdgeShiftCssPx < -4.0 &&
            Math.abs(data.refraction?.centerShiftCssPx) < 1.0,
        `sandbox: real refraction failed ${JSON.stringify(data.refraction)}`,
        errs,
    );
    assert(
        data.settings6WebP?.contexts === 1 &&
            data.settings6WebP?.texUploads === 6 &&
            data.settings6WebP?.texErrors === 0 &&
            data.settings6WebP?.activePills === 2 &&
            data.settings6WebP?.idle2sDraws === 0,
        `sandbox: 6 WebP failed ${JSON.stringify(data.settings6WebP)}`,
        errs,
    );
    return errs;
}

export function validateToolchainResult(data) {
    const errs = [];
    for (const kind of ["non-proto", "proto"]) {
        for (const mode of ["baseline", "ui-light", "ui-s1"]) {
            const key = `${kind}-${mode}`;
            const m = data[key];
            assert(Boolean(m), `toolchain: missing ${key}`, errs);
            if (!m) continue;
            assert(
                mode === "ui-s1" ? m.hasS1Code === true : m.hasS1Code === false,
                `toolchain: ${key} hasS1Code=${m.hasS1Code}`,
                errs,
            );
            assert(
                m.hasSharedFrostedCss === true,
                `toolchain: ${key} missing shared frosted menu/InfoPopover CSS`,
                errs,
            );
            assert(
                (m.wallpaperMarkersFound?.length ?? 0) === 0,
                `toolchain: ${key} leaked wallpapers`,
                errs,
            );
        }
    }
    return errs;
}

const args = process.argv.slice(2);
const wkPath = args[0];
if (!wkPath) {
    console.error(
        "Usage: node assert-shared-glass.mjs <wk.json> [--chromium <chr.json>] [--sandbox <sb.json>] [--toolchain <tc.json>] [--negative-test]",
    );
    process.exit(2);
}
const getOpt = (flag) => {
    const idx = args.indexOf(flag);
    return idx >= 0 ? args[idx + 1] : null;
};
const chrPath = getOpt("--chromium");
const sbPath = getOpt("--sandbox");
const tcPath = getOpt("--toolchain");
const runNeg = args.includes("--negative-test");

const wk = JSON.parse(fs.readFileSync(wkPath, "utf8"));
const allErrs = [...validateSharedResult(wk, "WKWebView")];
if (chrPath) {
    allErrs.push(
        ...validateSharedResult(
            JSON.parse(fs.readFileSync(chrPath, "utf8")),
            "Chromium",
        ),
    );
}
if (sbPath) {
    allErrs.push(
        ...validateSandboxResult(JSON.parse(fs.readFileSync(sbPath, "utf8"))),
    );
}
if (tcPath) {
    allErrs.push(
        ...validateToolchainResult(JSON.parse(fs.readFileSync(tcPath, "utf8"))),
    );
}
if (allErrs.length) {
    console.error("FAIL:\n  - " + allErrs.join("\n  - "));
    process.exit(1);
}

if (runNeg) {
    const mutations = [
        [
            "CSS/no-refraction",
            /real refraction proof failed/,
            (d) => (d.refractionProof.topEdgeShiftCssPx = 0),
        ],
        [
            "Eager solid init",
            /solid a11y lazy init \/ recovery failed/,
            (d) => (d.fixes.fix1_initialSolidA11y.getContextCallsTopbar = 1),
        ],
        [
            "Hidden draw",
            /hidden document gating failed/,
            (d) => (d.fixes.fix2_hiddenUpdateDraws.topbarDrawsWhileHidden = 1),
        ],
        [
            "Topbar position lag",
            /topbar position-only shift lag/,
            (d) => (d.fixes.fix3_positionOnlyShift.lagPx = 12),
        ],
        [
            "Region hAlign position lag",
            /hAlign start->end misaligned/,
            (d) => (d.regionPositionChanges.hEnd.lagX = 444.75),
        ],
        [
            "Region unrelated redraw",
            /unrelated rerender caused/,
            (d) => (d.regionPositionChanges.drawsOnUnrelatedRerender = 1),
        ],
        [
            "Image cache unbounded",
            /image cache retention\/release failed/,
            (d) => (d.imageCacheRelease.maxRetainedDuringSwitches = 20),
        ],
        [
            "Image cache leak on unmount",
            /image cache retention\/release failed/,
            (d) => (d.imageCacheRelease.retainedAfterUnmount = 1),
        ],
        [
            "Slider cancel write",
            /slider cancel \/ unmount leaked write/,
            (d) =>
                (d.fixes.fix5_sliderCancelAndCommit.trackCancel.writes = [80]),
        ],
        [
            "Slider 35->36->35 stuck at 36",
            /35->36->35 fast revert failed/,
            (d) => {
                d.fixes.fix5_sliderCancelAndCommit.revert35_36_35.writes = [36];
                d.fixes.fix5_sliderCancelAndCommit.revert35_36_35.persistedVal = 36;
            },
        ],
        [
            "Slider 35->36->35 unmount drops 35",
            /35->36->35 unmount flush failed/,
            (d) => {
                d.fixes.fix5_sliderCancelAndCommit.revert35_36_35_unmount.writes =
                    [36];
                d.fixes.fix5_sliderCancelAndCommit.revert35_36_35_unmount.persistedVal = 36;
            },
        ],
        [
            "Pointer commit same-tick unmount dropped",
            /pointer commit \+ same-tick unmount flush failed/,
            (d) => {
                d.fixes.fix5_sliderCancelAndCommit.pointerCommitThenUnmount.writes =
                    [36];
                d.fixes.fix5_sliderCancelAndCommit.pointerCommitThenUnmount.persistedVal = 36;
            },
        ],
        [
            "Unfinished drag during pending unmount leaked write",
            /unfinished drag during pending unmount leaked write/,
            (d) => {
                d.fixes.fix5_sliderCancelAndCommit.unfinishedDragDuringPendingUnmount.writes =
                    [36, 85];
            },
        ],
        [
            "3rd pill extra ctx",
            /dynamic 1->2->3->2 failed/,
            (d) => (d.dynamicPills1232.newContexts = 1),
        ],
        [
            "3rd pill ghost alpha",
            /dynamic 1->2->3->2 failed/,
            (d) => (d.dynamicPills1232.thirdAlphaAfterUnmount = 128),
        ],
    ];
    for (const [name, expectedPattern, mutate] of mutations) {
        const clone = structuredClone(wk);
        mutate(clone);
        const errs = validateSharedResult(clone, "mut");
        if (errs.length === 0) {
            console.error(
                `NEGATIVE SELF-TEST FAILED: mutation "${name}" was NOT rejected!`,
            );
            process.exit(1);
        }
        if (!errs.some((e) => expectedPattern.test(e))) {
            console.error(
                `NEGATIVE SELF-TEST FAILED: mutation "${name}" failed for UNEXPECTED reason: ${JSON.stringify(errs)} (expected ${expectedPattern})`,
            );
            process.exit(1);
        }
    }
    if (sbPath) {
        const sb = JSON.parse(fs.readFileSync(sbPath, "utf8"));
        const sbClone = structuredClone(sb);
        sbClone.snapshotSyncTrace[1].computedBackdropFilter =
            "blur(28px) saturate(1.45)";
        const sbErrs = validateSandboxResult(sbClone);
        if (
            sbErrs.length === 0 ||
            !sbErrs.some((e) => /snapshot step 1 \(100\) failed/.test(e))
        ) {
            console.error(
                `NEGATIVE SELF-TEST FAILED: stale sandbox blur(28px) unexpected result: ${JSON.stringify(sbErrs)}`,
            );
            process.exit(1);
        }
    }
    console.log(
        `PASS: shared S1 verification passed + ${mutations.length + (sbPath ? 1 : 0)} targeted negative mutations rejected!`,
    );
} else {
    console.log("PASS: shared S1 verification passed!");
}
