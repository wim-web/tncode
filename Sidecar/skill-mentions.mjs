// T3 Code's composerInlineTokens.ts: a skill in a message is `$name`, or the name after another currency sign, followed
// by a space or the end. `$5` and `$1.2k` are amounts, not skills.
const source = /(^|\s)\p{Sc}(?![0-9][0-9_]*(?:[kKmMbBtT]|[eE][0-9]+)?(?:\s|$))(?=[a-zA-Z0-9:_-]*[a-zA-Z])([a-zA-Z0-9][a-zA-Z0-9:_-]*)/u.source;

/** Group 1 is the space before the sign, group 2 the skill's name. */
export const skillMentionPattern = new RegExp(`${source}(?=\\s|$)`, "gu");

/**
 * The part of a prompt the user typed: tncode adds a side chat's context before it, and attached text files and `@`
 * threads after it. Skills are read only there.
 */
export function mentionRange(range, text) {
  const from = Number.isInteger(range?.from) ? Math.max(0, range.from) : 0;
  const to = Number.isInteger(range?.to) ? Math.min(text.length, range.to) : text.length;
  return { from, to: Math.max(from, to) };
}
