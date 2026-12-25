export const CHAT_IMAGE_MAX_SIDE = 2048;
export const CHAT_IMAGE_COMPRESS_THRESHOLD_BYTES = Math.floor(
    1.5 * 1024 * 1024,
);
export const CHAT_IMAGE_JPEG_QUALITY = 0.85;

const COMPRESSIBLE_MIME_TYPES = new Set([
    "image/png",
    "image/jpeg",
    "image/webp",
]);

const COMPRESSIBLE_EXT_PATTERN = /\.(?:png|jpe?g|webp)$/i;
const GIF_EXT_PATTERN = /\.gif$/i;
const VIDEO_MIME_TYPES = new Set([
    "video/mp4",
    "video/webm",
    "video/quicktime",
]);
const VIDEO_EXT_PATTERN = /\.(?:mp4|m4v|webm|mov)$/i;

export interface ImageLikeFile {
    readonly name: string;
    readonly type: string;
    readonly size: number;
}

export interface PreparedChatImage {
    blob: Blob;
    filename: string;
    compressed: boolean;
}

export interface ImageCompressDeps {
    decodeImage: (file: File) => Promise<{
        width: number;
        height: number;
        drawToCanvas: (
            ctx: CanvasRenderingContext2D,
            width: number,
            height: number,
        ) => void;
        release: () => void;
    }>;
    createCanvas: (width: number, height: number) => HTMLCanvasElement;
}

export function isGifFile(file: ImageLikeFile): boolean {
    const mime = file.type.trim().toLowerCase();
    if (mime === "image/gif") return true;
    return mime === "" && GIF_EXT_PATTERN.test(file.name);
}

export function isCompressibleRasterImage(file: ImageLikeFile): boolean {
    if (isGifFile(file)) return false;
    const mime = file.type.trim().toLowerCase();
    if (mime) return COMPRESSIBLE_MIME_TYPES.has(mime);
    return COMPRESSIBLE_EXT_PATTERN.test(file.name);
}

export function isChatImageCandidate(file: ImageLikeFile): boolean {
    return isGifFile(file) || isCompressibleRasterImage(file);
}

export function isChatVideoCandidate(file: ImageLikeFile): boolean {
    const mime = file.type.trim().toLowerCase();
    if (mime && mime !== "application/octet-stream") {
        return VIDEO_MIME_TYPES.has(mime);
    }
    return VIDEO_EXT_PATTERN.test(file.name);
}

export function shouldCompressChatImage(
    file: ImageLikeFile,
    width: number,
    height: number,
): boolean {
    if (!isCompressibleRasterImage(file)) return false;
    if (
        !Number.isFinite(width) ||
        !Number.isFinite(height) ||
        width <= 0 ||
        height <= 0
    ) {
        return false;
    }
    return (
        Math.max(width, height) > CHAT_IMAGE_MAX_SIDE ||
        file.size > CHAT_IMAGE_COMPRESS_THRESHOLD_BYTES
    );
}

export function computeScaledDimensions(
    width: number,
    height: number,
    maxSide = CHAT_IMAGE_MAX_SIDE,
): { width: number; height: number } {
    const longest = Math.max(width, height);
    if (longest <= maxSide || longest <= 0) {
        return {
            width: Math.max(1, Math.round(width)),
            height: Math.max(1, Math.round(height)),
        };
    }
    const scale = maxSide / longest;
    return {
        width: Math.max(1, Math.round(width * scale)),
        height: Math.max(1, Math.round(height * scale)),
    };
}

export function replaceImageExtensionToJpg(filename: string): string {
    const trimmed = filename.trim() || "image.jpg";
    if (/\.[a-z0-9]+$/i.test(trimmed)) {
        return trimmed.replace(/\.[a-z0-9]+$/i, ".jpg");
    }
    return `${trimmed}.jpg`;
}

