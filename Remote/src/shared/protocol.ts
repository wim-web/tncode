// What the Mac app, this server and the page say to each other. RemoteAccess.swift and RemoteThreadFeed.swift hold
// the Swift side of the same shapes.

/** The sidebar's status word for a thread (`SidebarRowState.Badge`). */
export type ThreadStatus = "preparing" | "working" | "waiting" | "approval" | "input" | "failed" | "woke" | "done";

export interface ThreadRow {
  id: string;
  title: string;
  status?: ThreadStatus;
  /** Milliseconds since 1970. */
  updatedAt?: number;
  /** A quiet row: regular weight and dimmer text, as the Mac sidebar draws it. */
  receded?: boolean;
  /** When the running turn began, for the time beside Working. */
  workingSince?: number;
  /** The project's name, for a thread listed outside its folder: on a shelf, or as a card. */
  project?: string;
  /** The folder such a thread belongs to, for the device's project filter. */
  projectID?: string;
  /** The letters of the project's icon, on a card. */
  monogram?: string;
  /** When a snoozed thread wakes. */
  wakesAt?: number;
  /** Pinned above the folders. */
  pinned?: boolean;
  /** A message typed on the Mac and left unsent. */
  unsent?: boolean;
  /** How many of the thread's terminals and of its agent's own subagents run something now. */
  terminals?: number;
  subagents?: number;
  pullRequest?: PullRequestBadge;
  issues?: { text: string; label: string };
  /** The mark of the thread's provider. */
  provider?: ProviderLogoName;
  /** Whether the Mac would offer Snooze for it now. */
  canSnooze?: boolean;
}

/** A row's pull request badge: the number (or `+count`), the state its glyph and color follow, and CI. */
export interface PullRequestBadge {
  text: string;
  /** Left out until the pull request has been read. */
  state?: "open" | "draft" | "merged" | "closed";
  checks?: "passed" | "pending" | "failed";
  label: string;
}

/** The machine the threads run on, which a row's second line names. */
export interface Machine {
  kind: "laptop" | "desktop" | "macMini" | "macStudio" | "server";
  label: string;
}

/** The providers whose mark the Mac draws; the page draws the same ones. */
export type ProviderLogoName = "openai" | "claude" | "anthropic" | "github" | "opencode";

/**
 * A model as the composer's model button names it: its short name and the level it runs at, then a lightning bolt
 * for a faster speed, Ultracode's mark while it is on, and the context window.
 */
export interface ModelName {
  provider: string;
  name: string;
  effort?: string;
  logo?: ProviderLogoName;
  speed?: "fast" | "ultrafast";
  ultracode?: boolean;
  context?: string;
}

/** A switch's state, or the choice a select runs at. */
export type OptionValue = boolean | string;

/**
 * The model a device names: an account's model, with the level and the options chosen for it. The Mac looks each
 * part up among what it offers.
 */
export interface ModelChoice {
  account: string;
  model: string;
  /** Left out, the model runs at its default level. */
  level?: string;
  options?: Record<string, OptionValue>;
}

/** One thing done in the model picker. */
export type ModelChange =
  | { kind: "model"; account: string; model: string }
  | { kind: "level"; level: string }
  | { kind: "option"; id: string; value: OptionValue }
  /** Stars the model, or takes its star away. */
  | { kind: "favorite"; account: string; model: string };

export interface PickerModel {
  id: string;
  name: string;
  /** Why it cannot be chosen. */
  unavailable?: string;
  favorite?: boolean;
}

/** One account in the picker's rail. */
export interface PickerProvider {
  /** The account, which a choice names beside the model. */
  id: string;
  title: string;
  logo?: ProviderLogoName;
  /** The letter on the tile of a provider without a logo. */
  initial?: string;
  /** The agent the account belongs to: an agent's accounts share one button in the rail. */
  family?: string;
  familyTitle?: string;
  /** Agents come before the other accounts in the rail. */
  agent?: boolean;
  /** Why the account cannot run yet. Only the model in use is listed for it then. */
  setup?: string;
  models: PickerModel[];
}

