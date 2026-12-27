/**
 * Evaluator & offline HTML report generator for single-factor S1 optical sweeps (Stage 2A–2D)
 * and combination/ablation/performance/blind-selection runs (Stage 3).
 */
import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import {
    cropPng,
    decodePng,
    encodePng,
    measureElementContrastFromImages,
    type DecodedPng,
} from "./report.ts";
import {
    analyzeOpticalBaseline,
    computeImageRegionMae,
    measureSingleLineRefraction,
    type OpticalBaselineReport,
} from "./optics.ts";
import type { EngineSuiteResult, OpticsVariantSuiteResult } from "./scenes.tsx";

export interface VariantPatchRecord {
    readonly id: string;
    readonly bundleSlug: string;
    readonly stage: string;
    readonly label: string;
    readonly description: string;
    readonly factors: readonly string[];
    readonly sourceSha256: string;
    readonly patchedSha256: string;
    readonly bundleSha256: string;
    readonly appliedPatches: ReadonlyArray<{
        readonly factor: string;
        readonly label: string;
        readonly targetLines: number;
        readonly replacementLines: number;
    }>;
    readonly recommended?: boolean;
}

export interface MultiHeightSummary {
    readonly heights: Record<
        string,
        {
            readonly heightCss: number;
            readonly at1_25Css: number | null;
            readonly at4_25Css: number | null;
            readonly monotonic: boolean;
            readonly subpixelMaxDispJitterCss: number | null;
        }
    >;
}

export interface VariantContrastCheckSummary {
    readonly engine: "wkwebview" | "chromium";
    readonly variantId: string;
    readonly wallpaperNonKbdWorst: number | null;
    readonly wallpaperNonKbdAllPass: boolean;
    readonly wallpaperKbdDarkWorst: number | null;
    readonly wallpaperFailCount: number;
    readonly stressFailCount: number;
}

export interface OpticsSweepReportData {
    readonly runId: string;
    readonly createdAt: string;
    readonly baselineDir: string;
    readonly system: Record<string, unknown>;
    readonly variants: VariantPatchRecord[];
    readonly identityParityMae: Record<string, number | null>;
    readonly opticalAnalysis: OpticalBaselineReport;
    readonly multiHeightByEngine: Record<
        string,
        Record<string, MultiHeightSummary>
    >;
    readonly contrastChecks: VariantContrastCheckSummary[];
    readonly fullAudits: Array<{
        readonly engine: "wkwebview" | "chromium";
        readonly variantId: string;
        readonly audit: NonNullable<OpticsVariantSuiteResult["fullAudit"]>;
    }>;
    readonly benchmarks: Array<{
        readonly engine: "wkwebview" | "chromium";
        readonly variantId: string;
        readonly benchmark: NonNullable<OpticsVariantSuiteResult["benchmark"]>;
        readonly syncReadPixels: OpticsVariantSuiteResult["syncReadPixels"];
    }>;
    readonly visualCrops: Record<string, string>;
    readonly sliderCrops: Array<{
        readonly engine: string;
        readonly variantId: string;
        readonly sceneId: string;
        readonly intensity: number;
        readonly topbarCrop: string;
        readonly dockCrop: string;
    }>;
}

function round2(n: number): number {
    return Math.round(n * 100) / 100;
}

function esc(s: unknown): string {
    return String(s ?? "")
        .replaceAll("&", "&amp;")
        .replaceAll("<", "&lt;")
        .replaceAll(">", "&gt;")
        .replaceAll('"', "&quot;");
}

