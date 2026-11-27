<script setup lang="ts">
import {
  computed,
  nextTick,
  onMounted,
  onUnmounted,
  reactive,
  ref,
  watch,
} from "vue";
import { ElMessageBox } from "element-plus";
import Sortable, { type SortableEvent } from "sortablejs";
import {
  Search,
  Plus,
  ChevronLeft,
  ChevronRight,
  RefreshCw,
  Type,
  CircleChevronDown,
  Hash,
  FolderTree,
  CalendarDays,
  Check,
  Copy,
  ArrowUpToLine,
  ArrowDownToLine,
  Trash2,
  MessageSquareText,
  Pencil,
  CalendarCheck,
  CalendarX2,
  GripVertical,
  CircleDashed,
  CircleCheck,
} from "lucide-vue-next";
import { useWorkdayStore, type Task } from "../store";
import {
  flatTodoParents,
  flatTodoRows,
  type FlatTodoRow,
} from "../services/flatTodoCore";
import { TASK_PRIORITIES, taskPriorityMeta } from "../services/taskPriority";
import { listCompletedTaskPage, onWorkDataChanged } from "../services/tauri";
import { contextMenuPosition } from "../services/planTaskInteractionCore";

const props = defineProps<{
  subjectId: string;
  readOnly: boolean;
  resetKey: number;
  active: boolean;
}>();
const emit = defineEmits<{
  "filter-subject": [id: string];
  "add-subject": [];
}>();
const store = useWorkdayStore();
const status = ref<"open" | "done">("open");
const query = ref("");
const titleInput = ref<HTMLInputElement>();
const createTitle = ref("");
const createSubject = ref("");
const createParent = ref("");
const createDate = ref("");
const draftId = ref("");
const creating = ref(false);
const createError = ref("");
const busy = reactive(new Set<string>());
const errors = reactive<Record<string, string>>({});
const titleDrafts = reactive<Record<string, string>>({});
const editingTask = ref<Task>();
let returnFocusTaskId = "";
const activeParentId = ref("");
const table = ref<HTMLTableElement>();
let rowSortable: Sortable | undefined;
let originalRows: Element[] = [];
const sorting = ref(false);
const sortSaving = ref(false);
const canSort = computed(() => props.active && !props.readOnly && status.value === "open" && !sortSaving.value && !creating.value && !busy.size && !editingTask.value && store.workspaceLoaded);
const columnWidths = ref([68, 166, 116, 180, 360, 106, 96, 100]);
const contextMenu = ref<{ task: Task; left: number; top: number }>();
const menuElement = ref<HTMLElement>();
const insertCount = ref(1);
const menuError = ref("");
const noteTask = ref<Task>();
const noteText = ref("");
const noteSaving = ref(false);
const noteError = ref("");
const history = ref<Task[]>([]);
const historyLoading = ref(false);
const historyError = ref("");
const historyPage = ref(1);
const historyPages = ref(0);
const historyTotal = ref(0);
let historySequence = 0;
let searchTimer: ReturnType<typeof setTimeout> | undefined;
let unlisten: (() => void) | undefined;
let disposed = false;

const allRows = computed(() => {
  const subjectOrder = new Map(
    store.subjects.map((subject, index) => [subject.id, index]),
  );
  return flatTodoRows(store.tasks, store.todayTasks, store.workspaceToday).sort(
    (left, right) =>
      (subjectOrder.get(left.task.subjectId) ?? 0) -
      (subjectOrder.get(right.task.subjectId) ?? 0),
  );
});
const rows = computed<FlatTodoRow[]>(() => {
  if (status.value === "done")
    return history.value.map((task) => ({
      task,
      parentPath: task.pathLabel?.split(" / ").slice(0, -1).join(" / ") || "-",
      today: false,
      date: task.planDate,
    }));
  const term = query.value.trim().toLocaleLowerCase();
  return allRows.value.filter(
    ({ task }) =>
      (!props.subjectId || task.subjectId === props.subjectId) &&
      task.title.toLocaleLowerCase().includes(term),
  );
});
const newParents = computed(() =>
  flatTodoParents(store.tasks, createSubject.value),
);
const count = computed(() =>
  status.value === "done" ? historyTotal.value : rows.value.length,
);
const subjectName = (id: string) =>
  store.subjects.find((subject) => subject.id === id)?.name ?? "主体已删除";
const activeParentTask = computed(() =>
  store.tasks.find((task) => task.id === activeParentId.value),
);
const parentOptions = computed(() =>
  activeParentTask.value
    ? flatTodoParents(
        store.tasks,
        activeParentTask.value.subjectId,
        activeParentId.value,
      )
    : [],
);

function subjectColor(id: string) {
  return ["blue", "violet", "cyan", "orange"][
    Math.max(
      0,
      store.subjects.findIndex((subject) => subject.id === id),
    ) % 4
  ];
}

function statusLabel(task: Task) {
  if (task.status === "done") return "已完成";
  return task.executionState === "started" || task.actual > 0
    ? "进行中"
    : "待办";
}

function beginTitleEdit(task: Task) {
  if (props.readOnly || busy.has(task.id)) return;
  editingTask.value = { ...task };
  titleDrafts[task.id] ??= task.title;
  void nextTick(() => {
    const input = table.value?.querySelector<HTMLInputElement>(
      ".flat-todo-cell-editor",
    );
    input?.focus();
    input?.select();
  });
}

function cancelTitleEdit(task: Task) {
  delete titleDrafts[task.id];
  delete errors[task.id];
  editingTask.value = undefined;
  focusTitleCell(task.id, true);
}

function focusTitleCell(taskId: string, force = false) {
  if (!force && returnFocusTaskId !== taskId) return;
  returnFocusTaskId = "";
  void nextTick(() => {
    const row = Array.from(table.value?.tBodies[0].rows ?? []).find(
      (item) => item.dataset.taskId === taskId,
    );
    row?.querySelector<HTMLElement>('[data-column="4"]')?.focus();
  });
}

function handleEditorEscape(event: KeyboardEvent) {
  if (event.key === "Escape" && contextMenu.value) {
    event.preventDefault();
    event.stopImmediatePropagation();
    const taskId = contextMenu.value.task.id;
    closeRowMenu();
    focusTitleCell(taskId, true);
    return;
  }
  if (event.key !== "Escape" || !editingTask.value || !props.active) return;
  event.preventDefault();
  event.stopImmediatePropagation();
  cancelTitleEdit(editingTask.value);
}

