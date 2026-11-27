import type { Task } from "../store";
import { canAcceptInlineTimerChild } from "./inlineTimerTaskCreationCore";

export type FlatTodoRow = {
  task: Task;
  parentPath: string;
  today: boolean;
  date?: string;
};

export function flatTodoRows(
  tasks: readonly Task[],
  todayTasks: readonly Task[],
  workDate: string,
): FlatTodoRow[] {
  const sources = tasks.filter(
    (task) =>
      task.status !== "done" && !task.dayInstanceDate && task.version > 0,
  );
  const sourceIds = new Set(sources.map((task) => task.id));
  const members = todayTasks.filter(
    (task) =>
      task.dayInstanceDate === workDate &&
      task.dayInstanceKind !== "context" &&
      !task.todayContext,
  );
  const included = new Set(
    members.map((task) => task.dayInstanceSourceTaskId).filter(Boolean),
  );
  const index = new Map(
    [...todayTasks, ...tasks].map((task) => [task.id, task]),
  );
  const parentPath = (task: Task) => {
    const titles: string[] = [];
    const seen = new Set([task.id]);
    let parent = task.parentId ? index.get(task.parentId) : undefined;
    while (
      parent &&
      !seen.has(parent.id) &&
      parent.subjectId === task.subjectId
    ) {
      seen.add(parent.id);
      titles.unshift(parent.title);
      parent = parent.parentId ? index.get(parent.parentId) : undefined;
    }
    return (
      titles.join(" / ") ||
      (task.parentId
        ? task.pathLabel?.split(" / ").slice(0, -1).join(" / ")
        : "") ||
      "-"
    );
  };
  const instances = members.filter(
    (task) =>
      task.status !== "done" &&
      (!task.dayInstanceSourceTaskId ||
        !sourceIds.has(task.dayInstanceSourceTaskId)),
  );
  return [...sources, ...instances].map((task) => ({
    task,
    parentPath: parentPath(task),
    today: Boolean(task.dayInstanceDate) || included.has(task.id),
    date:
      task.dayInstanceDate ||
      (included.has(task.id) ? workDate : task.planDate) ||
      undefined,
  }));
}

export function flatTodoParents(
  tasks: readonly Task[],
  subjectId: string,
  movingId?: string,
) {
  const movingHasChildren =
    movingId && tasks.some((task) => task.parentId === movingId);
  if (movingHasChildren) return [];
  const excluded = new Set(movingId ? [movingId] : []);
  let size = -1;
  while (size !== excluded.size) {
    size = excluded.size;
    for (const task of tasks)
      if (task.parentId && excluded.has(task.parentId)) excluded.add(task.id);
  }
  return tasks.filter(
    (task) =>
      canAcceptInlineTimerChild(task, subjectId) &&
      task.version > 0 &&
      !task.dayInstanceDate &&
      !excluded.has(task.id),
  );
}
