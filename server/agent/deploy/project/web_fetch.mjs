import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { connect as netConnect } from "node:net";
import { checkServerIdentity, connect as tlsConnect } from "node:tls";
import { pathToFileURL } from "node:url";
import { createBrotliDecompress, createGunzip, createInflate } from "node:zlib";
import {
    ALLOWED_SCHEMES,
    parseAllowedPorts,
    resolvePublicTarget,
} from "../browser/net_guard.mjs";

export const MAX_RAW_BYTES = 2 * 1024 * 1024;
export const DEFAULT_MAX_OUTPUT_BYTES = 32 * 1024;
export const MAX_REDIRECTS = 5;
export const DEFAULT_TIMEOUT_MS = 15_000;
const MAX_URL_BYTES = 4096;
const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);

const NAMED_ENTITIES = {
    amp: "&",
    lt: "<",
    gt: ">",
    quot: '"',
    apos: "'",
    nbsp: " ",
    mdash: "—",
    ndash: "–",
    hellip: "…",
    copy: "©",
    reg: "®",
    trade: "™",
    laquo: "«",
    raquo: "»",
};

export function decodeHtmlEntities(input) {
    return String(input ?? "").replace(/&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z]+);/g, (match, token) => {
        if (token.startsWith("#x") || token.startsWith("#X")) {
            const code = Number.parseInt(token.slice(2), 16);
            if (Number.isFinite(code) && code > 0 && code <= 0x10ffff) {
                return String.fromCodePoint(code);
            }
            return match;
        }
        if (token.startsWith("#")) {
            const code = Number.parseInt(token.slice(1), 10);
            if (Number.isFinite(code) && code > 0 && code <= 0x10ffff) {
                return String.fromCodePoint(code);
            }
            return match;
        }
        const named = NAMED_ENTITIES[token.toLowerCase()];
        return named !== undefined ? named : match;
    });
}

function resolveHttpHref(rawHref, baseUrl) {
    const trimmed = decodeHtmlEntities(rawHref).trim();
    if (!trimmed || trimmed.startsWith("#")) return null;
    try {
        const resolved = new URL(trimmed, baseUrl);
        if (ALLOWED_SCHEMES.has(resolved.protocol)) {
            return resolved.toString();
        }
    } catch {
        // ignore invalid href
    }
    return null;
}

export function extractHtmlTitle(html) {
    const match = String(html ?? "").match(/<title\b[^>]*>([\s\S]*?)<\/title>/i);
    if (!match) return "";
    return decodeHtmlEntities(match[1]).replace(/\s+/g, " ").trim().slice(0, 256);
}