function openRowMenu(event: MouseEvent, task: Task) {
  event.preventDefault();
  if ((event.target as HTMLElement).closest(".flat-todo-cell-editor")) return;
  const position = contextMenuPosition(
    event.clientX,
    event.clientY,
    238,
    360,
    window.innerWidth,
    window.innerHeight,
  );
  contextMenu.value = { task: { ...task }, ...position };
  menuError.value = "";
  insertCount.value = 1;
  void nextTick(() => {
    const bounds = menuElement.value?.getBoundingClientRect();
    if (bounds && contextMenu.value) Object.assign(contextMenu.value, contextMenuPosition(event.clientX, event.clientY, bounds.width, bounds.height, window.innerWidth, window.innerHeight));
    menuElement.value
      ?.querySelector<HTMLButtonElement>("button:not(:disabled)")
      ?.focus();
  });
}

function closeRowMenu() {
  contextMenu.value = undefined;
}

function closeMenuOutside(event: PointerEvent) {
  if (!menuElement.value?.contains(event.target as Node)) closeRowMenu();
}

function menuKeydown(event: KeyboardEvent) {
  if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
  if ((event.target as HTMLElement).matches("input")) return;
  event.preventDefault();
  const buttons = Array.from(
    menuElement.value?.querySelectorAll<HTMLButtonElement>(
      "button:not(:disabled)",
    ) ?? [],
  );
  const index = buttons.indexOf(document.activeElement as HTMLButtonElement);
  buttons[
    (index + (event.key === "ArrowDown" ? 1 : -1) + buttons.length) %
      buttons.length
  ]?.focus();
}

async function menuInsert(placement: "before" | "after", duplicate = false) {
  const task = contextMenu.value?.task;
  if (!task) return;
  closeRowMenu();
  let id = "";
  await run(task, async () => {
    id = await store.insertFlatTaskRows(
      task,
      placement,
      duplicate
        ? 1
        : Math.max(1, Math.min(50, Math.floor(insertCount.value || 1))),
      duplicate,
    );
  });
  const created = allRows.value.find((row) => row.task.id === id)?.task;
  if (created) {
    query.value = "";
    status.value = "open";
    if (!duplicate) beginTitleEdit(created);
  }
}

async function menuDelete() {
  const task = contextMenu.value?.task;
  if (!task) return;
  closeRowMenu();
  try {
    await ElMessageBox.confirm(
      "删除“" + task.title + "”？其下的子事项也会一起删除。",
      "删除行",
      {
        confirmButtonText: "删除",
        cancelButtonText: "取消",
        type: "warning",
        confirmButtonClass: "work-confirm-danger",
      },
    );
  } catch {
    return;
  }
  await run(task, () => store.deleteFlatTask(task));
}

function menuNote() {
  const task = contextMenu.value?.task;
  closeRowMenu();
  if (!task) return;
  noteTask.value = task;
  noteText.value = task.note ?? "";
  noteError.value = "";
}

async function saveNote() {
  if (!noteTask.value || noteSaving.value || props.readOnly) return;
  noteSaving.value = true;
  try {
    await store.saveFlatTask(noteTask.value, {
      note: noteText.value.trim() || null,
    });
    noteTask.value = undefined;
  } catch (error) {
    noteError.value = errorText(error);
  } finally {
    noteSaving.value = false;
  }
}

async function menuCopy() {
  const task = contextMenu.value?.task;
  if (!task) return;
  try {
    await navigator.clipboard.writeText(task.title);
    closeRowMenu();
  } catch {
    menuError.value = "复制失败，请重试";
  }
}

function openDatePicker(event: MouseEvent) {
  const input = (event.currentTarget as HTMLElement).parentElement?.querySelector<HTMLInputElement>('input[type="date"]');
  if (!input || input.disabled) return;
  input.focus();
  if (input.showPicker) input.showPicker();
  else input.click();
}

async function changeDate(row: FlatTodoRow, event: Event) {
  const input = event.target as HTMLInputElement;
  const date = input.value;
  if ((row.date ?? "") === date) return;
  await run(row.task, () => store.setFlatTaskDate(row.task, date || undefined));
  await nextTick();
  input.value = rows.value.find((item) => item.task.id === row.task.id)?.date ?? "";
}

async function menuDate(date?: string) {
  const task = contextMenu.value?.task;
  closeRowMenu();
  if (task) await run(task, () => store.setFlatTaskDate(task, date));
}

function navigateCell(event: KeyboardEvent) {
  const target = event.target as HTMLElement;
  if (target.matches("input, select, button")) return;
  const cell = target.closest<HTMLTableCellElement>("td[data-column]");
  if (!cell) return;
  const row = cell.parentElement as HTMLTableRowElement;
  const rowIndex = Array.from(table.value!.tBodies[0].rows).indexOf(row);
  const column = Number(cell.dataset.column);
  if ((event.key === "Enter" || event.key === "F2") && column === 4) {
    event.preventDefault();
    const task = rows.value.find(
      (item) => item.task.id === row.dataset.taskId,
    )?.task;
    if (task) beginTitleEdit(task);
    return;
  }
  const offsets: Record<string, [number, number]> = {
    ArrowUp: [-1, 0],
    ArrowDown: [1, 0],
    ArrowLeft: [0, -1],
    ArrowRight: [0, 1],
  };
  const offset = offsets[event.key];
  if (!offset) return;
  event.preventDefault();
  const nextRow = table.value!.tBodies[0].rows[rowIndex + offset[0]];
  nextRow
    ?.querySelector<HTMLElement>('[data-column="' + (column + offset[1]) + '"]')
    ?.focus();
}

function sameSortScope(left: Task, right: Task) {
  return left.subjectId === right.subjectId && left.parentId === right.parentId && left.dayInstanceDate === right.dayInstanceDate;
}

async function finishRowSort(event: SortableEvent) {
  const body = table.value?.tBodies[0];
  const taskId = event.item.dataset.taskId;
  const task = rows.value.find((row) => row.task.id === taskId)?.task;
  const orderedIds = Array.from(body?.querySelectorAll<HTMLTableRowElement>("tr[data-task-id]") ?? []).map((row) => row.dataset.taskId);
  // Restore Vue's DOM order before updating the authoritative task array.
  for (const row of originalRows) if (row.parentElement === body) body?.appendChild(row);
  originalRows = [];
  sorting.value = false;
  if (!task || event.oldDraggableIndex === event.newDraggableIndex || !canSort.value) return;
  const peers = orderedIds.map((id) => rows.value.find((row) => row.task.id === id)?.task).filter((item): item is Task => !!item && sameSortScope(task, item));
  const index = peers.findIndex((item) => item.id === task.id);
  if (index < 0) return;
  sortSaving.value = true;
  try {
    await run(task, () => store.reorderFlatTask(task, peers[index - 1]?.id, peers[index + 1]?.id));
  } finally {
    sortSaving.value = false;
  }
}

