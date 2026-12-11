import { memo, useState, type ComponentProps, type ReactNode } from "react";
import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import { Icon } from "./icons";
import { useText } from "./text";

// An agent's reply, drawn as the Mac app draws it: prose, lists, tables and code blocks with a language label, a
// wrap toggle and a copy button. The text is untrusted: nothing in it becomes markup, a script or a remote image.

const plugins = [remarkGfm];

const components: Components = {
  pre: ({ children }) => <>{children}</>,
  code: Code,
  a: ({ href, children }) => <a href={href} target="_blank" rel="noreferrer noopener">{children}</a>,
  // The page loads nothing from other sites: an image is shown as its link.
  img: ({ src, alt }) => <a href={typeof src === "string" ? src : undefined} target="_blank" rel="noreferrer noopener">{alt || src}</a>,
  table: ({ children }) => <div className="table"><table>{children}</table></div>,
  th: ({ children, style }) => <th className={alignment(style)}>{children}</th>,
  td: ({ children, style }) => <td className={alignment(style)}>{children}</td>,
  input: ({ checked }) => <span className="task" data-checked={checked ? "true" : undefined} aria-hidden="true" />,
};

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

export const Markdown = memo(function Markdown({ text }: { text: string }) {
  return <div className="prose"><ReactMarkdown remarkPlugins={plugins} components={components}>{text}</ReactMarkdown></div>;
});
