import assert from "node:assert/strict";
import { createServer } from "vite";
import { chromium } from "playwright";

const harness = [
  'import { createApp, h, ref } from "vue";',
  'import { createPinia } from "pinia";',
  'import ElementPlus from "element-plus";',
  'import FlatTodoWorkspace from "/src/components/FlatTodoWorkspace.vue";',
  'import { useWorkdayStore } from "/src/store.ts";',
  'import "/src/styles.css";',
  "const app = createApp({ setup() {",
  "const store = useWorkdayStore();",
  'store.subjects.splice(0, store.subjects.length, { id: "a", name: "工作", version: 1, openTaskCount: 1 }, { id: "b", name: "个人", version: 1, openTaskCount: 1 });',
  'store.tasks.splice(0, store.tasks.length, { id: "active", subjectId: "a", title: "未完成事项", status: "open", priority: "normal", version: 1, directMinutes: 0, actual: 0, sortOrder: 10, selectable: true });',
  'store.workspaceToday = "2026-11-27"; store.workspaceLoaded = true;',
  'const subjectId = ref(""); const readOnly = ref(false);',
  "window.setReadOnly = value => { readOnly.value = value; };",
  "window.clearWorkspace = () => { store.clearCloudBusinessMemory(); };",
  "store.toggleFlatTask = async task => { window.lastMutation = task.id; };",
  "store.saveFlatTask = async (task, patch) => { window.lastMutation = task.id; window.lastPatch = patch; };",
  "store.setFlatTaskDate = async (task, date) => { window.lastDate = { id: task.id, date }; store.tasks.find(item => item.id === task.id).planDate = date; };",
  "store.deleteFlatTask = async task => { window.lastDeleted = task.id; };",
  "store.insertFlatTaskRows = async (task, placement, count, duplicate) => { window.lastInsert = { id: task.id, placement, count, duplicate }; return ''; };",
  'window.addSortRows = () => { const seed = store.tasks[0]; store.tasks.push({ ...seed, id: "sort-b", title: "排序第二项", sortOrder: 20 }, { ...seed, id: "sort-c", title: "排序第三项", sortOrder: 30 }, { ...seed, id: "other-subject", subjectId: "b", title: "其他主体事项", sortOrder: 10 }); };',
  'store.reorderFlatTask = async (task, previousSiblingId, nextSiblingId) => { window.lastReorder = { id: task.id, previousSiblingId, nextSiblingId }; const index = store.tasks.findIndex(item => item.id === task.id); const [moving] = store.tasks.splice(index, 1); const target = nextSiblingId ? store.tasks.findIndex(item => item.id === nextSiblingId) : store.tasks.findIndex(item => item.id === previousSiblingId) + 1; store.tasks.splice(target, 0, moving); };',
  "return () => h(FlatTodoWorkspace, { subjectId: subjectId.value, readOnly: readOnly.value, active: true, resetKey: 0, onFilterSubject: id => { subjectId.value = id; } });",
  '} }); app.use(createPinia()).use(ElementPlus).mount("#app");',
].join("\n");