function mountRowSortable() {
  const body = table.value?.tBodies[0];
  if (!body) return;
  rowSortable = new Sortable(body, {
    animation: 140,
    draggable: "tr[data-task-id]",
    handle: ".flat-todo-drag-handle",
    disabled: !canSort.value,
    forceFallback: true,
    fallbackOnBody: true,
    fallbackTolerance: 4,
    ghostClass: "flat-row-ghost",
    chosenClass: "flat-row-chosen",
    dragClass: "flat-row-dragging",
    onStart() {
      originalRows = Array.from(body.children);
      sorting.value = true;
      closeRowMenu();
    },
    onClone(event) {
      const cells = event.item.querySelectorAll("td");
      event.clone.style.width = event.item.getBoundingClientRect().width + "px";
      event.clone.querySelectorAll("td").forEach((cell, index) => {
        cell.style.width = cells[index].getBoundingClientRect().width + "px";
      });
    },
    onMove(event) {
      const moving = rows.value.find((row) => row.task.id === event.dragged.dataset.taskId)?.task;
      const target = rows.value.find((row) => row.task.id === event.related.dataset.taskId)?.task;
      return !!moving && !!target && sameSortScope(moving, target);
    },
    onEnd(event) { void finishRowSort(event); },
  });
}

watch(canSort, (enabled) => rowSortable?.option("disabled", !enabled));

function resizeColumn(event: PointerEvent, index: number) {
  event.preventDefault();
  const handle = event.currentTarget as HTMLElement;
  const start = event.clientX;
  const width = columnWidths.value[index];
  handle.setPointerCapture(event.pointerId);
  const move = (pointer: PointerEvent) => {
    columnWidths.value[index] = Math.max(
      index === 4 ? 180 : 72,
      width + pointer.clientX - start,
    );
  };
  const stop = () => {
    handle.removeEventListener("pointermove", move);
    handle.removeEventListener("pointerup", stop);
    handle.removeEventListener("pointercancel", stop);
  };
  handle.addEventListener("pointermove", move);
  handle.addEventListener("pointerup", stop);
  handle.addEventListener("pointercancel", stop);
}

watch(
  () => [
    props.subjectId,
    store.selectedSubjectId,
    store.subjects.map((subject) => subject.id).join("|"),
  ],
  () => {
    if (draftId.value) return;
    createSubject.value =
      props.subjectId ||
      (store.subjects.some((subject) => subject.id === createSubject.value)
        ? createSubject.value
        : store.subjects.find(
            (subject) => subject.id === store.selectedSubjectId,
          )?.id ||
          store.subjects[0]?.id ||
          "");
  },
  { immediate: true },
);
watch(createSubject, () => {
  createParent.value = "";
});
watch(() => [props.active, props.subjectId, status.value], closeRowMenu);
watch(
  () => props.resetKey,
  () => {
    status.value = "open";
    query.value = "";
  },
);
watch(
  () => store.workspaceLoaded,
  (loaded) => {
    if (loaded) return;
    createTitle.value = "";
    createParent.value = "";
    draftId.value = "";
    createError.value = "";
    createDate.value = "";
    closeRowMenu();
    noteTask.value = undefined;
    editingTask.value = undefined;
    for (const key of Object.keys(titleDrafts)) delete titleDrafts[key];
    for (const key of Object.keys(errors)) delete errors[key];
  },
);

async function loadHistory(page = 1) {
  const sequence = ++historySequence;
  if (!props.active || status.value !== "done") {
    historyLoading.value = false;
    return;
  }
  historyLoading.value = true;
  historyError.value = "";
  try {
    const result = await listCompletedTaskPage(
      props.subjectId || undefined,
      page,
      20,
      query.value.trim() || undefined,
    );
    if (sequence !== historySequence) return;
    if (page > 1 && !result.tasks.length) {
      await loadHistory(Math.max(1, Math.min(page - 1, result.totalPages)));
      return;
    }
    history.value = result.tasks.map((task) => ({
      ...task,
      project: task.projectName ?? "",
      actual: task.totalMinutes,
      estimate: task.estimateMinutes,
      planDate: task.plannedDate,
      priority: task.priority ?? "normal",
    }));
    historyPage.value = result.page;
    historyPages.value = result.totalPages;
    historyTotal.value = result.total;
  } catch (error) {
    if (sequence === historySequence) historyError.value = errorText(error);
  } finally {
    if (sequence === historySequence) historyLoading.value = false;
  }
}

watch(
  [
    query,
    status,
    () => props.subjectId,
    () => props.active,
    () => store.workspaceLoaded,
  ],
  () => {
    historySequence++;
    if (searchTimer) clearTimeout(searchTimer);
    history.value = [];
    historyTotal.value = 0;
    historyPage.value = 1;
    historyLoading.value = false;
    if (props.active && status.value === "done" && store.workspaceLoaded)
      searchTimer = setTimeout(() => void loadHistory(), 180);
  },
);

onMounted(async () => {
  mountRowSortable();
  document.addEventListener("keydown", handleEditorEscape, true);
  document.addEventListener("pointerdown", closeMenuOutside, true);
  const cleanup = await onWorkDataChanged((event) => {
    if (
      event.domains.includes("tasks") &&
      props.active &&
      status.value === "done"
    )
      void loadHistory(historyPage.value);
  });
  if (disposed) cleanup();
  else unlisten = cleanup;
});
onUnmounted(() => {
  rowSortable?.destroy();
  disposed = true;
  historySequence++;
  unlisten?.();
  document.removeEventListener("keydown", handleEditorEscape, true);
  document.removeEventListener("pointerdown", closeMenuOutside, true);
  if (searchTimer) clearTimeout(searchTimer);
});

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

async function run(task: Task, action: () => Promise<unknown>) {
  if (props.readOnly || busy.has(task.id)) return;
  busy.add(task.id);
  errors[task.id] = "";
  try {
    await action();
    if (status.value === "done") await loadHistory(historyPage.value);
  } catch (error) {
    errors[task.id] = errorText(error);
    await store.loadWorkspaceData(true).catch(() => undefined);
    if (status.value === "done") await loadHistory(historyPage.value);
    if (errors[task.id].includes("VERSION_CONFLICT")) {
      const latest = [
        ...store.tasks,
        ...store.todayTasks,
        ...history.value,
      ].find((item) => item.id === task.id);
      if (latest)
        errors[task.id] +=
          "。最新标题“" +
          latest.title +
          "”。按 Esc 查看最新值，重新编辑后可再次保存。";
    }
  } finally {
    busy.delete(task.id);
  }
}

