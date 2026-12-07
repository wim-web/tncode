const { getSupportedThinkingLevels } = await import("@earendil-works/pi-ai");

// The effort levels a model offers. Pi also counts a level it only sends as the next listed one, such as
// minimal sent as low to ChatGPT models. The pickers leave those out: a thread saved with one shows the next
// level up, as the app rounds a missing level, and that is the level Pi sends.
export function offeredThinkingLevels(model) {
  const levels = getSupportedThinkingLevels(model);
  const sent = (level) => model.thinkingLevelMap?.[level] ?? level;
  return levels.filter((level, index) => {
    const next = levels[index + 1];
    return sent(level) === level || next !== sent(level) || sent(next) !== next;
  });
}
