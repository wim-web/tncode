import { useEffect, useState } from "react";
import type { ProjectFolder, ProjectGroup, ThreadList } from "../shared/protocol";

// Which projects this device lists, and where its next new thread starts. The Mac keeps its own filter; a phone's is
// kept on the phone.

const filterKey = "tncode.remote.filter";
const newThreadKey = "tncode.remote.newThreadProject";

function read(key: string): unknown {
  try {
    return JSON.parse(localStorage.getItem(key) ?? "null");
  } catch {
    // Private browsing: nothing was kept.
    return null;
  }
}

function write(key: string, value: unknown) {
  try {
    localStorage.setItem(key, JSON.stringify(value));
  } catch {
    // Kept for this visit only.
  }
}

/** The projects the device chose to list. None chosen lists them all, as the Mac sidebar's filter does. */
export function useProjectFilter() {
  const [chosen, setChosen] = useState<string[]>([]);
  useEffect(() => {
    const saved = read(filterKey);
    if (Array.isArray(saved)) setChosen(saved.map(String));
  }, []);
  const choose = (next: string[]) => {
    setChosen(next);
    write(filterKey, next);
  };
  return [chosen, choose] as const;
}

/** The chosen projects that still exist: the filter in force. Empty shows every project. */
export function filtered(projects: ProjectFolder[], chosen: string[]) {
  return projects.filter((project) => chosen.includes(project.id));
}

/** The group whose projects are exactly the ones chosen, which the filter's button then names. */
export function activeGroup(groups: ProjectGroup[] | undefined, projects: ProjectFolder[], chosen: string[]) {
  const shown = new Set(filtered(projects, chosen).map((project) => project.id));
  if (shown.size === 0) return undefined;
  return groups?.find((group) => {
    const members = group.projects.filter((id) => projects.some((project) => project.id === id));
    return members.length === shown.size && members.every((id) => shown.has(id));
  });
}

/**
 * Where New thread starts: the one project the list is narrowed to, else the project the last new thread started
 * in, else the first one listed.
 */
export function startingProject(list: ThreadList): string | null {
  const projects = list.projects.filter((project) => !project.scratch);
  const saved = read(filterKey);
  const narrowed = filtered(projects, Array.isArray(saved) ? saved.map(String) : []);
  if (narrowed.length === 1 && narrowed[0]) return narrowed[0].id;
  const last = read(newThreadKey);
  if (typeof last === "string" && projects.some((project) => project.id === last)) return last;
  return (narrowed[0] ?? projects[0])?.id ?? null;
}

export function rememberStartingProject(id: string) {
  write(newThreadKey, id);
}