async function submitNew(event?: KeyboardEvent) {
  if (
    event?.isComposing ||
    event?.keyCode === 229 ||
    props.readOnly ||
    creating.value ||
    !createTitle.value.trim()
  )
    return;
  if (!store.subjects.some((subject) => subject.id === createSubject.value)) {
    createError.value = "请选择有效主体";
    return;
  }
  creating.value = true;
  createError.value = "";
  try {
    if (!draftId.value) {
      const id = createParent.value
        ? store.addChildTask(createParent.value, createTitle.value.trim())
        : store.addTask(createTitle.value.trim(), createSubject.value);
      if (!id) throw new Error("所选父项无法添加子项");
      draftId.value = id;
    }
    const savedId = await store.createFlatTask(
      draftId.value,
      createTitle.value,
      createSubject.value,
      createParent.value || undefined,
    );
    if (createDate.value) {
      draftId.value = savedId;
      const saved = store.tasks.find((task) => task.id === savedId);
      if (!saved) throw new Error("新事项暂未加载，请重试");
      await store.setFlatTaskDate(saved, createDate.value);
    }
    createTitle.value = "";
    createParent.value = "";
    draftId.value = "";
    creating.value = false;
    await nextTick();
    titleInput.value?.focus();
  } catch (error) {
    createError.value = errorText(error);
  } finally {
    creating.value = false;
  }
}

async function saveTitle(task: Task) {
  if (props.readOnly || busy.has(task.id)) return;
  const title = titleDrafts[task.id]?.trim();
  if (title === undefined || title === task.title) {
    editingTask.value = undefined;
    focusTitleCell(task.id);
    return;
  }
  if (!title) {
    errors[task.id] = "事项名称不能为空";
    return;
  }
  let applyToFuture = false;
  const source = store.tasks.find(
    (candidate) => candidate.id === task.dayInstanceSourceTaskId,
  );
  if (task.dayInstanceDate && source?.recurrence) {
    try {
      await ElMessageBox.confirm(
        "这条今日事项来自重复事项，请选择修改范围。",
        "编辑重复事项",
        {
          confirmButtonText: "修改今后全部",
          cancelButtonText: "仅修改今天",
          distinguishCancelAndClose: true,
        },
      );
      applyToFuture = true;
    } catch (action) {
      if (action !== "cancel") return;
    }
  }
  await run(task, async () => {
    await store.saveFlatTask(task, { title }, applyToFuture);
    delete titleDrafts[task.id];
    if (editingTask.value?.id === task.id) {
      editingTask.value = undefined;
      focusTitleCell(task.id);
    }
  });
}

function blurOnEnter(event: KeyboardEvent) {
  if (!event.isComposing && event.keyCode !== 229) {
    returnFocusTaskId = editingTask.value?.id ?? "";
    (event.target as HTMLInputElement).blur();
  }
}
</script>