const server = await createServer({
  server: { host: "127.0.0.1", port: 0, strictPort: false },
  plugins: [
    {
      name: "flat-todo-verification",
      resolveId: (id) =>
        id === "virtual:flat-todo-verification" ? "\0" + id : undefined,
      load: (id) =>
        id === "\0virtual:flat-todo-verification" ? harness : undefined,
    },
  ],
});
let browser;
try {
  await server.listen();
  browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({
    viewport: { width: 1280, height: 780 },
  });
  await page.addInitScript(() => {
    const callbacks = new Map();
    let nextCallback = 1;
    window.pendingHistory = [];
    window.__TAURI_INTERNALS__ = {
      metadata: {
        currentWindow: { label: "main" },
        currentWebview: { windowLabel: "main", label: "main" },
      },
      transformCallback(callback) {
        const id = nextCallback++;
        callbacks.set(id, callback);
        return id;
      },
      unregisterCallback(id) {
        callbacks.delete(id);
      },
      invoke(command, args = {}) {
        if (command === "task_list_completed_page")
          return new Promise((resolve) =>
            window.pendingHistory.push({ request: args.request, resolve }),
          );
        return Promise.resolve(command === "plugin:event|listen" ? 1 : null);
      },
    };
    window.__TAURI_EVENT_PLUGIN_INTERNALS__ = { unregisterListener() {} };
    window.resolveHistory = (query, rows, total = rows.length, page = 1) => {
      const index = window.pendingHistory.findIndex(
        (item) =>
          (item.request.query ?? "") === query && item.request.page === page,
      );
      if (index < 0) throw new Error("missing pending history query");
      const [pending] = window.pendingHistory.splice(index, 1);
      pending.resolve({
        tasks: rows,
        total,
        page,
        pageSize: 20,
        totalPages: Math.ceil(total / 20),
      });
    };
  });
  await page.route("**/__flat-todo-verification", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: '<html><head><meta charset="utf-8"></head><body><div id="app"></div><script type="module" src="/@id/__x00__virtual:flat-todo-verification"></script></body></html>',
    }),
  );
  await page.goto(server.resolvedUrls.local[0] + "__flat-todo-verification");
  const table = page.locator(".flat-todo-workspace");
  await table.locator('[data-task-id="active"]').waitFor();
  const activeRow = table.locator('[data-task-id="active"]');
  await page.evaluate(() => window.addSortRows());
  const dragHandle = table.locator('[data-task-id="sort-c"] .flat-todo-drag-handle');
  assert.equal(await dragHandle.evaluate(el => getComputedStyle(el).cursor), "grab");
  const from = await dragHandle.boundingBox();
  const to = await activeRow.locator('.flat-todo-drag-handle').boundingBox();
  await page.mouse.move(from.x + from.width / 2, from.y + from.height / 2);
  await page.mouse.down();
  await page.mouse.move(to.x + to.width / 2, to.y + 3, { steps: 16 });
  await page.mouse.up();
  await page.waitForFunction(() => window.lastReorder?.id === "sort-c");
  assert.equal(await page.evaluate(() => window.lastReorder.nextSiblingId), "active");
  assert.equal(await table.locator('tr[data-task-id]').first().getAttribute('data-task-id'), "sort-c");
  await activeRow.hover();
  await activeRow.getByRole("checkbox", { name: "完成 未完成事项", exact: true }).click();
  await page.waitForFunction(() => window.lastMutation === "active");
  assert.equal(await table.locator('tr[data-task-id]').first().getAttribute('data-task-id'), "sort-c");
  const moved = await dragHandle.boundingBox();
  const other = await table.locator('[data-task-id="other-subject"] .flat-todo-drag-handle').boundingBox();
  await page.evaluate(() => { window.lastReorder = undefined; });
  await page.mouse.move(moved.x + moved.width / 2, moved.y + moved.height / 2);
  await page.mouse.down();
  await page.mouse.move(other.x + other.width / 2, other.y + other.height - 2, { steps: 16 });
  await page.mouse.up();
  assert.equal(await table.locator('tr[data-task-id]').last().getAttribute('data-task-id'), "other-subject");
  assert.equal(await activeRow.locator('[data-column="3"] .flat-todo-cell-value').innerText(), "-");
  await table.getByRole("button", { name: "新待办设为今天", exact: true }).click();
  assert.equal(await table.getByLabel("新待办日期", { exact: true }).inputValue(), "2026-11-27");
  await activeRow.getByRole("button", { name: "设为今天 未完成事项", exact: true }).click();
  await page.waitForFunction(() => window.lastDate?.date === "2026-11-27");
  assert.equal(await activeRow.getByRole("button", { name: "设为今天 未完成事项", exact: true }).isDisabled(), true);
  await activeRow.getByLabel("日期 未完成事项", { exact: true }).fill("2026-11-28");
  await page.waitForFunction(() => window.lastDate?.date === "2026-11-28");
  await activeRow.getByLabel("日期 未完成事项", { exact: true }).fill("2026-11-27");
  await page.waitForFunction(() => window.lastDate?.date === "2026-11-27");
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.getByRole("menu", { name: "行操作" }).getByRole("spinbutton", { name: "上方插入行数" }).fill("2");
  await page.getByRole("menuitem", { name: "上方插入行", exact: true }).click();
  await page.waitForFunction(() => window.lastInsert?.count === 2 && window.lastInsert.placement === "before");
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.getByRole("menuitem", { name: "复制行", exact: true }).click();
  await page.waitForFunction(() => window.lastInsert?.duplicate === true);
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.getByRole("menuitem", { name: "清空日期", exact: true }).click();
  await page.waitForFunction(() => window.lastDate?.date === undefined);
  assert.equal(await activeRow.getByLabel("日期 未完成事项", { exact: true }).inputValue(), "");
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.getByRole("menuitem", { name: "设为今天", exact: true }).click();
  await page.waitForFunction(() => window.lastDate?.date === "2026-11-27");
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.getByRole("menuitem", { name: "编辑备注", exact: true }).click();
  const noteDialog = page.getByRole("dialog", { name: "编辑备注", exact: true });
  await noteDialog.getByRole("textbox", { name: "事项备注" }).fill("补充说明");
  await noteDialog.getByRole("button", { name: "保存", exact: true }).click();
  await page.waitForFunction(() => window.lastPatch?.note === "补充说明");
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.getByRole("menuitem", { name: "删除行", exact: true }).click();
  await page.getByRole("dialog", { name: "删除行" }).getByRole("button", { name: "删除", exact: true }).click();
  await page.waitForFunction(() => window.lastDeleted === "active");
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  await page.keyboard.press("ArrowDown");
  assert.equal(await page.evaluate(() => document.activeElement.textContent.trim()), "下方插入行");
  await page.keyboard.press("Escape");
  assert.equal(await page.getByRole("menu", { name: "行操作" }).count(), 0);
  assert.equal(await page.evaluate(() => document.activeElement.dataset.column), "4");
  await page.evaluate(() => window.setReadOnly(true));
  assert.equal(await activeRow.getByRole("button", { name: "设为今天 未完成事项", exact: true }).isDisabled(), true);
  assert.equal(await dragHandle.evaluate(el => getComputedStyle(el).cursor === "grab"), false);
  await activeRow.locator('[data-column="4"]').click({ button: "right" });
  assert.equal(await page.getByRole("menuitem", { name: "删除行", exact: true }).isDisabled(), true);
  assert.equal(await page.getByRole("menuitem", { name: "设为今天", exact: true }).isDisabled(), true);
  assert.equal(await page.getByRole("menuitem", { name: "复制事项文本", exact: true }).isEnabled(), true);
  await page.keyboard.press("Escape");
  assert.equal(
    await table.getByLabel("新待办名称", { exact: true }).isDisabled(),
    true,
  );
  assert.equal(
    await table.getByLabel("搜索事项", { exact: true }).isEnabled(),
    true,
  );
  assert.equal(
    await table.getByLabel("筛选主体", { exact: true }).isEnabled(),
    true,
  );
  await table.getByRole("tab", { name: "已完成", exact: true }).click();
  await page.waitForFunction(() => window.pendingHistory.length === 1);
  const record = (id, title) => ({
    id,
    title,
    subjectId: "b",
    priority: "normal",
    status: "done",
    version: 1,
    totalMinutes: 0,
    directMinutes: 0,
    sortOrder: 10,
    completedAt: Date.now(),
  });
  await table.getByLabel("搜索事项", { exact: true }).fill("新查询");
  await page.waitForFunction(() => window.pendingHistory.length === 2);
  await page.evaluate(
    (rows) => window.resolveHistory("新查询", rows),
    [record("new", "新查询结果")],
  );
  await table.locator('[data-task-id="new"]').waitFor();
  await page.evaluate(
    (rows) => window.resolveHistory("", rows),
    [record("old", "旧查询结果")],
  );
  assert.equal(await table.locator('[data-task-id="old"]').count(), 0);
  assert.equal(await table.locator('[data-task-id="new"]').count(), 1);
  await page.evaluate(() => window.setReadOnly(false));
  await table.getByLabel("搜索事项", { exact: true }).fill("分页");
  await page.waitForFunction(() =>
    window.pendingHistory.some((item) => item.request.query === "分页"),
  );
  await page.evaluate(
    (rows) => window.resolveHistory("分页", rows, 21),
    [record("first", "分页第一页")],
  );
  await table.getByRole("button", { name: "下一页", exact: true }).click();
  await page.waitForFunction(() =>
    window.pendingHistory.some((item) => item.request.page === 2),
  );
  await page.evaluate(
    (rows) => window.resolveHistory("分页", rows, 21, 2),
    [record("last", "分页最后一项")],
  );
  await table
    .locator('[data-task-id="last"]')
    .getByRole("button", { name: "重新打开 分页最后一项", exact: true })
    .click();
  await page.waitForFunction(() =>
    window.pendingHistory.some((item) => item.request.page === 2),
  );
  await page.evaluate(() => window.resolveHistory("分页", [], 20, 2));
  await page.waitForFunction(() =>
    window.pendingHistory.some((item) => item.request.page === 1),
  );
  await page.evaluate(
    (rows) => window.resolveHistory("分页", rows, 20),
    [record("first", "分页第一页")],
  );
  await table.locator('[data-task-id="first"]').waitFor();
  const titleCell = table.locator('[data-task-id="first"] [data-column="4"]');
  await titleCell.dblclick();
  await titleCell.getByRole("textbox").fill("退出结果");
  await titleCell.getByRole("textbox").press("Enter");
  await page.waitForFunction(() =>
    window.pendingHistory.some((item) => item.request.page === 1),
  );
  await page.evaluate(() => window.resolveHistory("分页", [], 0));
  await table.locator('[data-task-id="first"]').waitFor({ state: "detached" });
  await table.getByLabel("搜索事项", { exact: true }).fill("工作区切换");
  await page.waitForFunction(() =>
    window.pendingHistory.some((item) => item.request.query === "工作区切换"),
  );
  await page.evaluate(() => window.clearWorkspace());
  await page.evaluate(
    (rows) => window.resolveHistory("工作区切换", rows),
    [record("stale-workspace", "旧工作区")],
  );
  assert.equal(
    await table.locator('[data-task-id="stale-workspace"]').count(),
    0,
  );
  console.log(
    "flat todo drag sorting, checkbox, scope guard, dates, row menu, keyboard, read-only browsing, history and workspace reset passed",
  );
} finally {
  await browser?.close();
  await server.close();
}
