import { createContext, memo, useContext, useState, type ComponentProps, type ReactNode } from "react";
import ReactMarkdown, { defaultUrlTransform, type Components, type ExtraProps, type UrlTransform } from "react-markdown";
import remarkGfm from "remark-gfm";
import type { VisualizationReference } from "../shared/protocol";
import { Icon } from "./icons";
import { useText } from "./text";
import { ExternalImage, ImageFallback, ThreadImage, type ImageMessage } from "./ThreadImage";
import { ThreadPreview } from "./ThreadPreview";

const plugins = [remarkGfm];
const MessageContext = createContext<ImageMessage | undefined>(undefined);
const LinkedImagePath = createContext<string | undefined>(undefined);
const PreviewPositions = createContext<Map<number, VisualizationReference> | undefined>(undefined);
const fileScheme = /^file:/i;
const imageExtension = /\.(avif|bmp|gif|ico|heic|heif|jpeg|jpg|png|tif|tiff|webp|svg)$/i;
const urlTransform: UrlTransform = (url, key, node) => {
  if (fileScheme.test(url) && ((node.tagName === "img" && key === "src") ||
    (node.tagName === "a" && key === "href" && localImageLink(url)))) return url;
  return defaultUrlTransform(url);
};

const components: Components = {
  pre: ({ children }) => <>{children}</>,
  code: Code,
  a: MarkdownLink,
  img: MarkdownImage,
  p: MarkdownParagraph,
  table: ({ children }) => <div className="table"><table>{children}</table></div>,
  th: ({ children, style }) => <th className={alignment(style)}>{children}</th>,
  td: ({ children, style }) => <td className={alignment(style)}>{children}</td>,
  input: ({ checked }) => <span className="task" data-checked={checked ? "true" : undefined} aria-hidden="true" />,
};

function MarkdownParagraph({ children, node }: ComponentProps<"p"> & ExtraProps) {
  const message = useContext(MessageContext);
  const preview = useContext(PreviewPositions)?.get(node?.position?.start.line ?? 0);
  return message && preview ? <ThreadPreview {...message} source={{ kind: "visualization", line: preview.line }} title={preview.title} />
    : <p>{children}</p>;
}

function MarkdownLink({ href, children, node }: ComponentProps<"a"> & ExtraProps) {
  const t = useText();
  const message = useContext(MessageContext);
  if (!href) return <>{children}</>;
  const hasImage = node && includesImage(node);
  const path = localImageLink(href);
  if (path) {
    if (!message) return <>{children}</>;
    if (hasImage) return <LinkedImagePath.Provider value={path}>{children}</LinkedImagePath.Provider>;
    return <ThreadImage message={message} source={{ path }} alt={imageName(path)} caption={children} />;
  }
  if (hasImage) {
    return <>{children} <a href={href} target="_blank" rel="noreferrer noopener">{t("Open link", "リンクを開く")}</a></>;
  }
  return <a href={href} target="_blank" rel="noreferrer noopener">{children}</a>;
}

function includesImage(node: NonNullable<ExtraProps["node"]>): boolean {
  return node.tagName === "img" || node.children.some((child) => child.type === "element" && includesImage(child));
}

function MarkdownImage({ src, alt = "" }: ComponentProps<"img">) {
  const message = useContext(MessageContext);
  const linked = useContext(LinkedImagePath);
  if (typeof src !== "string") return <ImageFallback alt={alt} />;
  const path = localPath(src);
  if (path) {
    const label = alt || imageName(path);
    return message ? <ThreadImage message={message} source={{ path: linked ?? path }} alt={label} /> : <span>{label}</span>;
  }
  const url = externalImageURL(src);
  if (!url) return <ImageFallback alt={alt} />;
  if (url.protocol === "https:") return <ExternalImage key={url.href} url={url} alt={alt} />;
  return <a href={url.href} target="_blank" rel="noreferrer noopener">{alt || url.host}</a>;
}

function imageName(path: string) {
  return path.slice(path.lastIndexOf("/") + 1);
}

function localImageLink(href: string) {
  const path = localPath(href);
  return path && imageExtension.test(imageName(path)) ? path : null;
}

function localPath(src: string) {
  const location = src.split(/[?#]/, 1)[0] ?? "";
  const filePath = /^file:(?:\/\/(?:localhost)?(?=\/))?(\/.*)$/i.exec(location)?.[1];
  if (!filePath && /^[a-z][a-z\d+.-]*:/i.test(location)) return null;
  try {
    const path = decodeURIComponent(filePath ?? location);
    if (!path || path.startsWith("//") || /[\\\u0000-\u001f]/u.test(path)) return null;
    return path;
  } catch {
    return null;
  }
}

function externalImageURL(src: string) {
  if (!/^https?:\/\//i.test(src) && !src.startsWith("//")) return null;
  try {
    const url = new URL(src.startsWith("//") ? `https:${src}` : src);
    return url.username || url.password ? null : url;
  } catch {
    return null;
  }
}

/** The column's alignment as a class: the page's policy allows no inline styles. */
function alignment(style: ComponentProps<"td">["style"]) {
  return style?.textAlign === "right" ? "align-right" : style?.textAlign === "center" ? "align-center" : undefined;
}

function Code({ className, children }: { className?: string; children?: ReactNode }) {
  const text = String(children ?? "");
  const language = /language-([\w+#.-]+)/.exec(className ?? "")?.[1];
  // A fenced block ends in a newline; code inside a sentence does not.
  if (!language && !text.includes("\n")) return <code>{children}</code>;
  return <CodeBlock language={language ?? "text"} text={text.replace(/\n$/, "")} />;
}

function CodeBlock({ language, text }: { language: string; text: string }) {
  const t = useText();
  const [wrap, setWrap] = useState(true);
  const [copied, setCopied] = useState(false);
  const copy = () => {
    void navigator.clipboard?.writeText(text).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 1000);
    }, () => {});
  };
  return (
    <div className="code-block">
      <div className="code-head">
        <span>{language}</span>
        <button type="button" className="ghost" aria-pressed={wrap} aria-label={t("Wrap lines", "行を折り返す")} onClick={() => setWrap(!wrap)}>
          <Icon name="wrap" size={12} />
        </button>
        <button type="button" className={copied ? "ghost copied" : "ghost"} aria-label={t("Copy code", "コードをコピー")} onClick={copy}>
          <Icon name={copied ? "check" : "copy"} size={12} />
        </button>
      </div>
      <pre className={wrap ? "wrap" : undefined}><code>{text}</code></pre>
    </div>
  );
}

export const Markdown = memo(function Markdown({ text, imageMessage, visualizations }: {
  text: string; imageMessage?: ImageMessage; visualizations?: VisualizationReference[];
}) {
  const positions = new Map<number, VisualizationReference>();
  if (imageMessage && visualizations?.length) {
    const references = new Map(visualizations.map((reference) => [reference.line, reference]));
    const lines: string[] = [];
    for (const [index, line] of text.split(/\r\n|\r|\n/).entries()) {
      const reference = references.get(index);
      if (reference) {
        // Keep one Markdown parse so links can still use definitions on either side of a preview.
        positions.set(lines.length + 2, reference);
        lines.push("", ".", "");
      } else {
        lines.push(line);
      }
    }
    text = lines.join("\n");
  }
  return (
    <MessageContext.Provider value={imageMessage}>
      <PreviewPositions.Provider value={positions}>
        <div className="prose"><ReactMarkdown remarkPlugins={plugins} components={components} urlTransform={urlTransform}>{text}</ReactMarkdown></div>
      </PreviewPositions.Provider>
    </MessageContext.Provider>
  );
});