<template>
  <section class="flat-todo-workspace" aria-label="全部待办表格">
    <header class="flat-todo-toolbar">
      <div class="flat-todo-status" role="tablist" aria-label="表格事项状态">
        <button
          type="button"
          role="tab"
          :aria-selected="status === 'open'"
          @click="status = 'open'"
        >
          <CircleDashed :size="14" aria-hidden="true" />未完成
        </button>
        <button
          type="button"
          role="tab"
          :aria-selected="status === 'done'"
          @click="status = 'done'"
        >
          <CircleCheck :size="14" aria-hidden="true" />已完成
        </button>
      </div>
      <span class="flat-todo-count">{{ count }} 项</span>
      <select
        :value="subjectId"
        aria-label="筛选主体"
        @change="
          emit('filter-subject', ($event.target as HTMLSelectElement).value)
        "
      >
        <option value="">全部主体</option>
        <option
          v-for="subject in store.subjects"
          :key="subject.id"
          :value="subject.id"
        >
          {{ subject.name }}
        </option>
      </select>
      <label class="flat-todo-search"
        ><Search :size="15" /><input
          v-model="query"
          placeholder="搜索事项"
          aria-label="搜索事项"
        /><button
          v-if="query"
          type="button"
          aria-label="清除搜索"
          @click="query = ''"
        >
          ×
        </button></label
      >
    </header>
    <div class="flat-todo-table-scroll">
      <table
        ref="table"
        class="flat-todo-table"
        :style="{
          width: columnWidths.reduce((sum, width) => sum + width, 0) + 'px',
        }"
        @keydown="navigateCell"
      >
        <colgroup>
          <col
            v-for="(width, index) in columnWidths"
            :key="index"
            :style="{ width: width + 'px' }"
          />
        </colgroup>
        <thead>
          <tr>
            <th class="flat-todo-row-number"><Hash :size="14" /></th>
            <th>
              <span><CalendarDays :size="14" />日期</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 1)"
              ></i>
            </th>
            <th>
              <span><CircleChevronDown :size="14" />主体</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 2)"
              ></i>
            </th>
            <th>
              <span><FolderTree :size="14" />上级事项</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 3)"
              ></i>
            </th>
            <th>
              <span><Type :size="14" />事项</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 4)"
              ></i>
            </th>
            <th>
              <span><CircleChevronDown :size="14" />状态</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 5)"
              ></i>
            </th>
            <th>
              <span><CircleChevronDown :size="14" />优先级</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 6)"
              ></i>
            </th>
            <th>
              <span><Hash :size="14" />用时(h)</span
              ><i
                class="flat-todo-resize"
                @pointerdown="resizeColumn($event, 7)"
              ></i>
            </th>
          </tr>
        </thead>
        <tbody>
          <tr v-if="status === 'open'" class="flat-todo-create">
            <td class="flat-todo-row-number"><Plus :size="16" /></td>
            <td class="flat-todo-date-cell">
              <div class="flat-todo-date-control">
              <button
                type="button"
                class="flat-todo-date-picker-button"
                aria-label="选择新待办日期"
                title="选择日期"
                :disabled="readOnly || creating"
                @click="openDatePicker"
              ><CalendarDays :size="15" /></button>
              <input
                v-model="createDate"
                type="date"
                :data-empty="!createDate"
                aria-label="新待办日期"
                :disabled="readOnly || creating"
              />
              <button
                type="button"
                class="flat-todo-today-button"
                aria-label="新待办设为今天"
                title="设为今天"
                :disabled="readOnly || creating || !store.workspaceToday"
                @click="createDate = store.workspaceToday"
              >今</button>
              </div>
            </td>
            <td>
              <select
                v-model="createSubject"
                aria-label="新待办主体"
                :disabled="readOnly || creating || !!draftId"
              >
                <option
                  v-for="subject in store.subjects"
                  :key="subject.id"
                  :value="subject.id"
                >
                  {{ subject.name }}
                </option></select
              ><button
                v-if="!store.subjects.length"
                type="button"
                :disabled="readOnly"
                @click="emit('add-subject')"
              >
                添加主体
              </button>
            </td>
            <td>
              <select
                v-model="createParent"
                aria-label="新待办父项"
                :disabled="readOnly || creating || !!draftId"
              >
                <option value="">-</option>
                <option
                  v-for="parent in newParents"
                  :key="parent.id"
                  :value="parent.id"
                >
                  {{ parent.pathLabel || parent.title }}
                </option>
              </select>
            </td>
            <td>
              <input
                ref="titleInput"
                v-model="createTitle"
                aria-label="新待办名称"
                placeholder="添加待办，按 Enter 保存"
                :disabled="
                  readOnly ||
                  creating ||
                  !store.workspaceLoaded ||
                  !createSubject
                "
                @keydown.enter.prevent="submitNew"
              /><span v-if="createError" class="flat-todo-error" role="alert">{{
                createError
              }}</span>
            </td>
            <td>
              <button
                type="button"
                class="flat-todo-add"
                :disabled="
                  readOnly ||
                  creating ||
                  !store.workspaceLoaded ||
                  !createSubject ||
                  !createTitle.trim()
                "
                @click="submitNew()"
              >
                {{ creating ? "保存中…" : "添加" }}
              </button>
            </td>
            <td></td>
            <td></td>
          </tr>
          <tr
            v-for="(row, rowIndex) in rows"
            :key="row.task.id"
            :data-task-id="row.task.id"
            :aria-busy="busy.has(row.task.id)"
            :class="{
              'context-selected': contextMenu?.task.id === row.task.id,
            }"
            @contextmenu="openRowMenu($event, row.task)"
          >
            <td class="flat-todo-row-number">
              <button
                type="button"
                class="flat-todo-drag-handle"
                :disabled="!canSort && !sorting"
                title="按住拖动排序，同一主体和上级内调整"
                :aria-label="'拖动排序 ' + row.task.title"
              ><GripVertical :size="15" /></button>
              <span>{{
                (status === "done" ? (historyPage - 1) * 20 : 0) + rowIndex + 1
              }}</span
              ><input
                type="checkbox"
                :checked="row.task.status === 'done'"
                :aria-label="row.task.status === 'done' ? '重新打开 ' + row.task.title : '完成 ' + row.task.title"
                :disabled="readOnly || busy.has(row.task.id) || sorting || sortSaving"
                @change="run(row.task, () => store.toggleFlatTask(row.task))"
              />
            </td>
            <td tabindex="0" data-column="1" class="flat-todo-date-cell">
              <div class="flat-todo-date-control">
              <button
                type="button"
                class="flat-todo-date-picker-button"
                :aria-label="'选择日期 ' + row.task.title"
                title="选择日期"
                :disabled="readOnly || busy.has(row.task.id)"
                @click="openDatePicker"
              ><CalendarDays :size="15" /></button>
              <input
                type="date"
                :value="row.date || ''"
                :data-empty="!row.date"
                :aria-label="'日期 ' + row.task.title"
                :disabled="readOnly || busy.has(row.task.id)"
                title="设为今天加入今日，留空待执行"
                @change="changeDate(row, $event)"
              />
              <button
                type="button"
                class="flat-todo-today-button"
                :aria-label="'设为今天 ' + row.task.title"
                :title="row.date === store.workspaceToday ? '已设为今天' : '设为今天'"
                :disabled="readOnly || busy.has(row.task.id) || !store.workspaceToday || row.date === store.workspaceToday"
                @click="run(row.task, () => store.setFlatTaskDate(row.task, store.workspaceToday))"
              >今</button>
              </div>
            </td>
            <td tabindex="0" data-column="2">
              <span
                :class="[
                  'flat-todo-tag',
                  'subject-' + subjectColor(row.task.subjectId),
                ]"
                >{{ subjectName(row.task.subjectId) }}</span
              >
            </td>
            <td
              tabindex="0"
              data-column="3"
              class="flat-todo-select-cell"
              @pointerenter="activeParentId = row.task.id"
              @focusin="activeParentId = row.task.id"
            >
              <span class="flat-todo-cell-value" :title="row.parentPath">{{
                row.parentPath
              }}</span
              ><select
                v-if="status === 'open' && !row.task.dayInstanceDate"
                :value="row.task.parentId || ''"
                :aria-label="'上级事项 ' + row.task.title"
                :disabled="readOnly || busy.has(row.task.id)"
                @change="
                  run(row.task, () =>
                    store.movePlanTask(
                      row.task.id,
                      ($event.target as HTMLSelectElement).value || undefined,
                    ),
                  )
                "
              >
                <option value="">-</option>
                <option
                  v-if="activeParentId !== row.task.id && row.task.parentId"
                  :value="row.task.parentId"
                >
                  {{ row.parentPath }}
                </option>
                <option
                  v-for="parent in activeParentId === row.task.id
                    ? parentOptions
                    : []"
                  :key="parent.id"
                  :value="parent.id"
                >
                  {{ parent.pathLabel || parent.title }}
                </option>
              </select>
            </td>
            <td
              tabindex="0"
              data-column="4"
              class="flat-todo-title"
              @dblclick="beginTitleEdit(row.task)"
            >
              <input
                v-if="editingTask?.id === row.task.id"
                class="flat-todo-cell-editor"
                :value="titleDrafts[row.task.id] ?? row.task.title"
                :aria-label="'事项名称 ' + row.task.title"
                :disabled="readOnly || busy.has(row.task.id)"
                @input="
                  titleDrafts[row.task.id] = (
                    $event.target as HTMLInputElement
                  ).value
                "
                @blur="saveTitle(editingTask || row.task)"
                @keydown.enter.prevent="blurOnEnter"
                @keydown.esc.prevent="cancelTitleEdit(row.task)"
              />
              <span
                v-else
                class="flat-todo-cell-value"
                :title="row.task.title"
                >{{ row.task.title }}</span
              >
              <span v-if="busy.has(row.task.id)" class="flat-todo-saving"
                >保存中…</span
              ><span
                v-if="errors[row.task.id]"
                class="flat-todo-error"
                role="alert"
                >{{ errors[row.task.id] }}</span
              >
            </td>
            <td tabindex="0" data-column="5">
              <button
                type="button"
                :class="[
                  'flat-todo-tag',
                  row.task.status === 'done'
                    ? 'status-done'
                    : statusLabel(row.task) === '进行中'
                      ? 'status-doing'
                      : 'status-todo',
                ]"
                :aria-label="
                  (row.task.status === 'done' ? '重新打开 ' : '完成 ') +
                  row.task.title
                "
                :disabled="readOnly || busy.has(row.task.id)"
                @click="run(row.task, () => store.toggleFlatTask(row.task))"
              >
                {{ statusLabel(row.task) }}<Check :size="11" />
              </button>
            </td>
            <td tabindex="0" data-column="6" class="flat-todo-select-cell">
              <span
                :class="['flat-todo-tag', 'flat-priority-' + row.task.priority]"
                >{{ taskPriorityMeta(row.task.priority).label }}</span
              ><select
                :value="row.task.priority"
                :aria-label="'优先级 ' + row.task.title"
                :disabled="readOnly || busy.has(row.task.id)"
                @change="
                  run(row.task, () =>
                    store.saveFlatTask(row.task, {
                      priority: ($event.target as HTMLSelectElement)
                        .value as Task['priority'],
                    }),
                  )
                "
              >
                <option
                  v-for="priority in TASK_PRIORITIES"
                  :key="priority.value"
                  :value="priority.value"
                >
                  {{ priority.label }}
                </option>
              </select>
            </td>
            <td tabindex="0" data-column="7" class="flat-todo-number">
              {{ row.task.actual ? (row.task.actual / 60).toFixed(1) : "—" }}
            </td>
          </tr>
        </tbody>
      </table>
      <div
        v-if="historyError && status === 'done'"
        class="flat-todo-empty"
        role="alert"
      >
        <p>{{ historyError }}</p>
        <button type="button" @click="loadHistory()">
          <RefreshCw :size="14" />重新加载
        </button>
      </div>
      <div v-else-if="historyLoading" class="flat-todo-empty" role="status">
        正在加载…
      </div>
      <div v-else-if="!rows.length" class="flat-todo-empty">
        <p>
          {{
            query
              ? "没有匹配的事项"
              : status === "done"
                ? "还没有已完成事项"
                : "在上方输入第一条待办"
          }}
        </p>
        <button
          v-if="query || subjectId"
          type="button"
          @click="
            query = '';
            emit('filter-subject', '');
          "
        >
          清除筛选
        </button>
      </div>
    </div>
    <footer
      v-if="status === 'done' && historyPages > 1"
      class="flat-todo-pagination"
    >
      <span>每页 20 项</span
      ><button
        type="button"
        aria-label="上一页"
        :disabled="historyLoading || historyPage <= 1"
        @click="loadHistory(historyPage - 1)"
      >
        <ChevronLeft :size="16" /></button
      ><span>{{ historyPage }} / {{ historyPages }}</span
      ><button
        type="button"
        aria-label="下一页"
        :disabled="historyLoading || historyPage >= historyPages"
        @click="loadHistory(historyPage + 1)"
      >
        <ChevronRight :size="16" />
      </button>
    </footer>
    <Teleport to="body">
      <div
        v-if="contextMenu"
        ref="menuElement"
        class="flat-row-menu"
        role="menu"
        aria-label="行操作"
        :style="{ left: contextMenu.left + 'px', top: contextMenu.top + 'px' }"
        @keydown="menuKeydown"
        @contextmenu.prevent
      >
        <div class="flat-row-insert">
          <button
            type="button"
            role="menuitem"
            :disabled="
              readOnly || status === 'done' || busy.has(contextMenu.task.id)
            "
            @click="menuInsert('before')"
          >
            <ArrowUpToLine :size="15" />上方插入行</button
          ><input
            v-model.number="insertCount"
            type="number"
            min="1"
            max="50"
            aria-label="上方插入行数"
          /><span>行</span>
        </div>
        <div class="flat-row-insert">
          <button
            type="button"
            role="menuitem"
            :disabled="
              readOnly || status === 'done' || busy.has(contextMenu.task.id)
            "
            @click="menuInsert('after')"
          >
            <ArrowDownToLine :size="15" />下方插入行</button
          ><input
            v-model.number="insertCount"
            type="number"
            min="1"
            max="50"
            aria-label="下方插入行数"
          /><span>行</span>
        </div>
        <div class="flat-row-menu-divider"></div>
        <button
          type="button"
          role="menuitem"
          :disabled="
            readOnly || status === 'done' || busy.has(contextMenu.task.id)
          "
          @click="menuInsert('after', true)"
        >
          <Copy :size="15" />复制行
        </button>
        <button
          type="button"
          role="menuitem"
          :disabled="readOnly || busy.has(contextMenu.task.id)"
          @click="
            beginTitleEdit(contextMenu.task);
            closeRowMenu();
          "
        >
          <Pencil :size="15" />编辑事项
        </button>
        <button
          type="button"
          role="menuitem"
          :disabled="readOnly || busy.has(contextMenu.task.id)"
          @click="menuNote"
        >
          <MessageSquareText :size="15" />编辑备注
        </button>
        <button type="button" role="menuitem" @click="menuCopy">
          <Copy :size="15" />复制事项文本
        </button>
        <div class="flat-row-menu-divider"></div>
        <button
          type="button"
          role="menuitem"
          :disabled="readOnly || busy.has(contextMenu.task.id)"
          @click="menuDate(store.workspaceToday)"
        >
          <CalendarCheck :size="15" />设为今天
        </button>
        <button
          type="button"
          role="menuitem"
          :disabled="readOnly || busy.has(contextMenu.task.id)"
          @click="menuDate()"
        >
          <CalendarX2 :size="15" />清空日期
        </button>
        <div class="flat-row-menu-divider"></div>
        <button
          type="button"
          role="menuitem"
          class="danger"
          :disabled="readOnly || busy.has(contextMenu.task.id)"
          @click="menuDelete"
        >
          <Trash2 :size="15" />删除行
        </button>
        <p v-if="menuError" class="flat-todo-error" role="alert">
          {{ menuError }}
        </p>
      </div>
    </Teleport>
    <el-dialog
      :model-value="!!noteTask"
      title="编辑备注"
      width="min(540px, 92vw)"
      append-to-body
      :close-on-click-modal="false"
      @update:model-value="
        (value: boolean) => {
          if (!value && !noteSaving) noteTask = undefined;
        }
      "
    >
      <textarea
        v-model="noteText"
        class="flat-row-note"
        rows="6"
        aria-label="事项备注"
        :disabled="noteSaving"
        placeholder="添加事项备注"
      />
      <p v-if="noteError" class="flat-todo-error" role="alert">
        {{ noteError }}
      </p>
      <template #footer
        ><button
          class="secondary-button"
          type="button"
          :disabled="noteSaving"
          @click="noteTask = undefined"
        >
          取消</button
        ><button
          class="primary-button"
          type="button"
          :disabled="readOnly || noteSaving"
          @click="saveNote"
        >
          {{ noteSaving ? "保存中…" : "保存" }}
        </button></template
      >
    </el-dialog>
  </section>
