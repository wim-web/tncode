import { Link, useRouter } from "@tanstack/react-router";
import { useServerFn } from "@tanstack/react-start";
import { useEffect, useState, useSyncExternalStore } from "react";
import { createThread, draftModel, draftPermission, draftWorkspace } from "../api";
import type { ModelChange, ModelChoice, ModelName, Outcome, PermissionChange, PermissionName, PermissionPicker, ThreadList, Upload,
  WorkspaceChoice, WorkspacePicker } from "../shared/protocol";
import { attempt, Composer } from "./Composer";
import { Icon } from "./icons";
import { emptyLive, live } from "./live";
import { ModelSheet, useModelSheet } from "./ModelSheet";
import { rememberStartingProject, startingProject } from "./projects";
import { ProjectSheet } from "./ProjectSheet";
import { useText } from "./text";
import { ContextStrip, PermissionSheet, usePermissionSheet, WorkspaceSheet } from "./ThreadOptions";

// New thread, as the Mac's empty draft: "What should we build in <project>?" with the project to choose, a way to
// start without one, and the composer, with the strip under it for where the thread runs and the mode its tools run
// in. Sending makes the thread on the Mac and opens it here.

/** What the text and files of the thread being written are kept under. */
const draft = "new";

/**
 * The model picked for the thread being written, with the model button's words for it. Only the page keeps it,
 * with what was typed, until the thread starts: the Mac has no thread to save it in yet.
 */
let pickedModel: { choice: ModelChoice; chip: ModelName } | null = null;

/** Where the thread being written starts, once chosen here, for the project it was chosen in: kept the same way. */
let pickedPlace: { project: string; choice: WorkspaceChoice } | null = null;

/**
 * Where the thread starts, for the strip to name (`shown`), and what the Mac is told of it (`sent`): only a place
 * picked here. A place the project no longer has (its previous worktree is gone) is not a pick, and nothing picked
 * leaves the Mac to start the thread where New thread starts in the project.
 */
export function startingPlace(picker: WorkspacePicker | null, picked: WorkspaceChoice | null): { shown?: WorkspaceChoice; sent?: WorkspaceChoice } {
  if (!picker) return {};
  const offered = picked !== null && picker.choices.some((choice) => choice.id === picked);
  return offered ? { shown: picked, sent: picked } : { shown: picker.selected };
}

/** What a request ends with when the Mac never judged it: no reason to think the model picked is gone. */
const unanswered = new Set(["timeout", "network", "unpaired", "closed", "server", "pending", "project"]);

export function NewThread() {
  const { list, online } = useSyncExternalStore(live.subscribe, live.snapshot, () => emptyLive);
  const router = useRouter();
  const create = useServerFn(createThread);
  const picker = useServerFn(draftModel);
  const places = useServerFn(draftWorkspace);
  const modes = useServerFn(draftPermission);
  useEffect(() => live.connect(null), []);
  const start = async (projectID: string | null, text: string, attachments: Upload[], key: string, model?: ModelChoice,
    workspace?: WorkspaceChoice): Promise<Outcome> => {
    const outcome = await create({ data: { projectID, text, attachments, key, model, workspace } });
    if (outcome.ok && outcome.threadID) {
      pickedModel = null;
      pickedPlace = null;
      if (projectID) rememberStartingProject(projectID);
      // The new thread takes this screen's place: Back leads to the list.
      void router.navigate({ to: "/t/$threadId", params: { threadId: outcome.threadID }, replace: true });
    }
    return outcome;
  };
  return (
    <NewThreadView list={list} online={online} start={start}
      models={(projectID, choice, change) => picker({ data: { projectID, choice, change } })}
      workspaces={(projectID) => places({ data: { projectID } })}
      permissions={(projectID, choice, change) => modes({ data: { projectID, choice, change } })} />
  );
}