export function htmlToMarkdown(rawHtml, baseUrl) {
    let html = String(rawHtml ?? "");
    html = html
        .replace(/<!--[\s\S]*?-->/g, "")
        .replace(/<(script|style|svg|noscript|template|iframe|canvas|object|embed)\b[^>]*>[\s\S]*?<\/\1>/gi, "")
        .replace(/<(meta|link|base|source|track|wbr)\b[^>]*\/?>/gi, "");

    const bodyMatch = html.match(/<body\b[^>]*>([\s\S]*?)<\/body>/i);
    if (bodyMatch) html = bodyMatch[1];

    const codeBlocks = [];
    html = html.replace(/<pre\b[^>]*>([\s\S]*?)<\/pre>/gi, (_m, inner) => {
        const text = decodeHtmlEntities(inner.replace(/<[^>]+>/g, "")).replace(/\r\n?/g, "\n").trim();
        const token = `@@SKYNET_CODE_BLOCK_${codeBlocks.length}@@`;
        codeBlocks.push(`\n\`\`\`\n${text}\n\`\`\`\n`);
        return token;
    });

    html = html.replace(/<code\b[^>]*>([\s\S]*?)<\/code>/gi, (_m, inner) => {
        const text = decodeHtmlEntities(inner.replace(/<[^>]+>/g, "")).replace(/\s+/g, " ").trim();
        return text ? `\`${text}\`` : "";
    });

    html = html.replace(/<h([1-6])\b[^>]*>([\s\S]*?)<\/h\1>/gi, (_m, level, inner) => {
        const text = decodeHtmlEntities(inner.replace(/<[^>]+>/g, "")).replace(/\s+/g, " ").trim();
        if (!text) return "\n";
        return `\n\n${"#".repeat(Number(level))} ${text}\n\n`;
    });

    html = html.replace(
        /<a\b[^>]*\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))[^>]*>([\s\S]*?)<\/a>/gi,
        (_m, d, s, u, inner) => {
            const label = decodeHtmlEntities(inner.replace(/<[^>]+>/g, "")).replace(/\s+/g, " ").trim();
            const href = resolveHttpHref(d ?? s ?? u ?? "", baseUrl);
            if (!label) return href ? href : "";
            if (!href) return label;
            return `[${label}](${href})`;
        },
    );

    html = html.replace(/<blockquote\b[^>]*>([\s\S]*?)<\/blockquote>/gi, (_m, inner) => {
        const text = decodeHtmlEntities(inner.replace(/<[^>]+>/g, ""))
            .split(/\r?\n/)
            .map((line) => line.trim())
            .filter(Boolean)
            .map((line) => `> ${line}`)
            .join("\n");
        return text ? `\n\n${text}\n\n` : "\n";
    });

    html = html
        .replace(/<li\b[^>]*>/gi, "\n- ")
        .replace(/<\/li>/gi, "")
        .replace(/<br\s*\/?>/gi, "\n")
        .replace(/<hr\s*\/?>/gi, "\n\n---\n\n")
        .replace(/<\/(p|div|section|article|main|aside|header|footer|nav|ul|ol|table|tr|dl|dt|dd|figure|figcaption)>/gi, "\n")
        .replace(/<(td|th)\b[^>]*>/gi, " | ")
        .replace(/<\/(td|th)>/gi, "")
        .replace(/<[^>]+>/g, "");

    let text = decodeHtmlEntities(html)
        .replace(/\r\n?/g, "\n")
        .replace(/[ \t\f\v]+/g, " ")
        .replace(/ *\n */g, "\n")
        .replace(/\n{3,}/g, "\n\n")
        .trim();

    for (let i = 0; i < codeBlocks.length; i += 1) {
        text = text.replace(`@@SKYNET_CODE_BLOCK_${i}@@`, codeBlocks[i]);
    }
    return text.replace(/\n{3,}/g, "\n\n").trim();
}

export function truncateUtf8Bytes(text, maxBytes) {
    const str = String(text ?? "");
    const buf = Buffer.from(str, "utf8");
    if (buf.length <= maxBytes) {
        return { text: str, truncated: false };
    }
    const marker = "\n…（网页正文已截断）";
    const markerBytes = Buffer.byteLength(marker, "utf8");
    const budget = Math.max(0, maxBytes - markerBytes);
    let end = budget;
    while (end > 0 && (buf[end] & 0xc0) === 0x80) {
        end -= 1;
    }
    return {
        text: buf.subarray(0, end).toString("utf8") + marker,
        truncated: true,
    };
}

function parseContentType(rawHeader) {
    const header = String(rawHeader ?? "").trim();
    const parts = header.split(";").map((part) => part.trim()).filter(Boolean);
    const mime = (parts[0] || "").toLowerCase();
    let charset = "utf-8";
    for (let i = 1; i < parts.length; i += 1) {
        const match = parts[i].match(/^charset\s*=\s*"?([^"\s;]+)"?$/i);
        if (match) {
            charset = match[1].toLowerCase();
            break;
        }
    }
    return { mime, charset, raw: header };
}