</template>

<style scoped>
.flat-todo-workspace {
  min-width: 0;
  border: 1px solid var(--line);
  border-radius: 4px;
  background: var(--panel);
  overflow: hidden;
}
.flat-row-menu {
  position: fixed;
  z-index: 3100;
  width: 238px;
  max-height: calc(100vh - 16px);
  overflow-y: auto;
  padding: 6px;
  border: 1px solid var(--line-strong);
  border-radius: 8px;
  color: var(--text);
  background: var(--panel-solid);
  box-shadow:
    0 8px 28px rgb(0 0 0 / 20%),
    0 2px 7px rgb(0 0 0 / 12%);
}
.flat-row-menu > button,
.flat-row-insert button {
  display: flex;
  align-items: center;
  gap: 9px;
  width: 100%;
  height: 32px;
  padding: 0 9px;
  color: var(--text-soft);
  font-size: 13px;
  text-align: left;
}
.flat-row-menu button:hover:enabled,
.flat-row-menu button:focus-visible {
  background: var(--surface-hover);
  color: var(--text);
  outline: none;
}
.flat-row-menu button.danger {
  color: var(--danger-text);
}
.flat-row-menu-divider {
  height: 1px;
  margin: 5px 3px;
  background: var(--line);
}
.flat-row-insert {
  display: flex;
  align-items: center;
  gap: 5px;
}
.flat-row-insert button {
  flex: 1;
}
.flat-row-insert input {
  width: 42px;
  height: 24px;
  padding: 1px 4px;
  border-color: var(--line);
  text-align: center;
  font-size: 12px;
}
.flat-row-insert > span {
  padding-right: 8px;
  color: var(--muted);
  font-size: 12px;
}
.flat-row-note {
  width: 100%;
  resize: vertical;
  line-height: 1.7;
}
.flat-todo-date-control {
  display: flex;
  align-items: center;
  gap: 4px;
  min-width: 0;
}
.flat-todo-date-cell input {
  flex: 1;
  width: 100%;
  padding: 4px 0;
  font-size: 12px;
  font-variant-numeric: tabular-nums;
}
.flat-todo-date-control .flat-todo-today-button,
.flat-todo-date-control .flat-todo-date-picker-button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  flex: 0 0 24px;
  height: 24px;
  padding: 0;
  font-size: 12px;
  font-weight: 500;
  line-height: 1;
  color: var(--text);
  opacity: 0.35;
}
.flat-todo-date-cell:hover .flat-todo-today-button,
.flat-todo-date-control:focus-within .flat-todo-today-button,
.flat-todo-date-cell:hover .flat-todo-date-picker-button,
.flat-todo-date-control:focus-within .flat-todo-date-picker-button {
  opacity: 1;
}
.flat-todo-date-control .flat-todo-today-button:hover:enabled,
.flat-todo-date-control .flat-todo-date-picker-button:hover:enabled {
  background: var(--surface-hover);
}
.flat-todo-date-control .flat-todo-today-button:focus-visible,
.flat-todo-date-control .flat-todo-date-picker-button:focus-visible {
  outline: 2px solid var(--accent);
  outline-offset: 1px;
}
.flat-todo-date-cell input[data-empty="true"]:not(:focus)::-webkit-datetime-edit {
  color: transparent;
}
.flat-todo-date-cell input::-webkit-calendar-picker-indicator {
  display: none;
}
.flat-todo-table tr.context-selected {
  background: color-mix(in srgb, #4c8bf5 9%, var(--panel));
}
.flat-todo-toolbar {
  display: flex;
  align-items: center;
  gap: 12px;
  padding: 10px 14px;
  border-bottom: 1px solid var(--line);
  flex-wrap: wrap;
}
.flat-todo-toolbar > select {
  width: 138px;
  height: 30px;
  font-size: 12px;
}
.flat-todo-toolbar .flat-todo-search {
  width: 210px;
}
.flat-todo-status {
  display: inline-flex;
  flex-shrink: 0;
  gap: 2px;
  padding: 3px;
  border: 1px solid var(--line);
  border-radius: 8px;
  background: var(--surface-inset);
}
.flat-todo-status button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  min-width: 84px;
  height: 28px;
  padding: 0 12px;
  border: 1px solid transparent;
  border-radius: 5px;
  font-size: 12px;
  font-weight: 500;
  line-height: 1;
  color: var(--muted);
  background: transparent;
  transition: color 120ms ease, background-color 120ms ease, border-color 120ms ease;
}
.flat-todo-status button:hover:enabled {
  color: var(--text-soft);
  background: var(--surface-soft);
}
.flat-todo-status button[aria-selected="true"],
.flat-todo-status button[aria-selected="true"]:hover:enabled {
  color: var(--accent);
  border-color: var(--line-strong);
  background: var(--panel-2);
  box-shadow: 0 1px 3px color-mix(in srgb, var(--shadow-color) 35%, transparent);
}
.flat-todo-status button:focus-visible {
  outline: 2px solid var(--accent);
  outline-offset: 2px;
}
@media (prefers-reduced-motion: reduce) {
  .flat-todo-status button { transition: none; }
}
.flat-todo-count {
  color: var(--muted);
  font-size: 12px;
  font-variant-numeric: tabular-nums;
  padding-left: 12px;
  border-left: 1px solid var(--line);
  margin-right: auto;
}
.flat-todo-search {
  display: flex;
  gap: 6px;
  align-items: center;
  color: var(--muted);
}
.flat-todo-search input {
  width: 160px;
  height: 30px;
  font-size: 12px;
}
input,
select {
  min-width: 0;
  border: 1px solid transparent;
  border-radius: 5px;
  background: transparent;
  color: var(--text);
  padding: 6px;
  font: inherit;
}
input:focus,
select:focus {
  outline: 2px solid var(--accent);
  outline-offset: -1px;
  background: var(--surface-soft);
}
select {
  max-width: 100%;
}
button {
  border: 0;
  border-radius: 5px;
  background: transparent;
  color: var(--accent);
  padding: 5px 8px;
  font: inherit;
}
button:hover:enabled {
  background: var(--accent-soft);
}
button:disabled,
input:disabled,
select:disabled {
  opacity: 0.55;
}
.flat-todo-table-scroll {
  overflow: auto;
  max-height: calc(100vh - 235px);
  min-height: 220px;
}
.flat-todo-table {
  min-width: 100%;
  table-layout: fixed;
  border-collapse: separate;
  border-spacing: 0;
  font-size: 13px;
}
.flat-todo-table th {
  position: sticky;
  top: 0;
  z-index: 2;
  height: 35px;
  padding: 0 10px;
  text-align: left;
  color: var(--text-soft);
  font-weight: 500;
  font-size: 12px;
  background: var(--panel-2);
  border-right: 1px solid var(--line);
  border-bottom: 1px solid var(--line);
}
.flat-todo-table th > span {
  display: flex;
  align-items: center;
  gap: 7px;
}
.flat-todo-table th svg {
  color: var(--muted);
}
.flat-todo-table td {
  position: relative;
  height: 37px;
  border-right: 1px solid var(--line);
  border-bottom: 1px solid var(--line);
  padding: 0 10px;
  vertical-align: middle;
  overflow: hidden;
  white-space: nowrap;
  text-overflow: ellipsis;
}
.flat-todo-table td:focus,
.flat-todo-table td:focus-within {
  outline: 2px solid #4c8bf5;
  outline-offset: -2px;
  background: color-mix(in srgb, #4c8bf5 5%, var(--panel));
}
.flat-todo-title input,
.flat-todo-create td:nth-child(5) input {
  width: 100%;
}
.flat-todo-title {
  cursor: cell;
}
.flat-todo-cell-value {
  display: block;
  overflow: hidden;
  text-overflow: ellipsis;
}
.flat-todo-cell-editor {
  position: absolute;
  inset: 0;
  height: 100%;
  border: 0;
  border-radius: 0;
  padding: 0 10px;
}
.flat-todo-select-cell select {
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
  opacity: 0;
  cursor: pointer;
}
.flat-todo-create {
  background: var(--surface-subtle);
}
.flat-todo-create select {
  width: 100%;
  padding-left: 0;
  color: var(--muted);
}
.flat-todo-table .flat-todo-row-number {
  padding: 0;
  text-align: center;
  color: var(--muted);
  font-size: 12px;
  background: var(--surface-subtle);
}
.flat-todo-row-number input {
  display: none;
  width: 15px;
  height: 15px;
  margin: 0;
  position: absolute;
  left: 37px;
  top: 50%;
  transform: translateY(-50%);
}
.flat-todo-row-number > span { display: block; padding-left: 22px; }
.flat-todo-drag-handle { position: absolute; left: 5px; top: 50%; transform: translateY(-50%); display: flex; align-items: center; justify-content: center; width: 22px; height: 26px; padding: 0; color: var(--muted); user-select: none; touch-action: none; }
.flat-todo-drag-handle:enabled { cursor: grab; }
.flat-todo-drag-handle:enabled:active { cursor: grabbing; }
.flat-todo-table tr:hover .flat-todo-row-number > span,
.flat-todo-row-number:focus-within > span {
  display: none;
}
.flat-todo-table tr:hover .flat-todo-row-number input,
.flat-todo-row-number:focus-within input {
  display: block;
}
.flat-row-ghost { opacity: 0.3; background: var(--accent-soft); }
.flat-row-chosen { background: var(--surface-hover); }
.flat-row-dragging { display: table; table-layout: fixed; background: var(--panel-solid); color: var(--text); box-shadow: 0 6px 18px rgb(0 0 0 / 18%); cursor: grabbing; }
.flat-todo-table th.flat-todo-row-number svg {
  vertical-align: middle;
}
.flat-todo-tag {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  max-width: 100%;
  padding: 2px 9px;
  border-radius: 20px;
  line-height: 19px;
  font-size: 12px;
  overflow: hidden;
  text-overflow: ellipsis;
}
.flat-todo-tag svg {
  display: none;
}
button.flat-todo-tag:hover:enabled svg {
  display: block;
}
.subject-blue {
  color: #27558d;
  background: #d5e6ff;
}
.subject-violet {
  color: #584c96;
  background: #e3dcff;
}
.subject-cyan {
  color: #24717a;
  background: #cbeef0;
}
.subject-orange {
  color: #8d5927;
  background: #ffe6c9;
}
.status-todo {
  color: #735600;
  background: #ffdd63;
}
.status-doing {
  color: white;
  background: #f06486;
}
.status-done {
  color: white;
  background: #53bf78;
}
.flat-priority-urgent {
  color: #b83a42;
  background: #fddce0;
}
.flat-priority-high {
  color: #945e18;
  background: #ffe8be;
}
.flat-priority-normal {
  color: #37669f;
  background: #dceaff;
}
.flat-priority-low {
  color: var(--muted);
  background: var(--surface-hover);
}
.flat-todo-number {
  font-variant-numeric: tabular-nums;
}
.flat-todo-resize {
  position: absolute;
  top: 0;
  bottom: 0;
  right: -3px;
  width: 7px;
  cursor: col-resize;
  z-index: 3;
  touch-action: none;
}
.flat-todo-resize:hover {
  background: #4c8bf5;
}
.flat-todo-table tbody tr:hover {
  background: var(--surface-soft);
}
.flat-todo-today {
  color: var(--muted);
  font-size: 12px;
}
.flat-todo-table td:has(.flat-todo-error) {
  padding-bottom: 24px;
  height: 65px;
}
.flat-todo-error {
  display: block;
  color: var(--danger, #d56b6b);
  font-size: 12px;
  padding: 4px 6px;
  white-space: normal;
}
.flat-todo-saving {
  color: var(--muted);
  font-size: 11px;
  padding-left: 6px;
}
.flat-todo-empty {
  padding: 32px 16px;
  color: var(--muted);
  text-align: center;
  font-size: 13px;
}
.flat-todo-empty button {
  display: inline-flex;
  align-items: center;
  gap: 5px;
}
.flat-todo-pagination {
  display: flex;
  gap: 12px;
  align-items: center;
  justify-content: flex-end;
  padding: 12px 16px;
  color: var(--muted);
  border-top: 1px solid var(--line);
  font-size: 12px;
}
.sr-only {
  position: absolute;
  width: 1px;
  height: 1px;
  overflow: hidden;
  clip-path: inset(50%);
}
</style>
