import { createFileRoute } from "@tanstack/react-router";
import { NewThread } from "../ui/NewThread";

export const Route = createFileRoute("/new")({
  validateSearch: ({ project }: Record<string, unknown>): { project?: string | null } =>
    project === null || (typeof project === "string" && project.length > 0) ? { project } : {},
  component: () => <NewThread project={Route.useSearch().project} />,
});
