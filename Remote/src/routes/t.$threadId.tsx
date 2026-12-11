import { createFileRoute, redirect } from "@tanstack/react-router";
import { threadIDPattern } from "../shared/protocol";
import { ThreadScreen } from "../ui/ThreadScreen";

export const Route = createFileRoute("/t/$threadId")({
  beforeLoad: ({ params }) => {
    if (!threadIDPattern.test(params.threadId)) throw redirect({ to: "/" });
  },
  component: () => <ThreadScreen threadID={Route.useParams().threadId} />,
});