/** A switch, or a select with its choices. */
export interface PickerOption {
  id: string;
  label: string;
  detail?: string;
  value?: OptionValue;
  /** The value as a row shows it. */
  valueLabel: string;
  choices?: { id: string; label: string; detail?: string; isDefault?: boolean }[];
}

export interface PickerSpeed {
  /** The option a tier sets. */
  option: string;
  tiers: { id: string; label: string; detail?: string; mark?: "fast" | "ultrafast"; value: OptionValue }[];
  selected: string;
}

/** The Mac's model picker: the accounts with their models, and what the model chosen now offers. */
export interface ModelPicker {
  providers: PickerProvider[];
  /** The model chosen now. A new thread's is handed back to the Mac when the thread starts. */
  choice: ModelChoice;
  /** The model's full name, beside the effort heading. */
  name: string;
  chip: ModelName;
  /** The effort levels, for a model with more than one. */
  effort?: { levels: { id: string; label: string }[]; selected: string; defaultLevel: string };
  /** Thinking on or off, for a model without effort levels. */
  thinking?: PickerOption;
  /** The options listed under the effort. */
  options?: PickerOption[];
  speed?: PickerSpeed;
  ultracode?: PickerOption;
  /** Why nothing can be chosen now. */
  disabled?: string;
}

/** Where a thread about to start runs: the project's checkout, a new worktree, or the worktree its latest thread in one runs in. */
export type WorkspaceChoice = "local" | "worktree" | "previous";

/** The Mac draft's Workspace menu for a project. A project without a Git repository has one choice alone. */
export interface WorkspacePicker {
  choices: { id: WorkspaceChoice; label: string; detail?: string }[];
  /** Where New thread starts there. */
  selected: WorkspaceChoice;
}

/** The modes a thread's tools run in, from the most to the least supervised. */
export type PermissionMode = "supervised" | "autoAcceptEdits" | "auto" | "fullAccess";

/** The composer's permissions button: the mode, and its name with where it is set ("Automatic review · Project settings"). */
export interface PermissionName {
  mode: PermissionMode;
  label: string;
}

/** A pick in the permissions sheet: a mode, or none to follow the provider's base setting again. */
export interface PermissionChange {
  mode: PermissionMode | null;
}

/**
 * The permissions a device can pick for a thread. A pick sets what `scope` names: the project's setting for the
 * provider, the provider's base setting (for a thread without a project), or the mode of a delegated thread alone.
 */
export interface PermissionPicker {
  chip: PermissionName;
  scope: "project" | "provider" | "thread";
  provider: string;
  project?: string;
  modes: { id: PermissionMode; title: string; summary: string }[];
  /** The mode picked for the scope. None while a project follows the base setting. */
  selected?: PermissionMode;
  /** The base setting's mode, which a project follows until it picks one. */
  base?: string;
  /** Why nothing can be picked. */
  disabled?: string;
}

export interface ProjectFolder {
  id: string;
  title: string;
  /** The two letters of the project's icon. */
  monogram: string;
  threads: ThreadRow[];
  /** The folder of the threads without a project. A new one of those names no project. */
  scratch?: boolean;
  /** The model a new thread here starts on. */
  model?: ModelName;
}

/** A thread listed outside its folder, with its project's name: a card, or a row on the snoozed or settled shelf. */
export interface ShelfRow extends ThreadRow {
  project: string;
}

/** A named set of projects (Settings' project groups), which the filter shows in one tap. */
export interface ProjectGroup {
  id: string;
  name: string;
  projects: string[];
}

/**
 * The sidebar, laid out as the Mac's Settings → Appearance lays it out: the pinned threads as cards, then each
 * project's folder, or, ungrouped, every thread as a card in the sidebar's own order, then the two shelves.
 */
