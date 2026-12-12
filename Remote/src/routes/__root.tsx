import { HeadContent, Outlet, Scripts, createRootRoute, useRouter } from "@tanstack/react-router";
import { useServerFn } from "@tanstack/react-start";
import { useEffect, type ReactNode } from "react";
import { discardUpload, getSession } from "../api";
import styles from "../styles.css?url";
import { attachments } from "../ui/attachments";
import { live } from "../ui/live";
import { Pairing } from "../ui/Pairing";
import { LanguageProvider } from "../ui/text";

export const Route = createRootRoute({
  loader: () => getSession(),
  staleTime: 30_000,
  head: ({ loaderData }) => ({
    meta: [
      { charSet: "utf-8" },
      // Typing in a 14px field must not zoom the page.
      { name: "viewport", content: "width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover" },
      { name: "color-scheme", content: "dark light" },
      { name: "theme-color", media: "(prefers-color-scheme: dark)", content: "#000000" },
      { name: "theme-color", media: "(prefers-color-scheme: light)", content: "#fcfcfc" },
      { name: "apple-mobile-web-app-capable", content: "yes" },
      { name: "mobile-web-app-capable", content: "yes" },
      { name: "format-detection", content: "telephone=no" },
      { title: loaderData?.appName ?? "tncode" },
    ],
    links: [
      { rel: "stylesheet", href: styles },
      { rel: "manifest", href: "/manifest.webmanifest" },
      { rel: "apple-touch-icon", href: "/icon-180.png" },
      { rel: "icon", type: "image/png", href: "/icon-180.png" },
    ],
  }),
  component: Root,
  errorComponent: Unreachable,
  notFoundComponent: () => <Shell japanese={false}><main className="center"><p className="muted">404</p><a href="/">tncode</a></main></Shell>,
});

function Root() {
  const session = Route.useLoaderData();
  const router = useRouter();
  useEffect(() => {
    // A stream the server closed for good: ask again whether this device is still paired.
    live.onRefused = () => void router.invalidate();
    return () => {
      live.onRefused = null;
    };
  }, [router]);
  useEffect(() => {
    if (!session.paired) live.disconnect();
  }, [session.paired]);
  const discard = useServerFn(discardUpload);
  useEffect(() => {
    if (!session.paired) return;
    attachments.discard = (id) => void discard({ data: { id } }).catch(() => {});
    // A reload forgets what was being written; the files it had sent ahead are given back.
    attachments.reclaim();
  }, [discard, session.paired]);
  return (
    <Shell japanese={session.japanese}>
      <LanguageProvider value={session.japanese}>
        {session.paired ? <Outlet /> : <Pairing appName={session.appName} />}
      </LanguageProvider>
    </Shell>
  );
}

function Shell({ japanese, children }: { japanese: boolean; children: ReactNode }) {
  useEffect(() => {
    // The keyboard covers the bottom of the page without resizing it: the screen is sized to what stays visible.
    const viewport = window.visualViewport;
    if (!viewport) return;
    const root = document.documentElement;
    const fit = () => {
      const { height, scale, offsetTop } = viewport;
      // Allow for browser toolbar changes when estimating whether the keyboard is open.
      const keyboardOpen = scale === 1 && root.clientHeight - height > 120;
      root.style.setProperty("--app-height", `${height}px`);
      root.toggleAttribute("data-keyboard-open", keyboardOpen);
      if (offsetTop > 0) window.scrollTo(0, 0);
    };
    fit();
    viewport.addEventListener("resize", fit);
    viewport.addEventListener("scroll", fit);
    return () => {
      viewport.removeEventListener("resize", fit);
      viewport.removeEventListener("scroll", fit);
      root.removeAttribute("data-keyboard-open");
    };
  }, []);
  return (
    <html lang={japanese ? "ja" : "en"}>
      <head><HeadContent /></head>
      <body>{children}<Scripts /></body>
    </html>
  );
}

function Unreachable() {
  const router = useRouter();
  const japanese = typeof navigator !== "undefined" && navigator.language.startsWith("ja");
  return (
    <Shell japanese={japanese}>
      <main className="center">
        <h1>{japanese ? "Mac に接続できません。" : "Can’t reach your Mac."}</h1>
        <p className="muted">
          {japanese ? "Mac で tncode が開いていること、両方のデバイスで Tailscale が接続されていることを確かめてください。"
            : "Check that tncode is open on your Mac and that Tailscale is connected on both devices."}
        </p>
        <button type="button" className="primary" onClick={() => void router.invalidate()}>{japanese ? "再試行" : "Try again"}</button>
      </main>
    </Shell>
  );
}