export async function generateOpticsSweepReport(opts: {
    readonly outDir: string;
    readonly baselineDir: string;
    readonly system: Record<string, unknown>;
    readonly variants: VariantPatchRecord[];
    readonly variantResults: OpticsVariantSuiteResult[];
}): Promise<OpticsSweepReportData> {
    const outDir = path.resolve(opts.outDir);
    const webDir = path.join(outDir, "web");
    const snapDir = path.join(webDir, "snaps");
    const cropsDir = path.join(webDir, "crops");
    await fsp.mkdir(cropsDir, { recursive: true });

    const baselineManifest = JSON.parse(
        await fsp.readFile(
            path.join(opts.baselineDir, "manifest.json"),
            "utf8",
        ),
    );
    const baseEngines: EngineSuiteResult[] = [];
    for (const file of ["wk-result.json", "chromium-result.json"]) {
        const p = path.join(opts.baselineDir, file);
        if (fs.existsSync(p)) {
            baseEngines.push(JSON.parse(await fsp.readFile(p, "utf8")));
        }
    }

    const pngCache = new Map<string, DecodedPng | null>();
    const loadPng = (absPath: string): DecodedPng | null => {
        if (pngCache.has(absPath)) return pngCache.get(absPath) ?? null;
        if (!fs.existsSync(absPath)) {
            pngCache.set(absPath, null);
            return null;
        }
        try {
            const img = decodePng(fs.readFileSync(absPath));
            pngCache.set(absPath, img);
            return img;
        } catch {
            pngCache.set(absPath, null);
            return null;
        }
    };

    // Merge baseline A/B captures with all experimental variant captures per engine
    const mergedEngines = baseEngines.map((base) => {
        const extraCaps = opts.variantResults
            .filter((r) => r.engine === base.engine)
            .flatMap((r) => r.captures);
        return {
            engine: base.engine,
            env: base.env,
            geometry: base.geometry,
            captures: [...base.captures, ...extraCaps],
        };
    });

    // Helper that resolves snap files from either current run's snapDir or baseline's snapDir
    const baseSnapDir = path.join(opts.baselineDir, "web", "snaps");
    const baseWebDir = path.join(opts.baselineDir, "web");
    const loadSmartPng = (absPath: string): DecodedPng | null => {
        const direct = loadPng(absPath);
        if (direct) return direct;
        if (absPath.startsWith(snapDir)) {
            const rel = path.relative(snapDir, absPath);
            return loadPng(path.join(baseSnapDir, rel));
        }
        if (absPath.startsWith(webDir)) {
            const rel = path.relative(webDir, absPath);
            return loadPng(path.join(baseWebDir, rel));
        }
        return null;
    };

    const opticalAnalysis = analyzeOpticalBaseline({
        webDir,
        snapDir,
        nativeManifest: baselineManifest.engines?.native ?? null,
        engineResults: mergedEngines,
        loadPng: loadSmartPng,
    });

    // 1. Verify e-identity vs formal a-35 bit-for-bit parity
    const identityParityMae: Record<string, number | null> = {};
    for (const eng of mergedEngines) {
        const aCap = eng.captures.find(
            (c) =>
                c.viewportId === "wide" &&
                c.sceneId === "stress-grid-light" &&
                c.sampleId === "a-35",
        );
        const eCap = eng.captures.find(
            (c) =>
                c.viewportId === "wide" &&
                c.sceneId === "stress-grid-light" &&
                c.sampleId === "e-identity",
        );
        if (aCap && eCap) {
            const aImg = loadSmartPng(path.join(snapDir, aCap.backdropImage));
            const eImg = loadSmartPng(path.join(snapDir, eCap.backdropImage));
            identityParityMae[eng.engine] =
                aImg && eImg
                    ? computeImageRegionMae(
                          aImg,
                          eImg,
                          0,
                          0,
                          aImg.width,
                          aImg.height,
                          2,
                      )
                    : null;
        }
    }

    // 2. Multi-height (30, 32, 44, 64, 92px) refraction + 0.25px sub-pixel stepping check
    const rawRamp = loadSmartPng(path.join(webDir, "optics-ramp.png"));
    const multiHeightByEngine: OpticsSweepReportData["multiHeightByEngine"] =
        {};
    for (const vr of opts.variantResults) {
        if (!rawRamp || vr.multiHeightCaptures.length === 0) continue;
        const dpr = vr.env.dpr;
        const heightsOut: MultiHeightSummary["heights"] = {};
        const step0 = vr.multiHeightCaptures[0];
        const img0 = loadSmartPng(path.join(snapDir, step0.image));
        if (!img0) continue;

        for (const pill of step0.pills) {
            const isDock = pill.id === "h-92";
            const xStart = isDock ? 545 : pill.x + pill.radius + 4;
            const xEnd = isDock ? 635 : pill.x + pill.w - pill.radius - 4;
            const prof0 = measureSingleLineRefraction(
                img0,
                rawRamp,
                pill,
                dpr,
                "top",
                xStart,
                xEnd,
                isDock ? "cyan" : "red",
                20,
            );
            const at4_25 =
                prof0.rows.find((r) => Math.abs(r.withinCss - 4.25) <= 0.3)
                    ?.displacementCss ?? null;

            // Measure sub-pixel displacement jitter across dy = 0, 0.25, 0.5, 0.75 at within = 1.25px
            const d125s: number[] = [];
            for (const step of vr.multiHeightCaptures) {
                const sImg = loadSmartPng(path.join(snapDir, step.image));
                const sPill = step.pills.find((p) => p.id === pill.id);
                if (!sImg || !sPill) continue;
                const sp = measureSingleLineRefraction(
                    sImg,
                    rawRamp,
                    sPill,
                    dpr,
                    "top",
                    xStart,
                    xEnd,
                    isDock ? "cyan" : "red",
                    20,
                );
                if (sp.at1_25Css !== null) d125s.push(sp.at1_25Css);
            }
            const jitter =
                d125s.length >= 2
                    ? round2(Math.max(...d125s) - Math.min(...d125s))
                    : null;

            heightsOut[pill.id] = {
                heightCss: pill.h,
                at1_25Css: prof0.at1_25Css,
                at4_25Css: at4_25,
                monotonic: prof0.monotonicNonIncreasing,
                subpixelMaxDispJitterCss: jitter,
            };
        }
        if (!multiHeightByEngine[vr.engine]) {
            multiHeightByEngine[vr.engine] = {};
        }
        multiHeightByEngine[vr.engine][vr.variantId] = { heights: heightsOut };
    }

    // 3. Contrast non-regression check across all 6 real wallpapers + 3 stress charts (fixed-mask WCAG)
    const contrastChecks: VariantContrastCheckSummary[] = [];
    for (const eng of mergedEngines) {
        const sampleIds = ["a-35", ...opts.variants.map((v) => v.id)];
        for (const sid of sampleIds) {
            const caps = eng.captures.filter(
                (c) =>
                    c.sampleId === sid &&
                    (c.sceneKind === "wallpaper" || c.sceneKind === "stress"),
            );
            if (caps.length === 0) continue;
            let nonKbdWorst: number | null = null;
            let nonKbdAllPass = true;
            let kbdDarkWorst: number | null = null;
            let wpFails = 0;
            let stFails = 0;

            for (const cap of caps) {
                const geom = eng.geometry[cap.viewportId];
                const fullImg = loadSmartPng(path.join(snapDir, cap.fullImage));
                const backImg = loadSmartPng(
                    path.join(snapDir, cap.backdropImage),
                );
                const maskImg = loadSmartPng(path.join(snapDir, cap.maskImage));
                if (!geom || !fullImg || !backImg || !maskImg) continue;
                const avatarExcl = geom.elements.filter(
                    (e) => e.role === "avatar",
                );
                for (const el of geom.elements) {
                    if (el.role === "avatar") continue;
                    const pill = geom.pills.find((p) => p.id === el.pillId);
                    if (!pill) continue;
                    const res = measureElementContrastFromImages({
                        fullImg,
                        backdropImg: backImg,
                        maskImg,
                        element: el,
                        pill,
                        dpr: eng.env.dpr,
                        excludeRects: avatarExcl.filter(
                            (a) => a.pillId === el.pillId,
                        ),
                    });
                    if (!res.comparable) continue;
                    if (!res.pass) {
                        if (cap.sceneKind === "wallpaper") wpFails += 1;
                        else stFails += 1;
                    }
                    if (cap.sceneKind === "wallpaper") {
                        if (el.id === "search-shortcut") {
                            if (
                                cap.appearance === "dark" &&
                                (kbdDarkWorst === null ||
                                    res.effectiveContrast < kbdDarkWorst)
                            ) {
                                kbdDarkWorst = res.effectiveContrast;
                            }
                        } else {
                            if (!res.pass) nonKbdAllPass = false;
                            if (
                                nonKbdWorst === null ||
                                res.effectiveContrast < nonKbdWorst
                            ) {
                                nonKbdWorst = res.effectiveContrast;
                            }
                        }
                    }
                }
            }
            contrastChecks.push({
                engine: eng.engine,
                variantId: sid,
                wallpaperNonKbdWorst: nonKbdWorst,
                wallpaperNonKbdAllPass: nonKbdAllPass,
                wallpaperKbdDarkWorst: kbdDarkWorst,
                wallpaperFailCount: wpFails,
                stressFailCount: stFails,
            });
        }
    }

    // 4. Generate exact 1:1 visual comparison crops & slider 0/20/35/60/100 crops
    const visualCrops: Record<string, string> = {};
    const showcaseScenes = [
        "stress-grid-light",
        "optics-ramp-light",
        "optics-unseen-light",
        "forest-dark",
        "coast-light",
    ];
    const wkMerged =
        mergedEngines.find((e) => e.engine === "wkwebview") ?? mergedEngines[0];
    if (wkMerged) {
        const dpr = wkMerged.env.dpr;
        const wideGeom = wkMerged.geometry.wide;
        const leftPill = wideGeom.pills.find((p) => p.id === "topbar-left");
        const dockPill = wideGeom.pills.find((p) => p.id === "dock");
        const allVisIds = [
            "native-clear",
            "a-35",
            "b-clear",
            ...opts.variants.map((v) => v.id),
        ];

        for (const scId of showcaseScenes) {
            for (const sid of allVisIds) {
                let img: DecodedPng | null = null;
                if (sid === "native-clear") {
                    img = loadSmartPng(
                        path.join(
                            webDir,
                            "native",
                            `srgb-native-wide-${scId}-clear.png`,
                        ),
                    );
                } else {
                    const cap = wkMerged.captures.find(
                        (c) =>
                            c.viewportId === "wide" &&
                            c.sceneId === scId &&
                            c.sampleId === sid,
                    );
                    if (cap) {
                        img = loadSmartPng(
                            path.join(snapDir, cap.backdropImage),
                        );
                    }
                }
                if (!img) continue;
                for (const pill of [leftPill, dockPill]) {
                    if (!pill) continue;
                    const pad = 10 * dpr;
                    const cropped = cropPng(
                        img,
                        Math.max(0, Math.round(pill.x * dpr - pad)),
                        Math.max(0, Math.round(pill.y * dpr - pad)),
                        Math.round(pill.w * dpr + pad * 2),
                        Math.round(pill.h * dpr + pad * 2),
                    );
                    const rel = `crops/vis-${scId}-${sid.replace(/[^a-z0-9-]/gi, "_")}-${pill.id}.png`;
                    await fsp.writeFile(
                        path.join(webDir, rel),
                        encodePng(cropped),
                    );
                    visualCrops[`${scId}|${sid}|${pill.id}`] = rel;
                }
            }
        }
    }

    const sliderCrops: OpticsSweepReportData["sliderCrops"] = [];
    for (const vr of opts.variantResults) {
        const wideGeom = vr.geometry.wide;
        const leftPill = wideGeom?.pills.find((p) => p.id === "topbar-left");
        const dockPill = wideGeom?.pills.find((p) => p.id === "dock");
        if (!leftPill || !dockPill) continue;
        const dpr = vr.env.dpr;
        for (const sc of vr.sliderCaptures) {
            const fullImg = loadSmartPng(path.join(snapDir, sc.fullImage));
            if (!fullImg) continue;
            const pad = 8 * dpr;
            const topCrop = cropPng(
                fullImg,
                Math.max(0, Math.round(leftPill.x * dpr - pad)),
                Math.max(0, Math.round(leftPill.y * dpr - pad)),
                Math.round(leftPill.w * dpr + pad * 2),
                Math.round(leftPill.h * dpr + pad * 2),
            );
            const dockCrop = cropPng(
                fullImg,
                Math.max(0, Math.round(dockPill.x * dpr - pad)),
                Math.max(0, Math.round(dockPill.y * dpr - pad)),
                Math.round(dockPill.w * dpr + pad * 2),
                Math.round(dockPill.h * dpr + pad * 2),
            );
            const slug = vr.variantId.replace(/[^a-z0-9-]/gi, "_");
            const topRel = `crops/slider-${vr.engine}-${slug}-${sc.sceneId}-i${sc.intensity}-top.png`;
            const dockRel = `crops/slider-${vr.engine}-${slug}-${sc.sceneId}-i${sc.intensity}-dock.png`;
            await fsp.writeFile(path.join(webDir, topRel), encodePng(topCrop));
            await fsp.writeFile(
                path.join(webDir, dockRel),
                encodePng(dockCrop),
            );
            sliderCrops.push({
                engine: vr.engine,
                variantId: vr.variantId,
                sceneId: sc.sceneId,
                intensity: sc.intensity,
                topbarCrop: topRel,
                dockCrop: dockRel,
            });
        }
    }

    const fullAudits = opts.variantResults
        .filter((r) => r.fullAudit !== null)
        .map((r) => ({
            engine: r.engine,
            variantId: r.variantId,
            audit: r.fullAudit!,
        }));

    const benchmarks = opts.variantResults
        .filter((r) => r.benchmark !== null)
        .map((r) => ({
            engine: r.engine,
            variantId: r.variantId,
            benchmark: r.benchmark!,
            syncReadPixels: r.syncReadPixels,
        }));

    const report: OpticsSweepReportData = {
        runId: path.basename(outDir),
        createdAt: new Date().toISOString(),
        baselineDir: opts.baselineDir,
        system: opts.system,
        variants: opts.variants,
        identityParityMae,
        opticalAnalysis,
        multiHeightByEngine,
        contrastChecks,
        fullAudits,
        benchmarks,
        visualCrops,
        sliderCrops,
    };

    await fsp.writeFile(
        path.join(outDir, "optics-sweep-report.json"),
        JSON.stringify(report, null, 2),
    );
    await fsp.writeFile(
        path.join(webDir, "optics-sweep.html"),
        renderOpticsSweepHtml(report),
    );
    return report;
}