export interface ThreadList {
  /** Threads are grouped in project folders. Left out by a Mac that says nothing of its layout: folders, then. */
  grouped?: boolean;
  /** A folder's threads take two lines: the title, then the machine, pull requests, issues and provider. */
  multiline?: boolean;
  machine?: Machine;
  pinned?: ShelfRow[];
  /** Every other listed thread, when they are not grouped. The folders then hold none. */
  active?: ShelfRow[];
  projects: ProjectFolder[];
  snoozed: ShelfRow[];
  settled: ShelfRow[];
  groups?: ProjectGroup[];
  /** The model a new thread without a project starts on. */
  scratchModel?: ModelName;
}

/** What a device does to a thread's row, as the Mac sidebar's row controls and menu do. */
export type RowAction = "settle" | "unsettle" | "pin" | "unpin" | "wake" | "dismissWoke";

/** A choice in the Snooze menu: one of the Mac's presets, with the time the thread would wake. */
export interface SnoozeOption {
  id: string;
  label: string;
  detail: string;
}

/** One window of an account's subscription limits. */
export interface LimitWindow {
  id: string;
  /** "5h", "Week", "Week · Opus". */
  label: string;
  /** The share left, 0 to 100. */
  remaining: number;
  resetsAt?: number;
}

/** An account's limits as the Mac sidebar's rings show them. */
export interface AccountLimits {
  id: string;
  /** "Claude · Max". */
  title: string;
  /** The mark in the middle of the account's rings. */
  logo?: ProviderLogoName;
  /** The provider's own color for its rings, where it has one. */
  color?: string;
  /** Why the limits could not be read. */
  failure?: string;
  windows: LimitWindow[];
  /** The windows of the double ring: 5 hours outside, the week (or month) inside. */
  outer?: string;
  inner?: string;
}

/** The most files a message from a device carries. The Mac composer takes more, but a phone's picker does not need them. */
export const maxFilesPerMessage = 10;
/** The largest file a device sends: the Mac composer reads an image of up to 50 MB and shrinks it to fit. */
export const maxUploadBytes = 50 * 1024 * 1024;

/** A file a device sent ahead of the message it goes with. */
export interface Upload {
  /** The name the server keeps the file under. */
  id: string;
  /** The file's own name. */
  name: string;
}

export interface Message {
  id: string;
  role: "user" | "assistant";
  text: string;
  /** An update the agent wrote on the way to its answer. */
  progress?: boolean;
  incomplete?: "interrupted" | "truncated";
  attachments?: string[];
  imageAttachments?: { index: number; id: string }[];
  widget?: boolean;
  visualizations?: VisualizationReference[];
}

export interface VisualizationReference {
  line: number;
  title: string;
}

export type Phase = "closed" | "connecting" | "ready" | "running" | "stopping" | "stopTimedOut";

/** Everything about a thread but its messages and the reply being written. */
export interface ThreadState {
  title?: string;
  project?: string;
  monogram?: string;
  phase: Phase;
  /** What the agent is doing now: a tool's name or a command. */
  activity?: string;
  workingSince?: number;
  approval?: { id: string; title: string; directory?: string; details: string };
  question?: { questions: string[] };
  error?: string;
  /** The thread was deleted or archived while a device showed it. */
  missing?: boolean;
  /** Messages waiting for the running turn to end. */
  queued?: { id: string; text: string; attachments?: string[] }[];
  model?: ModelName;
  /** The composer's permissions button, where the Mac shows one. */
  permission?: PermissionName;
  /** Why the thread takes no messages, when it does not. */
  readOnly?: string;
}

/** A thread's news: the messages from `from` on and the reply's text from `partialFrom` on (UTF-16 units). */
export interface ThreadUpdate extends ThreadState {
  from: number;
  messages: Message[];
  partialFrom: number;
  partial: string;
}

