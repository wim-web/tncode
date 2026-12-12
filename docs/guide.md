# tncode

tncode is a native macOS client for local projects and conversations. As in T3 Code, Codex, Claude, GitHub Copilot and OpenCode conversations run on each agent's own program, and other models run on the bundled Pi agent. [T3 Code sidebar](https://github.com/pingdotgg/t3code/blob/v0.1.12/docs/user/thread-sidebar.md)

## Build and open

Install Xcode with Swift 6.2 or later and Node.js 22.19 or newer with npm. From the repository root, run:

```sh
./scripts/build-app.sh
open "dist/tncode.app"
```

The app bundles Node.js and Pi. Local builds use the current Mac's architecture and ad-hoc signing. GitHub Actions signs each release with the same self-signed certificate and the bundle ID `dev.tncode.app`. Gatekeeper may still warn when you first open a download.

Release builds use a signed helper, `tncode-keychain`, to read and update saved API keys, server passwords, and linked environment grants. The first time the helper accesses an existing item, macOS may ask for your login keychain password. Choose **Always Allow** to remember the decision for that item. macOS checks the helper's code hash, which stays the same when only the app changes. A change to the helper or the compiler can trigger another prompt. Local and Dev builds access Keychain directly and may prompt after each rebuild.

The release workflow imports the base64-encoded PKCS#12 identity from the Actions secret `TNCODE_CERTIFICATE_P12` using the password in `TNCODE_CERTIFICATE_PASSWORD`. To restore the signing identity on a new runner or repository, reuse the backed-up PKCS#12 file and its password. Replacing the certificate changes the app's Keychain identity.

`./scripts/build-app.sh --install` puts the app in `~/Applications` instead of `dist`, so it stays when the checkout is removed. If the installed copy is running, the script stops without replacing it: a running app starts its thread workers from its own bundle. Quit it and run the script again.

To try a change while you keep using tncode, build the Dev edition with `./scripts/build-app.sh --dev` and open `dist/tncode Dev.app`. It has its own bundle ID, data folder (`~/.tncode-dev`), and link scheme (`tncode-dev://`), so it runs beside the release app. The first launch of each Dev build copies the release app's threads and settings from `~/.tncode` and the app's preferences; the Dev build's own changes last until the next build. Worktrees aren't copied: a copied thread opens the same checkout in both editions, so files the Dev build changes there change for the release app too. New Dev worktrees go in `~/.tncode-dev/worktrees` unless **Settings → Worktrees** names another folder. Pending GitHub comments stay with the release app. Like T3 Code's Dev build, it shows blueprint artwork across the top of the sidebar and in the send button; **Settings → Appearance → Interface → Advanced → Environment identification** switches it to Nightly artwork, a version pill, or nothing. Pi sign-ins in `~/.pi/agent` and API keys in Keychain are shared.

To keep a build for comparison, pass its destination directory to `./scripts/build-app.sh`. Set `TNCODE_VERIFY_APP` to the resulting `.app` path when running the UI verifier.

**tncode → About tncode** shows the bundled version, build, and runtime versions. Select **Open source licenses…** to search the notices included in that build.

Open `tncode://settings/open-source-licenses` to go directly to the notices. `tncode://settings/about#app-version` and the **Version** Settings search result show the packaged version.

### Update the app

