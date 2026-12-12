export const previewPolicy = "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; " +
  "style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; frame-src 'none'; " +
  "base-uri 'none'; form-action 'none'; frame-ancestors 'self'";

const frameStyle = `
  :root {
    color-scheme: light dark;
    --color-text: light-dark(#18181b, #f5f5f5);
    --color-text-secondary: light-dark(#71717b, #a1a1a1);
    --color-background: light-dark(#fcfcfc, #000);
    --color-surface: light-dark(#fff, #111);
    --color-surface-muted: light-dark(#f4f4f5, #1e1e1e);
    --color-border: light-dark(#e4e4e7, rgba(255, 255, 255, .08));
    --color-accent: light-dark(#1b4ed8, #346bf1);
    --color-on-accent: #fff;
    --color-link: light-dark(#1447e6, #51a2ff);
    --color-success: light-dark(#007a55, #00d492);
    --color-warning: light-dark(#bb4d00, #ffb900);
    --color-danger: light-dark(#c10007, #ff6467);
    --color-info: light-dark(#1447e6, #51a2ff);
    --color-code-background: light-dark(#fafafa, #191919);
    --font-sans: -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
    --font-mono: ui-monospace, "SF Mono", Menlo, monospace;
    --radius: 10px;
    color: var(--color-text);
  }
  body { display: flow-root; margin: 0; font: 14px var(--font-sans); overflow-wrap: anywhere; }
  img, svg, canvas { max-width: 100%; }
  .viz-dotted-background {
    background-image: radial-gradient(circle, color-mix(in srgb, CanvasText 14%, transparent) .8px, transparent .8px);
    background-position: center;
    background-size: 16px 16px;
  }
`;

const frameScript = `
  (() => {
    for (const name of ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport"]) {
      Object.defineProperty(window, name, { value: undefined });
    }
    addEventListener("click", event => {
      const link = event.target.closest?.("a[href], area[href]");
      if (link && !link.getAttribute("href").startsWith("#")) event.preventDefault();
    }, true);
    addEventListener("DOMContentLoaded", () => {
      const body = document.body;
      let lastHeight;
      function reportHeight() {
        const height = Math.ceil(Math.max(body.getBoundingClientRect().height, body.scrollHeight));
        if (height === lastHeight) return;
        lastHeight = height;
        parent.postMessage({ type: "tncode-preview-height", height }, "*");
      }
      new ResizeObserver(reportHeight).observe(body);
      addEventListener("load", reportHeight, true);
      reportHeight();
    });
  })();
`;

export function previewDocument(content: ReadableStream<Uint8Array> | null, japanese: boolean) {
  const header = `<!doctype html><html lang="${japanese ? "ja" : "en"}"><head><meta charset="utf-8">\n` +
    `<meta name="viewport" content="width=device-width, initial-scale=1">\n<style>${frameStyle}</style>\n` +
    `<script>${frameScript}</script></head><body>\n`;
  const footer = "\n</body></html>";
  if (!content) {
    const notice = japanese ? "このHTMLプレビューを読み込めませんでした。" : "Unable to load this HTML preview.";
    return `${header}<p>${notice}</p>${footer}`;
  }
  const encode = new TextEncoder();
  return content.pipeThrough(new TransformStream({
    start(controller) { controller.enqueue(encode.encode(header)); },
    flush(controller) { controller.enqueue(encode.encode(footer)); },
  }));
}