async function decodeImageInBrowser(file: File): Promise<{
    width: number;
    height: number;
    drawToCanvas: (
        ctx: CanvasRenderingContext2D,
        width: number,
        height: number,
    ) => void;
    release: () => void;
}> {
    if (typeof createImageBitmap === "function") {
        const bitmap = await createImageBitmap(file);
        return {
            width: bitmap.width,
            height: bitmap.height,
            drawToCanvas: (ctx, width, height) => {
                ctx.drawImage(bitmap, 0, 0, width, height);
            },
            release: () => {
                bitmap.close();
            },
        };
    }
    const objectUrl = URL.createObjectURL(file);
    try {
        const img = await new Promise<HTMLImageElement>((resolve, reject) => {
            const element = new Image();
            element.onload = () => resolve(element);
            element.onerror = () => reject(new Error("无法解码图片"));
            element.src = objectUrl;
        });
        return {
            width: img.naturalWidth || img.width,
            height: img.naturalHeight || img.height,
            drawToCanvas: (ctx, width, height) => {
                ctx.drawImage(img, 0, 0, width, height);
            },
            release: () => {
                URL.revokeObjectURL(objectUrl);
            },
        };
    } catch (error) {
        URL.revokeObjectURL(objectUrl);
        throw error;
    }
}

function createBrowserCanvas(width: number, height: number): HTMLCanvasElement {
    const canvas = document.createElement("canvas");
    canvas.width = width;
    canvas.height = height;
    return canvas;
}

function canvasToJpegBlob(
    canvas: HTMLCanvasElement,
    quality: number,
): Promise<Blob | null> {
    return new Promise((resolve) => {
        if (typeof canvas.toBlob !== "function") {
            resolve(null);
            return;
        }
        canvas.toBlob((blob) => resolve(blob), "image/jpeg", quality);
    });
}

/**
 * 仅用于聊天图片上传前的轻量前端缩放：
 * 对 PNG/JPEG/WebP 超过长边 2048px 或大小 1.5 MiB 时等比缩放到长边 <= 2048px，
 * 先铺白底（防止 PNG 透明通道变黑）并全端统一重编码为 JPEG 0.85；
 * GIF 原样保留；编码后反而变大或出错则回退原文件交由服务端硬限校验。
 */
export async function prepareChatImageForUpload(
    file: File,
    deps?: Partial<ImageCompressDeps>,
): Promise<PreparedChatImage> {
    if (!isCompressibleRasterImage(file)) {
        return { blob: file, filename: file.name, compressed: false };
    }
    const decodeImage = deps?.decodeImage ?? decodeImageInBrowser;
    const createCanvas = deps?.createCanvas ?? createBrowserCanvas;
    let decoded: Awaited<ReturnType<typeof decodeImageInBrowser>> | null = null;
    try {
        decoded = await decodeImage(file);
        if (!shouldCompressChatImage(file, decoded.width, decoded.height)) {
            return { blob: file, filename: file.name, compressed: false };
        }
        const target = computeScaledDimensions(
            decoded.width,
            decoded.height,
            CHAT_IMAGE_MAX_SIDE,
        );
        const canvas = createCanvas(target.width, target.height);
        const ctx = canvas.getContext("2d");
        if (!ctx) {
            return { blob: file, filename: file.name, compressed: false };
        }
        // 透明通道 PNG 转 JPEG 前先铺白底，避免透明区域变黑。
        ctx.fillStyle = "#ffffff";
        ctx.fillRect(0, 0, target.width, target.height);
        decoded.drawToCanvas(ctx, target.width, target.height);
        const encoded = await canvasToJpegBlob(canvas, CHAT_IMAGE_JPEG_QUALITY);
        if (!encoded || encoded.size <= 0 || encoded.size >= file.size) {
            return { blob: file, filename: file.name, compressed: false };
        }
        return {
            blob: encoded,
            filename: replaceImageExtensionToJpg(file.name),
            compressed: true,
        };
    } catch {
        return { blob: file, filename: file.name, compressed: false };
    } finally {
        decoded?.release();
    }
}