function isTextMime(mime) {
    if (!mime) return true;
    if (mime.startsWith("text/")) return true;
    if (mime === "application/json" || mime.endsWith("+json")) return true;
    if (mime === "application/xml" || mime.endsWith("+xml")) return true;
    if (mime === "application/xhtml+xml") return true;
    if (mime === "application/javascript" || mime === "application/ecmascript") return true;
    return false;
}

function decodeBuffer(buffer, headerCharset, isHtml) {
    let charset = headerCharset || "utf-8";
    if (isHtml && (!headerCharset || headerCharset === "utf-8")) {
        const head = buffer.subarray(0, 2048).toString("latin1");
        const metaMatch =
            head.match(/<meta\b[^>]*charset\s*=\s*["']?\s*([a-zA-Z0-9._-]+)/i) ||
            head.match(/<meta\b[^>]*content\s*=\s*["'][^"']*charset\s*=\s*([a-zA-Z0-9._-]+)/i);
        if (metaMatch) {
            charset = metaMatch[1].toLowerCase();
        }
    }
    try {
        return new TextDecoder(charset, { fatal: false }).decode(buffer);
    } catch {
        return buffer.toString("utf8");
    }
}

export function parseFetchUrl(rawUrl) {
    const text = String(rawUrl ?? "").trim();
    if (!text) throw new Error("网址不能为空");
    if (Buffer.byteLength(text, "utf8") > MAX_URL_BYTES) {
        throw new Error("网址过长");
    }
    let parsed;
    try {
        parsed = new URL(text);
    } catch {
        throw new Error(`无效的网址: ${text}`);
    }
    if (!ALLOWED_SCHEMES.has(parsed.protocol)) {
        throw new Error(`不支持的网址协议: ${parsed.protocol}`);
    }
    if (parsed.username || parsed.password) {
        throw new Error("网址不允许携带用户名或密码");
    }
    if (!parsed.hostname) {
        throw new Error("网址缺少主机名");
    }
    const port = parsed.port ? Number(parsed.port) : parsed.protocol === "https:" ? 443 : 80;
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
        throw new Error("网址端口无效");
    }
    return { parsed, port };
}

function singleHopRequest(parsed, target, remainingMs, options = {}) {
    return new Promise((resolve, reject) => {
        const isHttps = parsed.protocol === "https:";
        const requestFn = isHttps ? httpsRequest : httpRequest;
        const tcpConnect = options.connect ?? netConnect;
        const tlsConnectFn = options.tlsConnect ?? tlsConnect;

        let settled = false;
        const fail = (err) => {
            if (settled) return;
            settled = true;
            reject(err);
        };
        const finish = (value) => {
            if (settled) return;
            settled = true;
            resolve(value);
        };

        const req = requestFn(
            {
                method: "GET",
                host: target.host,
                port: target.port,
                path: `${parsed.pathname}${parsed.search}`,
                servername: isHttps ? target.servername : undefined,
                headers: {
                    Host: parsed.host,
                    "User-Agent": "SkynetAgentWebFetch/1.0",
                    Accept: "text/html, text/markdown, text/plain, application/json, application/xml;q=0.9, */*;q=0.1",
                    "Accept-Encoding": "gzip, deflate, br",
                },
                createConnection: () => {
                    const tcpSocket = tcpConnect({
                        host: target.host,
                        port: target.port,
                        family: target.family,
                    });
                    if (!isHttps) return tcpSocket;
                    const tlsOpts = {
                        socket: tcpSocket,
                        rejectUnauthorized: options.rejectUnauthorized ?? true,
                    };
                    if (target.servername) {
                        tlsOpts.servername = target.servername;
                        tlsOpts.checkServerIdentity = (_host, cert) =>
                            checkServerIdentity(target.servername, cert);
                    }
                    return tlsConnectFn(tlsOpts);
                },
            },
            (res) => {
                const status = res.statusCode ?? 0;
                const headers = res.headers ?? {};
                if (REDIRECT_STATUSES.has(status) && headers.location) {
                    res.resume();
                    finish({ redirect: true, status, location: String(headers.location) });
                    return;
                }

                const ct = parseContentType(headers["content-type"]);
                if (!isTextMime(ct.mime)) {
                    res.destroy();
                    fail(new Error(`不支持抓取非文本/二进制内容（Content-Type: ${ct.mime}）`));
                    return;
                }

                const encoding = String(headers["content-encoding"] ?? "").trim().toLowerCase();
                let wireBytes = 0;
                let decodedBytes = 0;
                const chunks = [];
                let stream = res;
                let decoder = null;

                res.on("data", (chunk) => {
                    wireBytes += chunk.length;
                    if (wireBytes > MAX_RAW_BYTES) {
                        res.destroy(new Error(`响应体超过 ${MAX_RAW_BYTES / (1024 * 1024)} MiB 上限`));
                    }
                });

                if (encoding === "gzip" || encoding === "x-gzip") {
                    decoder = createGunzip({ maxOutputLength: MAX_RAW_BYTES + 1 });
                } else if (encoding === "deflate") {
                    decoder = createInflate({ maxOutputLength: MAX_RAW_BYTES + 1 });
                } else if (encoding === "br") {
                    decoder = createBrotliDecompress({ maxOutputLength: MAX_RAW_BYTES + 1 });
                } else if (encoding && encoding !== "identity") {
                    res.destroy();
                    fail(new Error(`不支持的响应压缩编码: ${encoding}`));
                    return;
                }

                if (decoder) {
                    res.on("error", (err) => {
                        decoder.destroy(err);
                    });
                    stream = res.pipe(decoder);
                }

                stream.on("data", (chunk) => {
                    decodedBytes += chunk.length;
                    if (decodedBytes > MAX_RAW_BYTES) {
                        stream.destroy(new Error(`解压后响应体超过 ${MAX_RAW_BYTES / (1024 * 1024)} MiB 上限`));
                        return;
                    }
                    chunks.push(chunk);
                });
                stream.on("error", (err) => {
                    fail(new Error(`读取响应失败: ${err.message}`));
                });
                stream.on("end", () => {
                    finish({
                        redirect: false,
                        status,
                        contentType: ct,
                        body: Buffer.concat(chunks),
                    });
                });
            },
        );

        const timer = setTimeout(() => {
            req.destroy(new Error("网页抓取超时"));
        }, Math.max(100, remainingMs));

        req.on("error", (err) => {
            clearTimeout(timer);
            fail(err);
        });
        req.on("close", () => {
            clearTimeout(timer);
        });
        req.end();
    });
}

/**
 * 安全抓取单个公网网页：
 * - 复用 net_guard 校验公网 IP，并按已校验 IP 直连（含 TLS SNI 与证书域名校验），防御 DNS Rebinding；
 * - 最多跟随 5 跳重定向，每一跳均重新解析与校验 IP；
 * - 硬限 15s 超时、2 MiB 原始/解压响应、拒绝二进制内容，清洗 HTML 为轻量 Markdown 并截断到 maxBytes（≤ 32 KiB）。
 */
export async function fetchWebPage(rawUrl, options = {}) {
    const timeoutMs = Math.min(
        Math.max(1000, Number(options.timeoutMs ?? DEFAULT_TIMEOUT_MS) || DEFAULT_TIMEOUT_MS),
        DEFAULT_TIMEOUT_MS,
    );
    const maxBytes = Math.min(
        Math.max(1024, Number(options.maxBytes ?? DEFAULT_MAX_OUTPUT_BYTES) || DEFAULT_MAX_OUTPUT_BYTES),
        DEFAULT_MAX_OUTPUT_BYTES,
    );
    const allowedPorts = options.allowedPorts ?? parseAllowedPorts(process.env.SKYNET_SANDBOX_TCP_PORTS);
    const deadline = Date.now() + timeoutMs;

    let currentUrl = String(rawUrl ?? "").trim();
    let redirects = 0;

    while (true) {
        const remainingMs = deadline - Date.now();
        if (remainingMs <= 0) {
            return { ok: false, url: rawUrl, final_url: currentUrl, error: "网页抓取超时" };
        }
        let parsedInfo;
        try {
            parsedInfo = parseFetchUrl(currentUrl);
        } catch (err) {
            return { ok: false, url: rawUrl, final_url: currentUrl, error: err.message };
        }
        let target;
        try {
            target = await resolvePublicTarget(parsedInfo.parsed.hostname, parsedInfo.port, {
                allowedPorts,
                lookup: options.lookup,
            });
        } catch (err) {
            return { ok: false, url: rawUrl, final_url: currentUrl, error: err.message };
        }

        let response;
        try {
            response = await singleHopRequest(parsedInfo.parsed, target, remainingMs, options);
        } catch (err) {
            return {
                ok: false,
                url: rawUrl,
                final_url: parsedInfo.parsed.toString(),
                error: err instanceof Error ? err.message : String(err),
            };
        }

        if (response.redirect) {
            redirects += 1;
            if (redirects > MAX_REDIRECTS) {
                return {
                    ok: false,
                    url: rawUrl,
                    final_url: parsedInfo.parsed.toString(),
                    error: `重定向次数超过上限（最多 ${MAX_REDIRECTS} 次）`,
                };
            }
            try {
                currentUrl = new URL(response.location, parsedInfo.parsed).toString();
            } catch {
                return {
                    ok: false,
                    url: rawUrl,
                    final_url: parsedInfo.parsed.toString(),
                    error: "重定向目标地址无效",
                };
            }
            continue;
        }

        const finalUrl = parsedInfo.parsed.toString();
        if (response.status < 200 || response.status >= 300) {
            return {
                ok: false,
                url: rawUrl,
                final_url: finalUrl,
                status: response.status,
                error: `目标网页返回 HTTP ${response.status}`,
            };
        }

        if (!response.contentType.mime && response.body.includes(0)) {
            return {
                ok: false,
                url: rawUrl,
                final_url: finalUrl,
                status: response.status,
                error: "不支持抓取二进制内容",
            };
        }

        const isHtml =
            response.contentType.mime === "text/html" ||
            response.contentType.mime === "application/xhtml+xml";
        const decodedText = decodeBuffer(response.body, response.contentType.charset, isHtml);
        const title = isHtml ? extractHtmlTitle(decodedText) : "";
        let cleaned;
        if (isHtml) {
            cleaned = htmlToMarkdown(decodedText, finalUrl);
        } else if (
            response.contentType.mime === "application/json" ||
            response.contentType.mime.endsWith("+json")
        ) {
            try {
                cleaned = JSON.stringify(JSON.parse(decodedText), null, 2);
            } catch {
                cleaned = decodedText.trim();
            }
        } else {
            cleaned = decodedText.replace(/\r\n?/g, "\n").trim();
        }

        const capped = truncateUtf8Bytes(cleaned, maxBytes);
        return {
            ok: true,
            url: rawUrl,
            final_url: finalUrl,
            status: response.status,
            content_type: response.contentType.mime || "text/plain",
            title,
            content: capped.text,
            truncated: capped.truncated,
            redirects,
        };
    }
}

async function runCli() {
    const rawArg = process.argv[2] ?? "{}";
    let payload;
    try {
        payload = JSON.parse(rawArg);
    } catch {
        process.stdout.write(JSON.stringify({ ok: false, error: "web_fetch 请求参数无效" }));
        return;
    }
    const result = await fetchWebPage(payload.url, {
        maxBytes: payload.max_bytes,
        timeoutMs: payload.timeout_ms,
    });
    process.stdout.write(JSON.stringify(result));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    runCli().catch((err) => {
        process.stdout.write(
            JSON.stringify({
                ok: false,
                error: err instanceof Error ? err.message : String(err),
            }),
        );
    });
}
