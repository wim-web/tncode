import { useServerFn } from "@tanstack/react-start";
import { useEffect } from "react";
import { refreshLimits } from "../api";
import type { AccountLimits } from "../shared/protocol";
import { Ring } from "./icons";
import { ProviderLogo, providerLogos } from "./logos";
import { Sheet } from "./Sheet";
import type { Text } from "./text";
import { useNow } from "./time";

// The Mac sidebar's limits: a double ring for each account above the footer, and what each window has left when
// the rings are tapped. The Mac reads the limits; the page only shows what it read.

/** A color the Mac named for an account's rings, when it is one a stroke can take as it is. */
function ringColor(account: AccountLimits) {
  return account.color && /^#[0-9a-f]{6}$/i.test(account.color) ? account.color : undefined;
}

/** The account's mark, when it is one this page knows how to draw. */
function logo(account: AccountLimits) {
  return account.logo !== undefined && Object.hasOwn(providerLogos, account.logo) ? account.logo : undefined;
}

/** One account as two rings: the 5-hour window outside, the week (or the month) inside. A window the account does not report is dotted. */
export function DoubleRing({ account }: { account: AccountLimits }) {
  const share = (id: string | undefined) => {
    const window = account.windows.find((candidate) => candidate.id === id);
    return window ? window.remaining / 100 : null;
  };
  const [outer, inner] = [share(account.outer), share(account.inner)];
  return (
    <svg className={account.failure ? "rings failed" : "rings"} width={22} height={22} viewBox="0 0 24 24" aria-hidden="true">
      <Ring share={outer} radius={10.9} color={ringColor(account)} dotted={outer === null} />
      <Ring share={inner} radius={6} color={ringColor(account)} dotted={inner === null} />
      {logo(account) ? <ProviderLogo name={logo(account)!} size={6.5} x={8.75} y={8.75} /> : null}
    </svg>
  );
}

/** "2h 5m", as the Mac writes the time until a window resets: a zero second unit is left out. */
export function untilReset(milliseconds: number, t: Text) {
  const minutes = Math.floor(Math.max(0, milliseconds) / 60_000);
  const [days, hours, rest] = [Math.floor(minutes / 1440), Math.floor((minutes % 1440) / 60), minutes % 60];
  if (days > 0) return hours > 0 ? t(`${days}d ${hours}h`, `${days}日${hours}時間`) : t(`${days}d`, `${days}日`);
  if (hours > 0) return rest > 0 ? t(`${hours}h ${rest}m`, `${hours}時間${rest}分`) : t(`${hours}h`, `${hours}時間`);
  return t(`${rest}m`, `${rest}分`);
}

export function summary(accounts: AccountLimits[]) {
  return accounts.map((account) =>
    `${account.title}: ${account.failure ?? account.windows.map((window) => `${window.label} ${window.remaining}%`).join(" · ")}`).join(", ");
}

export function UsageSheet({ accounts, close, t, now: fixed }: { accounts: AccountLimits[]; close: () => void; t: Text; now?: number }) {
  const refresh = useServerFn(refreshLimits);
  const ticking = useNow(30_000);
  const now = fixed ?? ticking;
  useEffect(() => {
    // Opening the limits on the Mac reads them again; so does opening them here.
    void refresh().catch(() => {});
  }, [refresh]);
  return (
    <Sheet label={t("Usage limits", "使用上限")} close={close}>
      <div className="sheet-list usage">
        {accounts.map((account) => (
          <section key={account.id} className="account">
            <h3>{logo(account) ? <ProviderLogo name={logo(account)!} size={12} /> : null}{account.title}</h3>
            {account.failure ? <p className="muted">{account.failure}</p> : null}
            {account.windows.map((window) => (
              <div key={window.id} className={account.failure ? "window stale" : "window"}>
                <svg className="rings" width={14} height={14} viewBox="0 0 24 24" aria-hidden="true">
                  <Ring share={window.remaining / 100} radius={10} color={ringColor(account)} />
                </svg>
                <span className="window-name">{window.label}</span>
                <span className="window-left">{window.remaining}%</span>
                {window.resetsAt !== undefined && now !== null ? (
                  <span className="window-reset">
                    {window.resetsAt > now ? t(`${untilReset(window.resetsAt - now, t)} to reset`, `あと${untilReset(window.resetsAt - now, t)}`)
                      : t("Resets momentarily", "まもなくリセット")}
                  </span>
                ) : null}
              </div>
            ))}
          </section>
        ))}
      </div>
    </Sheet>
  );
}
