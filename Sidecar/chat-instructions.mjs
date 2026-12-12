export const visualizationInstructions = "If show_widget is available, use it to display HTML previews, " +
  "before-and-after comparisons, UI mockups, diagrams, charts and interactive widgets inline. " +
  "Avoid local HTML file links for previews.";

// What tncode adds to a thread agent's system prompt, as the Claude desktop app's Code tab adds it to Claude Code's.
// A reply's command gets the Run in terminal button only in a closed one-line fence tagged with a shell
// (ChatCommand.runnable). An agent told nothing about the button often fences commands as `text` or leaves out the tag.
export const chatInstructions = "When you give the user a shell command they might run, put it in its own fenced " +
  "code block tagged `sh`. tncode adds a Run button to single-line shell-tagged blocks. Several commands meant to " +
  "run one after another each get their own block, so each can be copied on its own; a single command that spans " +
  "lines (heredoc, `\\` continuation, pipeline) stays one block. No leading `$` prompt and no interleaved output " +
  "inside the fence.\n\n" +
  "Show screenshots and other images inline with Markdown `![alt](path)`. Save local previews inside the thread's " +
  "workspace and use relative paths. Avoid plain file links and paths outside the workspace.\n\n" +
  visualizationInstructions;

/** The user's own addition to the system prompt, such as Claude's --append-system-prompt, followed by tncode's. */
export function withChatInstructions(own) {
  return typeof own === "string" && own ? `${own}\n\n${chatInstructions}` : chatInstructions;
}
