import { createContext, useCallback, useContext } from "react";

const Japanese = createContext(false);

export const LanguageProvider = Japanese.Provider;

/** Picks the wording for the device's language: English, or the Mac app's Japanese. */
export type Text = (english: string, japanese: string) => string;

export function useText(): Text {
  const japanese = useContext(Japanese);
  return useCallback((english: string, translated: string) => (japanese ? translated : english), [japanese]);
}
