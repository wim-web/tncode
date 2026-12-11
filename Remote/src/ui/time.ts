import { useEffect, useState } from "react";
import type { Text } from "./text";

/** The sidebar's compact age, as the Mac app writes it: now, 5m, 2h, 3d. */
export function compactAge(at: number, now: number, t: Text) {
  const minutes = Math.floor(Math.max(0, now - at) / 60_000);
  if (minutes < 1) return t("now", "たった今");
  if (minutes < 60) return t(`${minutes}m`, `${minutes}分`);
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return t(`${hours}h`, `${hours}時間`);
  const days = Math.floor(hours / 24);
  return t(`${days}d`, `${days}日`);
}

/** How long a turn has run, as the Mac app's working row writes it: 12s, 3m 05s, 1h 02m. */
export function elapsed(milliseconds: number, t: Text) {
  const seconds = Math.max(0, Math.floor(milliseconds / 1000));
  const minutes = Math.floor(seconds / 60);
  const two = (value: number) => String(value).padStart(2, "0");
  if (minutes === 0) return t(`${seconds}s`, `${seconds}秒`);
  const hours = Math.floor(minutes / 60);
  if (hours === 0) return t(`${minutes}m ${two(seconds % 60)}s`, `${minutes}分${two(seconds % 60)}秒`);
  return t(`${hours}h ${two(minutes % 60)}m`, `${hours} 時間 ${two(minutes % 60)} 分`);
}

/** How long a card's thread has worked, as the Mac sidebar writes it beside Working: 12s, 4m, 1h 5m. */
export function workingDuration(milliseconds: number, t: Text) {
  const seconds = Math.max(0, Math.floor(milliseconds / 1000));
  if (seconds < 60) return t(`${seconds}s`, `${seconds}秒`);
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return t(`${minutes}m`, `${minutes}分`);
  return t(`${Math.floor(minutes / 60)}h ${minutes % 60}m`, `${Math.floor(minutes / 60)}時間${minutes % 60}分`);
}

/** The time, read again every `interval`. Null until the page runs in the browser: the server's clock is not the device's. */
export function useNow(interval: number): number | null {
  const [now, setNow] = useState<number | null>(null);
  useEffect(() => {
    setNow(Date.now());
    const timer = setInterval(() => setNow(Date.now()), interval);
    return () => clearInterval(timer);
  }, [interval]);
  return now;
}
