import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import ts from "typescript";

const source = readFileSync(
  new URL("../src-ui/src/services/flatTodoCore.ts", import.meta.url),
  "utf8",
);
const parentCoreSource = readFileSync(
  new URL(
    "../src-ui/src/services/inlineTimerTaskCreationCore.ts",
    import.meta.url,
  ),
  "utf8",
);
const parentCore = ts.transpileModule(parentCoreSource, {
  compilerOptions: { module: ts.ModuleKind.ES2020 },
}).outputText;
const parentCoreUrl =
  "data:text/javascript;base64," + Buffer.from(parentCore).toString("base64");
const code = ts
  .transpileModule(source, {
    compilerOptions: {
      module: ts.ModuleKind.ES2020,
      target: ts.ScriptTarget.ES2020,
    },
  })
  .outputText.replace(
    '"./inlineTimerTaskCreationCore"',
    JSON.stringify(parentCoreUrl),
  );
const { flatTodoRows, flatTodoParents } = await import(
  "data:text/javascript;base64," + Buffer.from(code).toString("base64")
);
const task = (id, extra = {}) => ({
  id,
  subjectId: "a",
  title: "同名事项",
  status: "open",
  version: 1,
  directMinutes: 0,
  sortOrder: 10,
  priority: "normal",
  ...extra,
});
const tasks = [
  task("parent", { title: "父项" }),
  task("child", { parentId: "parent" }),
  task("other", { subjectId: "b" }),
];
const members = [
  task("context", {
    title: "今日父项",
    dayInstanceKind: "context",
    dayInstanceDate: "2026-11-26",
  }),
  task("instance", {
    parentId: "context",
    dayInstanceKind: "member",
    dayInstanceDate: "2026-11-26",
    dayInstanceSourceTaskId: "child",
  }),
  task("temporary", {
    parentId: "context",
    dayInstanceKind: "member",
    dayInstanceDate: "2026-11-26",
  }),
  task("orphan", {
    dayInstanceKind: "member",
    dayInstanceDate: "2026-11-26",
    dayInstanceSourceTaskId: "completed-source",
  }),
  task("old", { dayInstanceKind: "member", dayInstanceDate: "2026-11-25" }),
];
const rows = flatTodoRows(tasks, members, "2026-11-26");
assert.deepEqual(
  rows.map((row) => row.task.id),
  ["parent", "child", "other", "temporary", "orphan"],
);
assert.equal(rows.find((row) => row.task.id === "child").today, true);
assert.equal(rows.find((row) => row.task.id === "child").date, "2026-11-26");
assert.equal(rows.find((row) => row.task.id === "parent").parentPath, "-");
assert.equal(rows.find((row) => row.task.id === "child").parentPath, "父项");
assert.equal(
  rows.find((row) => row.task.id === "temporary").parentPath,
  "今日父项",
);
assert.equal(flatTodoRows(tasks, members, "2026-11-27").length, 3);
assert.equal(
  flatTodoRows(
    tasks,
    members.map((member) => ({ ...member, status: "done" })),
    "2026-11-26",
  ).find((row) => row.task.id === "child").today,
  true,
);
assert.deepEqual(
  flatTodoParents(
    [...tasks, task("recurring", { recurrence: {} })],
    "a",
    "parent",
  ),
  [],
);
console.log(
  "flat todo identity, context, source mapping, date and parent checks passed",
);
