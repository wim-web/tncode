import { createFileRoute } from "@tanstack/react-router";
import { NewThread } from "../ui/NewThread";

export const Route = createFileRoute("/new")({ component: NewThread });
