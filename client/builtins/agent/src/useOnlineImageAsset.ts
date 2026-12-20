import { useCallback, useEffect, useRef, useState } from "react";
import { useAppAssetUrl } from "@skynet/app-sdk/react";

export interface OnlineImageAssetState {
    url: string | null;
    loading: boolean;
    error: string | null;
    status: number | null;
    imgBroken: boolean;
    reloadNonce: number;
    handleRetry: () => void;
    onLoadCapture: () => void;
    onErrorCapture: () => void;
}

/**
 * 加载应用私有图片资源，并在断线重连后自动重试一次可恢复失败（404/415 永久错误不重试）。
 */
export function useOnlineImageAsset(
    previewPath: string | null,
    online = true,
): OnlineImageAssetState {
    const { url, loading, error, status, retry } = useAppAssetUrl(previewPath);
    const [imgBroken, setImgBroken] = useState(false);
    const [imgLoaded, setImgLoaded] = useState(false);
    const [reloadNonce, setReloadNonce] = useState(0);
    const pendingOnlineRetryRef = useRef(false);

    const handleRetry = useCallback(() => {
        setImgBroken(false);
        setImgLoaded(false);
        setReloadNonce((n) => n + 1);
        retry();
    }, [retry]);

    const onLoadCapture = useCallback(() => {
        setImgLoaded(true);
    }, []);

    const onErrorCapture = useCallback(() => {
        setImgLoaded(false);
        setImgBroken(true);
    }, []);

    useEffect(() => {
        setImgBroken(false);
        setImgLoaded(false);
    }, [previewPath, url]);

    useEffect(() => {
        if (!previewPath || imgLoaded) {
            pendingOnlineRetryRef.current = false;
            return;
        }
        if (!online) {
            pendingOnlineRetryRef.current = true;
            return;
        }
        if (!loading && pendingOnlineRetryRef.current) {
            if ((error && status !== 404 && status !== 415) || imgBroken) {
                pendingOnlineRetryRef.current = false;
                handleRetry();
            } else if (status === 404 || status === 415) {
                pendingOnlineRetryRef.current = false;
            }
        }
    }, [
        previewPath,
        online,
        loading,
        error,
        status,
        imgBroken,
        imgLoaded,
        handleRetry,
    ]);

    return {
        url,
        loading,
        error,
        status,
        imgBroken,
        reloadNonce,
        handleRetry,
        onLoadCapture,
        onErrorCapture,
    };
}