/** The screen as it looks for what the Mac sent. `project` starts it in a project, or without one (null), for a preview or a test. */
export function NewThreadView({ list, online, start, models, workspaces, permissions, project: fixed, picking = false, shown }: {
  list: ThreadList | null; online: boolean;
  start: (projectID: string | null, text: string, attachments: Upload[], key: string, model?: ModelChoice,
    workspace?: WorkspaceChoice) => Promise<Outcome>;
  /** Asks the Mac for the model picker of a thread in the project, for the choice made so far, after `change`. */
  models?: (projectID: string | null, choice?: ModelChoice, change?: ModelChange) => Promise<Outcome>;
  /** Asks the Mac where a thread in the project can start. */
  workspaces?: (projectID: string) => Promise<Outcome>;
  /** Asks the Mac for the permissions of a thread in the project on the model chosen so far, after `change`. */
  permissions?: (projectID: string | null, choice?: ModelChoice, change?: PermissionChange) => Promise<Outcome>;
  project?: string | null; picking?: boolean;
  /** What the Mac would say, and the sheet that is open, for a preview or a test. */
  shown?: { workspace?: WorkspacePicker; permission?: PermissionPicker; sheet?: "workspace" | "permission" };
}) {
  const t = useText();
  const router = useRouter();
  /** Undefined until the list arrived or a project was chosen; null for a thread without a project. */
  const [picked, setPicked] = useState<string | null | undefined>(fixed);
  const [choosing, setChoosing] = useState(picking);
  const [failure, setFailure] = useState("");
  const [creating, setCreating] = useState(false);
  const [chosen, setChosen] = useState(pickedModel);
  const [workspace, setWorkspace] = useState<WorkspacePicker | null>(shown?.workspace ?? null);
  /** The place picked here. None leaves it to the Mac: where New thread starts in the project. */
  const [place, setPlace] = useState<WorkspaceChoice | null>(null);
  const [placing, setPlacing] = useState(shown?.sheet === "workspace");
  const [permission, setPermission] = useState<PermissionName | null>(shown?.permission?.chip ?? null);
  useEffect(() => {
    if (picked === undefined && list) setPicked(startingProject(list));
  }, [list, picked]);
  // Where a thread can start is each project's own: its checkout, or a worktree where it has a repository.
  useEffect(() => {
    if (shown?.workspace) return;
    setWorkspace(null);
    setPlace(picked && pickedPlace?.project === picked ? pickedPlace.choice : null);
    if (!picked || !workspaces) return;
    let current = true;
    void attempt(() => workspaces(picked)).then((outcome) => {
      if (current && outcome.ok && outcome.workspace) setWorkspace(outcome.workspace);
    });
    return () => {
      current = false;
    };
  }, [picked]);
  // The mode the thread's tools would run in follows its project and the provider of its model.
  const choiceKey = JSON.stringify(chosen?.choice ?? null);
  useEffect(() => {
    if (shown?.permission || picked === undefined || !permissions) return;
    let current = true;
    void attempt(() => permissions(picked, chosen?.choice)).then((outcome) => {
      if (current) setPermission(outcome.ok && outcome.permission ? outcome.permission.chip : null);
    });
    return () => {
      current = false;
    };
  }, [picked, choiceKey]);
  const permissionSheet = usePermissionSheet(`${picked ?? ""} ${choiceKey}`,
    (change) => (permissions ? permissions(picked ?? null, chosen?.choice, change) : Promise.resolve({ ok: false, error: "server" })),
    t, (next) => setPermission(next.chip));
  const ask = async (change?: ModelChange): Promise<Outcome> => {
    if (!models) return { ok: false, error: "server" };
    const outcome = await models(picked ?? null, chosen?.choice, change);
    if (outcome.ok || !chosen || change || unanswered.has(outcome.error)) return outcome;
    // The Mac no longer offers what was picked earlier: the picker opens on the model the thread would start on.
    const fresh = await models(picked ?? null);
    if (!fresh.ok) return outcome;
    pickedModel = null;
    setChosen(null);
    return fresh;
  };
  // A pick moves with the thread being written to whichever project it starts in, as a draft's does on the Mac.
  const sheet = useModelSheet(picked ?? "", ask, t,
    (next, change) => {
      // A star is the Mac's to keep, and picks nothing for this thread.
      if (change.kind === "favorite") return;
      pickedModel = { choice: next.choice, chip: next.chip };
      setChosen(pickedModel);
    });

  const projects = list?.projects.filter((candidate) => !candidate.scratch) ?? [];
  const project = picked ? projects.find((candidate) => candidate.id === picked) : undefined;
  const model = chosen?.chip ?? (project ? project.model : list?.scratchModel);
  const { shown: startsIn, sent: placeSent } = startingPlace(workspace, place);
  const send = async (text: string, attachments: Upload[], key: string) => {
    setCreating(true);
    // The project that was chosen is asked for even if it has left the list since: the Mac then says it is gone,
    // where starting without a project instead would put the thread somewhere nobody chose.
    const outcome = await start(picked ?? null, text, attachments, key, chosen?.choice, placeSent).finally(() => setCreating(false));
    if (outcome.ok) setChosen(null);
    return outcome;
  };
  const picker = (
    <button type="button" className="project-pick" aria-haspopup="dialog" aria-expanded={choosing} onClick={() => setChoosing(true)}>
      {project ? <span className="monogram" aria-hidden="true">{project.monogram}</span> : null}
      <span className="project-pick-name">{project?.title ?? t("Choose a project", "プロジェクトを選択")}</span>
      <Icon name="down" size={14} />
    </button>
  );
  return (
    <div className="screen">
      <header className="bar thread-bar">
        <Link to="/" replace className="icon-button" aria-label={t("Threads", "スレッド")} onClick={(event) => {
          if (!router.history.canGoBack()) return;
          event.preventDefault();
          router.history.back();
        }}><Icon name="back" size={20} /></Link>
        <span className="bar-title">{t("New thread", "新しいスレッド")}</span>
      </header>
      {online ? null : <div className="banner" role="status">{t("Reconnecting…", "再接続中…")}</div>}
      <main className="hero">
        {list === null ? <p className="notice">{t("Loading…", "読み込み中…")}</p> : project ? (
          <>
            {/* The picker sits where each language puts the project's name. */}
            <h1>{t("What should we build in ", "")}{picker}{t("?", " で何を作りますか？")}</h1>
            <button type="button" className="link" onClick={() => setPicked(null)}>{t("or start without a project", "またはプロジェクトなしで開始")}</button>
          </>
        ) : (
          <>
            <h1>{t("What should we work on?", "何に取り組みましょうか？")}</h1>
            {projects.length > 0 ? picker : null}
            {picked ? <button type="button" className="link" onClick={() => setPicked(null)}>{t("or start without a project", "またはプロジェクトなしで開始")}</button> : null}
          </>
        )}
        {creating ? <p className="muted" role="status">{t("Starting the thread…", "スレッドを開始しています…")}</p> : null}
      </main>
      {list !== null ? (
        <div className="dock">
          {failure ? <p className="error" role="alert">{failure}</p> : null}
          <Composer draft={draft} target={`${picked ?? ""} ${choiceKey} ${startsIn ?? ""}`} model={model}
            chooseModel={models ? sheet.show : undefined} send={send} fail={setFailure} t={t} />
          <ContextStrip t={t} permission={permission ?? undefined} choosePermission={permissions ? permissionSheet.show : undefined}
            workspace={project && workspace && startsIn
              ? { picker: workspace, chosen: startsIn, choose: workspace.choices.length > 1 ? () => setPlacing(true) : undefined }
              : undefined} />
        </div>
      ) : null}
      {choosing ? (
        <ProjectSheet label={t("New thread in...", "新しいスレッドの作成先...")} projects={projects} chosen={project ? [project.id] : []}
          pick={(id) => {
            setPicked(id);
            setChoosing(false);
          }} close={() => setChoosing(false)} t={t} />
      ) : null}
      {sheet.open ? (
        <ModelSheet picker={sheet.picker} failure={sheet.failure} busy={sheet.busy} change={sheet.change} close={sheet.close} t={t} />
      ) : null}
      {placing && workspace && startsIn ? (
        <WorkspaceSheet picker={workspace} chosen={startsIn} close={() => setPlacing(false)} t={t}
          pick={(choice) => {
            setPlace(choice);
            pickedPlace = picked ? { project: picked, choice } : null;
            setPlacing(false);
          }} />
      ) : null}
      {permissionSheet.open || shown?.sheet === "permission" ? (
        <PermissionSheet picker={permissionSheet.picker ?? shown?.permission ?? null} failure={permissionSheet.failure}
          busy={permissionSheet.busy} change={permissionSheet.change} close={permissionSheet.close} t={t} />
      ) : null}
    </div>
  );
}