Each push to `main` that passes verification is built by GitHub Actions and published as a [release](https://github.com/wim-web/tncode/releases). A release build names itself after its commit, such as `2026.12.07-7b22839` (the commit's day and short hash), and so does its release. The app checks for newer releases 15 seconds after launch and every four hours. The round button at the end of the sidebar footer checks on demand; when an update is out it fills, shows the commits since your build on hover, and downloads the update on click. Once downloaded, click it again and confirm to quit, swap the app in place, and reopen it. Running tasks stop at the restart. **Settings → About → Version** does the same with **Check for Updates**, **Download**, and **Install**. A build made with `./scripts/build-app.sh` from a branch updates too, to releases published after its commit. Dev builds don't update themselves.

## Start a conversation

1. A new workspace starts on ChatGPT. If Pi on this Mac is already signed in to ChatGPT, select **Start** in Welcome. Otherwise, select **Sign in…** and sign in with your ChatGPT account under **Settings → Providers → ChatGPT → Setup**. To use Claude, GitHub Copilot, an API key, or a local model instead, set it up under **Settings → Providers** and choose its model under **Settings → Threads → New threads → Model**.
2. Press ⌘O, or choose **Add project** in the New Thread project picker or the command palette. It lists the repositories [ghq](https://github.com/x-motemen/ghq) keeps (`ghq list`). Type to filter them by name, or by host and owner: the letters only need to appear in order, so `smbk` finds `smart-booking`. Use the arrow keys and Return, or click a repository. A repository that is already a project shows **Added** and opens that project. For a folder outside ghq, choose **Browse for a folder…**, or type a path starting with `/` or `~`. The draft opens with its message field focused.
3. Enter a message and select **Send**. Select **Stop** to cancel an active turn. On relaunch, the app reopens the selected conversation if it has unfinished text. Select a conversation in the sidebar to continue it.
4. Use the sidebar filter button to filter threads by project. Shift-click a project or highlight it and press Shift-Return to add or remove it from the filter. Choose **All projects** to clear the filter.
   To switch between sets of projects, such as personal and work, choose **Create group…** in the filter, or **Save N selected as a group…** after picking projects. Name the group and check its projects; each change is saved as you make it. Choosing a group shows only its projects, and the filter button shows the group's name. Use the pencil or right-click a group to edit or delete it. A project can belong to several groups. With **Group sidebar by project** (Settings → Appearance) on and all projects shown, project folders sit under their group's heading, followed by **No group**; a project in several groups appears under each heading.
5. Use the thread context menu, or the thread title above the conversation, to pin, settle, snooze, rename, or archive a thread. Renaming edits the title in place: press Return to save or Escape to cancel. Double-click a sidebar row to rename it directly. **Settings → Archive** reopens or restores an archived thread. Right-click a project folder for **New thread**, **Copy path**, **Pin project** and **Project settings**.
   As in T3 Code, the line under a thread's title shows the Mac it runs on, a pulsing terminal while a command runs in the thread's terminal, how many of the agent's subagents are still at work, and the thread's PR and issues. Click the terminal to open it, the PR to open it (with several, **Linked items** opens), or the issues to open **Linked items**. One-line rows show the terminal and issues after the title.

The **New Thread** button at the top of the sidebar opens the project picker when there are several project groups. Existing conversations without a project count as one **No project** group. With one group, or with the ungrouped sidebar filtered to one group, the button opens a draft in that group. If that draft is already open, the button opens the project picker. Shift-click the button to use the current conversation’s project directly.

To start directly in a particular project, click **New Thread** on its sidebar folder row or click the project name above the conversation. This also works for **No project**. An empty draft can be reused. A draft with unsent text stays in the sidebar when you start another.

**Settings → Archive** lists archived threads by project and checkout. Choose **Unarchive** to return a thread to the sidebar and keep editing the current conversation. Turn on **Archive confirmation** in **Settings → General** to see the thread name before archiving it.

In **Project Overview**, choose a symbol, emoji, monogram, or image for the sidebar. tncode saves the imported image with the project. **Reset project icon to default** restores that project's original icon.

**Welcome → Find Pi Projects** lists projects with local Pi history. Select a session to import its saved messages as a read-only conversation. Pi records its provider and model, but an external session does not identify the account that originally received those messages.

To start from a repository you do not have yet, paste its Git URL (https, ssh, git, or `git@host:owner/repo`) into **Add project** and press Return. tncode runs `ghq get`, so the checkout lands under ghq's root, and opens it. A URL that ghq already has opens the existing checkout without cloning. Escape stops a clone in progress. tncode runs ghq with your login shell's environment, so a ghq installed with Homebrew, aqua or mise is found; without ghq, **Browse for a folder…** still adds any folder.

Choose **Add project** from a draft's project picker to register another folder. Cancel returns to the draft. A new folder opens its own empty draft. A previously registered folder opens its latest unarchived conversation, or an empty draft if that conversation is settled or there is no saved conversation. Your earlier draft and attachments stay in the sidebar.

By default, Return sends a message. When Pi accepts steering during a turn, Return steers Pi and ⌘Return queues a follow-up. **Settings → Chat** lets you change the send shortcut and choose **Queue** or **Steer** as the usual follow-up action. Shift-Return inserts a new line.

Queued messages wait at the end of the conversation and go out in order as each turn ends, also after a compaction and while you work in another thread. Use a queued message's **Send now**, edit or remove buttons. While a turn runs, the round send button steers or queues the typed message; hold ⌘ to take the other action. You can update a paused queue before signing in to the provider. **Stop** and relaunch leave outstanding messages paused until you send one or select **Resume thread**.

**Attach Files** accepts UTF-8 text files and PNG and JPEG images. You can paste an image or drop files onto the composer or a thread in the sidebar. Select an image thumbnail to preview it. For a local Pi model that accepts images, turn on **Image input** under **Settings → Providers → Local OpenAI-compatible → Runtime**.

Select a text attachment to read its contents. **Remove from Draft** removes the selected attachment from the draft or queued edit. For sent files, **Save File** opens the macOS save dialog. Older Pi histories that recorded only the name show **Attachment unavailable**.

Pasting at least 32 KiB of UTF-8 text creates a text attachment when it fits. Press ⌘⇧V or choose **Edit → Paste and Match Style** to paste text inline. If a normal paste exceeds the 64 KiB text attachment limit, it stays inline when the resulting draft fits within 120,000 UTF-16 units.

Type `@` in the composer to list the files and folders of the thread's checkout, `/` to list commands, `$` to list skills, or `#` to list the repository's pull requests. Keep typing to narrow the list. Use the arrow keys to highlight a row and press Return or Tab to choose it. Escape closes the list until you start another word. When a row's description is cut off, the highlighted row shows it in full above the row.

- `@`: a file or folder goes into the message as a link to its path. After a few letters, the list also offers up to five other threads. A thread goes in as a link, and Pi can read that thread's conversation as reference material.
- `/`: `/model` opens the model picker. Once the thread has a first message, `/side` and `/btw` at the start of a message ask in a side chat, and `/clear` makes the next message start a fresh session: Pi won't see the earlier messages, which stay in the transcript. Select the banner's close button to keep the current session. The list also offers Pi's `/compact`, which summarizes the conversation to save context, the commands Pi's extensions add, your prompt templates, and your skills as `/skill:name`. Except `/model` and the skills, these work only at the start of a message.
- `$`: a skill goes in as `$name`, and Pi adds the skill's instructions to the message. On Codex and Claude the list shows that agent's own skills, as in T3 Code: Codex's come from `codex app-server`, and Claude's from `~/.claude/skills` (or `CLAUDE_CONFIG_DIR`), the project's `.claude/skills`, `--add-dir` folders and the plugins turned on in Claude's settings. OpenCode's come from its server. Codex and OpenCode read `$name` themselves; Claude runs the last skill in the message as `/name`. GitHub Copilot lists none. A skill row shows whether the skill is yours, the project's or repository's, a plugin app's, or the system's.
- `#`: pull requests linked to the thread come first. Type a number or words from the title to search. A pull request goes in as a link with its number and title. The list needs the GitHub CLI described under Pull Requests.

The side chat composer has the same lists, without the model, side chat and `/clear` commands.

With the composer focused, press ⌘S to stash its text and attachments. Select **Stash** on the composer's top edge to restore an entry into the current draft or delete it. If the composer is empty and the stash has one entry, ⌘S restores it. The stash holds up to 100 prompts. When it is full, stashing leaves the composer as it is; restore or delete a stash to make room. Stashes are never discarded automatically.

For a submitted conversation, right-click its sidebar row and choose **Copy → Thread**. **Edit → Open Thread Link from Clipboard** and macOS can open this link in the same local workspace. If you move the workspace itself, copy a new link.

Hover over a message you sent. **Copy prompt link** copies a link that opens its text as a new draft. To change the conversation in the current thread, wait for the turn to finish and stash any draft. Choose **Edit from here** to put the original text and attachments back in the composer, or **Run again** to resend them. Confirming either action removes the selected message and everything after it from the chat history. Rewinding keeps the current contents of your working files.

A shared prompt link such as `tncode://new/v1?prompt=Review+the+tests&repo=owner%2Frepo` opens a review sheet. Confirm the project or choose **Use without project** to open an unsent draft. Select **Send** when the draft is ready.

For a PR link such as `tncode://new/v1?pr=owner%2Frepo%2F42&prompt=Review+this+change`, review the folder and commit before selecting **Check out**. If you clone the repository first, open the link again. When a linked conversation already exists, **Open Thread** keeps its draft. **Replace Draft and Open** applies the linked prompt to it.

Choose **Fork from this response** on a completed reply to start a separate conversation with the messages through that reply. As in T3 Code, this works while a later turn is still running: the fork opens, and the turn carries on in the background. **Forked from conversation** and **Conversation fork** take you between the two histories. On Codex, Claude and OpenCode the fork's first message continues in a copy of the agent's own session that ends at that reply, as in T3 Code. When the agent cannot copy its session there, and on GitHub Copilot, the fork starts a new session and its first message takes the earlier messages along as context, with a context handoff row above that message.

In a Pi conversation, use **Add Panel Surface → Side chat**, or send `/btw` followed by a question, to ask beside the current thread. The side chat has its own Pi history. **Add to chat** attaches a copy of its messages to the parent’s draft.

Press ⌘K outside the terminal to open the command palette. Type to filter, use the arrow keys and Return to choose an action, or press Escape to return to the workspace. **New thread in…** lets you select a project.

Type a setting name such as **Chat width** or **Model ID** in the palette to jump to its control. ⌘⇧[ and ⌘⇧] move between visible sidebar threads. ⌘1 through ⌘9 open the corresponding visible row.

Choose a hit under **In messages** to open the conversation at that message. Press ⌘F to search the current thread. Return and ⇧Return move between matching messages on its active Pi branch. Escape returns to the composer.

Press ⌘P to find a file by name, or ⌘⇧F to search text in the current checkout. Choosing a text match opens Files at the matching line. Both searches are also available in the command palette.

If a project folder moves, use **Relink folder…** under **Project settings → Checkouts** to point the project at the new path and retain its conversations.

Choose **Start without a project** on the empty home screen to work in a private folder. The thread menu's **Turn into project** action registers that folder and keeps the conversation history.

Unsent composer text stays with its thread when you switch threads or quit. If saving fails, the app keeps the draft open. Restore write access, then select **Retry Saving** or **Retry and Quit**. Right-click a draft in the sidebar to copy its working path or selected branch, open its project settings, or discard it.

With models that support tools, agents can run commands, edit files, and call tools through extensions and MCP servers using your macOS account. **Supervised** asks before each action. **Auto-accept edits** allows file changes and asks before other actions. **Automatic review** lets Codex, Claude Code, or GitHub Copilot review eligible actions. tncode asks you to decide on any approval requests the agent still sends. Copilot uses **Assisted** when available and falls back to **Manual** on older versions. **Full access** runs without asking.

Open **Settings → Providers**, select a provider, and change **Base permission**. Codex, Claude Code, and GitHub Copilot start with **Automatic review**, OpenCode starts with **Full access**, and Pi providers start with **Supervised**. To change one provider in one project, open **Settings → Threads**, select the project at the top, then use its row under **Permissions by provider**. For example, choose **Supervised** for OpenCode in tncode while the playground project still uses **Full access**. **Use base setting** follows the provider's current base. The composer shows the effective mode and opens the settings it came from. A delegated thread can lower its own permission. Scheduled tasks, side chats, and linked environments can apply stricter limits. A running turn keeps the mode its worker started with.

When an earlier workspace opens, existing provider settings become the bases. A saved new-project default other than Full access fills in bases for already configured or used providers that had no setting of their own. A saved project-wide mode becomes an override for providers that previously followed it. Older builds also saved Full access when creating a project, so the upgrade keeps it if the new base differs and follows the base where it already matches. An older **Automatic review** setting for OpenCode or Pi migrates as **Supervised**.

tncode's own tools ask before they change GitHub or scheduled tasks. Pull request and issue changes, such as `pull_request_create`, `pull_request_merge` and `create_issue`, ask unless the thread has **Full access**; `schedule_task` and `delete_scheduled_task` ask in every mode. **Settings → Threads → Tool approvals** lists these tools. Turn one off to let agents use it without asking in every permission mode. T3 Code asks before none of them.

Pi starts as the `pi` command does. It reads your extensions, skills, prompt templates, settings and `AGENTS.md` files from your Pi folder (`~/.pi/agent`, or `PI_CODING_AGENT_DIR`), `~/.agents/skills`, and the project. It also reads the skills you made for Claude Code and Codex in `~/.claude/skills` and `~/.codex/skills`; when two skills share a name, Pi's own wins. A project's own `.pi` resources, `.agents/skills`, `.claude/skills` and `.codex/skills` load only after you trust the folder: run `pi` in it and choose `/trust`, then start a new thread there. Until then the first reply notes that they were skipped. To trust every project instead, add `--approve` to the provider's **Launch arguments** under **Settings → Providers → Runtime**; `--no-approve` keeps project resources off without the note. Launch arguments take the `pi` command's options, such as `--skill`, `--extension`, `--no-skills` or `--tools`, and apply to threads opened after you change them. The model, its effort and the session stay tncode's choice, so options such as `--model`, `--thinking` and `--session` are refused. When an extension asks for confirmation, a choice or text, the composer shows it like a tool approval or a question. Its notifications appear in the transcript, and its status text appears above the composer.

A local model with tools enabled can ask a question during its turn. Select the options or type an answer, use **Next** and **Previous** to review the pages, then select **Submit**. **Dismiss** sends the model a declined response. **Stop** ends the turn. A supervised write requested after an answer still needs its own approval.

When a model supports tools, Pi asks for a password, token, PIN or pairing code in a card in the transcript instead of in chat. Type the value and select **Save securely**, or select **Decline**. The value is written to a file in `~/.tncode/secrets` that only your macOS user can read, and Pi receives only the file's path for its commands. The value stays out of the chat and the model's context unless a command prints it. Files are deleted 24 hours after they are written. A card closes after 10 minutes without an answer.

Codex, Claude, GitHub Copilot and OpenCode run on the programs installed on this Mac, as in T3 Code: `codex app-server`, Claude Code through the Claude Agent SDK, `copilot --acp`, and OpenCode 2's `opencode serve`. Install and sign in with each CLI (`codex login`, `claude auth login`, or `copilot` then `/login`). OpenCode's free models, such as `opencode/big-pickle`, need no sign-in, and its other models come from the providers set up in OpenCode. As in T3 Code, OpenCode starts turned off; turn it on under **Settings → Providers**. **Settings → Providers** lists them under **Agents**, above Pi's accounts under **Pi**, and the model picker's rail keeps the two groups apart; Pi's own ChatGPT, Claude and GitHub Copilot sign-ins show as "ChatGPT (Pi)" and so on outside that list. tncode looks for them on your login shell's `PATH` and in the usual install folders, and **Settings → Providers → Runtime** sets a **Binary path**, **Launch arguments**, and Codex's `CODEX_HOME` or Claude's `CLAUDE_CONFIG_DIR`. tncode starts an OpenCode server on 127.0.0.1 for each thread; to use a server you run yourself, enter its **Server URL** and, if it has one, its **Server password**, which is stored in Keychain. Each provider's status shows whether its CLI was found and signed in, and its models come from the CLI. The agent keeps its own session; tncode keeps a copy of the messages beside the thread for the transcript, search and `@` thread references. Codex web search, Computer Use and other features of the agent's program work as they do in that agent. The model picker shows each agent's own options for the model, as T3 Code does. Its footer offers the speed: Codex's service tiers (**Standard**, **Fast** and any other tier Codex lists, such as **Ultrafast**) or Claude's **Fast Mode**, and Claude's **Ultracode** switch sits beside it. Under the effort levels come the other options: Claude's context window (200k or 1M) on the models that have one, Codex's cyber access program, and GitHub Copilot's session options such as its mode and agent. Claude Haiku 4.5 has **Thinking** on or off in place of effort levels, and Codex's models can also run at **Ultra**. The composer's model button shows a lightning bolt while a faster speed is on, Ultracode's icon while it is on, and the context window. Without a choice a model runs at the agent's own default: Codex reads `service_tier` from your Codex config. Commit messages from Codex or Claude use the writer model's speed and Claude options too. Tool approvals, questions and secret cards appear in tncode, and each agent also gets tncode's `request_secret` and `read_thread` tools over a local MCP connection. A side chat on an agent gets the main thread's recent messages as text. As in T3 Code, a started thread can move to another agent or another Claude account: pick its model in the thread, and the next message carries the conversation over as a **Context handoff**, shown in the transcript with the models it went from and to. Each agent keeps its own session, so moving back resumes it and hands over only what was said since. A thread moves between an agent and a Pi account the same way, in either direction: the transcript keeps showing the whole thread, and the side it moves to gets what it has not seen as a context handoff. A fork made on Pi starts at one of Pi's own replies. A thread on Pi changes to another Pi account's model inside its session, without a handoff. Commit messages from Codex or Claude use `codex exec` or `claude -p` without tools or a saved session, and OpenCode writes them in a session without tools that it then deletes; GitHub Copilot can't write them.

For a long task, open the model picker and choose **Codex → GPT-6.3 Astra**. Under **Effort**, choose **Persistent**. Codex can work on one request for hours and may use considerably more tokens. To turn it off, choose another effort level. **Persistent** appears only when your Codex CLI lists it for the selected model.

Pi uses the bundled Pi SDK and the accounts saved in `~/.pi/agent`, which the Pi command line shares. **Settings → Providers** lists the Pi providers you use. **Add provider** searches every provider Pi knows, grouped as sign-in, API key and local, and adds the one you choose; its **Setup** asks what Pi asks for that provider. Select a provider to sign in under **Setup**, rename it, hide or star its models, or add custom models. **Remove provider** in its editor takes it off the list and deletes its saved API key; threads on it keep running, and a saved sign-in stays in Pi. Turn a provider's switch off to keep it out of the model picker. API keys are stored in Keychain. The workspace index and Pi conversation files live in `~/.tncode`, and new worktrees go in `~/.tncode/worktrees` unless **Settings → Worktrees** names another folder.

**Settings → Threads → New threads → Model** sets the model new threads start with. Choose a project in **Applying settings for** at the top of the page to give that project its own model; its reset button returns the project to the default.

As in T3 Code, the model, effort and speed you last picked in a composer carry over: new threads start with them, even in a project with its own model. To let a project's own model come first, set **Settings → Threads → New threads → Start new threads with** to **Project model**. Projects without their own model still start with your last pick. A thread keeps the model it was first sent with, so a later pick in another thread doesn't change it. Changing **Model** for **All projects** replaces the last pick until you pick again.

Open **Settings** from the sidebar or press ⌘, to search the available controls. For example, search for **Default model** and press Return to change the model for new threads, or search for **Open source licenses** to read the packaged notices.

Switches and menus in Settings save as soon as you change them. A text field saves when you click outside it or close Settings, and a single-line field also saves when you press Return. A text field you are editing shows a highlighted border. Once a change is saved, **Saved** appears briefly next to the setting's name. If a value is rejected, the field shows the stored value again, or a message under the field explains why.

**Settings → Keybindings** lists the keyboard shortcuts, grouped as in T3 Code; the keys in this guide are the defaults. Select a shortcut, press the new keys, then select **Save**; Escape keeps the old one. **When** limits where a shortcut works, for example `!terminalFocus` everywhere but the terminal, and a warning marks keys that another command also uses there. A row's **…** menu resets, unassigns or removes it, and **Add keybinding** gives a command another key. Changes are saved in `keybindings.json` in the data folder, in T3 Code's format. The file button opens it in your editor; tncode reads your edits when you return to it. Settings search also finds each command.

**Settings → Threads → Snooze options** sets the choices in the Snooze menu. Add a duration or a local day and time. You can keep up to eight choices. **Reset to defaults** restores the preset list. Existing reminders keep their scheduled times.

**Settings → Threads → Add project starts in** sets the initial folder for adding or cloning a project. **Help → Show Welcome** or **Settings → About → Welcome page** reopens onboarding. Closing it returns to the selected draft.

**Usage** (the chart button at the bottom of the sidebar) shows token counts and USD costs recorded in local Pi conversation histories. Select a period, filter by project or provider, and select a model to inspect input, output and cache tokens. **Refresh usage** includes newly recorded replies. A total marked **+ unreported** includes only messages with a recorded value.

**Usage → Limits** shows the remaining share and reset time for each subscription window. Codex, Claude Code, and GitHub Copilot read limits from the account signed in to their CLI. OpenCode reads OpenCode Go's usage with the Go key saved on this Mac, or the workspace usage its server reports. Accounts connected through Pi have their own entries marked **(Pi)**. Only enabled subscription providers appear. The line on each bar shows where steady spending would leave you now. If the fill ends left of the line, you are spending faster than the window elapses. Opening Limits checks accounts whose last reading is more than 2 minutes old. **Refresh limits** checks again immediately.

A row above the buttons at the bottom of the sidebar shows each signed-in account's limits as a double ring: the outer ring is the 5-hour window and the inner ring the weekly allowance, or the monthly one. A dotted ring means the account does not report that window, and a ring turns red at 10% or less. Select the row to see every window with the time until it resets. Right-click it to open **Usage** or choose accounts, or choose them in **Settings → Appearance → Usage limits in sidebar**; turning every account off hides the row. While the row shows, the limits are checked every 15 minutes, or every 5 minutes when you sent a message or a reply ran in the last 30 minutes. They are also checked after a reply and when you open the row, unless they were checked in the last 2 minutes.

Select **Limits** on the composer's top edge to keep the current thread's provider limits open above the composer, and select it again to close them. The panel stays open across threads and launches until you close it. It checks again when it opens and after a reply, when the last check is more than 2 minutes old; its refresh button checks right away.

Press ⌘U to open Usage from the workspace. With focus on the report, C selects Cost, T selects Tokens, and L selects Limits. Press ⌘U again to close it.

If the app cannot read its workspace index, the startup screen shows the affected folder and offers **Retry**. If a valid previous index exists, **Restore Previous Workspace** restores that project and thread list and keeps the damaged index and conversation files.

**tncode → Appearance Settings…** changes the color scheme, themes and chat width across projects. Each changed row has a reset button; **Settings → General → Restore device defaults** resets them all.

**Settings → General → Restore device defaults** lists the local preferences it will change. Review the list, then choose **Confirm** to restore them.

## Schedule work and delegate to agents

Click the timer at the top of the sidebar to open **Scheduled tasks**, then **New task**. Choose a project and enter the prompt. Use **Fixed time** for a daily or weekday run, **Once** for a specific date, or **Interval** for a repeating timer. Each run starts a thread in the selected project without changing the conversation on screen. The Mac must be awake and tncode running to execute work.

Click a task to open its page. It shows the trigger, the next run and where runs post, and **Run history** lists the runs so far; click one to open its thread. Use the header to edit the task, run it now or pause it. **Model** sets the model and effort for the task's runs. Until you pick one, the task follows its project's model. A task that posts into one thread moves that thread to the task's model as each run starts. The same list is in **Settings → Scheduled tasks**.

Choose **New GitHub issue** or **New GitHub pull request** to start a thread when a matching item is opened in the project repository. Optionally filter on a label such as `bug`. Enter the investigation instructions in **Prompt** and the proposed next step in **Fix prompt after approval**. When the investigation finishes, review it in the thread and approve or decline the follow-up. An agent can also propose a scheduled task in chat. Review the prompt and timing in its approval card.

Ask a thread to delegate to a configured agent, for example “Have Claude implement this change in a separate worktree and Codex review the resulting commit.” Expand the subagent card to see which model is working, open the child thread, or stop it. Children can share a checkout or start from the parent checkout’s committed revision in their own worktree. A finished child returns its result to the parent thread. For execution on another machine, see [Delegate to a linked T3 environment](linked-delegation.md).

## Use threads from your phone

Remote access opens your threads in a browser on a phone or another computer in your [Tailscale](https://tailscale.com) tailnet. You can read a thread as the agent writes, start a new thread, send messages with images and text files, stop a turn and answer a tool approval. Nothing is opened to the internet.

Before the first use, install Tailscale on the Mac and the phone and sign in to the same tailnet on both. Then turn on **HTTPS Certificates** on the **DNS** page of the Tailscale admin console.

1. Open **Settings → Remote access** and turn on **Remote access**. tncode sets up Tailscale Serve and shows the address, for example `https://your-mac.your-tailnet.ts.net`.
2. Select **Pair a device**. A QR code and an eight-digit pairing code appear. The code works once, for five minutes.
3. Scan the QR code with the phone’s camera, or open the address in its browser. On an iPhone or iPad, tap **Share**, then **Add to Home Screen**, and open tncode from the Home Screen. The Home Screen app keeps its own sign-in, so pair there and not in Safari.
4. Enter the pairing code on the phone. The thread list opens, laid out as the Mac’s sidebar is in **Settings → Appearance**: pinned threads first, then each project’s threads (or every thread as a card, without **Group sidebar by project**), then **Snoozed** and **Settled**. With **Two-line folder rows** on, a row’s second line shows the Mac’s name, running terminals and subagents, linked pull requests and issues, and the provider. Tap a project to close or open it.
5. Tap a thread to open it. Type under the conversation and tap the arrow to send. While a turn runs, the button stops it; a message you send meanwhile waits in the thread’s queue and goes out after the turn, as a queued message does on the Mac.

To attach files, tap the paperclip in the composer and choose photos or files. A message takes up to 10 files. As in the Mac’s composer, they are PNG or JPEG images and text files up to 64 KB. Tap the **×** on an attachment to take it back before you send.

Tap a thumbnail in a message or table to enlarge it. Choose **Actual size** to pan across the image or **Fit to screen** to see it all. For sent attachments and images in the thread’s working folder, **Save image** downloads a PNG preview up to 4,096 pixels on its longest side. Files outside that folder and files reached through symbolic links are unavailable.

For an image hosted on another site, tap **Show image from** followed by the site’s name. Your device contacts that site only when you ask to see the image. Choose **Open original** to open it on the site. Images served over plain HTTP appear as links.

HTML previews appear in the conversation. Your device requests each preview from the Mac as you scroll to it. The preview runs in a separate frame and cannot read the conversation.

To start a thread, tap the pencil at the top of the list. Tap the project name to choose another project, or tap **or start without a project**. The thread starts on the Mac in the background, and the Mac keeps showing the thread it had open.

Under the composer of a new thread, the left button names where the thread will run: **Current checkout** or **New worktree**, as the project’s Workspace setting says. Tap it to choose the other, or **Previous worktree** when another thread in the project used one. For a new worktree, tncode makes the worktree before the agent starts. A project without a Git repository has no choice here.

The right button names the mode the thread’s tools run in and where it is set, for example **Automatic review · Project settings**. Tap it to pick another mode. The pick changes that setting on the Mac: the project’s permission for the provider, which **Provider default** hands back to the provider, or the provider’s base permission for a thread without a project. It then applies to every thread that follows the setting. A thread you already opened has the same button under its composer. A delegated thread changes only its own mode.

To change the model, tap the model’s name in the composer. The picker lists what the Mac’s picker lists: your starred models, then each provider’s models, and below them the effort, the other options, the speed and Ultracode of the model in use. A pick in a thread is saved on the Mac and applies from the thread’s next message. A pick in a new thread applies when the thread starts. A star you set here shows in the Mac’s picker too. An account that still needs a sign-in says so; set it up in **Settings → Providers** on the Mac.

To clear a thread from the list, swipe its row to the left and tap **Settle**, or **Snooze** to pick one of the Mac’s snooze times. A snoozed row offers **Wake**, and a settled one **Un-settle**. Press a row for a moment for its menu, which also pins and unpins the thread and dismisses a Woke mark.

The filter button beside the pencil limits the list to the projects or the project group you choose. The choice is kept on the device and does not change the Mac’s sidebar. The rings at the bottom show what is left of each account’s usage limits, for the accounts the Mac’s sidebar shows; tap them for each window and its reset time.

When the agent asks to run a tool, **Decline** and **Approve** appear above the composer. A question from the agent is shown, and answered on the Mac. The Mac must be awake and tncode running.

**Devices** lists each paired device with the Tailscale account it paired from. A device keeps working only while it is signed in to that account. Select **Remove** to sign a device out, or tap the gear on the phone’s thread list and choose **Disconnect this device**.

Turning remote access off, or quitting tncode, removes the Tailscale Serve entry. tncode uses HTTPS port 443, 8443 or 10000, whichever is free, and never replaces a Serve configuration it did not make.

## Work in a Git checkout

1. In a draft, click **Current checkout** below the composer or press ⌘⇧X to open the **Workspace** menu. Choose **New worktree** to prepare a separate checkout. If another thread in this project used a worktree, choose **Previous worktree** to reuse it. To name the new branch or select another existing worktree, right-click the workspace control and choose **Thread workspace**.
2. Send the first message to create a new worktree. If preparation fails, correct the problem and select **Retry** in that thread. The app keeps the prompt and failed stage across relaunch. Before Pi starts the turn, **Cancel** returns the text to the draft. **Work locally** sends it from the project folder.
3. Open **Changes** in the thread header. Select a file to read its unstaged or staged patch. Use the file's stage or unstage button to change the index.
4. Check the files to include and select **Commit**. Enter a subject to commit directly. Leave it empty to generate a subject and optional body with Pi. In **Settings → Source Control**, choose repository conventions, Conventional Commits, or custom instructions and an optional writer model. A generated commit preserves excluded staging. With a typed subject, excluded files keep their working copies and their staged changes become unstaged when the commit succeeds.
5. Use **Toggle terminal drawer** in the header (⌘J) to start an interactive shell in the thread's directory. The buttons at the terminal's top right open a new terminal, split it horizontally or vertically, or close it; with several terminals they sit above the terminal list. Press ⌘⇧[ or ⌘⇧] to move between panes. Drag the top edge to adjust the drawer height for that thread. ⌘J and ⌘W in a terminal both hide it; hiding keeps the drawer height and shells. Confirm **Close Terminal** to end the selected shell.

**Settings → Threads → New threads → Workspace** sets the default to **Current checkout** or **New worktree**. Choose a project in **Applying settings for** to set its own default. Its reset button restores the **All projects** setting. A new worktree starts from the default branch, or the checked-out branch when the repository has no default. Use the branch button below the composer to change the base before the first send. The new branch name starts with `thread-` followed by the first eight characters of the thread ID. In a folder without a Git repository, the thread works in the project folder.

**Settings → Worktrees → Worktree location** sets the storage folder for new checkouts. An existing checkout or a checkout awaiting Retry keeps its saved path.

Use the branch button or ⌘⇧G to search local and cached remote refs. Type a name that isn't listed and choose **Create new ref** to create a branch. Selecting a branch that already has a linked checkout moves the thread to that checkout.

For a new worktree, **Start from remote** defaults to on. On the first send, tncode fetches the selected branch's upstream, or the same branch on `origin`. If the remote has no such branch, the app uses the local ref. Turn the option off to start at the selected local or cached ref. **Settings → Worktrees** changes the default for future drafts.

Open **Files** to search or browse the selected checkout. Small text files save after a short pause in typing. A read-only file keeps pending edits until write access returns. If another program replaces or edits the file, copy your pending text or choose **Discard Edits** to reload the disk version.

In Markdown files, select **Show rendered markdown** to read headings and links, then **Show markdown source** to edit. CSV and TSV files open as tables. **Show source** opens the original text, including quoting and line breaks.

If a worktree moves while an edit is pending, select its new path in the draft's workspace menu. The editor reconnects the draft to the same checkout. **Unsaved Files** above the file list also lets you copy or discard pending text from an old location.

Select an image to see its dimensions, change its zoom, or open the expanded preview. Select a PDF to page through it, fit its width, or search its text. **Retry** reloads a file after you replace a damaged copy.

For a standalone SQLite database, select a table and use **Previous Rows** and **Next Rows** to read it in pages of 50. Files reads a snapshot of the selected checkout's database. If it is in WAL mode or has a rollback journal, open a standalone copy.

Open a ZIP, JAR, TAR, TAR.GZ, TGZ, or GZIP file to browse its entries. Select a text file or image to preview it. Files reads the members in memory and leaves the archive and checkout untouched.

For text files over 1 MiB, enter a line number in **Go to Line** or use **Next Page** and **Previous Page**. Each page holds up to 32 lines. Lines longer than 16 KiB show their first 16 KiB, up to a complete UTF-8 character.

Open **Browser** in the thread header. Enter a URL, a host such as `localhost:5173`, or search terms, then press Return. **tncode → Browser Settings…** selects the search engine. A custom HTTP or HTTPS search URL uses `%s` for the query. Use **New Browser Tab** to choose the Default or Alternate profile. Tabs keep their own history and zoom. Tabs in the same thread and profile share temporary website data until you quit the app.

Choose **Open Mini Player** to keep the page over the conversation. Drag the arrow handle to move it or drag an edge to resize it. **Open in Browser Panel** returns the page to its tab. **Open in Floating Window** moves it to a separate macOS window.

With the page focused, press ⌘F or choose **Find on page**. Return and ⇧Return step through matches in that tab. Escape returns focus to the page.

An unfinished custom search URL stays editable after you save it. Until the URL contains a usable `%s` placeholder, address-bar searches use DuckDuckGo. **Reset** beside **Search engine** restores DuckDuckGo and clears the custom URL.

Select **Pull requests** at the bottom of the sidebar to browse PRs across your registered GitHub.com projects. Filter by project, people, labels, review or check status, and save a view to reuse its filters. Each PR opens in its own tab. **Issues** lists issues for the current checkout. **Back** returns to the conversation.

A file a reply names opens from the chat, as in T3 Code: a Markdown link to it, a path in inline code such as `Sources/Foo.swift:42`, or an absolute path in the text is a link when the file exists. Click it to open the file in **Files** at that line; ⌘-click, a file outside the thread's checkout, or an app opens in its default app. Code blocks in replies are syntax-highlighted for common languages, and `diff` blocks colour added and removed lines.

Ask the agent to show a screenshot in its reply or compare two designs side by side. For a single screenshot, tncode asks the agent to use a Markdown image in the thread’s working folder. Keep that image in place so the reply can still display it later.

For an HTML comparison, the agent can call `show_widget` with HTML or SVG. With **Full access**, it can also pass an HTML file from the working folder. tncode saves a copy in the thread history and embeds local PNG, JPEG, WebP and GIF images referenced by `<img src>`. Those files must also be in the working folder. The saved preview can still display them after the original files move.

A reply's one-line shell command (a `sh`, `bash`, `zsh` or `fish` code block) has a **Run in terminal** button, as in T3 Code. tncode adds a note to each agent's system prompt that asks it to put a command you might run in its own `sh` code block, as the Claude desktop app does for Claude Code. A command in a `text` block or an untagged one gets no button. The button opens the thread's terminal and types the command at the prompt, in a new terminal when the selected one is busy. When the command ends, tncode sends the thread its exit code and output as the next message, so the agent carries on by itself; during a turn the report waits in the queue. This needs zsh or fish as your shell: tncode starts them with hooks that mark each command's start and end. In another shell the command runs without a report.

Click a PR link in chat to open its thread panel. A link to a comment opens **Timeline**. A link to a changed line opens **Code**. Command-click opens GitHub. **Settings → Diffs & pull requests** controls where ordinary clicks open.

In **Summary**, read the formatted description, edit it or the title, manage reviewers and labels, and inspect checks and review threads. **Pull request actions** shows the operations available to your GitHub account for the current head and base branch. Choose a merge method and confirm the PR and commit to merge. For a native GitHub stack, use the stack menu to select the layer to act through.

The comment editor also offers **Close with comment** or **Reopen with comment** when your GitHub account can change the PR state. If GitHub accepts the comment and the state change fails, use **Pull request actions** to retry the state change.

**Code** opens with the changed files folded. Expand a path to read its diff, or use the file-tree button to jump to a file. You can switch commits and diff layouts, mark files viewed, and queue line or range comments. The speech-bubble button at the bottom right opens **Comment** and **Review**. Submit a review to send queued notes with a comment, approval, or request for changes. Draft reviews survive relaunch.

**Timeline** shows the newest events first and groups comments into expandable conversations. Follow a link to a comment to open its group directly. Moving between **Code** and **Timeline** reuses the loaded diff and history. Choose **Refresh pull request** in the actions menu to read the current state again.

Enable **Review guides** in **Settings → Source control & issues** to add the **Guide** tab. Select **Write guide** to generate a tour of the displayed revision with the configured model. You can jump to the cited lines, ask about them in chat, and finish a review from the guide.

Open **Linked items** from the right panel's + menu (L). **Link pull request** accepts a GitHub.com PR URL or a PR number from the thread's checkout. **Link issue** accepts an issue in that checkout. **Link to thread** in Issue details fills in the issue URL. The links stay with the selected thread across relaunch.

A thread also keeps the PR opened from its own branch, even one pushed without `-u`, so you don't have to link it. A thread in its own worktree picks it up when you open the thread or when a turn ends. A thread on the project checkout picks it up only when one of its own turns ends on that branch. The PR's number and state show under the thread title in the sidebar and in the thread details. When it merges or closes after your last message, the thread moves to **Settled**. To keep merged threads where they are, turn off **Auto-settle merged threads** in **Settings → Threads**.

From either Issue detail view, edit the title or description and select **Save**, or enter a comment and select **Comment**. If GitHub’s acknowledgement is lost, **Check result** reads the issue for the submitted text. The app keeps the pending comment through relaunch and enables submission again when it can confirm the new comment.

Use the controls beside **Labels** and **Assignees** to add or remove a label or person. Open the issue's state menu to choose one of the repository's available statuses. **Close issue** and **Reopen issue** follow your GitHub account's permissions. You can also ask the agent to file an issue, link it to the thread, comment on it, or change its state. For example, “File an issue for the failing import and link it here.”

To resume a thread when GitHub reports changes, turn on **Automatically watch linked pull requests** in **Settings → Threads**. This applies to open PRs linked after you turn it on. For an individual PR, choose **Watch for changes** or **Stop watching** in its **Linked items** menu. You can also ask the agent to watch a PR.

**Watched pull request changes** in **Settings → Threads** sets what a watch does with each change: **Do nothing**, **Report**, or **Fix automatically**. **Report** starts a turn in which the agent reads the change and replies without changing anything. **Fix automatically** also lets it commit and push to the PR's branch, as long as the thread's checkout is on that branch. Merge conflicts and failing checks start as **Fix automatically**. New comments and reviews, passing checks, and a merge or close start as **Do nothing**. The agent resolves conflicts by merging the base branch, without a rebase or force push. After 3 fixes that leave checks failing, the watch reports the failures instead. A watch you ask the agent to start reports every change and still fixes what the settings allow.

A workflow awaiting maintainer approval always wakes the thread, once for that commit. If an unmerged PR leaves the merge queue, the thread receives GitHub's reason when one is available. Watches run while tncode is open and resume after relaunch.

For a failed GitHub Actions check, choose **View log** to read up to the last 200 lines and 96 KiB of the selected job. **Retry** fetches it again after access is restored.

Pull Requests uses the GitHub CLI (`gh`) on your login shell's `PATH` or in a standard Homebrew or MacPorts location. tncode reads the shell's `PATH` once at startup, including when you open the app from the Dock. Restart tncode after changing your shell's `PATH`. Sign in to GitHub CLI from Terminal before opening the list. The app uses the checkout's GitHub.com `origin` fetch remote or its sole GitHub.com fetch repository.

To open a specific folder when launching a new instance, run:

```sh
open -na "dist/tncode.app" --args --project "/path/to/project"
```

## Verify the app locally

Run the headless suite while using your Mac. It exercises the Pi worker, saved conversations, and checkout Git operations with private fixtures, and runs every Swift test that does not create AppKit windows. Tests that create windows call `requireTestDesktop()` first and skip unless `TNCODE_TEST_DESKTOP=dedicated` is set, so plain `swift test` leaves your screen and keyboard alone. Any other skipped test makes the run fail.

```sh
node scripts/verify-headless.mjs
```

To test Keychain access across releases, run the following check with `rcodesign` 0.29.0 and an unlocked login keychain. It signs two command-line clients with a temporary certificate, creates a disposable Keychain item, reads and updates it from the second build, and removes it. It also checks that each side rejects a peer with the wrong signature. The check disables Keychain prompts in the test processes.

```sh
bash scripts/verify-keychain-update.sh /path/to/rcodesign
```

For the full native UI suite, use a separate macOS login session or virtual machine with Accessibility and keyboard input access for the test driver. Build the app and run the following commands inside that session.

```sh
export TNCODE_TEST_DESKTOP=dedicated
swift test -c release
swiftc -module-cache-path .build/ax-cache scripts/ax.swift -o .build/ax
node scripts/verify-app.mjs "$PWD/.build/ax" --fixture-model
node scripts/verify-app.mjs "$PWD/.build/ax" --fixture-model --worktree
node scripts/verify-app.mjs "$PWD/.build/ax" --usage-only
node scripts/verify-app.mjs "$PWD/.build/ax" --workspace-controls-only
node scripts/verify-app.mjs "$PWD/.build/ax" --conversation-controls-only
node scripts/verify-app.mjs "$PWD/.build/ax" --project-flows-only
node scripts/verify-native-paste.mjs "$PWD/.build/ax" "dist/tncode.app"
node scripts/verify-app.mjs "$PWD/.build/ax" --thread-actions-only
node scripts/verify-app.mjs "$PWD/.build/ax" --queue-edit-only
node scripts/verify-app.mjs "$PWD/.build/ax" --sidebar-and-checks-only
node scripts/verify-app.mjs "$PWD/.build/ax" --image-preview-only
node scripts/verify-text-attachment-save.mjs --foreground "$PWD/.build/ax" "dist/tncode.app"
node scripts/verify-app.mjs "$PWD/.build/ax" --new-thread-routes-only
node scripts/verify-app.mjs "$PWD/.build/ax" --draft-projects-only
node scripts/verify-app.mjs "$PWD/.build/ax" --palette-files-only
node scripts/verify-app.mjs "$PWD/.build/ax" --startup-draft-only
node scripts/verify-app.mjs "$PWD/.build/ax" --recovery-actions-only
node scripts/verify-app.mjs "$PWD/.build/ax" --pr-files-only
node scripts/verify-app.mjs "$PWD/.build/ax" --right-terminal-only
node scripts/verify-app.mjs "$PWD/.build/ax" --model-account-only
node scripts/verify-app.mjs "$PWD/.build/ax" --side-chat-only
node scripts/verify-app.mjs "$PWD/.build/ax" --settings-links-only
node scripts/verify-app.mjs "$PWD/.build/ax" --chat-settings-only
node scripts/verify-app.mjs "$PWD/.build/ax" --prompt-links-only
node scripts/verify-app.mjs "$PWD/.build/ax" --pr-prompt-links-only
node scripts/verify-app.mjs "$PWD/.build/ax" --issue-edits-only
node scripts/verify-draft-links.mjs "$PWD/.build/ax" "dist/tncode.app"
node scripts/verify-app.mjs "$PWD/.build/ax" --local-changes-only
node scripts/verify-app.mjs "$PWD/.build/ax" --sqlite-files-only
node scripts/verify-app.mjs "$PWD/.build/ax" --archive-files-only
node scripts/verify-app.mjs "$PWD/.build/ax" --browser-find-only
node scripts/verify-app.mjs "$PWD/.build/ax" --browser-find-keys-only
node scripts/verify-app.mjs "$PWD/.build/ax" --browser-search-settings-only
node scripts/verify-commit-generation.mjs "$PWD/.build/ax" "dist/tncode.app"
node scripts/verify-stop-retry.mjs "dist/tncode.app" "$PWD/.build/ax"
node scripts/verify-app.mjs "$PWD/.build/ax" --snooze-only
node scripts/verify-app.mjs "$PWD/.build/ax" --snooze-options-only
node scripts/verify-app.mjs "$PWD/.build/ax" --project-settings-only
node scripts/verify-app.mjs "$PWD/.build/ax" --project-icons-only
node scripts/verify-app.mjs "$PWD/.build/ax" --archived-threads-only
node scripts/verify-file-drops.mjs "$PWD/.build/ax" "dist/tncode.app"
node scripts/verify-attachments.mjs --release-suite "dist/tncode.app"
```

The app verifier writes its report under `dist/verification-*/logs`. The neighboring `fixture` link points to the test data in a temporary folder outside the source checkout. Model turns use a disposable Keychain item. The worktree run checks failure and retry, terminal lifetime, selected commits, and PR details from the mock GitHub CLI. The file-drop verifier moves the pointer across a disposable source window and the app. The release suite supplies loopback providers for both the attachment and question tests. To test real local model replies, run Ollama on port 18541 with `smollm2:135m` installed and omit `--fixture-model`.

The desktop verifier runs a private copy of the named build. Every real-app scenario checks for `TNCODE_TEST_DESKTOP=dedicated` before starting. The idle timer can delay those scenarios within the dedicated session.

The startup-draft, recovery-actions, PR-files, right-terminal, model-account, side-chat, settings-links, chat-settings, prompt-links, PR-prompt-links, issue-edits, queue-edit, snooze-options, and local-changes scenarios use background Accessibility actions. They can run while another application has keyboard focus. The settings-links check opens the packaged version and license list while retaining an unsaved project model edit. The PR-link check clones from a local Git mirror and changes the simulated PR head before confirmation. The issue-edits check uses a private mock GitHub CLI and counts its requests across two app restarts.

The model-account check routes an existing conversation and a fresh draft after a project settings reset. The side-chat check holds the first parent turn, verifies the child's reply, and follows its attachment back into the parent after relaunch. The separate Stop-retry verifier holds the private app's Pi worker for the ten-second retry. Its watchdog releases that worker on controller exit or after 18 seconds.

`logs/artifact.json` records the bundle's code directory hash and bundled Pi version. Its SHA-256 digests cover the app executable, Pi worker, Accessibility driver, verification scripts, fixture modules, and the private copy of the mock GitHub CLI.

To test which network connections the packaged Pi helper attempts during startup, idle time, an explicit local turn, and shutdown, run `node scripts/verify-default-telemetry.mjs`. It checks the Node network and child-process APIs against a loopback receiver and applies a macOS process sandbox. Native app and WebKit traffic require separate observation.

### Check the sidebar project scope

After `node scripts/verify-app.mjs "$PWD/.build/ax" --sidebar-and-checks-only` in the dedicated session, the report is in `dist/verification-*/logs/report.txt`. The fixture starts with Alpha and Beta threads, Gamma's active unsent draft, and an empty project.

1. Right-click the sidebar folder button (`thread-filters`) and enable **Group by Project**. Open the filter and press Return. Confirm **All projects** closes the picker and Gamma's draft stays open.
2. Open the picker and click Alpha. Reopen the picker and Shift-click Beta twice to add and remove it. Search for an unmatched title in **Search projects** (`project-filter-search`). Confirm **No matching projects** (`project-filter-no-results`) appears and Return keeps the picker open.
3. Replace the query with `a`. Press Down to highlight Beta. Press Shift-Return to add Beta, then press it again to remove Beta. Confirm the query stays in the field. Add Beta again and press Escape to close the picker. Collapse Alpha, quit, and reopen the fixture. Confirm the saved scope contains Alpha and Beta, Alpha stays collapsed, and Gamma's unsent draft is still active.
4. Choose **All projects** (`project-filter-all`). Reopen the picker, search for `EMPTY`, and press Return. Confirm the picker closes and the sidebar offers **Show All Projects** (`sidebar-clear-project-scope`). Press it to restore the full scope.
5. Open the context menu on Beta's inactive thread. Choose **Filter by Beta**, then reopen the menu and choose **Show All Projects** (`thread-project-scope`). Confirm both actions keep Gamma's draft active.

In the dedicated session, run `swift test --filter SidebarPersistenceTests` for the offscreen AppKit check that sends Shift-Return while the search field contains marked text.

### Verify GitHub reads

From the repository root, run the Swift verifier with the mock GitHub CLI. It creates a disposable repository and linked worktree. It checks PR and Issue reads, search, pagination, retry, and responses that arrive after a newer request.

```sh
mkdir -p .build
swiftc -module-cache-path .build/pr-test-cache \
    Sources/tncode/GitWorkspace.swift Sources/tncode/LoginShellEnvironment.swift \
    Sources/tncode/GitHubPullRequests.swift Sources/tncode/GitHubPartialRead.swift \
    Sources/tncode/GitHubPullRequestFiles.swift \
    Sources/tncode/GitHubBrowse.swift \
    scripts/verify-github-pull-requests.swift -o .build/verify-github-pull-requests
.build/verify-github-pull-requests "$PWD/scripts/fixtures/github-read"
```

With a signed-in GitHub CLI, `.build/verify-github-pull-requests --public-cli` checks real list, label-search, pagination, and detail responses for the public `cli/cli` repository. It uses a temporary local checkout.

For a packaged-app check, initialize a disposable checkout with fetch remote `git@github.com:fixture/workspace.git`. Launch the app binary with `scripts/fixtures/github-read` on the front of PATH. Pass the checkout with `--project` and a disposable app store with `--workspace`. Set `PI_GH_FIXTURE_STATE` to a file containing `initial`.

- Open `pull-requests` and switch tabs with `github-tab-pull-requests` or `github-tab-issues`. Each list uses the `pr-` or `issue-` prefix for `checkout`, `repository`, `search`, `search-submit`, `filter`, `refresh`, and `load-more`.
- Search for `label:bug`. The PR list shows `pr-row-42`, then adds `pr-row-44`. The Issue list shows `issue-row-71`, then adds `issue-row-73`. In the Issue list, select **Closed** to see `issue-row-70`. Search for `empty` with **Open** selected to exercise `list-empty` and `search-clear`.
- Select `pr-row-42` to inspect `pr-detail-title`, `pr-check-status-0`, `pr-open`, and `pr-check-open-0`. Select `issue-row-71` to inspect `issue-detail-title`, `issue-detail-state`, `issue-detail-author`, `issue-detail-labels`, `issue-detail-body`, and `issue-open`. The Swift verifier checks link destinations.
- Change the fixture state to `updated` and refresh to see a changed PR head and Issue description. Use `no-auth` or `network` with list refresh to exercise `list-error` and `list-retry`. Use `page-error` with **Load more** to exercise `page-error` and `page-retry`. Use `missing` with `issue-detail-refresh` to exercise `issue-detail-error` and `issue-detail-retry`. Restore `initial` before retrying. Close the browser with `pr-close`.