export interface Device {
  id: string;
  /** SHA-256 of the token in the device's cookie. */
  tokenHash: string;
  /** The Tailscale account the device paired from. */
  login: string;
  name: string;
}

export type ImageRequest = {
  type: "image";
  threadID: string;
  messageID: string;
  size: "thumb" | "full";
} & ({ path: string; attachmentID?: never } | { attachmentID: string; path?: never });

export type PreviewSource = { kind: "widget"; line?: never } | { kind: "visualization"; line: number };

export type PreviewRequest = { type: "preview"; threadID: string; messageID: string } & PreviewSource;

/**
 * What the page asks the app to do: in a thread, or to start one (`projectID` null for one without a project).
 * `model` asks for a thread's model picker, after `change` if there is one; `draftModel` for the picker of a thread
 * about to start, for the `choice` made so far. `permission` and `draftPermission` ask the same of a thread's
 * permissions, and `draftWorkspace` where a thread about to start in a project can run. `row` settles, pins or wakes
 * a thread from the list; `snoozeOptions` asks for its Snooze menu and `snooze` picks a preset in it.
 */
export type AppRequest =
  | ImageRequest
  | PreviewRequest
  | { type: "send"; threadID: string; text: string; attachments?: Upload[] }
  | { type: "stop"; threadID: string }
  | { type: "approval"; threadID: string; approvalID: string; approve: boolean }
  | { type: "create"; projectID: string | null; text: string; attachments?: Upload[]; model?: ModelChoice; workspace?: WorkspaceChoice }
  | { type: "model"; threadID: string; change?: ModelChange }
  | { type: "draftModel"; projectID: string | null; choice?: ModelChoice; change?: ModelChange }
  | { type: "draftWorkspace"; projectID: string }
  | { type: "permission"; threadID: string; change?: PermissionChange }
  | { type: "draftPermission"; projectID: string | null; choice?: ModelChoice; change?: PermissionChange }
  | { type: "refreshLimits" }
  | { type: "row"; threadID: string; action: RowAction }
  | { type: "snoozeOptions"; threadID: string }
  | { type: "snooze"; threadID: string; preset: string };

/** What this server tells the app, a JSON line each. */
export type AppEvent =
  | { type: "listening"; port: number }
  | { type: "failed"; code: "portInUse" | "error"; message: string }
  | { type: "paired"; device: Device }
  | { type: "pairingEnded"; reason: "used" | "attempts" }
  | { type: "unpaired"; id: string }
  | { type: "seen"; id: string }
  | { type: "clients"; count: number }
  | { type: "watch"; threadID: string }
  | { type: "unwatch"; threadID: string }
  | (AppRequest & { id: string; device: string });

/** What the app tells this server. */
export type AppCommand =
  | { type: "configure"; port: number; origins?: string[]; hosts?: string[]; devices?: Device[]; appName?: string; dev?: boolean;
      /** The folder files from devices are kept in until their message is sent. */
      uploads?: string }
  | { type: "pairing"; code?: string | null; expiresAt?: number | null }
  | { type: "revoke"; id: string }
  | ({ type: "threads" } & ThreadList)
  | ({ type: "thread"; threadID: string } & Partial<ThreadUpdate>)
  | { type: "limits"; accounts: AccountLimits[] }
  | { type: "result"; id: string; error?: string | null; threadID?: string | null; picker?: ModelPicker | null;
      workspace?: WorkspacePicker | null; permission?: PermissionPicker | null; snoozes?: SnoozeOption[] | null };

/**
 * How a request to the app ended; `threadID` names the thread a `create` started, `picker`, `workspace`,
 * `permission` and `snoozes` are what was asked for.
 */
export type Outcome =
  | { ok: true; threadID?: string; picker?: ModelPicker; workspace?: WorkspacePicker; permission?: PermissionPicker; snoozes?: SnoozeOption[] }
  | { ok: false; error: string };

export const threadIDPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
