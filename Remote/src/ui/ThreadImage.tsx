import { useCallback, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { Icon } from "./icons";
import { useText } from "./text";

export interface ImageMessage {
  threadID: string;
  messageID: string;
}

type ImageSource = { path: string } | { attachmentID: string };

export function ThreadImage({ message, source, alt, caption }: { message: ImageMessage; source: ImageSource; alt: string; caption?: ReactNode }) {
  const url = (size: "thumb" | "full") => `/api/image?${new URLSearchParams({ ...message, size, ...source })}`;
  const thumbnail = url("thumb");
  const file = "path" in source ? source.path : alt;
  const name = file.slice(file.lastIndexOf("/") + 1).replace(/\.[^.]+$/, "");
  return <ImagePreview key={thumbnail} thumbnail={thumbnail} full={url("full")} alt={alt} caption={caption} download={`${name || "image"}.png`} />;
}

export function ExternalImage({ url, alt }: { url: URL; alt: string }) {
  const t = useText();
  const [revealed, setRevealed] = useState(false);
  if (revealed) return <ImagePreview thumbnail={url.href} full={url.href} alt={alt || url.host} />;
  return (
    <button type="button" className="image-reveal" onClick={() => setRevealed(true)}>
      <Icon name="image" />
      <span>
        {alt ? <span className="image-reveal-alt">{alt}</span> : null}
        {t(`Show image from ${url.host}`, `${url.host} の画像を表示`)}
      </span>
    </button>
  );
}

export function ImageFallback({ alt }: { alt: string }) {
  const t = useText();
  return (
    <span className="image-fallback">
      <Icon name="image" />
      <span>{alt ? t(`${alt} · Image unavailable`, `${alt} · 画像を表示できません`) : t("Image unavailable", "画像を表示できません")}</span>
    </span>
  );
}

function ImagePreview({ thumbnail, full, alt, caption, download }: {
  thumbnail: string; full: string; alt: string; caption?: ReactNode; download?: string;
}) {
  const t = useText();
  const [open, setOpen] = useState(false);
  return (
    <>
      <button type="button" className="image-preview" aria-haspopup="dialog" aria-label={alt || caption ? undefined : t("Open image", "画像を開く")}
        onClick={(event) => {
          event.currentTarget.focus({ preventScroll: true });
          setOpen(true);
        }}>
        <PreviewPicture src={thumbnail} alt={alt} loading="lazy" />
        {caption ? <span className="image-caption">{caption}</span> : null}
      </button>
      {open ? createPortal(<ImageViewer full={full} alt={alt} download={download} close={() => setOpen(false)} />, document.body) : null}
    </>
  );
}

function PreviewPicture({ src, alt, loading }: { src: string; alt: string; loading?: "lazy" }) {
  const [failed, setFailed] = useState(false);
  const checkImage = useCallback((image: HTMLImageElement | null) => {
    // The request can finish with an error before React has attached onError.
    if (image?.complete && image.naturalWidth === 0) setFailed(true);
  }, []);
  if (failed) return <ImageFallback alt={alt} />;
  return <img ref={checkImage} src={src} alt={alt} loading={loading} decoding="async"
    referrerPolicy="no-referrer" onError={() => setFailed(true)} />;
}

function ImageViewer({ full, alt, download, close }: { full: string; alt: string; download?: string; close: () => void }) {
  const t = useText();
  const dialog = useRef<HTMLDialogElement>(null);
  const [actualSize, setActualSize] = useState(false);
  const [loaded, setLoaded] = useState(false);
  useLayoutEffect(() => {
    dialog.current?.showModal();
  }, []);
  return (
    <dialog className="image-dialog" ref={dialog} aria-label={alt || t("Image", "画像")} onClose={close}>
      <div className="image-dialog-actions">
        <button type="button" className="image-size" disabled={!loaded} onClick={() => setActualSize(!actualSize)}>
          {actualSize ? t("Fit to screen", "画面に合わせる") : t("Actual size", "実寸で表示")}
        </button>
        {download
          ? <a href={loaded ? full : undefined} aria-disabled={!loaded} download={download}>{t("Save image", "画像を保存")}</a>
          : <a href={full} target="_blank" rel="noreferrer noopener">{t("Open original", "元画像を開く")}</a>}
        <button type="button" className="icon-button" aria-label={t("Close", "閉じる")} autoFocus onClick={() => dialog.current?.close()}>
          <Icon name="x" size={20} />
        </button>
      </div>
      <div className="image-viewport" onLoad={() => setLoaded(true)}
        data-actual-size={actualSize ? "true" : undefined} tabIndex={actualSize ? 0 : undefined}>
        <PreviewPicture src={full} alt={alt} />
      </div>
    </dialog>
  );
}
