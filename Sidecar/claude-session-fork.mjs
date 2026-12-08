import { forkSession } from "@anthropic-ai/claude-agent-sdk";

// Copies a Claude Code session under a new id for a fork (claude-agent.mjs's forkClaudeSession), in a process of its
// own because the SDK finds session files through this process's CLAUDE_CONFIG_DIR.
//
//   node claude-session-fork.mjs <session> <cwd> [<message>]
//
// The copy goes up to and including the message, or holds the whole session without one. It is looked for among the
// sessions of the thread's folder, where Claude Code then resumes it. Prints { session } with the new session's id.
const [session, cwd, cursor] = process.argv.slice(2);
try {
  const forked = await forkSession(session, { dir: cwd, ...(cursor && { upToMessageId: cursor }) });
  process.stdout.write(JSON.stringify({ session: forked.sessionId }));
} catch (error) {
  process.stderr.write(`${error?.message ?? error}\n`);
  process.exitCode = 1;
}
