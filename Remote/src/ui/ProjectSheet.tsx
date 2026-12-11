import { useState } from "react";
import type { ProjectFolder, ProjectGroup } from "../shared/protocol";
import { Icon } from "./icons";
import { Sheet } from "./Sheet";
import type { Text } from "./text";

/**
 * The Mac's project picker as a sheet: a search field, then the projects, each with a check when it is chosen. The
 * list's filter adds All projects and the project groups above them.
 */
export function ProjectSheet({ label, projects, chosen, pick, all, groups, close, t }: {
  label: string;
  projects: ProjectFolder[];
  chosen: string[];
  pick: (id: string) => void;
  /** All projects, where choosing none means every one. */
  all?: () => void;
  groups?: { list: ProjectGroup[]; active?: string; pick: (group: ProjectGroup) => void };
  close: () => void;
  t: Text;
}) {
  const [query, setQuery] = useState("");
  const term = query.trim().toLowerCase();
  const matches = projects.filter((project) => term === "" || project.title.toLowerCase().includes(term));
  const matchingGroups = (groups?.list ?? []).filter((group) => term === "" || group.name.toLowerCase().includes(term));
  const none = matches.length === 0 && matchingGroups.length === 0;
  return (
    <Sheet label={label} close={close}>
      <label className="sheet-search">
        <Icon name="search" size={16} />
        <input type="search" value={query} placeholder={t("Search projects...", "プロジェクトを検索…")}
          aria-label={t("Search projects", "プロジェクトを検索")} onChange={(event) => setQuery(event.target.value)} />
      </label>
      <div className="sheet-list">
        {none ? <p className="notice">{t("No matching projects.", "一致するプロジェクトはありません。")}</p> : null}
        {all && term === "" ? (
          <Option checked={chosen.length === 0} onClick={all}>
            <Icon name="filter" size={16} /><span className="option-name">{t("All projects", "すべてのプロジェクト")}</span>
          </Option>
        ) : null}
        {groups && matchingGroups.length > 0 ? (
          <>
            <h3 className="sheet-label">{t("Groups", "グループ")}</h3>
            {matchingGroups.map((group) => (
              <Option key={group.id} checked={groups.active === group.id} onClick={() => groups.pick(group)}>
                <span className="option-name">{group.name}</span>
              </Option>
            ))}
            {matches.length > 0 ? <h3 className="sheet-label">{t("Projects", "プロジェクト")}</h3> : null}
          </>
        ) : null}
        {matches.map((project) => (
          <Option key={project.id} checked={chosen.includes(project.id)} onClick={() => pick(project.id)}>
            <span className="monogram" aria-hidden="true">{project.monogram}</span>
            <span className="option-name">{project.title}</span>
          </Option>
        ))}
      </div>
    </Sheet>
  );
}

function Option({ checked, onClick, children }: { checked: boolean; onClick: () => void; children: React.ReactNode }) {
  return (
    <button type="button" className="option" role="menuitemcheckbox" aria-checked={checked} onClick={onClick}>
      {children}
      {checked ? <span className="option-check"><Icon name="check" size={16} /></span> : null}
    </button>
  );
}
