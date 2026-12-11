import { createFileRoute, getRouteApi } from "@tanstack/react-router";
import { ThreadList } from "../ui/ThreadList";

const root = getRouteApi("__root__");

export const Route = createFileRoute("/")({
  component: () => <ThreadList session={root.useLoaderData()} />,
});