function renderOpticsSweepHtml(r: OpticsSweepReportData): string {
    const fmt = (v: number | null | undefined) =>
        v === null || v === undefined ? "-" : String(v);

    const zonedRows = r.opticalAnalysis.zonedSummaries
        .filter((z) => z.viewportId === "wide" || z.sceneGroup === "wallpaper")
        .flatMap((z) =>
            Object.entries(z.bySample).map(
                ([sid, v]) => `<tr>
                    <td>${esc(z.engine)}</td>
                    <td>${esc(z.viewportId)}</td>
                    <td>${esc(z.sceneGroup)}</td>
                    <td><strong>${esc(sid)}</strong></td>
                    <td>${fmt(v.topbar.outer_0_1)} / ${fmt(v.dock.outer_0_1)}</td>
                    <td>${fmt(v.topbar.inner_0_1)} / ${fmt(v.dock.inner_0_1)}</td>
                    <td>${fmt(v.topbar.inner_1_4)} / ${fmt(v.dock.inner_1_4)}</td>
                    <td>${fmt(v.topbar.inner_4_mid)} / ${fmt(v.dock.inner_4_mid)}</td>
                    <td>${fmt(v.topbar.center)} / ${fmt(v.dock.center)}</td>
                    <td><strong>${fmt(v.topbar.inside_all)} / ${fmt(v.dock.inside_all)}</strong></td>
                    <td><strong>${fmt(v.dock.corners)}</strong></td>
                    <td>${fmt(v.dock.centerBiasMean)}</td>
                </tr>`,
            ),
        )
        .join("");

    const metRows = r.opticalAnalysis.metrologyByEngine
        .flatMap((m) => {
            const ids = [
                ...new Set([
                    ...Object.keys(m.refractionGridWide.topbarTop),
                    ...Object.keys(m.stepTransitionWide.topbar),
                ]),
            ];
            return ids.map((sid) => {
                const gt = m.refractionGridWide.topbarTop[sid];
                const gd = m.refractionGridWide.dockTop[sid];
                const st = m.refractionSingleLineWide.topbarTop[sid];
                const sd = m.refractionSingleLineWide.dockTop[sid];
                const swT = m.stepTransitionWide.topbar[sid];
                const swD = m.stepTransitionWide.dock[sid];
                const elT = m.edgeLightingWide.topbarOverBlack[sid];
                const elD = m.edgeLightingWide.dockOverWhite[sid];
                const tp = m.tonePatchesWide[sid];
                return `<tr>
                    <td>${esc(m.engine)}</td>
                    <td><strong>${esc(sid)}</strong></td>
                    <td>网格 ${fmt(gt?.at1_25Css)} (1-4误差 ${fmt(gt?.mae1to4VsNativeCss)}) / 单线 ${fmt(st?.at1_25Css)}</td>
                    <td>网格 ${fmt(gd?.at1_25Css)} / ${fmt(gd?.at8_25Css)} (1-4误差 ${fmt(gd?.mae1to4VsNativeCss)}) · 单线 ${fmt(sd?.at1_25Css)} / ${fmt(sd?.at8_25Css)}</td>
                    <td>顶栏 ${fmt(swT?.width10to90Css)}px / Dock ${fmt(swD?.width10to90Css)}px (黑端 ${fmt(swD?.darkPlateauGray)})</td>
                    <td>顶栏内 ${fmt(elT?.topInnerPx0Gray)}/${fmt(elT?.topInnerPx1Gray)} · Dock外 ${fmt(elD?.rightOuterPx0Gray)}</td>
                    <td>灰 ${fmt(tp?.meanGrayMae)} / 彩 ${fmt(tp?.meanColorMae)}</td>
                </tr>`;
            });
        })
        .join("");

    const contrastRows = r.contrastChecks
        .map(
            (c) => `<tr>
                <td>${esc(c.engine)}</td>
                <td><strong>${esc(c.variantId)}</strong></td>
                <td class="${c.wallpaperNonKbdAllPass ? "pass" : "fail"}">${c.wallpaperNonKbdAllPass ? "全达标" : "有失败"} (最差 ${fmt(c.wallpaperNonKbdWorst)}:1)</td>
                <td>${fmt(c.wallpaperKbdDarkWorst)}:1 (已知 ⌘K 单列)</td>
                <td>${c.wallpaperFailCount} / ${c.stressFailCount}</td>
            </tr>`,
        )
        .join("");

    const showcaseScenes = [
        "stress-grid-light",
        "optics-ramp-light",
        "optics-unseen-light",
        "forest-dark",
        "coast-light",
    ];
    const visIds = [
        "native-clear",
        "a-35",
        "b-clear",
        ...r.variants.map((v) => v.id),
    ];
    const visualBlocks = showcaseScenes
        .map((sc) => {
            const headers = visIds.map((id) => `<th>${esc(id)}</th>`).join("");
            const row = (pillId: string, title: string) =>
                `<tr><td><strong>${title}</strong></td>${visIds
                    .map((id) => {
                        const rel = r.visualCrops[`${sc}|${id}|${pillId}`];
                        return `<td>${rel ? `<img class="crop" src="./${esc(rel)}" alt="${esc(id)}" />` : "-"}</td>`;
                    })
                    .join("")}</tr>`;
            return `<details open><summary><strong>${esc(sc)}（1:1 宽屏无前景光学底板对照）</strong></summary>
                <table><thead><tr><th>区域</th>${headers}</tr></thead>
                <tbody>${row("topbar-left", "顶栏左")}${row("dock", "Dock")}</tbody></table></details>`;
        })
        .join("");

    const perfRows = r.benchmarks
        .flatMap((b) =>
            b.benchmark.tracks.map(
                (t, idx) => `<tr>
                    <td>${esc(b.engine)}</td>
                    <td><strong>${esc(b.variantId)}</strong></td>
                    <td>${idx === 0 ? `${b.benchmark.coldStartMedianMs} ms` : ""}</td>
                    <td>${esc(t.track)}</td>
                    <td>${t.rafMedianMs} / ${t.rafP95Ms} ms (jank&gt;20ms: ${t.jankOver20ms})</td>
                    <td>${t.mainScriptMedianMs} / ${t.mainScriptP95Ms} ms</td>
                    <td>${t.drawCallsTotal} draws (CPU ${fmt(t.drawCpuMedianMs)}ms, realloc=${t.canvasReallocs}, tex=${t.texUploads})</td>
                    <td>${idx === 0 ? `${b.benchmark.idle2sDraws} draws` : ""}</td>
                    <td>${idx === 0 && b.syncReadPixels ? `${b.syncReadPixels.medianMs} / ${b.syncReadPixels.p95Ms} ms` : ""}</td>
                </tr>`,
            ),
        )
        .join("");

    const auditRows = r.fullAudits
        .map(
            ({ engine, variantId, audit: a }) => `<tr>
                <td>${esc(engine)}</td>
                <td><strong>${esc(variantId)}</strong></td>
                <td>1/3/6=${a.dockSlot1Count}/${a.dockSlot3Count}/${a.dockSlot6Count}, cancel=${a.dockDragCancelRecovered}</td>
                <td>webgl=${a.settingsPreviewWebglActive}, canvas=${a.settingsPreviewCanvasCount}, maxDesk=${a.maxDesktopCanvasCount}</td>
                <td>${a.lightDarkSwitchVerified} / RT:${a.reduceTransparencyFallbackVerified} / HC:${a.highContrastFallbackVerified} / RM0:${a.reduceMotionZeroIdleDraws}</td>
                <td>noWebGL:${a.noWebglFallbackVerified} / ctxRestore:${a.contextLossRestoreVerified} / zeroLeak:${a.teardownZeroLeak}</td>
            </tr>`,
        )
        .join("");

    return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8" />
<link rel="icon" href="data:," />
<title>S1 光学改进单因素与组合实验报告 — ${esc(r.runId)}</title>
<style>
  body { margin: 0; padding: 24px 28px 60px; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif; background: #111419; color: #e8ecf2; line-height: 1.5; }
  h1, h2, h3 { margin: 20px 0 10px; }
  h2 { border-bottom: 1px solid #2a313d; padding-bottom: 6px; font-size: 17px; }
  .notice { background: #1b222c; border: 1px solid #304156; border-radius: 10px; padding: 12px 16px; margin: 12px 0; font-size: 13px; }
  table { width: 100%; border-collapse: collapse; margin: 10px 0 18px; font-size: 12px; }
  th, td { border: 1px solid #2a313d; padding: 6px 8px; text-align: left; vertical-align: top; }
  th { background: #1a2029; color: #b9c4d4; }
  .pass { color: #4cd964; }
  .fail { color: #ff6961; }
  .crop { display: block; max-width: 260px; height: auto; border-radius: 5px; border: 1px solid #323b4a; }
  details { background: #161a21; border: 1px solid #28303d; border-radius: 8px; padding: 8px 12px; margin: 8px 0; }
  summary { cursor: pointer; font-size: 13px; }
  a { color: #5ac8fa; }
</style>
</head>
<body>
  <h1>S1 光学改进单因素与组合实验报告（${esc(r.runId)}）</h1>
  <div class="notice">
    <strong>对照声明：</strong>全部实验版本仅在构建期对正式 <code>liquidGlassCore.ts</code> 内存注入最小精确差异，未修改任何产品代码；保持默认强度 35、文字与控件不变。
    无差异对照组 <code>e-identity</code> vs A 像素差 MAE：<code>${esc(JSON.stringify(r.identityParityMae))}</code> ·
    <a href="./index.html?mode=preview">打开一屏原尺寸盲选预览页 →</a>
  </div>

  <h2>一、独立物理量测（宽屏直边折射位移 / 10–90% 阶跃过渡 / 边光 / 灰阶与彩色块）</h2>
  <table>
    <thead><tr><th>引擎</th><th>样本</th><th>32px 顶栏 1.25px 位移</th><th>92px Dock 1.25 / 8.25px 位移</th><th>黑白阶跃过渡宽与黑端</th><th>亮边与外暗线灰度</th><th>optics-ramp 色块误差</th></tr></thead>
    <tbody>${metRows}</tbody>
  </table>

  <h2>二、按引擎与 SDF 距离分区 MAE（对比 macOS 27.2.1 原生 Clear，0–255 色阶）</h2>
  <table>
    <thead><tr><th>引擎</th><th>视口</th><th>场景组</th><th>样本</th><th>外 0–1</th><th>内 0–1</th><th>内 1–4</th><th>内 4–中</th><th>中央</th><th>整个轮廓内</th><th>Dock 四角</th><th>Dock 中央偏差</th></tr></thead>
    <tbody>${zonedRows}</tbody>
  </table>

  <h2>三、前景文字可读性不退步核查（原字号与字色不变，已知深色 ⌘K 单列）</h2>
  <table>
    <thead><tr><th>引擎</th><th>样本</th><th>真实 6 套壁纸主文字与图标</th><th>深色 ⌘K 最差对比度（单列）</th><th>壁纸 / 压力图不达标项数</th></tr></thead>
    <tbody>${contrastRows}</tbody>
  </table>

  <h2>四、1:1 原尺寸底板并排对照（原生 C / 正式 A / LiquidUI B / 候选 E）</h2>
  ${visualBlocks}

  ${perfRows ? `<h2>五、双引擎性能回归与同步 readPixels 辅助耗时（分列口径）</h2><table><thead><tr><th>引擎</th><th>样本</th><th>重挂中位</th><th>轨迹</th><th>rAF 中位/P95</th><th>主线程脚本 中位/P95</th><th>WebGL 提交与重分配</th><th>静止 2s</th><th>同步 readPixels 辅助 中位/P95</th></tr></thead><tbody>${perfRows}</tbody></table>` : ""}
  ${auditRows ? `<h2>六、Stage 3 全项边界与无障碍验收（Dock 1/3/6、拖动取消、设置预览、真增强对比度、上下文恢复）</h2><table><thead><tr><th>引擎</th><th>样本</th><th>Dock 档位与拖动取消</th><th>上下文上限与设置预览</th><th>主题与无障碍回退</th><th>无 WebGL / 上下文恢复 / 零泄漏</th></tr></thead><tbody>${auditRows}</tbody></table>` : ""}
</body>
</html>`;
}
