import { useRouter } from "@tanstack/react-router";
import { useServerFn } from "@tanstack/react-start";
import { useEffect, useState, type FormEvent } from "react";
import { pairDevice } from "../api";
import { useText } from "./text";

/** The first screen on a device that is not paired: where to find the code, and where to type it. */
export function Pairing({ appName, notice }: { appName: string; notice?: string }) {
  const t = useText();
  const router = useRouter();
  const pair = useServerFn(pairDevice);
  const [code, setCode] = useState("");
  const [status, setStatus] = useState(notice ?? "");
  const [busy, setBusy] = useState(false);
  // A web app on the Home Screen keeps its own cookies: pairing in Safari first would not carry over.
  const [addFirst, setAddFirst] = useState(false);
  useEffect(() => {
    const iOS = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
    const standalone = window.matchMedia("(display-mode: standalone)").matches ||
      (navigator as { standalone?: boolean }).standalone === true;
    setAddFirst(iOS && !standalone);
  }, []);

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    setBusy(true);
    setStatus("");
    try {
      const outcome = await pair({ data: { code } });
      if (outcome.ok) {
        await router.invalidate();
        return;
      }
      setStatus(outcome.error === "code" && outcome.remaining > 0
        ? t(`That code doesn’t match. ${outcome.remaining} tries left.`, `コードが違います。あと ${outcome.remaining} 回試せます。`)
        : t("No pairing is open. Choose Pair a device on your Mac to get a new code.",
          "ペアリングの受付が開いていません。Mac で「デバイスをペアリング」を押して、新しいコードを出してください。"));
    } catch {
      setStatus(t("Can’t reach your Mac.", "Mac に接続できません。"));
    } finally {
      setBusy(false);
    }
  };

  const form = (
    <form className="pair" onSubmit={submit}>
      <p className="muted">
        {t(`On your Mac, open ${appName} › Settings › Remote access, choose Pair a device, and enter the code shown there.`,
          `Mac の ${appName} で「設定 › リモートアクセス」を開き、「デバイスをペアリング」を押して、表示されたコードを入力してください。`)}
      </p>
      <input className="code" inputMode="numeric" autoComplete="one-time-code" maxLength={9} placeholder="0000 0000"
        aria-label={t("Pairing code", "ペアリングコード")} value={code}
        onChange={(event) => {
          const digits = event.target.value.replace(/\D/g, "").slice(0, 8);
          setCode(digits.length > 4 ? `${digits.slice(0, 4)} ${digits.slice(4)}` : digits);
        }} />
      <button className="primary" type="submit" disabled={busy}>{t("Pair", "ペアリング")}</button>
      <p className="status" role="status">{status}</p>
    </form>
  );

  if (!addFirst) {
    return <main className="center"><h1>{t(`Pair with ${appName}`, `${appName} とペアリング`)}</h1>{form}</main>;
  }
  return (
    <main className="center">
      <h1>{t("Add to Home Screen", "ホーム画面に追加")}</h1>
      <p className="muted">
        {t(`${appName} pairs from the Home Screen, where it keeps its own sign-in.`,
          `${appName} はホーム画面から開いてペアリングします。ホーム画面のアプリは、Safari とは別にログイン状態を持つためです。`)}
      </p>
      <ol className="steps">
        <li>{t("Tap the Share button in Safari.", "Safari の共有ボタンを押す。")}</li>
        <li>{t("Choose Add to Home Screen.", "「ホーム画面に追加」を選ぶ。")}</li>
        <li>{t(`Open ${appName} from the Home Screen and enter the pairing code.`, `ホーム画面の ${appName} を開き、ペアリングコードを入力する。`)}</li>
      </ol>
      <details>
        <summary>{t("Use it in Safari instead", "Safari のまま使う")}</summary>
        {form}
      </details>
    </main>
  );
}
