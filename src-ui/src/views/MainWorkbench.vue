<script setup lang="ts">
import { computed, defineAsyncComponent, h, nextTick, onMounted, onUnmounted, reactive, ref, watch } from "vue";
import { open } from "@tauri-apps/plugin-dialog";
import { AlertTriangle, CalendarDays, CheckCircle2, Clock3, Copy, Database, FileText, Folder, Home, Keyboard, LoaderCircle, Minus, Pencil, Plus, RefreshCw, Save, Settings, Square, UserRound, X, Table2, ListTree } from "lucide-vue-next";
import { ElMessage, ElMessageBox } from "element-plus";
import { useWorkdayStore, type Task } from "../store";
import { checkAppUpdate, clearCloudReadCache, closeMainWindow, confirmDailyReportImport, configureCloud, downloadAndInstallUpdate, executeSeaTableTaskSync, getCloudSession, getSettings, getStorageMode, isMainWindowMaximized, listCloudDevices, listTodayTasks, minimizeMainWindow, onAppUpdateEvent, onCloudSyncStateChanged, onCurrentWindowResized, onNavigatePage, onOpenTimerTaskSelection, onShortcutsChanged, onTimerFactFollowed, onTrayCheckUpdate, prepareDirectCloudForceRefresh, previewDailyReportImport, previewSeaTableTaskSync, previewStorageMigration, probeCloudProject, registerCloudDevice, replaceCloudWithStagedLocalData, replaceLocalWithCloudDataCopy, restartApp, retryFailedSeaTableSync, revokeCloudDevice, setCloudStorageMode, setIntegrationSecret, setLocalStorageMode, signInCloud, signOutAllCloudDevices, signOutCloud, stageLocalDataCopyToCloud, testSeaTableConnection, toggleMainWindowMaximize, updateIntegrationConfig, updateSetting, type AppUpdateCheckResult, type AppUpdateEventPayload, type CloudDevice, type CloudProjectProbe, type CloudSessionSnapshot, type DailyReportImportPreviewItem, type DailyReportImportPreviewResult, type DailyReportImportTargetKind, type SeaTableSyncPreview, type SeaTableSyncResult, type SettingsSnapshot, type StorageMigrationPreview, type StorageModeSnapshot } from "../services/tauri";
import PlanListEditor from "../components/PlanListEditor.vue";
import FlatTodoWorkspace from "../components/FlatTodoWorkspace.vue";
import CompletedTaskHistory from "../components/CompletedTaskHistory.vue";
import GlobalTimerBar from "../components/GlobalTimerBar.vue";
import UnassignedTimeIndicator from "../components/UnassignedTimeIndicator.vue";
import TimeTrackingWorkspace from "../components/TimeTrackingWorkspace.vue";
import TodayOverviewWorkspace from "../components/TodayOverviewWorkspace.vue";
import TimerStopConfirmationDialog from "../components/TimerStopConfirmationDialog.vue";
import TimerTaskDialog from "../components/TimerTaskDialog.vue";
import appIconUrl from "../../../src-tauri/icons/icon.svg";
import { cloudSaveStatusLabel, cloudSyncPresentation, directCloudMutationFeedback } from "../services/cloudSyncPresentation";
import { cloudSessionLabel, cloudSessionNeedsPassword } from "../services/cloudSessionPresentation";
import { cloudDeviceActionDisabled, cloudDeviceActionLabel, cloudDeviceKind, runConfirmedCloudAction } from "../services/cloudDevicePresentation";
import { isCompletionFeedbackEnabled, playCompletionFeedback, setCompletionFeedbackEnabled, setCompletionFeedbackSoundEnabled } from "../services/completionFeedback";
import { remainingOpenTaskCount } from "../services/completionFeedbackCore";
import { APP_THEMES, applyAppTheme, isAppTheme, type AppTheme } from "../services/theme";
import type { ExecutionPanelMode } from "../services/executionTaskPanelCore";
import { cloneWorkSchedule, createDefaultWorkSchedule, loadSubjectWorkSchedule, saveSubjectWorkSchedule, type WorkScheduleDay } from "../services/subjectWorkScheduleMock";
import { setHoverNavigationEnabled } from "../services/hoverNavigation";
import { recordWorkbenchNavigationMetric } from "../services/workbenchNavigationMetrics";

const store = useWorkdayStore();
const planView = ref<"table" | "tree">("table");
const tableSubjectId = ref("");
const tableResetKey = ref(0);
const activePlanSubjectId = computed(() => planView.value === "tree" ? store.selectedSubjectId : tableSubjectId.value);

function openWorkbenchPage(page: string) {
  if (page === "plan") {
    planView.value = "table";
    tableSubjectId.value = "";
    tableResetKey.value++;
    store.activePage = "plan";
    return;
  }
  store.selectPage(page);
}

function openPlanSubject(subjectId: string) {
  if (planView.value === "tree") {
    store.selectSubject(subjectId);
    return;
  }
  tableSubjectId.value = subjectId;
  store.activePage = "plan";
}

function setPlanView(view: "table" | "tree") {
  if (view === planView.value) return;
  planView.value = view;
  if (view === "tree") {
    if (tableSubjectId.value && tableSubjectId.value !== store.selectedSubjectId) store.selectSubject(tableSubjectId.value);
    else void store.selectPlanTaskTab(store.planTaskTab);
  }
}

watch(() => store.subjects.map((subject) => subject.id), (ids) => {
  if (!ids.includes(tableSubjectId.value)) tableSubjectId.value = "";
});
type AsyncSectionModule = { default: object };
function cachedSectionLoader(name: string, factory: () => Promise<AsyncSectionModule>) {
  let modulePromise: Promise<AsyncSectionModule> | undefined;
  return () => {
    if (!modulePromise) {
      modulePromise = factory().then((module) => {
        recordWorkbenchNavigationMetric("modulePreloaded", name);
        return module;
      });
    }
    return modulePromise;
  };
}
const asyncSectionOptions = (loader: () => Promise<unknown>) => ({
  loader: loader as () => Promise<{ default: object }>,
  loadingComponent: { template: '<div class="section-loading" role="status"><span></span><span></span><span></span><small>正在准备页面…</small></div>' },
  delay: 40,
});
const loadReportWorkspace = cachedSectionLoader("reports", () => import("../components/ReportWorkspace.vue"));
const loadAutomationHooksSettings = cachedSectionLoader("settings-hooks", () => import("../components/AutomationHooksSettings.vue"));
const loadDataBackupSettings = cachedSectionLoader("settings-backup", () => import("../components/DataBackupSettings.vue"));
const loadCloudOperationHistorySettings = cachedSectionLoader("settings-history", () => import("../components/CloudOperationHistorySettings.vue"));
const loadCloudSnapshotsSettings = cachedSectionLoader("settings-snapshots", () => import("../components/CloudSnapshotsSettings.vue"));
const ReportWorkspace = defineAsyncComponent(asyncSectionOptions(loadReportWorkspace));
const AutomationHooksSettings = defineAsyncComponent(asyncSectionOptions(loadAutomationHooksSettings));
const DataBackupSettings = defineAsyncComponent(asyncSectionOptions(loadDataBackupSettings));
const CloudOperationHistorySettings = defineAsyncComponent(asyncSectionOptions(loadCloudOperationHistorySettings));
const CloudSnapshotsSettings = defineAsyncComponent(asyncSectionOptions(loadCloudSnapshotsSettings));
const appVersion = __APP_VERSION__;
const pages = [
  { id: "today", label: "今日", icon: Home },
  { id: "plan", label: "待办", icon: CalendarDays },
  { id: "timer", label: "时间记录", icon: Clock3 },
  { id: "reports", label: "报告", icon: FileText },
  { id: "settings", label: "设置", icon: Settings }
];
const settingsNavGroups = [
  { label: "基础设置", items: [
    { id: "appearance", label: "外观与本机", icon: Settings }
  ] },
  { label: "数据与集成", items: [
    { id: "seatable", label: "SeaTable", icon: Database },
    { id: "storage", label: "数据存储", icon: Database },
    { id: "backup", label: "本地备份", icon: Save },
    { id: "history", label: "操作记录", icon: RefreshCw },
    { id: "snapshots", label: "历史镜像", icon: Save }
  ] },
  { label: "行为与自动化", items: [
    { id: "shortcuts", label: "快捷键", icon: Keyboard },
    { id: "feedback", label: "交互与托盘", icon: CheckCircle2 },
    { id: "hooks", label: "自动化钩子", icon: RefreshCw }
  ] },
  { label: "系统", items: [{ id: "update", label: "应用更新", icon: RefreshCw }] }
];

const subjectDialogOpen = ref(false);
const subjectNameDraft = ref("");
const editingSubjectId = ref("");
const subjectSalaryHourlyRate = ref(0);
const subjectDailyReportDirectory = ref("");
const subjectDialogTitle = computed(() => editingSubjectId.value ? "主体设置" : "添加主体");
const weekdayLabels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"];
const todayEyebrow = computed(() => {
  const value = store.workspaceToday;
  if (!value) return "";
  const [year, month, day] = value.split("-").map(Number);
  if (!year || !month || !day) return value;
  const weekday = new Date(year, month - 1, day).getDay();
  return `${value} · ${weekdayLabels[(weekday + 6) % 7]}`;
});
const subjectScheduleDraft = ref<WorkScheduleDay[]>(createDefaultWorkSchedule());
const scheduleCopySource = ref(0);
const scheduleCopyTargets = ref([1, 2, 3, 4]);
const scheduleCopyOpen = ref(false);
const subjectScheduleError = ref("");
const windowMaximized = ref(false);
const settingsSnapshot = ref<SettingsSnapshot>();
const settingsLoaded = ref(false);
const settingsSaving = ref(false);
const updateChecking = ref(false);
const updateInstalling = ref(false);
const updateStatusText = ref("未检查更新");
const updateProgressText = ref("");
const cloudWorking = ref(false);
const cloudSession = ref<CloudSessionSnapshot>();
const cloudDevices = ref<CloudDevice[]>([]);
const cloudProbe = ref<CloudProjectProbe>();
const cloudProbeWorking = ref(false);
const storageState = ref<StorageModeSnapshot>();
const migrationPreview = ref<StorageMigrationPreview>();
const localToCloudCopyPreview = ref<StorageMigrationPreview>();
const cloudToLocalCopyPreview = ref<StorageMigrationPreview>();
const dataCopyWorking = ref<"local_to_cloud" | "cloud_to_local_snapshot">();
const cloudSyncWorking = ref(false);
const importDialogOpen = ref(false);
const importLoading = ref(false);
const importSaving = ref(false);
const importPreview = ref<DailyReportImportPreviewResult>();
const importItems = ref<Array<DailyReportImportPreviewItem & { selected: boolean }>>([]);
const importTargetKind = ref<DailyReportImportTargetKind>("backlog");
const importSubjectId = ref("");
const importSourceDate = ref("");
const importError = ref("");
const importRequestId = ref("");
const importSubject = computed(() => store.subjects.find((subject) => subject.id === importSubjectId.value));
const seaTableDialogOpen = ref(false);
const seaTableLoading = ref(false);
const seaTableExecuting = ref(false);
const seaTablePreview = ref<SeaTableSyncPreview>();
const seaTableResult = ref<SeaTableSyncResult>();
const settingsDraft = reactive({
  obsidianRootPath: "",
  obsidianDailyPathPattern: "工作日报/{date}.md",
  seatableServerUrl: "https://cloud.seatable.cn",
  seatableTaskTable: "事项计划",
  seatableTaskView: "默认视图",
  seatableReimbursementTable: "报销",
  seatableLocalIdField: "本地事项ID",
  subjectName: "默认",
  salaryHourlyRate: 0,
  reportDurationFormat: "minutes" as "minutes" | "hours",
  timezone: "Asia/Shanghai",
  appTheme: "forest" as AppTheme,
  completionFeedbackEnabled: true,
  completionFeedbackSoundEnabled: true,
  hoverNavigationEnabled: false,
  trayHoverEnabled: true,
  trayMenuSuppressHover: true,
  trayIconStyle: "status-orb" as "status-orb" | "minimal" | "app-icon",
  startMinimized: false,
  shortcutsEnabled: true,
  mainWindowShortcut: "Alt+T",
  storageMode: "local" as "local" | "cloud",
  supabaseProjectUrl: "",
  supabaseAnonKey: "",
  supabaseEmail: "",
  supabasePassword: "",
  seatableToken: ""
});
const activeSettingsSection = ref("appearance");
const visitedPages = reactive(new Set<string>());
const enteringPages = reactive(new Set<string>());
const visitedHeavySettings = reactive(new Set<string>());
const contentScrollRef = ref<HTMLElement>();
const pageScrollPositions = new Map<string, number>();
let idlePreloadHandle: number | undefined;
const pageEntryTimers = new Map<string, number>();

function markHeavySettingVisited(sectionId: string) {
  if (!["backup", "history", "snapshots", "hooks"].includes(sectionId)) return;
  visitedHeavySettings.add(sectionId);
  if (sectionId === "backup") void loadDataBackupSettings();
  if (sectionId === "history") void loadCloudOperationHistorySettings();
  if (sectionId === "snapshots") void loadCloudSnapshotsSettings();
  if (sectionId === "hooks") void loadAutomationHooksSettings();
}

function preloadPage(pageId: string) {
  if (pageId === "reports") void loadReportWorkspace();
}

function scheduleIdlePreload() {
  const run = () => { idlePreloadHandle = undefined; void loadReportWorkspace(); };
  const idleWindow = window as Window & { requestIdleCallback?: (callback: () => void, options?: { timeout: number }) => number };
  if (idleWindow.requestIdleCallback) {
    idlePreloadHandle = idleWindow.requestIdleCallback(run, { timeout: 2_000 });
  } else {
    idlePreloadHandle = globalThis.setTimeout(run, 1_000);
  }
}

watch(() => store.activePage, async (page, previousPage) => {
  if (previousPage) {
    pageScrollPositions.set(previousPage, contentScrollRef.value?.scrollTop ?? 0);
    recordWorkbenchNavigationMetric("pageDeactivated", previousPage);
  }
  if (!visitedPages.has(page)) {
    visitedPages.add(page);
    enteringPages.add(page);
    const previousTimer = pageEntryTimers.get(page);
    if (previousTimer) window.clearTimeout(previousTimer);
    pageEntryTimers.set(page, window.setTimeout(() => {
      enteringPages.delete(page);
      pageEntryTimers.delete(page);
    }, 140));
    recordWorkbenchNavigationMetric("pageMounted", page);
  }
  recordWorkbenchNavigationMetric("pageActivated", page);
  await nextTick();
  if (contentScrollRef.value) contentScrollRef.value.scrollTop = pageScrollPositions.get(page) ?? 0;
}, { immediate: true });

async function scrollToSettingsSection(sectionId: string) {
  markHeavySettingVisited(sectionId);
  await nextTick();
  const target = document.querySelector<HTMLElement>(`[data-settings-section="${sectionId}"]`);
  if (!target) return;
  activeSettingsSection.value = sectionId;
  target.scrollIntoView({ behavior: "smooth", block: "start" });
}

async function openSettingsTarget(selector: string) {
  store.activePage = "settings";
  activeSettingsSection.value = "storage";
  await nextTick();
  const target = document.querySelector<HTMLElement>(selector)
    ?? document.querySelector<HTMLElement>('[data-settings-section="storage"]');
  target?.scrollIntoView({ behavior: "smooth", block: "start" });
}

async function openCloudAccountSettings() {
  await openSettingsTarget(cloudNeedsReauth.value ? ".storage-login-section" : ".storage-account-section");
}

async function openCloudStorageSettings() {
  await openSettingsTarget('[data-settings-section="storage"]');
}

function handleSettingsScroll(event: Event) {
  if (store.activePage !== "settings") return;
  const container = event.currentTarget as HTMLElement;
  const sections = Array.from(container.querySelectorAll<HTMLElement>("[data-settings-section]"));
  if (!sections.length) return;
  const marker = container.getBoundingClientRect().top + 28;
  const current = sections.reduce((closest, section) => Math.abs(section.getBoundingClientRect().top - marker) < Math.abs(closest.getBoundingClientRect().top - marker) ? section : closest);
  activeSettingsSection.value = current.dataset.settingsSection || activeSettingsSection.value;
  const bounds = container.getBoundingClientRect();
  for (const section of sections) {
    const rect = section.getBoundingClientRect();
    if (rect.top <= bounds.bottom + 240 && rect.bottom >= bounds.top - 240) markHeavySettingVisited(section.dataset.settingsSection || "");
  }
}
let unlistenWindowResize: (() => void) | undefined;
let unlistenNavigatePage: (() => void) | undefined;
let unlistenOpenTimerTaskSelection: (() => void) | undefined;
let unlistenCloudSyncState: (() => void) | undefined;
let cloudDataRefreshTimer: number | undefined;
let unlistenTimerFactFollowed: (() => void) | undefined;
let unlistenTrayCheckUpdate: (() => void) | undefined;
let unlistenAppUpdateEvent: (() => void) | undefined;
let unlistenShortcutsChanged: (() => void) | undefined;
const completingTaskIds = new Set<string>();
const startingTimerTaskIds = new Set<string>();
const recentCompletedTaskId = ref("");
const executionPanelOpen = ref(false);
const executionPanelMode = ref<ExecutionPanelMode>("execute");
const executionPanelSubjectId = ref("");
const executionPanelEntryId = ref("");
const executionPanelTimerNote = ref("");
let recentCompletedTimer: number | undefined;

const cloudSyncView = computed(() => cloudSyncPresentation(storageState.value, formatSyncTime));
const cloudSyncLabel = computed(() => cloudSyncView.value.label);
const cloudSyncDetail = computed(() => cloudSyncView.value.detail);
const cloudSyncAttentionLevel = computed(() => cloudSyncView.value.attentionLevel);
const storageStatusWarning = computed(() => Boolean(
  storageState.value?.mode === "cloud"
  && cloudBusinessReadOnly.value
));
const cloudSaveLabel = computed(() => cloudSaveStatusLabel(storageState.value));
const cloudSaveNeedsAttention = computed(() => cloudSyncView.value.needsAttention);
const cloudSaveAttentionLevel = computed(() => cloudSyncView.value.attentionLevel);
const cloudSyncIndicatorWorking = computed(() => cloudSyncWorking.value);
const directCloudEnabled = computed(() => storageState.value?.mode === "cloud");
const directCloudConfigured = computed(() => Boolean(cloudSession.value?.signedIn));
const cloudBusinessReadOnly = computed(() => Boolean(
  storageState.value?.mode === "cloud"
  && directCloudEnabled.value
  && !storageState.value.cloudWritable
));
const cloudReadOnlyReason = computed(() => {
  if (storageState.value?.readOnlyReason) return storageState.value.readOnlyReason;
  if (storageState.value?.cloudAccessState === "reauth_required") return "登录已失效，请重新登录 Supabase";
  return "云端离线，只能查看已加载数据；不会保存到本机等待同步";
});
const cloudAccountLabel = computed(() => {
  if (storageState.value?.mode !== "cloud") return "本地模式";
  return cloudSessionLabel(cloudSession.value);
});
const cloudNeedsReauth = computed(() => cloudSessionNeedsPassword(cloudSession.value));
const cloudDockSyncDisabled = computed(() => cloudSyncWorking.value);
const cloudDockRequiresStorageAttention = computed(() => (
  storageState.value?.mode !== "cloud"
  || !cloudSession.value?.signedIn
  || cloudBusinessReadOnly.value
));
const cloudDockSyncTitle = computed(() => {
  if (storageState.value?.mode !== "cloud") return "当前使用本地存储";
  if (!cloudSession.value?.signedIn) return "前往数据存储设置登录";
  return "忽略本机缓存和旧代次，强制重新读取 Supabase 最新数据";
});
const cloudDockSyncLabel = computed(() => {
  if (storageState.value?.mode !== "cloud" || !cloudSession.value?.signedIn) return "设置";
  return "强制刷新";
});
const cloudStatePillTitle = computed(() => `${cloudSaveLabel.value}，点击查看云端状态`);
const cloudDockWorkingLabel = computed(() => "强制刷新中");
const subjectScheduleStorageNote = computed(() => {
  if (storageState.value?.mode !== "cloud") return "保存后只写入本机。";
  return "保存后会直接提交到 Supabase，不会写入本机等待同步。";
});

function rejectCloudReadonlyMutation(): boolean {
  if (!cloudBusinessReadOnly.value) return false;
  ElMessage.warning(cloudReadOnlyReason.value);
  return true;
}

async function handleDirectCloudMutationFailure(error: unknown) {
  const feedback = directCloudMutationFeedback(error);
  if (feedback.level === "warning") ElMessage.warning(feedback.message);
  else ElMessage.error(feedback.message);
  if (feedback.refreshScope === "none") return;
  if (feedback.refreshScope === "reset") store.clearCloudBusinessMemory();
  await Promise.allSettled([
    store.loadWorkspaceData(),
    store.loadTimeData(),
    store.loadUnassignedState(),
    store.loadTodayOverview(),
  ]);
}

watch(cloudBusinessReadOnly, (readOnly) => {
  if (!readOnly) return;
  executionPanelOpen.value = false;
  subjectDialogOpen.value = false;
  importDialogOpen.value = false;
  seaTableDialogOpen.value = false;
});
watch(() => store.unassignedDialogOpen, (open) => {
  if (!open) return;
  openExecutionPanel({ mode: "unassigned-allocation" });
});
const cloudBusinessEntities = new Set([
  "tasks",
  "task_day_plans",
  "task_daily_estimates",
  "task_recurrence_rules",
  "task_occurrences",
  "work_days",
  "time_entries",
  "unassigned_sessions",
  "reports",
]);
const cloudHasBusinessData = computed(() => {
  return Boolean(migrationPreview.value?.entities.some((item) => cloudBusinessEntities.has(item.entity) && (item.cloudCount ?? 0) > 0));
});

function formatSyncTime(value: number) {
  return new Date(value).toLocaleString("zh-CN", {
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
  });
}

function settingString(scope: "shared" | "device", key: string, fallback = "") {
  const value = (scope === "shared" ? settingsSnapshot.value?.shared : settingsSnapshot.value?.device)?.[key];
  return typeof value === "string" ? value : fallback;
}

function settingNumber(scope: "shared" | "device", key: string, fallback = 0) {
  const value = (scope === "shared" ? settingsSnapshot.value?.shared : settingsSnapshot.value?.device)?.[key];
  return typeof value === "number" ? value : fallback;
}

function settingBoolean(scope: "shared" | "device", key: string, fallback = false) {
  const value = (scope === "shared" ? settingsSnapshot.value?.shared : settingsSnapshot.value?.device)?.[key];
  return typeof value === "boolean" ? value : fallback;
}

async function loadSettings() {
  try {
    settingsSnapshot.value = await getSettings();
    settingsDraft.obsidianRootPath = settingString("device", "obsidian_root_path");
    settingsDraft.obsidianDailyPathPattern = settingString("device", "obsidian_daily_path_pattern", "工作日报/{date}.md");
    settingsDraft.seatableServerUrl = String(settingsSnapshot.value.integrations.seatable?.config.serverUrl ?? "https://cloud.seatable.cn");
    settingsDraft.seatableTaskTable = String(settingsSnapshot.value.integrations.seatable?.config.taskTable ?? "事项计划");
    settingsDraft.seatableTaskView = String(settingsSnapshot.value.integrations.seatable?.config.taskView ?? "默认视图");
    settingsDraft.seatableReimbursementTable = String(settingsSnapshot.value.integrations.seatable?.config.reimbursementTable ?? "报销");
    settingsDraft.seatableLocalIdField = String(settingsSnapshot.value.integrations.seatable?.config.localIdField ?? "本地事项ID");
    settingsDraft.subjectName = store.subjects.find((subject) => subject.id === settingString("shared", "default_subject_id"))?.name ?? "默认";
    settingsDraft.salaryHourlyRate = settingNumber("shared", "salary_hourly_rate");
    settingsDraft.reportDurationFormat = settingString("shared", "report_duration_format", "minutes") === "hours" ? "hours" : "minutes";
    settingsDraft.timezone = settingString("shared", "timezone", store.workspaceTimezone);
    const appTheme = settingString("device", "app_theme", "forest");
    settingsDraft.appTheme = isAppTheme(appTheme) ? appTheme : "forest";
    applyAppTheme(settingsDraft.appTheme, true);
    settingsDraft.completionFeedbackEnabled = settingBoolean("device", "completion_feedback_enabled", true);
    setCompletionFeedbackEnabled(settingsDraft.completionFeedbackEnabled);
    settingsDraft.completionFeedbackSoundEnabled = settingBoolean("device", "completion_feedback_sound_enabled", true);
    setCompletionFeedbackSoundEnabled(settingsDraft.completionFeedbackSoundEnabled);
    settingsDraft.hoverNavigationEnabled = settingBoolean("device", "hover_navigation_enabled");
    setHoverNavigationEnabled(settingsDraft.hoverNavigationEnabled);
    settingsDraft.trayHoverEnabled = settingBoolean("device", "tray_hover_enabled", true);
    settingsDraft.trayMenuSuppressHover = settingBoolean("device", "tray_menu_suppress_hover", true);
    const trayIconStyle = settingString("device", "tray_icon_style", "status-orb");
    settingsDraft.trayIconStyle = trayIconStyle === "minimal" || trayIconStyle === "app-icon" ? trayIconStyle : "status-orb";
    settingsDraft.startMinimized = settingBoolean("device", "start_minimized");
    settingsDraft.shortcutsEnabled = settingBoolean("device", "shortcuts_enabled", settingBoolean("device", "main_window_shortcut_enabled", true));
    settingsDraft.mainWindowShortcut = settingString("device", "main_window_shortcut", "Alt+T");
    settingsDraft.storageMode = settingsSnapshot.value.storageMode;
    settingsDraft.supabaseProjectUrl = settingString("device", "supabase_project_url");
    settingsDraft.supabaseAnonKey = settingString("device", "supabase_anon_key");
    storageState.value = await getStorageMode();
    cloudSession.value = await getCloudSession();
    if (cloudSession.value.signedIn) cloudDevices.value = await listCloudDevices().catch(() => []);
    settingsLoaded.value = true;
  } catch {
    settingsLoaded.value = true;
  }
}

async function saveSettings() {
  if (rejectCloudReadonlyMutation()) return;
  if (settingsSaving.value) return;
  settingsSaving.value = true;
  try {
    await updateSetting("device", "obsidian_root_path", settingsDraft.obsidianRootPath);
    await updateSetting("device", "obsidian_daily_path_pattern", settingsDraft.obsidianDailyPathPattern);
    await updateSetting("device", "tray_hover_enabled", settingsDraft.trayHoverEnabled);
    await updateSetting("device", "tray_menu_suppress_hover", settingsDraft.trayMenuSuppressHover);
    await updateSetting("device", "tray_icon_style", settingsDraft.trayIconStyle);
    await updateSetting("device", "start_minimized", settingsDraft.startMinimized);
    await updateSetting("device", "shortcuts_enabled", settingsDraft.shortcutsEnabled);
    await updateSetting("device", "main_window_shortcut", settingsDraft.mainWindowShortcut.trim());
    await updateSetting("device", "completion_feedback_enabled", settingsDraft.completionFeedbackEnabled);
    setCompletionFeedbackEnabled(settingsDraft.completionFeedbackEnabled);
    await updateSetting("device", "completion_feedback_sound_enabled", settingsDraft.completionFeedbackSoundEnabled);
    setCompletionFeedbackSoundEnabled(settingsDraft.completionFeedbackSoundEnabled);
    await updateSetting("device", "hover_navigation_enabled", settingsDraft.hoverNavigationEnabled);
    setHoverNavigationEnabled(settingsDraft.hoverNavigationEnabled);
    await updateSetting("device", "app_theme", settingsDraft.appTheme);
    applyAppTheme(settingsDraft.appTheme, true);
    if (settingsDraft.storageMode === "local") storageState.value = await setLocalStorageMode();
    await updateSetting("shared", "salary_hourly_rate", Number(settingsDraft.salaryHourlyRate) || 0);
    await updateSetting("shared", "report_duration_format", settingsDraft.reportDurationFormat);
    await updateSetting("shared", "timezone", settingsDraft.timezone);
    await store.refreshWorkspaceCalendar();
    const integration = settingsSnapshot.value?.integrations.seatable;
    settingsSnapshot.value = await updateIntegrationConfig("seatable", Boolean(settingsDraft.seatableServerUrl), {
      serverUrl: settingsDraft.seatableServerUrl,
      taskTable: settingsDraft.seatableTaskTable,
      taskView: settingsDraft.seatableTaskView,
      reimbursementTable: settingsDraft.seatableReimbursementTable,
      localIdField: settingsDraft.seatableLocalIdField,
      itemField: "事项",
      subjectField: "主体",
      projectField: "项目",
      solutionField: "方案",
      statusField: "状态",
      dateField: "日期",
      hoursField: "用时(h)",
      reimbursementPendingStatus: "待结算",
      reimbursementAmountField: "报销金额",
      reimbursementItemField: "报销项",
    }, integration?.version);
    if (settingsDraft.seatableToken.trim()) {
      settingsSnapshot.value = await setIntegrationSecret("seatable", settingsDraft.seatableToken.trim());
      settingsDraft.seatableToken = "";
    }
    ElMessage.success("设置已保存");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : "设置保存失败");
  } finally {
    settingsSaving.value = false;
  }
}

async function configureSupabase() {
  if (cloudWorking.value) return;
  cloudWorking.value = true;
  try {
    storageState.value = await configureCloud(settingsDraft.supabaseProjectUrl, settingsDraft.supabaseAnonKey);
    cloudSession.value = await getCloudSession();
    if (cloudSession.value.signedIn) cloudDevices.value = await listCloudDevices().catch(() => []);
    settingsSnapshot.value = await getSettings();
    await probeSupabaseProject();
    ElMessage.success(cloudSession.value?.signedIn ? "Supabase 连接配置已保存" : "Supabase 连接配置已保存，请重新登录");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

const cloudProbeAlert = computed(() => {
  const probe = cloudProbe.value;
  if (!probe || probe.state === "ready" || probe.state === "unconfigured") return undefined;
  const titles: Record<string, string> = {
    schema_missing: "这个 Supabase 项目还没有初始化",
    schema_not_exposed: "这个 Supabase 项目还没有暴露 timegenie schema",
    unreachable: "暂时无法连接这个 Supabase 项目",
  };
  return {
    title: titles[probe.state] ?? "这个 Supabase 项目检测未通过",
    message: stripErrorCode(probe.message),
    script: probe.state === "schema_missing" ? "supabase/schema.sql" : "",
  };
});

function stripErrorCode(message: string) {
  const separator = message.indexOf(": ");
  if (separator <= 0) return message;
  return /^[A-Z][A-Z_]*$/.test(message.slice(0, separator)) ? message.slice(separator + 2) : message;
}

async function probeSupabaseProject() {
  if (cloudProbeWorking.value) return;
  cloudProbeWorking.value = true;
  try {
    cloudProbe.value = await probeCloudProject();
  } catch (error) {
    cloudProbe.value = { state: "unreachable", message: error instanceof Error ? error.message : String(error) };
  } finally {
    cloudProbeWorking.value = false;
  }
}

function cloudSchemaFailure(error: unknown) {
  const message = error instanceof Error ? error.message : typeof error === "string" ? error : "";
  return /^CLOUD_SCHEMA_(MISSING|NOT_EXPOSED)/.test(message);
}

async function loginSupabase() {
  if (cloudWorking.value) return;
  cloudWorking.value = true;
  try {
    await configureCloud(settingsDraft.supabaseProjectUrl, settingsDraft.supabaseAnonKey);
    cloudSession.value = await signInCloud(settingsDraft.supabaseEmail, settingsDraft.supabasePassword);
    await registerCloudDevice(settingString("device", "device_name", "当前设备"));
    cloudDevices.value = await listCloudDevices();
    storageState.value = await getStorageMode();
    cloudProbe.value = undefined;
    settingsDraft.supabasePassword = "";
    migrationPreview.value = await previewStorageMigration();
    ElMessage.success("已登录 Supabase，可预览本地数据迁移");
  } catch (error) {
    if (cloudSchemaFailure(error)) await probeSupabaseProject();
    else ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

async function previewCloudMigration() {
  cloudWorking.value = true;
  try {
    migrationPreview.value = await previewStorageMigration();
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

async function migrateToCloud() {
  if (!migrationPreview.value?.canExecute || cloudWorking.value) return;
  try {
    await ElMessageBox.confirm("迁移完成后 Supabase 将作为唯一权威数据源；云端修改会直接提交到 Supabase，不会建立本地同步队列。", "确认迁移到云端", {
      type: "warning", confirmButtonText: "确认迁移", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog",
    });
  } catch { return; }
  cloudWorking.value = true;
  try {
    const staged = await stageLocalDataCopyToCloud();
    await replaceCloudWithStagedLocalData({
      packageId: staged.packageId,
      contentHash: staged.contentHash,
      operationId: crypto.randomUUID(),
      confirmed: true,
    });
    storageState.value = await setCloudStorageMode();
    settingsDraft.storageMode = "cloud";
    settingsSnapshot.value = await getSettings();
    ElMessage.success("数据已迁移，当前使用 Supabase 云端模式");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

async function useExistingCloud() {
  if (cloudWorking.value) return;
  try {
    await ElMessageBox.confirm("当前设备将直接使用 Supabase 权威数据。未迁移的本地历史不会自动合并，请确认可以使用现有云端数据。", "使用现有云端数据", {
      type: "warning", confirmButtonText: "使用云端数据", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog",
    });
  } catch { return; }
  cloudWorking.value = true;
  try {
    storageState.value = await setCloudStorageMode();
    settingsDraft.storageMode = "cloud";
    settingsSnapshot.value = await getSettings();
    migrationPreview.value = await previewStorageMigration("cloud_to_local_snapshot");
    await Promise.all([store.loadWorkspaceData(), store.loadTimeData(), store.loadReports(), store.loadUnassignedState()]);
    ElMessage.success("已切换为直接读取 Supabase 云端数据");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

async function logoutSupabase() {
  cloudWorking.value = true;
  try {
    storageState.value = await signOutCloud();
    cloudSession.value = await getCloudSession();
    settingsDraft.storageMode = "local";
    migrationPreview.value = undefined;
    ElMessage.success("已退出云端账号并切回本地模式");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

async function handleCloudDockSync() {
  if (directCloudEnabled.value) {
    cloudSyncWorking.value = true;
    try {
      storageState.value = await prepareDirectCloudForceRefresh();
      executionPanelOpen.value = false;
      store.clearCloudBusinessMemory();
      await store.refreshWorkspaceCalendar();
      const workspaceLoaded = await store.loadWorkspaceData(true);
      if (!workspaceLoaded) throw new Error("未能从 Supabase 重新读取事项数据");
      const primaryResults = await Promise.allSettled([
        store.loadTimeData(true),
        store.refreshReports(true),
        store.loadUnassignedState(false, true),
        store.loadTimeHistory(store.timeHistoryPage, true),
      ]);
      const derivedResults = await Promise.allSettled([
        store.loadTodayPlan(store.selectedSubjectId, true),
        store.loadTodayOverview(undefined, true),
      ]);
      const refreshFailed = [...primaryResults, ...derivedResults].some((result) => (
        result.status === "rejected" || result.value === false
      ));
      if (refreshFailed) throw new Error("部分云端数据未能重新读取，请检查连接后重试");
      storageState.value = await getStorageMode();
      ElMessage.success("已丢弃本机云端缓存，并强制读取 Supabase 最新数据");
    } catch (error) {
      ElMessage.error(error instanceof Error ? error.message : String(error));
    } finally {
      cloudSyncWorking.value = false;
    }
    return;
  }
  await openCloudStorageSettings();
}

async function checkSeaTableConnection() {
  seaTableLoading.value = true;
  try {
    const result = await testSeaTableConnection();
    const suffix = result.warnings.length ? `；${result.warnings.join("；")}` : "";
    ElMessage.success(`已连接 ${result.baseName || "SeaTable Base"}，事项表：${result.taskTable}${suffix}`);
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    seaTableLoading.value = false;
  }
}

async function previewDataCopy(direction: "local_to_cloud" | "cloud_to_local_snapshot") {
  if (dataCopyWorking.value) return;
  dataCopyWorking.value = direction;
  try {
    const preview = await previewStorageMigration(direction);
    if (direction === "local_to_cloud") localToCloudCopyPreview.value = preview;
    else cloudToLocalCopyPreview.value = preview;
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    dataCopyWorking.value = undefined;
  }
}

async function copyLocalDataToCloud() {
  const preview = localToCloudCopyPreview.value;
  if (!preview?.canExecute || dataCopyWorking.value) return;
  const recovery = preview.safetySnapshotRequired
    ? "云端已有数据，将先创建 pre_replace 安全快照。"
    : "云端目标为空，不需要替换旧业务数据。";
  try {
    await ElMessageBox.confirm(
      `将把本地 ${preview.sourceEntityCount} 条业务数据完整复制到云端，并替换云端 ${preview.targetEntityCount} 条数据。${recovery} 不会删除本地源数据，不会自动合并，也不会建立后续同步。`,
      "确认本地复制到云端",
      { type: "warning", confirmButtonText: "完整替换云端", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog" },
    );
  } catch { return; }
  dataCopyWorking.value = "local_to_cloud";
  try {
    const staged = await stageLocalDataCopyToCloud();
    const result = await replaceCloudWithStagedLocalData({
      packageId: staged.packageId,
      contentHash: staged.contentHash,
      operationId: crypto.randomUUID(),
      confirmed: true,
    });
    storageState.value = await getStorageMode();
    localToCloudCopyPreview.value = await previewStorageMigration("local_to_cloud");
    ElMessage.success(`已复制 ${Object.values(result.entityCounts).reduce((sum, count) => sum + count, 0)} 条数据到云端；本地源数据保持不变`);
    await offerStorageModeSwitch("cloud");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    dataCopyWorking.value = undefined;
  }
}

async function copyCloudDataToLocal() {
  const preview = cloudToLocalCopyPreview.value;
  if (!preview?.canExecute || dataCopyWorking.value) return;
  try {
    await ElMessageBox.confirm(
      `将把云端 ${preview.sourceEntityCount} 条业务数据完整复制到本地，并替换本地 ${preview.targetEntityCount} 条数据。写入前会创建 .timegenie-backup 安全备份。不会删除云端源数据，不会自动合并，也不会建立后续同步。`,
      "确认云端复制到本地",
      { type: "warning", confirmButtonText: "创建备份并替换本地", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog" },
    );
  } catch { return; }
  dataCopyWorking.value = "cloud_to_local_snapshot";
  try {
    const result = await replaceLocalWithCloudDataCopy(true);
    await Promise.all([store.loadWorkspaceData(), store.loadTimeData(), store.loadReports(), store.loadUnassignedState(), store.loadTodayOverview()]);
    cloudToLocalCopyPreview.value = await previewStorageMigration("cloud_to_local_snapshot");
    ElMessage.success(`云端数据已复制到本地，安全备份：${result.safetyBackupPath}`);
    await offerStorageModeSwitch("local");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    dataCopyWorking.value = undefined;
  }
}

async function offerStorageModeSwitch(target: "local" | "cloud") {
  const currentlyTarget = storageState.value?.mode === target;
  if (currentlyTarget || cloudWorking.value) return;
  const label = target === "cloud" ? "Supabase 云端" : "本地存储";
  try {
    await ElMessageBox.confirm(
      `是否现在切换到${label}？切换只改变当前使用的数据空间，不会复制、合并或同步另一个空间的数据。`,
      "切换数据存储",
      { type: "success", confirmButtonText: `切换到${label}`, cancelButtonText: "保持当前模式", closeOnClickModal: false, customClass: "work-confirm-dialog" },
    );
  } catch { return; }
  cloudWorking.value = true;
  try {
    storageState.value = target === "cloud" ? await setCloudStorageMode() : await setLocalStorageMode();
    settingsDraft.storageMode = target;
    store.clearCloudBusinessMemory();
    await Promise.allSettled([store.loadWorkspaceData(), store.loadTimeData(), store.loadReports(), store.loadUnassignedState(), store.loadTodayOverview()]);
    ElMessage.success(`已切换到${label}`);
  } catch (error) {
    storageState.value = await getStorageMode().catch(() => storageState.value);
    ElMessage.error(stripErrorCode(error instanceof Error ? error.message : String(error)));
  } finally {
    cloudWorking.value = false;
  }
}

async function clearPersistentCloudCache() {
  try {
    await ElMessageBox.confirm(
      "只会清除这台电脑保存的云端只读快照，不会删除 Supabase 数据或本地存储数据。",
      "清除云端缓存",
      { type: "warning", confirmButtonText: "清除缓存", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog" },
    );
  } catch { return; }
  cloudWorking.value = true;
  try {
    storageState.value = await clearCloudReadCache();
    ElMessage.success("云端只读缓存已清除");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    cloudWorking.value = false;
  }
}

async function logoutAllSupabase() {
  const confirmed = await runConfirmedCloudAction(
    () => ElMessageBox.confirm("将退出当前账号的所有设备，包括这台设备。所有设备都需要重新登录。", "退出所有设备", {
      type: "warning", confirmButtonText: "退出所有设备", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog",
    }),
    async () => true,
  );
  if (!confirmed) return;
  cloudWorking.value = true;
  try {
    storageState.value = await signOutAllCloudDevices();
    cloudSession.value = await getCloudSession();
    cloudDevices.value = [];
    settingsDraft.storageMode = "local";
    ElMessage.success("已退出所有设备");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally { cloudWorking.value = false; }
}

async function revokeSupabaseDevice(device: CloudDevice) {
  const confirmed = await runConfirmedCloudAction(
    () => ElMessageBox.confirm(`撤销设备“${device.deviceName}”的云端授权？`, "撤销设备", {
      type: "warning", confirmButtonText: "确认撤销", cancelButtonText: "取消", closeOnClickModal: false, customClass: "work-confirm-dialog",
    }),
    async () => true,
  );
  if (!confirmed) return;
  cloudWorking.value = true;
  try {
    cloudDevices.value = await revokeCloudDevice(device.id);
    if (device.current) {
      cloudSession.value = await getCloudSession();
      settingsDraft.storageMode = "local";
    }
    ElMessage.success("设备授权已撤销");
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally { cloudWorking.value = false; }
}

function updateProgressLabel(event: AppUpdateEventPayload) {
  if (event.stage === "download_progress" && event.contentLength && event.downloadedBytes !== undefined) {
    const percent = Math.min(100, Math.round((event.downloadedBytes / event.contentLength) * 100));
    updateProgressText.value = `下载中 ${percent}%`;
    return;
  }
  if (event.message) updateProgressText.value = event.message;
}

async function installCheckedUpdate(result: AppUpdateCheckResult) {
  const nextVersion = result.update?.version;
  if (!nextVersion) return;
  try {
    await ElMessageBox.confirm(
      `发现新版本 ${nextVersion}。当前版本：${result.currentVersion}。`,
      "发现新版本",
      { type: "info", confirmButtonText: "立即安装", cancelButtonText: "稍后", closeOnClickModal: false, customClass: "work-confirm-dialog" },
    );
  } catch { return; }

  updateInstalling.value = true;
  updateStatusText.value = `正在安装 ${nextVersion}`;
  updateProgressText.value = "准备下载更新";
  try {
    await downloadAndInstallUpdate();
    updateStatusText.value = `版本 ${nextVersion} 已安装`;
    updateProgressText.value = "重启应用后生效";
    try {
      await ElMessageBox.confirm(
        `版本 ${nextVersion} 已安装完成，是否现在重启应用？`,
        "更新已安装",
        { type: "success", confirmButtonText: "立即重启", cancelButtonText: "稍后", closeOnClickModal: false, customClass: "work-confirm-dialog" },
      );
      await restartApp();
    } catch { /* 用户选择稍后重启 */ }
  } catch (error) {
    updateStatusText.value = "更新安装失败";
    updateProgressText.value = "";
    ElMessageBox.alert(error instanceof Error ? error.message : String(error), "更新失败", {
      type: "error",
      confirmButtonText: "知道了",
      customClass: "work-confirm-dialog",
    });
  } finally {
    updateInstalling.value = false;
  }
}

async function handleCheckUpdate() {
  if (updateChecking.value || updateInstalling.value) return;
  store.activePage = "settings";
  updateChecking.value = true;
  updateStatusText.value = "正在检查更新";
  updateProgressText.value = "";
  try {
    const result = await checkAppUpdate();
    if (!result.available) {
      updateStatusText.value = "已是最新版本";
      ElMessageBox.alert(`当前版本 ${result.currentVersion} 已是最新版本。`, "已是最新版本", {
        type: "success",
        confirmButtonText: "知道了",
        customClass: "work-confirm-dialog",
      });
      return;
    }
    updateStatusText.value = `发现新版本 ${result.update?.version ?? ""}`.trim();
    await installCheckedUpdate(result);
  } catch (error) {
    updateStatusText.value = "检查更新失败";
    ElMessageBox.alert(error instanceof Error ? error.message : String(error), "检查更新失败", {
      type: "error",
      confirmButtonText: "知道了",
      customClass: "work-confirm-dialog",
    });
  } finally {
    updateChecking.value = false;
  }
}

async function toggleWindowMaximize() {
  windowMaximized.value = await toggleMainWindowMaximize();
}

function previewTheme(theme: AppTheme) {
  settingsDraft.appTheme = theme;
  applyAppTheme(theme);
}

onMounted(async () => {
  await loadSettings();
  scheduleIdlePreload();
  windowMaximized.value = await isMainWindowMaximized();
  unlistenWindowResize = await onCurrentWindowResized((maximized) => {
    windowMaximized.value = maximized;
  });
  unlistenNavigatePage = await onNavigatePage((page) => {
    if (pages.some((item) => item.id === page)) openWorkbenchPage(page);
  });
  unlistenOpenTimerTaskSelection = await onOpenTimerTaskSelection(() => openTimerTaskDialog());
  unlistenCloudSyncState = await onCloudSyncStateChanged((state) => {
    storageState.value = state;
    if (state.mode === "cloud" && state.cloudWritable) {
      if (cloudDataRefreshTimer) window.clearTimeout(cloudDataRefreshTimer);
      cloudDataRefreshTimer = window.setTimeout(() => {
        cloudDataRefreshTimer = undefined;
        void Promise.all([store.loadWorkspaceData(), store.loadTodayPlan(store.todayPlanSubjectId || store.selectedSubjectId), store.loadTodayOverview()]);
      }, 250);
    }
  });
  unlistenTimerFactFollowed = await onTimerFactFollowed((event) => {
    void Promise.all([store.loadTimeData(), store.loadTimeHistory(store.timeHistoryPage), store.loadUnassignedState()]);
    ElMessage({
      type: "info",
      message: h("span", { class: "timer-followed-message" }, [
        "已在另一台设备保存，已跟随该结果 ",
        h(
          "button",
          {
            type: "button",
            class: "timer-followed-message__link",
            onClick: () => {
              store.activePage = "timer";
              store.selectedEntryId = event.entityId;
            },
          },
          "查看记录",
        ),
      ]),
      duration: 5000,
      showClose: true,
    });
  });
  unlistenTrayCheckUpdate = await onTrayCheckUpdate(() => {
    void handleCheckUpdate();
  });
  unlistenAppUpdateEvent = await onAppUpdateEvent(updateProgressLabel);
  unlistenShortcutsChanged = await onShortcutsChanged(({ enabled, mainWindowShortcut }) => {
    settingsDraft.shortcutsEnabled = enabled;
    settingsDraft.mainWindowShortcut = mainWindowShortcut;
  });
});

onUnmounted(() => {
  for (const timer of pageEntryTimers.values()) window.clearTimeout(timer);
  pageEntryTimers.clear();
  if (idlePreloadHandle !== undefined) {
    const idleWindow = window as Window & { cancelIdleCallback?: (handle: number) => void };
    if (idleWindow.cancelIdleCallback) idleWindow.cancelIdleCallback(idlePreloadHandle);
    else globalThis.clearTimeout(idlePreloadHandle);
  }
  if (cloudDataRefreshTimer) window.clearTimeout(cloudDataRefreshTimer);
  unlistenWindowResize?.();
  unlistenNavigatePage?.();
  unlistenOpenTimerTaskSelection?.();
  unlistenCloudSyncState?.();
  unlistenTimerFactFollowed?.();
  unlistenTrayCheckUpdate?.();
  unlistenAppUpdateEvent?.();
  unlistenShortcutsChanged?.();
  if (recentCompletedTimer) window.clearTimeout(recentCompletedTimer);
});

function openSubjectDialog() {
  if (rejectCloudReadonlyMutation()) return;
  editingSubjectId.value = "";
  subjectNameDraft.value = "";
  subjectSalaryHourlyRate.value = 0;
  subjectDailyReportDirectory.value = "";
  subjectScheduleDraft.value = createDefaultWorkSchedule();
  subjectScheduleError.value = "";
  subjectDialogOpen.value = true;
}

async function openSubjectEditor(subjectId: string) {
  if (rejectCloudReadonlyMutation()) return;
  const subject = store.subjects.find((item) => item.id === subjectId);
  if (!subject) return;
  editingSubjectId.value = subject.id;
  subjectNameDraft.value = subject.name;
  try {
    const settings = await getSettings();
    const value = settings.shared[`subject_salary_hourly_rate:${subject.id}`];
    subjectSalaryHourlyRate.value = typeof value === "number" ? value : settingNumber("shared", "salary_hourly_rate");
    const directory = settings.device[`subject_daily_report_directory:${subject.id}`];
    subjectDailyReportDirectory.value = typeof directory === "string" ? directory : "";
  } catch {
    subjectSalaryHourlyRate.value = 0;
    subjectDailyReportDirectory.value = "";
  }
  subjectScheduleError.value = "";
  subjectDialogOpen.value = true;
  try {
    subjectScheduleDraft.value = await loadSubjectWorkSchedule(subject.id);
  } catch (error) {
    subjectDialogOpen.value = false;
    ElMessage.error(error instanceof Error ? error.message : String(error));
  }
}

function toggleScheduleDay(day: WorkScheduleDay) {
  if (!day.enabled) day.segments = [];
  else if (!day.segments.length) day.segments = [{ start: "10:00", end: "12:00" }];
  subjectScheduleError.value = "";
}

function addScheduleSegment(day: WorkScheduleDay) {
  const previous = day.segments[day.segments.length - 1];
  day.enabled = true;
  day.segments.push(previous ? { start: previous.end, end: "18:00" } : { start: "10:00", end: "12:00" });
  subjectScheduleError.value = "";
}

function removeScheduleSegment(day: WorkScheduleDay, index: number) {
  day.segments.splice(index, 1);
  if (!day.segments.length) day.enabled = false;
  subjectScheduleError.value = "";
}

function restoreDefaultSchedule() {
  subjectScheduleDraft.value = createDefaultWorkSchedule();
  subjectScheduleError.value = "";
}

function applyMondayToWorkdays() {
  const monday = cloneWorkSchedule(subjectScheduleDraft.value)[0];
  subjectScheduleDraft.value = subjectScheduleDraft.value.map((day) => day.weekday < 5
    ? { ...monday, weekday: day.weekday, segments: monday.segments.map((segment) => ({ ...segment })) }
    : day);
  subjectScheduleError.value = "";
}

function copyScheduleToTargets() {
  const source = subjectScheduleDraft.value.find((day) => day.weekday === scheduleCopySource.value);
  if (!source || !scheduleCopyTargets.value.length) return;
  subjectScheduleDraft.value = subjectScheduleDraft.value.map((day) => scheduleCopyTargets.value.includes(day.weekday)
    ? { ...source, weekday: day.weekday, segments: source.segments.map((segment) => ({ ...segment })) }
    : day);
  scheduleCopyOpen.value = false;
  subjectScheduleError.value = "";
}

function validateSchedule() {
  for (const day of subjectScheduleDraft.value) {
    if (!day.enabled) continue;
    const segments = day.segments.slice().sort((left, right) => left.start.localeCompare(right.start));
    if (!segments.length) return `${weekdayLabels[day.weekday]}至少需要一个工作时段`;
    for (let index = 0; index < segments.length; index += 1) {
      const segment = segments[index];
      if (!segment.start || !segment.end || segment.start >= segment.end) return `${weekdayLabels[day.weekday]}的结束时间必须晚于开始时间`;
      if (index > 0 && segments[index - 1].end > segment.start) return `${weekdayLabels[day.weekday]}存在重叠的工作时段`;
    }
  }
  return "";
}

async function saveSubject() {
  if (rejectCloudReadonlyMutation()) return;
  subjectScheduleError.value = validateSchedule();
  if (subjectScheduleError.value) {
    ElMessage.warning(subjectScheduleError.value);
    return;
  }
  try {
    if (editingSubjectId.value) {
      if (!(await store.renameSubject(editingSubjectId.value, subjectNameDraft.value))) {
        ElMessage.warning("主体名称不能为空，也不能与现有主体重复");
        return;
      }
      subjectScheduleDraft.value = await saveSubjectWorkSchedule(editingSubjectId.value, subjectScheduleDraft.value);
      await updateSetting("shared", `subject_salary_hourly_rate:${editingSubjectId.value}`, Math.max(0, Number(subjectSalaryHourlyRate.value) || 0));
      await updateSetting("device", `subject_daily_report_directory:${editingSubjectId.value}`, subjectDailyReportDirectory.value.trim());
      subjectDialogOpen.value = false;
      ElMessage.success(directCloudEnabled.value ? "主体设置已直接保存到 Supabase" : "主体设置已更新");
      return;
    }
    const subjectId = await store.addSubject(subjectNameDraft.value);
    if (!subjectId) {
      ElMessage.warning("请输入主体名称");
      return;
    }
    const defaults = await loadSubjectWorkSchedule(subjectId);
    const customized = defaults.map((day) => ({ ...day, enabled: subjectScheduleDraft.value[day.weekday].enabled, segments: subjectScheduleDraft.value[day.weekday].segments.map((segment) => ({ ...segment })) }));
    await saveSubjectWorkSchedule(subjectId, customized);
    await updateSetting("shared", `subject_salary_hourly_rate:${subjectId}`, Math.max(0, Number(subjectSalaryHourlyRate.value) || 0));
    await updateSetting("device", `subject_daily_report_directory:${subjectId}`, subjectDailyReportDirectory.value.trim());
    subjectDialogOpen.value = false;
    ElMessage.success(directCloudEnabled.value ? "主体已直接保存到 Supabase" : "主体已添加");
  } catch (error) {
    if (directCloudEnabled.value) {
      await handleDirectCloudMutationFailure(error);
      return;
    }
    ElMessage.error(error instanceof Error ? error.message : String(error));
  }
}

async function chooseSubjectDailyReportDirectory() {
  const selected = await open({ directory: true, multiple: false, defaultPath: subjectDailyReportDirectory.value || undefined, title: "选择 Obsidian 日报目录" });
  if (typeof selected === "string") subjectDailyReportDirectory.value = selected;
}

function subjectTaskCount(subjectId: string) {
  return store.tasks.filter((task) => task.subjectId === subjectId && task.status !== "done").length;
}

function formatMinutes(minutes: number) {
  if (minutes < 60) return `${minutes}min`;
  const hours = Math.floor(minutes / 60);
  const rest = minutes % 60;
  return rest ? `${hours}h${rest}min` : `${hours}h`;
}

function formatLocalDate(date: Date) {
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, "0");
  const day = String(date.getDate()).padStart(2, "0");
  return `${year}-${month}-${day}`;
}

function importItemDepth(item: DailyReportImportPreviewItem) {
  let depth = 0;
  let parentId = item.parentId;
  const byId = new Map(importItems.value.map((candidate) => [candidate.id, candidate]));
  while (parentId && depth < 8) {
    depth += 1;
    parentId = byId.get(parentId)?.parentId;
  }
  return depth;
}

function importSelectedWithAncestors() {
  const selected = new Set(importItems.value.filter((item) => item.selected && !item.alreadyImported).map((item) => item.id));
  const byId = new Map(importItems.value.map((item) => [item.id, item]));
  for (const id of [...selected]) {
    let parentId = byId.get(id)?.parentId;
    while (parentId) {
      selected.add(parentId);
      parentId = byId.get(parentId)?.parentId;
    }
  }
  return [...selected];
}

async function refreshDailyReportPreview() {
  if (!importSubjectId.value || !importSourceDate.value || importLoading.value) return;
  const subjectId = importSubjectId.value;
  const sourceDate = importSourceDate.value;
  const targetKind = importTargetKind.value;
  importLoading.value = true;
  importError.value = "";
  importPreview.value = undefined;
  importItems.value = [];
  importRequestId.value = crypto.randomUUID();
  try {
    const [preview, todayTaskResult] = await Promise.all([
      previewDailyReportImport(subjectId, sourceDate, targetKind),
      targetKind === "day_instance" ? listTodayTasks(subjectId, sourceDate) : Promise.resolve(undefined),
    ]);
    const existingTodayTitles = new Set((todayTaskResult?.tasks ?? []).map((task) => task.title));
    importPreview.value = preview;
    importItems.value = preview.items.map((item) => ({
      ...item,
      selected: !item.alreadyImported && !(targetKind === "day_instance" && existingTodayTitles.has(item.title)),
    }));
  } catch (error) {
    importError.value = error instanceof Error ? error.message : String(error);
  } finally {
    importLoading.value = false;
  }
}

async function openPlanImport(targetKind: DailyReportImportTargetKind = "backlog", requestedSubjectId?: string) {
  if (rejectCloudReadonlyMutation()) return;
  const subjectId = requestedSubjectId || store.selectedSubjectId;
  if (!subjectId) {
    ElMessage.warning("请先选择一个主体，再从日报导入");
    return;
  }
  importTargetKind.value = targetKind;
  importSubjectId.value = subjectId;
  importSourceDate.value = store.workspaceToday || formatLocalDate(new Date());
  importDialogOpen.value = true;
  await refreshDailyReportPreview();
}

async function openDailyReportFromToday(subjectId?: string) {
  if (!subjectId) {
    ElMessage.warning("请先在今日页选择一个具体主体");
    return;
  }
  await openPlanImport("day_instance", subjectId);
}

async function openImportSubjectSettings() {
  importDialogOpen.value = false;
  await openSubjectEditor(importSubjectId.value);
}

async function confirmPlanImport() {
  if (rejectCloudReadonlyMutation()) return;
  if (!importPreview.value || importSaving.value) return;
  importSaving.value = true;
  try {
    const selectedItemIds = importSelectedWithAncestors();
    if (!selectedItemIds.length) return;
    const result = await confirmDailyReportImport({
      batchId: importPreview.value.batchId,
      selectedItemIds,
      expectedVersion: importPreview.value.version,
      clientRequestId: importRequestId.value || crypto.randomUUID(),
    });
    if (result.targetKind === "day_instance" && result.sourceDate === store.workspaceToday) {
      await Promise.all([store.loadWorkspaceData(true), store.loadTodayPlan(importSubjectId.value, true), store.loadTodayOverview(undefined, true)]);
    } else await store.loadWorkspaceData(true);
    importDialogOpen.value = false;
    const suffix = result.targetKind === "day_instance" && result.sourceDate !== store.workspaceToday ? `，已写入 ${result.sourceDate}` : "";
    ElMessage.success(result.alreadyConfirmed ? "该批日报已经确认过" : `已导入 ${result.createdCount} 条事项${suffix}`);
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    importSaving.value = false;
  }
}

async function openSeaTableSync() {
  if (rejectCloudReadonlyMutation()) return;
  if (!store.selectedSubjectId || seaTableLoading.value) return;
  seaTableLoading.value = true;
  try {
    seaTablePreview.value = await previewSeaTableTaskSync({
      subjectId: store.selectedSubjectId,
      workDate: store.workspaceToday,
      taskIds: store.selectedSubjectTasks.map((task) => task.id),
    });
    seaTableResult.value = undefined;
    seaTableDialogOpen.value = true;
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    seaTableLoading.value = false;
  }
}

async function confirmSeaTableSync() {
  if (rejectCloudReadonlyMutation()) return;
  if (!seaTablePreview.value || seaTableExecuting.value) return;
  if (seaTablePreview.value.conflictCount) {
    ElMessage.warning("存在可能重复的事项，请先在 SeaTable 中补充本地事项 ID 或清理重复记录");
    return;
  }
  try {
    await ElMessageBox.confirm(
      `将新增 ${seaTablePreview.value.createCount} 项、更新 ${seaTablePreview.value.updateCount} 项、跳过 ${seaTablePreview.value.skipCount} 项。`,
      "确认同步到 SeaTable",
      { type: "warning", confirmButtonText: "确认同步", cancelButtonText: "取消", customClass: "work-confirm-dialog", closeOnClickModal: false },
    );
  } catch {
    return;
  }
  seaTableExecuting.value = true;
  try {
    const result = await executeSeaTableTaskSync(seaTablePreview.value.runId);
    seaTableResult.value = result;
    if (result.failedCount) {
      ElMessage.warning(`部分同步失败：成功 ${result.successCount} 项，失败 ${result.failedCount} 项`);
    } else {
      seaTableDialogOpen.value = false;
      ElMessage.success(`同步完成：成功 ${result.successCount} 项，跳过 ${result.skippedCount} 项`);
    }
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    seaTableExecuting.value = false;
  }
}

async function retrySeaTableFailures() {
  if (rejectCloudReadonlyMutation()) return;
  if (!seaTableResult.value?.failedCount || seaTableExecuting.value) return;
  seaTableExecuting.value = true;
  try {
    const result = await retryFailedSeaTableSync(seaTableResult.value.runId);
    seaTableResult.value = result;
    if (result.failedCount) {
      ElMessage.warning(`仍有 ${result.failedCount} 项同步失败`);
    } else {
      seaTableDialogOpen.value = false;
      ElMessage.success(`失败事项已重试成功，共 ${result.successCount} 项`);
    }
  } catch (error) {
    ElMessage.error(error instanceof Error ? error.message : String(error));
  } finally {
    seaTableExecuting.value = false;
  }
}

function openExecutionPanel(options: {
  mode?: ExecutionPanelMode;
  subjectId?: string;
  entryId?: string;
  timerNote?: string;
} = {}) {
  if (rejectCloudReadonlyMutation()) return;
  executionPanelMode.value = options.mode ?? "execute";
  executionPanelSubjectId.value = options.subjectId ?? "";
  executionPanelEntryId.value = options.entryId ?? "";
  executionPanelTimerNote.value = options.timerNote ?? "";
  executionPanelOpen.value = true;
}

async function handleBackupImported() {
  await Promise.all([store.loadWorkspaceData(), store.loadTimeData(), store.loadReports(), store.loadUnassignedState()]);
  await loadSettings();
}

async function handleCloudSnapshotRestored() {
  store.clearCloudBusinessMemory();
  await store.refreshWorkspaceCalendar();
  const [workspaceLoaded] = await Promise.all([
    store.loadWorkspaceData(),
    store.loadTimeData(),
    store.loadReports(),
    store.loadUnassignedState(),
    store.loadTimeHistory(store.timeHistoryPage),
  ]);
  if (!workspaceLoaded) throw new Error("恢复后的事项数据重新载入失败");
  await Promise.all([store.loadTodayOverview(), loadSettings()]);
}

function openTimerTaskDialog(subjectId = "") {
  openExecutionPanel({ mode: "execute", subjectId });
}

function openEntryAllocation(entryId: string, subjectId = "") {
  openExecutionPanel({ mode: "entry-allocation", entryId, subjectId });
}

function updateExecutionPanelOpen(open: boolean) {
  executionPanelOpen.value = open;
  if (!open && executionPanelMode.value === "unassigned-allocation" && store.unassignedDialogOpen) {
    store.dismissUnassignedResolution();
  }
}

async function startTimerForTask(taskId: string) {
  if (rejectCloudReadonlyMutation()) return;
  if (startingTimerTaskIds.has(taskId)) return;
  startingTimerTaskIds.add(taskId);
  try {
    const task = [...store.todayPlanTasks, ...store.tasks].find((item) => item.id === taskId);
    if (!task || store.runningEntry?.defaultTask === taskId) return;
    const persistedTaskId = task.version > 0
      ? task.id
      : task.dayInstanceDate ? await store.saveTodayTask(task.id) : await store.saveTask(task.id);
    if (!persistedTaskId) throw new Error("计时事项保存失败");
    const result = await store.transitionTimer({ taskId: persistedTaskId });
    if (result.previousStopResult && !result.noOp) ElMessage.success("已切换事项，上一段计时可稍后确认归属");
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "开始计时失败");
  } finally {
    startingTimerTaskIds.delete(taskId);
  }
}

async function goToPlanFromTimerDialog(subjectId: string) {
  planView.value = "tree";
  if (subjectId && subjectId !== store.selectedSubjectId) await store.selectSubject(subjectId);
  store.activePage = "plan";
}

function handleTimerTaskStarted() {
  executionPanelTimerNote.value = "";
}

async function handleTaskRecurrence(
  taskId: string,
  recurrence?: { frequency: "daily" | "weekdays" | "weekly"; weekdaysMask?: number; effectiveStart: string },
) {
  if (rejectCloudReadonlyMutation()) return;
  try {
    await store.setTaskRecurrence(taskId, recurrence);
    ElMessage.success(recurrence ? "重复规则已保存" : "已关闭重复");
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "重复规则保存失败");
  }
}

async function handleTaskSave(taskId: string, field?: "title" | "plannedDate" | "estimate" | "priority") {
  if (rejectCloudReadonlyMutation()) return false;
  try {
    if (store.planTaskTab === "today") {
      const task = store.todayPlanTasks.find((item) => item.id === taskId);
      const source = task?.dayInstanceSourceTaskId
        ? store.tasks.find((item) => item.id === task.dayInstanceSourceTaskId)
        : undefined;
      if (source?.recurrence && (field === "title" || field === "estimate")) {
        const scope = await ElMessageBox.confirm(
          `“${task?.title || "重复事项"}”来自重复计划，要把这次修改应用到今后的重复事项吗？`,
          "修改重复事项",
          { confirmButtonText: "修改今后全部", cancelButtonText: "仅修改今天", distinguishCancelAndClose: true, type: "info" },
        ).then(() => "future" as const).catch((action) => action === "cancel" ? "today" as const : "closed" as const);
        if (scope === "closed") { await store.loadTodayPlan(task!.subjectId); return false; }
        if (scope === "future") return await store.saveTodayTaskToFuture(taskId, field);
        return await store.saveTodayTask(taskId);
      }
      return await store.saveTodayTask(taskId);
    }
    return await store.saveTask(taskId);
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "事项保存失败");
    return false;
  }
}

function currentOpenTaskCount(page = store.activePage) {
  if (page === "plan") return store.selectedSubjectTasks.filter((task) => task.status !== "done").length;
  if (page === "today") return store.todayTasks.filter((task) => task.status !== "done").length;
  return undefined;
}

async function handleTaskToggle(task: Task, event: MouseEvent) {
  if (rejectCloudReadonlyMutation()) return;
  if (completingTaskIds.has(task.id)) return;
  completingTaskIds.add(task.id);
  const sourcePage = store.activePage;
  const openBefore = currentOpenTaskCount(sourcePage);
  const row = event.currentTarget instanceof HTMLElement
    ? event.currentTarget.closest<HTMLElement>(".reminder-row, .el-table__row")
    : undefined;
  const completing = task.status !== "done";
  if (completing && isCompletionFeedbackEnabled()) row?.classList.add("task-completion-confirmed");
  try {
    const result = store.planTaskTab === "today"
      ? await store.commitTodayTaskToggle(task)
      : await store.commitTaskToggle(task);
    if (!result) return;
    if (result.direction === "completed" && isCompletionFeedbackEnabled()) {
      window.setTimeout(() => row?.classList.remove("task-completion-confirmed"), 380);
    }
    void Promise.all([store.planTaskTab === "today" ? store.loadTodayPlan(task.subjectId) : store.loadWorkspaceData(), store.loadTodayOverview()]);
    if (result.completedCount > 0 && isCompletionFeedbackEnabled()) {
      recentCompletedTaskId.value = result.taskId;
      if (recentCompletedTimer) window.clearTimeout(recentCompletedTimer);
      recentCompletedTimer = window.setTimeout(() => recentCompletedTaskId.value = "", 720);
      const count = document.querySelector<HTMLElement>("[data-completed-count]");
      count?.classList.remove("completion-count-bump");
      void count?.offsetWidth;
      count?.classList.add("completion-count-bump");
      const openAfter = remainingOpenTaskCount(openBefore, result.completedCount)
        ?? currentOpenTaskCount(sourcePage);
      playCompletionFeedback({ completedCount: result.completedCount, openBefore, openAfter });
    }
  } catch (error) {
    row?.classList.remove("task-completion-confirmed");
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "事项状态更新失败");
  } finally {
    if (!isCompletionFeedbackEnabled()) row?.classList.remove("task-completion-confirmed");
    completingTaskIds.delete(task.id);
  }
}

async function handleTaskMove(taskId: string, parentId?: string, previousSiblingId?: string, nextSiblingId?: string) {
  if (rejectCloudReadonlyMutation()) return;
  try {
    if (store.planTaskTab === "today") await store.moveTodayTask(taskId, parentId, previousSiblingId, nextSiblingId);
    else await store.movePlanTask(taskId, parentId, previousSiblingId, nextSiblingId);
  } catch (error) {
    await store.loadWorkspaceData();
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "事项移动失败");
  }
}

async function handleTaskNoteSave(taskId: string, note: string) {
  if (rejectCloudReadonlyMutation()) return;
  try {
    if (store.planTaskTab === "today") {
      const task = store.todayPlanTasks.find((item) => item.id === taskId);
      const source = task?.dayInstanceSourceTaskId
        ? store.tasks.find((item) => item.id === task.dayInstanceSourceTaskId)
        : undefined;
      if (source?.recurrence) {
        const scope = await ElMessageBox.confirm(
          `要把“${task?.title || "重复事项"}”的备注修改应用到今后的重复事项吗？`,
          "修改重复事项",
          { confirmButtonText: "修改今后全部", cancelButtonText: "仅修改今天", distinguishCancelAndClose: true, type: "info" },
        ).then(() => "future" as const).catch((action) => action === "cancel" ? "today" as const : "closed" as const);
        if (scope === "closed") return;
        if (scope === "future") await store.saveTodayTaskNoteToFuture(taskId, note);
        else await store.saveTodayTaskNote(taskId, note);
      } else await store.saveTodayTaskNote(taskId, note);
    } else await store.saveTaskNote(taskId, note);
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "备注保存失败");
  }
}

async function createTaskFromTodayImport(title: string, parentId?: string) {
  const draftId = parentId
    ? store.addTodayChildTask(parentId, title)
    : store.addTodayTask(title, store.selectedSubjectId);
  if (!draftId) throw new Error(parentId ? "该一级事项暂时不能新增子项" : "事项新增失败");
  const savedTaskId = await store.saveTodayTask(draftId);
  if (!savedTaskId) throw new Error("事项新增失败");
  return savedTaskId;
}

async function createTodayTaskRelativeFromImport(targetId: string, placement: "before" | "after", title: string) {
  const draftId = store.addTodayTaskRelative(targetId, placement);
  if (!draftId) throw new Error("事项新增失败");
  const draft = store.todayPlanTasks.find((task) => task.id === draftId);
  if (!draft) throw new Error("事项新增失败");
  draft.title = title;
  const savedTaskId = await store.saveTodayTask(draftId);
  if (!savedTaskId) throw new Error("事项新增失败");
  return savedTaskId;
}

async function saveTodayTaskTitleFromImport(taskId: string) {
  return await handleTaskSave(taskId, "title");
}

async function handleTodayPlanRemove(taskId: string) {
  try {
    await store.setTodayPlanMembership(taskId, "excluded");
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "移出今日失败");
  }
}

async function handleAddTasksToToday(taskIds: string[]) {
  try {
    await store.addTasksToToday(taskIds);
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "加入今日失败");
  }
}

async function handleTodayTaskDuplicate(taskId: string) {
  try {
    await store.duplicateTodayTask(taskId);
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "复制今日事项失败");
  }
}

async function handleTodayEstimateSave(taskId: string, estimateMinutes?: number) {
  try {
    if (store.planTaskTab === "today") await store.saveTodayTaskTodayEstimate(taskId, estimateMinutes);
    else await store.saveTaskTodayEstimate(taskId, estimateMinutes);
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "今日预计保存失败");
  }
}

async function handleCompletedTaskSave(task: Task) {
  try {
    await store.saveCompletedTask(task);
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "事项保存失败");
    await store.loadCompletedTasks(store.completedTasksPage);
  }
}

async function handleCompletedTaskReopen(task: Task) {
  try {
    await store.reopenCompletedTask(task);
    ElMessage.success("事项已恢复到进行中");
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "恢复事项失败");
  }
}

async function handleCompletedTaskDelete(task: Task) {
  try {
    await store.deleteCompletedTask(task);
    ElMessage.success("事项已删除");
  } catch (error) {
    ElMessage.error(typeof error === "string" ? error : error instanceof Error ? error.message : "删除事项失败");
  }
}
</script>

<template>
  <main class="management-shell">
    <header class="window-titlebar" data-tauri-drag-region="deep">
      <div class="window-titlebar-drag-area" data-tauri-drag-region="deep">
        <strong class="window-titlebar-app-name" data-tauri-drag-region>TimeGenie</strong>
        <span class="window-titlebar-version" data-tauri-drag-region>v{{ appVersion }}</span>
      </div>
      <div class="window-controls" aria-label="窗口控制">
        <button type="button" title="最小化" aria-label="最小化窗口" @pointerdown.stop.prevent="minimizeMainWindow"><Minus :size="15" /></button>
        <button type="button" :title="windowMaximized ? '还原' : '最大化'" :aria-label="windowMaximized ? '还原窗口' : '最大化窗口'" @pointerdown.stop.prevent="toggleWindowMaximize">
          <Copy v-if="windowMaximized" :size="13" />
          <Square v-else :size="12" />
        </button>
        <button class="close" type="button" title="关闭到托盘" aria-label="关闭窗口" @pointerdown.stop.prevent="closeMainWindow"><X :size="16" /></button>
      </div>
    </header>

    <aside class="sidebar">
      <div class="brand-block">
        <img class="brand-mark" :src="appIconUrl" alt="" />
        <div><strong>TimeGenie</strong><span>时序 · 计时 · 工时 · 日报</span></div>
      </div>
      <nav class="nav-list">
        <template v-for="page in pages" :key="page.id">
          <button v-hover-switch :class="{ active: store.activePage === page.id }" :aria-current="store.activePage === page.id ? 'page' : undefined" @pointerenter="preloadPage(page.id)" @click="openWorkbenchPage(page.id)">
            <component :is="page.icon" :size="17" />
            <span>{{ page.label }}</span>
            <i v-if="page.id === 'settings' && storageState?.mode === 'cloud' && cloudSaveNeedsAttention" :class="['nav-sync-indicator', { conflict: cloudSyncAttentionLevel === 'critical' }]" :title="cloudSyncLabel"></i>
          </button>
          <section v-if="page.id === 'plan'" class="subject-nav-list">
            <div
              v-for="subject in store.subjects"
              :key="subject.id"
              class="subject-nav-row"
              :class="{ active: store.activePage === 'plan' && activePlanSubjectId === subject.id }"
            >
              <button v-hover-switch class="subject-select-button" type="button" :title="subject.name" :aria-current="store.activePage === 'plan' && activePlanSubjectId === subject.id ? 'page' : undefined" @click="openPlanSubject(subject.id)">
                <Folder :size="13" />
                <span>{{ subject.name }}</span>
                <small>{{ subjectTaskCount(subject.id) }}</small>
              </button>
              <button class="subject-edit-button" type="button" :disabled="cloudBusinessReadOnly" :title="cloudBusinessReadOnly ? cloudReadOnlyReason : `编辑${subject.name}`" @click="openSubjectEditor(subject.id)"><Pencil :size="12" /></button>
            </div>
            <button class="subject-add-button" type="button" :disabled="cloudBusinessReadOnly" :title="cloudBusinessReadOnly ? cloudReadOnlyReason : '添加主体'" @click="openSubjectDialog"><Plus :size="13" /><span>添加主体</span></button>
          </section>
        </template>
      </nav>
      <section class="side-summary">
        <span>今日完成</span>
        <strong>{{ store.todayCompletionDoneCount }} / {{ store.todayCompletionTotalCount }}</strong>
        <div><i :style="{ width: `${store.todayCompletionPercent}%` }"></i></div>
      </section>
    </aside>

    <section class="content-shell">
      <header class="topbar" :class="{ 'has-plan-view': store.activePage === 'plan' }">
        <div class="topbar-title">
          <p class="eyebrow">{{ todayEyebrow }}</p>
          <h1>{{ pages.find((page) => page.id === store.activePage)?.label }}工作台</h1>
        </div>
        <div v-if="store.activePage === 'plan'" class="plan-view-switch" role="group" aria-label="待办视图">
          <button type="button" title="表格视图" aria-label="表格" :aria-pressed="planView === 'table'" @click="setPlanView('table')"><Table2 :size="17" /></button>
          <button type="button" title="层级视图" aria-label="层级" :aria-pressed="planView === 'tree'" @click="setPlanView('tree')"><ListTree :size="17" /></button>
        </div>
        <fieldset class="topbar-tools readonly-fieldset" :disabled="cloudBusinessReadOnly" :title="cloudBusinessReadOnly ? cloudReadOnlyReason : undefined">
          <UnassignedTimeIndicator />
          <GlobalTimerBar @open="openTimerTaskDialog()" />
        </fieldset>
      </header>

      <div ref="contentScrollRef" class="content-scroll" @scroll="handleSettingsScroll">
        <div v-if="cloudBusinessReadOnly && store.activePage !== 'settings'" class="cloud-sync-banner offline workspace-readonly-banner"><AlertTriangle :size="16" /><div><strong>{{ storageState?.cacheSource ? '当前显示只读缓存' : '当前页面只读' }}</strong><span>{{ cloudReadOnlyReason }}{{ storageState?.cacheFetchedAt ? ` · 缓存更新于 ${formatSyncTime(storageState.cacheFetchedAt)}` : storageState?.lastSyncedAt ? ` · 最近刷新 ${formatSyncTime(storageState.lastSyncedAt)}` : '' }}</span></div><button class="secondary-button compact" type="button" @click="openCloudStorageSettings">查看云端状态</button></div>
        <fieldset class="workspace-readonly-fieldset readonly-fieldset" :disabled="cloudBusinessReadOnly && store.activePage !== 'settings' && !(store.activePage === 'plan' && planView === 'table')">
        <TodayOverviewWorkspace
          v-if="visitedPages.has('today')"
          v-show="store.activePage === 'today'"
          :class="['workbench-page', { 'first-entry': enteringPages.has('today') }]"
          data-workbench-page="today"
          @open-timer="openTimerTaskDialog"
          @open-plan="openWorkbenchPage('plan')"
          @import-daily-report="openDailyReportFromToday"
          @resolve-unassigned="store.promptUnassignedResolution(true)"
        />

      <section v-if="visitedPages.has('plan')" v-show="store.activePage === 'plan'" :class="['plan-edit-layout', 'workbench-page', { 'first-entry': enteringPages.has('plan') }]" data-workbench-page="plan">
        <FlatTodoWorkspace
          v-show="planView === 'table'"
          :active="store.activePage === 'plan' && planView === 'table'"
          :subject-id="tableSubjectId"
          :read-only="cloudBusinessReadOnly"
          :reset-key="tableResetKey"
          @filter-subject="openPlanSubject"
          @add-subject="openSubjectDialog"
        />
        <template v-if="planView === 'tree'">
        <div class="plan-task-tabs" role="tablist" aria-label="事项状态">
          <button v-hover-switch type="button" role="tab" :aria-selected="store.planTaskTab === 'today'" :class="{ active: store.planTaskTab === 'today' }" @click="store.selectPlanTaskTab('today')">
            <span>今日</span><strong>{{ store.todayPlanTasks.filter((task) => task.subjectId === store.selectedSubjectId && task.todayMember).length }}</strong>
          </button>
          <button v-hover-switch type="button" role="tab" :aria-selected="store.planTaskTab === 'active'" :class="{ active: store.planTaskTab === 'active' }" @click="store.selectPlanTaskTab('active')">
            <span>进行中</span><strong>{{ store.selectedSubjectTasks.length }}</strong>
          </button>
          <button v-hover-switch type="button" role="tab" :aria-selected="store.planTaskTab === 'completed'" :class="{ active: store.planTaskTab === 'completed' }" @click="store.selectPlanTaskTab('completed')">
            <span>已完成</span><strong v-if="!store.completedTasksStale" data-completed-count>{{ store.completedTasksTotal }}</strong>
          </button>
        </div>
        <PlanListEditor
          v-if="store.planTaskTab === 'today'"
          mode="today"
          :tasks="store.selectedSubjectTasks"
          :display-tasks="store.todayPlanTasks"
          :subject-id="store.selectedSubjectId"
          :subject-name="store.selectedSubject?.name ?? '待办'"
          :selected-id="store.selectedTaskId"
          :loading="store.todayPlanLoading"
          :error="store.todayPlanError"
          :running-task-id="store.runningEntry?.defaultTask"
          :running-task-minutes="store.runningEntry ? Math.max(0, Math.ceil(store.entryDurationSeconds(store.runningEntry) / 60)) : 0"
          :format-minutes="formatMinutes"
          :today-date="store.workspaceToday"
          :timezone="store.workspaceTimezone"
          :save-today-import="store.saveTodayImport"
          :create-task="createTaskFromTodayImport"
          :create-relative-task="createTodayTaskRelativeFromImport"
          :duplicate-single-task="store.duplicateSingleTodayTask"
          :save-task="saveTodayTaskTitleFromImport"
          :save-plan-batch="store.saveTaskPlanBatch"
          :load-actual-snapshot="store.loadActualAdjustmentSnapshot"
          :save-actual-batch="store.saveActualAdjustmentBatch"
          :move-task="store.moveTodayTask"
          @select="store.selectedTaskId = $event"
          @add="store.addTodayTask('', store.selectedSubjectId)"
          @add-child="store.addTodayChildTask"
          @add-relative="store.addTodayTaskRelative"
          @save="handleTaskSave"
          @save-note="handleTaskNoteSave"
          @save-today-estimate="handleTodayEstimateSave"
          @add-today-tasks="handleAddTasksToToday"
          @remove-today="handleTodayPlanRemove"
          @import-plan="openPlanImport"
          @sync-sea-table="openSeaTableSync"
          @duplicate="handleTodayTaskDuplicate"
          @delete="store.deleteTodayTask"
          @toggle="handleTaskToggle"
          @indent="store.indentTodayTask"
          @outdent="store.outdentTodayTask"
          @start-timer="startTimerForTask"
          @move="handleTaskMove"
          @set-recurrence="handleTaskRecurrence"
        />
        <PlanListEditor
          v-if="store.planTaskTab === 'active'"
          :tasks="store.selectedSubjectTasks"
          :today-status-tasks="store.todayPlanTasks"
          :today-member-ids="store.todayPlanTasks.filter((task) => task.todayMember && task.dayInstanceSourceTaskId).map((task) => task.dayInstanceSourceTaskId!)"
          :subject-id="store.selectedSubjectId"
          :subject-name="store.selectedSubject?.name ?? '待办'"
          :selected-id="store.selectedTaskId"
          :running-task-id="store.runningEntry?.defaultTask"
          :running-task-minutes="store.runningEntry ? Math.max(0, Math.ceil(store.entryDurationSeconds(store.runningEntry) / 60)) : 0"
          :format-minutes="formatMinutes"
          :today-date="store.workspaceToday"
          :timezone="store.workspaceTimezone"
          :save-today-import="store.saveTodayImport"
          :create-task="createTaskFromTodayImport"
          :create-relative-task="store.createTaskRelative"
          :duplicate-single-task="store.duplicateSingleTask"
          :save-task="store.saveTask"
          :save-plan-batch="store.saveTaskPlanBatch"
          :load-actual-snapshot="store.loadActualAdjustmentSnapshot"
          :save-actual-batch="store.saveActualAdjustmentBatch"
          :move-task="store.movePlanTask"
          @select="store.selectedTaskId = $event"
          @add="store.addTask('', store.selectedSubjectId)"
          @add-child="store.addChildTask"
          @add-relative="store.addTaskRelative"
          @save="handleTaskSave"
          @save-note="handleTaskNoteSave"
          @save-today-estimate="handleTodayEstimateSave"
          @add-today-tasks="handleAddTasksToToday"
          @import-plan="openPlanImport"
          @sync-sea-table="openSeaTableSync"
          @duplicate="store.duplicateTask"
          @delete="store.deleteTask"
          @toggle="handleTaskToggle"
          @indent="store.indentTask"
          @outdent="store.outdentTask"
          @start-timer="startTimerForTask"
          @move="handleTaskMove"
          @set-recurrence="handleTaskRecurrence"
        />
        <CompletedTaskHistory
          v-else-if="store.planTaskTab === 'completed'"
          :tasks="store.completedTasks"
          :subject-name="store.selectedSubject?.name ?? '待办'"
          :page="store.completedTasksPage"
          :total="store.completedTasksTotal"
          :total-pages="store.completedTasksTotalPages"
          :loading="store.completedTasksLoading"
          :error="store.completedTasksError"
          :format-minutes="formatMinutes"
          @refresh="store.loadCompletedTasks(store.completedTasksPage)"
          @page="store.selectCompletedTasksPage"
          @reopen="handleCompletedTaskReopen"
          @save="handleCompletedTaskSave"
          @delete="handleCompletedTaskDelete"
        />
        </template>
      </section>

      <TimeTrackingWorkspace
        v-if="visitedPages.has('timer')"
        v-show="store.activePage === 'timer'"
        :class="['workbench-page', { 'first-entry': enteringPages.has('timer') }]"
        data-workbench-page="timer"
        @open-entry-allocation="openEntryAllocation"
      />

      <ReportWorkspace v-if="visitedPages.has('reports')" v-show="store.activePage === 'reports'" :class="['workbench-page', { 'first-entry': enteringPages.has('reports') }]" data-workbench-page="reports" />

      <section v-if="visitedPages.has('settings')" v-show="store.activePage === 'settings'" :class="['settings-layout', 'workbench-page', { 'first-entry': enteringPages.has('settings') }]" data-workbench-page="settings">
        <aside class="settings-page-nav" aria-label="设置页导航">
          <div class="settings-page-nav-head"><span class="settings-page-nav-mark"><Settings :size="16" /></span><div><strong>设置</strong><small>快速定位设置区域</small></div></div>
          <nav class="settings-page-nav-list">
            <section v-for="group in settingsNavGroups" :key="group.label" class="settings-page-nav-group">
              <div class="settings-page-nav-group-title">{{ group.label }}</div>
              <button v-for="item in group.items" :key="item.id" v-hover-switch class="settings-page-nav-item" :class="{ active: activeSettingsSection === item.id }" :aria-current="activeSettingsSection === item.id ? 'location' : undefined" type="button" @pointerenter="markHeavySettingVisited(item.id)" @click="scrollToSettingsSection(item.id)"><component :is="item.icon" :size="14" /><span>{{ item.label }}</span></button>
            </section>
          </nav>
        </aside>
        <div class="settings-grid">
        <div id="settings-appearance" data-settings-section="appearance" class="work-panel settings-panel settings-appearance-panel">
          <div class="panel-title"><h2>外观主题</h2><span>当前设备独立设置</span></div>
          <div class="theme-picker" role="radiogroup" aria-label="应用主题">
            <button
              v-for="theme in APP_THEMES"
              :key="theme.id"
              class="theme-option"
              :class="{ active: settingsDraft.appTheme === theme.id }"
              type="button"
              role="radio"
              :aria-checked="settingsDraft.appTheme === theme.id"
              :disabled="!settingsLoaded"
              @click="previewTheme(theme.id)"
            >
              <span class="theme-swatch" :style="{ '--theme-bg': theme.swatches[0], '--theme-panel': theme.swatches[1], '--theme-accent': theme.swatches[2] }">
                <i></i><i></i><i></i>
              </span>
              <span class="theme-option-copy"><strong>{{ theme.name }}</strong><small>{{ theme.description }}</small></span>
              <span class="theme-selected-mark" aria-hidden="true"></span>
            </button>
          </div>
          <small class="settings-hint">选择后立即预览，点击“保存设置”后在下次启动时继续使用。</small>
        </div>

        <div id="settings-local" data-settings-section="local" class="work-panel settings-panel">
          <div class="panel-title"><h2>本机配置</h2><span>路径只保存在当前设备</span></div>
          <label>Obsidian 根目录<input v-model="settingsDraft.obsidianRootPath" :disabled="!settingsLoaded" placeholder="D:/Obsidian" /></label>
          <label>日报路径规则<input v-model="settingsDraft.obsidianDailyPathPattern" :disabled="!settingsLoaded" placeholder="工作日报/{date}.md" /></label>
          <label>默认主体<input v-model="settingsDraft.subjectName" disabled /></label>
          <label>工资时薪<input v-model.number="settingsDraft.salaryHourlyRate" :disabled="!settingsLoaded" min="0" type="number" /></label>
          <div class="settings-choice-field">
            <span>工作空间时区</span>
            <select v-model="settingsDraft.timezone" :disabled="!settingsLoaded">
              <option value="Asia/Shanghai">中国标准时间（Asia/Shanghai）</option>
              <option value="Asia/Tokyo">日本标准时间（Asia/Tokyo）</option>
              <option value="Europe/London">英国时间（Europe/London）</option>
              <option value="America/New_York">美国东部时间（America/New_York）</option>
              <option value="America/Los_Angeles">美国西部时间（America/Los_Angeles）</option>
            </select>
            <small class="settings-hint">工作空间时区决定“今天”和每天零点。修改后只影响后续日期边界，不会重写已有工时、轮次或报告。</small>
          </div>
          <div class="settings-choice-field">
            <span>报告时长格式</span>
            <div class="settings-segmented" aria-label="报告时长格式">
              <div class="settings-segmented-option active"><strong>混合时长</strong><small>1h20min</small></div>
            </div>
            <small class="settings-hint">报告统一使用混合时长：不足 1 小时显示分钟，超过或达到 1 小时显示小时和剩余分钟。</small>
          </div>
        </div>

        <div id="settings-seatable" data-settings-section="seatable" class="work-panel settings-panel">
          <div class="panel-title"><h2>SeaTable</h2><span>{{ settingsSnapshot?.secrets.seatableTokenSet ? 'Token 已安全保存' : '尚未配置 Token' }}</span></div>
          <label>服务地址<input v-model="settingsDraft.seatableServerUrl" :disabled="!settingsLoaded" placeholder="https://cloud.seatable.cn" /></label>
          <label>事项表<input v-model="settingsDraft.seatableTaskTable" :disabled="!settingsLoaded" placeholder="事项计划" /></label>
          <label>事项视图<input v-model="settingsDraft.seatableTaskView" :disabled="!settingsLoaded" placeholder="默认视图" /></label>
          <label>本地事项 ID 字段<input v-model="settingsDraft.seatableLocalIdField" :disabled="!settingsLoaded" placeholder="本地事项ID" /></label>
          <label>报销表<input v-model="settingsDraft.seatableReimbursementTable" :disabled="!settingsLoaded" placeholder="报销" /></label>
          <label>Base API Token<input v-model="settingsDraft.seatableToken" :disabled="!settingsLoaded" type="password" :placeholder="settingsSnapshot?.secrets.seatableTokenSet ? '留空表示不修改' : '输入后保存到系统凭据库'" autocomplete="off" /></label>
          <button class="secondary-button" type="button" :disabled="seaTableLoading || !settingsSnapshot?.secrets.seatableTokenSet" @click="checkSeaTableConnection">{{ seaTableLoading ? '检测中...' : '检测连接与表结构' }}</button>
        </div>

        <div id="settings-storage" data-settings-section="storage" class="work-panel settings-panel settings-storage-panel">
          <div class="panel-title"><h2>数据存储</h2><span>{{ settingsDraft.storageMode === 'local' ? '本地 SQLite' : 'Supabase 云端' }}</span></div>
          <div class="storage-status-card">
            <div class="storage-status-main"><span :class="['storage-state-dot', storageState?.online ? 'online' : '', { warning: storageStatusWarning }]"></span><div><strong>{{ storageState?.mode === 'cloud' ? '云端数据' : '本地数据' }}</strong><small>{{ storageState?.mode === 'cloud' ? cloudSyncLabel : '无需网络即可使用' }}</small></div></div>
            <div v-if="storageState?.mode === 'cloud'" class="storage-status-meta"><span>变更序号</span><strong>{{ storageState.lastChangeSeq }}</strong></div>
          </div>
          <p v-if="cloudSyncDetail" class="cloud-sync-detail">{{ cloudSyncDetail }}</p>
          <div v-if="cloudProbeAlert" class="cloud-schema-guidance">
            <AlertTriangle :size="16" />
            <div><strong>{{ cloudProbeAlert.title }}</strong><p>{{ cloudProbeAlert.message }}</p><code v-if="cloudProbeAlert.script">{{ cloudProbeAlert.script }}</code></div>
            <button class="secondary-button compact" type="button" :disabled="cloudProbeWorking || cloudWorking" @click="probeSupabaseProject"><LoaderCircle v-if="cloudProbeWorking" class="sync-spin" :size="13" />{{ cloudProbeWorking ? '检测中...' : '重新检测' }}</button>
          </div>
          <div v-if="storageState?.mode === 'cloud'" class="cloud-sync-actions storage-status-actions">
            <button v-if="directCloudEnabled" class="secondary-button compact" type="button" :disabled="cloudSyncWorking" data-direct-cloud-refresh @click="handleCloudDockSync"><LoaderCircle v-if="cloudSyncWorking" class="sync-spin" :size="13" />{{ cloudSyncWorking ? '强制刷新中...' : '强制刷新云端数据' }}</button>
            <button class="secondary-button compact" type="button" :disabled="cloudWorking" @click="clearPersistentCloudCache">清除云端缓存</button>
          </div>
          <div v-if="cloudBusinessReadOnly" class="cloud-sync-banner offline" data-cloud-readonly-banner><AlertTriangle :size="16" /><div><strong>{{ storageState?.cacheSource ? '云端只读缓存' : '云端当前只读' }}</strong><span>{{ cloudReadOnlyReason }}{{ storageState?.cacheFetchedAt ? ` · 缓存更新于 ${formatSyncTime(storageState.cacheFetchedAt)}` : storageState?.lastSyncedAt ? ` · 最近刷新 ${formatSyncTime(storageState.lastSyncedAt)}` : '' }}</span></div><button class="secondary-button compact" type="button" :disabled="cloudSyncWorking" @click="handleCloudDockSync">强制刷新云端数据</button></div>

          <div class="storage-section storage-connection-section">
            <div class="storage-section-heading"><div><strong>连接配置</strong><small>用于连接当前 Supabase 项目</small></div><span>公开配置</span></div>
            <div class="storage-connection-grid">
              <label>Supabase Project URL<input v-model="settingsDraft.supabaseProjectUrl" :disabled="!settingsLoaded || cloudWorking" placeholder="https://example.supabase.co" /></label>
              <label>Supabase anon key<input v-model="settingsDraft.supabaseAnonKey" :disabled="!settingsLoaded || cloudWorking" type="password" placeholder="公开 anon key，不要填写 service_role" autocomplete="off" /></label>
            </div>
            <div class="settings-inline-actions"><button class="secondary-button" type="button" :disabled="cloudWorking" @click="configureSupabase">保存连接</button></div>
          </div>

          <p v-if="cloudSession?.status === 'offline_saved'" class="settings-help">账号已安全保存在本机，当前无法连接 Supabase；恢复网络后会自动续期，无需重新输入密码。</p>
          <template v-if="cloudNeedsReauth">
            <div class="storage-section storage-login-section">
              <div class="storage-section-heading"><div><strong>登录 Supabase</strong><small>登录后会安全保存在本机，下次启动自动恢复</small></div><span>需要验证</span></div>
              <div class="storage-login-grid"><label>登录邮箱<input v-model="settingsDraft.supabaseEmail" :disabled="cloudWorking" type="email" autocomplete="username" placeholder="user@example.com" /></label><label>登录密码<input v-model="settingsDraft.supabasePassword" :disabled="cloudWorking" type="password" autocomplete="current-password" /></label></div>
              <div class="settings-inline-actions"><button class="primary-button" type="button" :disabled="cloudWorking || !settingsDraft.supabaseEmail || !settingsDraft.supabasePassword" @click="loginSupabase">登录 Supabase</button></div>
            </div>
          </template>
          <template v-else>
            <div class="storage-section storage-account-section">
              <div class="storage-section-heading"><div><strong>账号与设备</strong><small>管理当前账号的登录状态和授权设备</small></div><span>已登录</span></div>
              <div class="cloud-account-row"><div><span>当前账号</span><strong>{{ cloudSession?.email || cloudSession?.userId || '已保存账号' }}</strong></div><div class="settings-inline-actions cloud-account-actions"><button class="secondary-button compact" type="button" :disabled="cloudWorking" @click="logoutSupabase">退出当前设备</button><button class="danger-button compact" type="button" :disabled="cloudWorking" @click="logoutAllSupabase">退出所有设备</button></div></div>
              <div v-if="cloudDevices.length" class="device-session-list">
                <div v-for="device in cloudDevices" :key="device.id" class="cloud-account-row">
                  <div><span>{{ cloudDeviceKind(device) }} · {{ device.appVersion }}</span><strong>{{ device.deviceName }}</strong><small>最近在线 {{ new Date(device.lastSeenAt).toLocaleString() }}{{ device.revokedAt ? ' · 已撤销' : '' }}</small></div>
                  <button class="secondary-button compact" type="button" :disabled="cloudDeviceActionDisabled(device, cloudWorking)" @click="revokeSupabaseDevice(device)">{{ cloudDeviceActionLabel(device) }}</button>
                </div>
              </div>
            </div>
            <div v-if="directCloudConfigured" class="storage-section storage-copy-section" data-direct-cloud-copy>
              <div class="storage-section-heading"><div><strong>一次性完整复制</strong><small>两个空间相互独立；复制只在明确确认时完整替换，不合并、不删除源数据，也不建立后续同步</small></div><span>显式操作</span></div>
              <div class="storage-copy-grid">
                <article class="storage-copy-card">
                  <div><strong>本地复制到云端</strong><small>以本机 SQLite 的一致性数据包完整替换 Supabase 业务数据</small></div>
                  <div v-if="localToCloudCopyPreview" class="storage-copy-impact"><span>源：本地 {{ localToCloudCopyPreview.sourceEntityCount }} 条</span><span>目标：云端 {{ localToCloudCopyPreview.targetEntityCount }} 条将被替换</span><span>{{ localToCloudCopyPreview.safetySnapshotRequired ? '替换前创建云端安全快照' : '云端目标为空' }}</span></div>
                  <p v-if="localToCloudCopyPreview?.conflicts.length">{{ localToCloudCopyPreview.conflicts.join('；') }}</p>
                  <div class="settings-inline-actions"><button class="secondary-button compact" type="button" :disabled="Boolean(dataCopyWorking)" @click="previewDataCopy('local_to_cloud')">{{ localToCloudCopyPreview ? '重新预览' : '预览替换影响' }}</button><button v-if="localToCloudCopyPreview" class="danger-button compact" type="button" :disabled="Boolean(dataCopyWorking) || !localToCloudCopyPreview.canExecute" @click="copyLocalDataToCloud"><LoaderCircle v-if="dataCopyWorking === 'local_to_cloud'" class="sync-spin" :size="13" />完整替换云端</button></div>
                </article>
                <article class="storage-copy-card">
                  <div><strong>云端复制到本地</strong><small>完整下载并校验后，以单个 SQLite 事务替换本地业务数据</small></div>
                  <div v-if="cloudToLocalCopyPreview" class="storage-copy-impact"><span>源：云端 {{ cloudToLocalCopyPreview.sourceEntityCount }} 条</span><span>目标：本地 {{ cloudToLocalCopyPreview.targetEntityCount }} 条将被替换</span><span>写入前创建本地安全备份</span></div>
                  <p v-if="cloudToLocalCopyPreview?.conflicts.length">{{ cloudToLocalCopyPreview.conflicts.join('；') }}</p>
                  <div class="settings-inline-actions"><button class="secondary-button compact" type="button" :disabled="Boolean(dataCopyWorking)" @click="previewDataCopy('cloud_to_local_snapshot')">{{ cloudToLocalCopyPreview ? '重新预览' : '预览替换影响' }}</button><button v-if="cloudToLocalCopyPreview" class="danger-button compact" type="button" :disabled="Boolean(dataCopyWorking) || !cloudToLocalCopyPreview.canExecute" @click="copyCloudDataToLocal"><LoaderCircle v-if="dataCopyWorking === 'cloud_to_local_snapshot'" class="sync-spin" :size="13" />创建备份并替换本地</button></div>
                </article>
              </div>
              <div class="storage-mode-switch-row"><span>当前使用：<strong>{{ storageState?.mode === 'cloud' ? 'Supabase 云端' : '本地存储' }}</strong></span><div class="settings-inline-actions"><button class="secondary-button compact" type="button" :disabled="cloudWorking || storageState?.mode === 'local' || Boolean(dataCopyWorking)" @click="offerStorageModeSwitch('local')">使用本地存储</button><button class="secondary-button compact" type="button" :disabled="cloudWorking || storageState?.mode === 'cloud' || Boolean(dataCopyWorking)" @click="offerStorageModeSwitch('cloud')"><LoaderCircle v-if="cloudWorking" class="sync-spin" :size="13" />{{ cloudWorking ? '切换中...' : '使用 Supabase 云端' }}</button></div></div>
            </div>
            <div v-else class="storage-section storage-migration-section">
              <div class="storage-section-heading"><div><strong>迁移本地数据</strong><small>将本机 SQLite 数据安全迁移到云端</small></div><span>可选</span></div>
              <button v-if="!migrationPreview" class="secondary-button" type="button" :disabled="cloudWorking" @click="previewCloudMigration">预览本地数据迁移</button>
              <div v-else class="migration-preview-block">
                <div class="migration-count-grid"><span v-for="item in migrationPreview.entities" :key="item.entity"><strong>{{ item.localCount }}</strong><small>{{ item.entity }}</small></span></div>
                <p v-if="migrationPreview.conflicts.length">{{ migrationPreview.conflicts.join('；') }}</p>
                <div class="settings-inline-actions">
                  <button class="primary-button" type="button" :disabled="cloudWorking || !migrationPreview.canExecute || storageState?.mode === 'cloud'" @click="migrateToCloud">{{ storageState?.mode === 'cloud' ? '当前已使用云端' : '迁移并切换到云端' }}</button>
                  <button v-if="cloudHasBusinessData" class="secondary-button" type="button" :disabled="cloudWorking || storageState?.mode === 'cloud'" @click="useExistingCloud">使用现有云端数据</button>
                </div>
              </div>
            </div>
          </template>
        </div>

        <div id="settings-backup" data-settings-section="backup" class="work-panel settings-panel settings-backup-panel">
          <DataBackupSettings v-if="visitedHeavySettings.has('backup')" @imported="handleBackupImported" />
          <div v-else class="settings-section-placeholder">进入此区域时加载本地备份功能</div>
        </div>

        <div id="settings-history" data-settings-section="history" class="work-panel settings-panel settings-history-panel">
          <CloudOperationHistorySettings v-if="visitedHeavySettings.has('history')" :enabled="storageState?.mode === 'cloud' && Boolean(cloudSession?.signedIn)" />
          <div v-else class="settings-section-placeholder">进入此区域时加载操作记录</div>
        </div>

        <div id="settings-snapshots" data-settings-section="snapshots" class="work-panel settings-panel settings-snapshots-panel">
          <CloudSnapshotsSettings v-if="visitedHeavySettings.has('snapshots')" :enabled="storageState?.mode === 'cloud' && Boolean(cloudSession?.signedIn)" :after-restore="handleCloudSnapshotRestored" />
          <div v-else class="settings-section-placeholder">进入此区域时加载历史镜像</div>
          <p v-if="storageState?.mode === 'cloud' && storageState.workspaceEpoch === 1" class="settings-help">首次执行云端回滚前，请确保其他设备已升级到支持工作空间世代隔离的版本。回滚后旧客户端将被强制拒绝写入，以保护恢复后的数据。</p>
        </div>

        <div id="settings-shortcuts" data-settings-section="shortcuts" class="work-panel settings-panel">
          <div class="panel-title"><h2>快捷键</h2><span>当前设备独立设置</span></div>
          <label class="switch-line"><input v-model="settingsDraft.shortcutsEnabled" :disabled="!settingsLoaded" type="checkbox" />启用快捷键</label>
          <label>快速打开主窗口<input v-model="settingsDraft.mainWindowShortcut" :disabled="!settingsLoaded" placeholder="Alt+T" /></label>
          <p class="settings-help">关闭后将停用全部应用快捷键，包括当前的 Alt+T 及以后新增的快捷键；Esc 隐藏主窗口始终可用，不受此开关影响。打开主窗口快捷键可使用 Ctrl、Alt、Shift、Super 与字母或数字组合，例如 Ctrl+Shift+T。</p>
          <button class="primary-button settings-save-button" type="button" :disabled="!settingsLoaded || settingsSaving || !settingsDraft.mainWindowShortcut.trim()" @click="saveSettings">{{ settingsSaving ? '保存中...' : '保存快捷键' }}</button>
        </div>

        <div id="settings-feedback" data-settings-section="feedback" class="work-panel settings-panel">
          <div class="panel-title"><h2>交互反馈</h2><span>当前设备独立设置</span></div>
          <label class="switch-line"><input v-model="settingsDraft.completionFeedbackEnabled" :disabled="!settingsLoaded" type="checkbox" @change="setCompletionFeedbackEnabled(settingsDraft.completionFeedbackEnabled)" />启用完成事项时的激励动画</label>
          <p class="settings-help">开启后显示彩带、完成提示和列表反馈；此选项不受 Windows 动画设置影响。</p>
          <label class="switch-line"><input v-model="settingsDraft.completionFeedbackSoundEnabled" :disabled="!settingsLoaded || !settingsDraft.completionFeedbackEnabled" type="checkbox" @change="setCompletionFeedbackSoundEnabled(settingsDraft.completionFeedbackSoundEnabled)" />播放完成事项时的激励音效</label>
          <p class="settings-help">使用本地成功提示音与视觉特效同步播放；关闭后仅保留视觉反馈。</p>
          <label class="switch-line"><input v-model="settingsDraft.hoverNavigationEnabled" :disabled="!settingsLoaded" type="checkbox" @change="setHoverNavigationEnabled(settingsDraft.hoverNavigationEnabled)" />鼠标移到菜单和标签页时自动切换</label>
          <p class="settings-help">默认关闭；开启后无需点击即可切换导航菜单、设置目录和页面标签，原有点击操作仍然可用。</p>
        </div>

        <div id="settings-tray" data-settings-section="tray" class="work-panel settings-panel">
          <div class="panel-title"><h2>托盘行为</h2><span>当前设备独立设置</span></div>
          <div class="settings-choice-field">
            <span>托盘图标样式</span>
            <div class="settings-segmented settings-segmented-three" role="radiogroup" aria-label="托盘图标样式">
              <button type="button" role="radio" :aria-checked="settingsDraft.trayIconStyle === 'status-orb'" :class="{ active: settingsDraft.trayIconStyle === 'status-orb' }" :disabled="!settingsLoaded" @click="settingsDraft.trayIconStyle = 'status-orb'"><strong>状态圆标</strong><small>推荐</small></button>
              <button type="button" role="radio" :aria-checked="settingsDraft.trayIconStyle === 'minimal'" :class="{ active: settingsDraft.trayIconStyle === 'minimal' }" :disabled="!settingsLoaded" @click="settingsDraft.trayIconStyle = 'minimal'"><strong>极简色块</strong><small>紧凑</small></button>
              <button type="button" role="radio" :aria-checked="settingsDraft.trayIconStyle === 'app-icon'" :class="{ active: settingsDraft.trayIconStyle === 'app-icon' }" :disabled="!settingsLoaded" @click="settingsDraft.trayIconStyle = 'app-icon'"><strong>应用图标</strong><small>静态</small></button>
            </div>
            <small class="settings-hint">状态圆标与极简色块会用不同图形和颜色展示执行中、已暂停和无当前事项。</small>
          </div>
          <label class="switch-line"><input v-model="settingsDraft.trayHoverEnabled" :disabled="!settingsLoaded" type="checkbox" />鼠标停留后显示悬浮面板</label>
          <label class="switch-line"><input v-model="settingsDraft.trayMenuSuppressHover" :disabled="!settingsLoaded" type="checkbox" />右键菜单打开时抑制悬浮面板</label>
          <label class="switch-line"><input v-model="settingsDraft.startMinimized" :disabled="!settingsLoaded" type="checkbox" />开机后最小化启动</label>
          <button class="primary-button settings-save-button" type="button" :disabled="!settingsLoaded || settingsSaving" @click="saveSettings">{{ settingsSaving ? '保存中...' : '保存设置' }}</button>
        </div>

        <div id="settings-hooks" data-settings-section="hooks" class="work-panel settings-panel settings-hooks-panel">
          <AutomationHooksSettings v-if="visitedHeavySettings.has('hooks')" />
          <div v-else class="settings-section-placeholder">进入此区域时加载自动化钩子</div>
        </div>

        <div id="settings-update" data-settings-section="update" class="work-panel settings-panel settings-update-panel">
          <div class="panel-title"><h2>应用更新</h2><span>v{{ appVersion }}</span></div>
          <div class="update-state-row">
            <div>
              <strong>{{ updateStatusText }}</strong>
              <small>{{ updateProgressText || '托盘右键菜单也可以检查更新' }}</small>
            </div>
            <button class="secondary-button compact" type="button" :disabled="updateChecking || updateInstalling" @click="handleCheckUpdate">{{ updateChecking ? '检查中...' : updateInstalling ? '安装中...' : '检查更新' }}</button>
          </div>
        </div>
        </div>
      </section>
        </fieldset>
      </div>
      <footer class="sync-status-dock" aria-label="保存状态">
        <div class="sync-status-main" :class="[cloudSyncAttentionLevel, { working: cloudSyncIndicatorWorking }]">
          <button class="sync-user-pill" type="button" :title="`${cloudAccountLabel}，点击管理账号`" @click="openCloudAccountSettings"><UserRound :size="14" /><strong>{{ cloudAccountLabel }}</strong></button>
          <button class="sync-state-pill" :class="[cloudSaveAttentionLevel, { synced: storageState?.mode === 'cloud' && !cloudSaveNeedsAttention }]" type="button" :title="cloudStatePillTitle" @click="openCloudStorageSettings">
            <LoaderCircle v-if="cloudSyncIndicatorWorking" class="sync-spin" :size="14" />
            <AlertTriangle v-else-if="cloudSaveNeedsAttention" :size="14" />
            <CheckCircle2 v-else :size="14" />
            <span>{{ cloudSaveLabel }}</span>
          </button>
        </div>
        <button class="sync-dock-button" :class="{ running: cloudSyncWorking }" type="button" :disabled="cloudDockSyncDisabled" :title="cloudDockSyncTitle" @click="handleCloudDockSync">
          <LoaderCircle v-if="cloudSyncWorking" class="sync-spin" :size="14" />
          <RefreshCw v-else-if="directCloudEnabled || cloudDockRequiresStorageAttention" :size="14" />
          <Settings v-else :size="14" />
          <span class="sync-dock-label">{{ cloudSyncWorking ? cloudDockWorkingLabel : cloudDockSyncLabel }}</span>
        </button>
      </footer>
    </section>

    <TimerTaskDialog
      :model-value="executionPanelOpen"
      :mode="executionPanelMode"
      :context-subject-id="executionPanelSubjectId"
      :entry-id="executionPanelEntryId"
      :timer-note="executionPanelTimerNote"
      @update:model-value="updateExecutionPanelOpen"
      @go-plan="goToPlanFromTimerDialog"
      @timer-started="handleTimerTaskStarted"
    />
    <TimerStopConfirmationDialog @adjust-allocation="openEntryAllocation" />
    <el-dialog v-model="seaTableDialogOpen" class="seatable-sync-dialog" title="同步到 SeaTable" width="min(720px, 94vw)" append-to-body destroy-on-close>
      <div v-if="seaTablePreview" class="seatable-sync-preview">
        <div class="seatable-sync-summary">
          <span><strong>{{ seaTablePreview.createCount }}</strong>新增</span>
          <span><strong>{{ seaTablePreview.updateCount }}</strong>更新</span>
          <span><strong>{{ seaTablePreview.skipCount }}</strong>跳过</span>
          <span :class="{ warning: seaTablePreview.conflictCount }"><strong>{{ seaTablePreview.conflictCount }}</strong>可能重复</span>
        </div>
        <div class="seatable-sync-list">
          <div v-for="item in seaTablePreview.items" :key="item.itemId" :class="['seatable-sync-item', `action-${item.action}`]">
            <span>{{ item.action === 'create' ? '新增' : item.action === 'update' ? '更新' : item.action === 'skip' ? '跳过' : '可能重复' }}</span>
            <div><strong>{{ item.title }}</strong><small>{{ item.reason }}</small></div>
          </div>
        </div>
        <p v-if="seaTableResult?.failedCount" class="seatable-sync-error">有 {{ seaTableResult.failedCount }} 项写入失败，可以只重试失败事项。</p>
      </div>
      <template #footer><button class="secondary-button" type="button" :disabled="seaTableExecuting" @click="seaTableDialogOpen = false">关闭</button><button v-if="seaTableResult?.failedCount" class="primary-button" type="button" :disabled="seaTableExecuting" @click="retrySeaTableFailures">{{ seaTableExecuting ? '重试中...' : '只重试失败项' }}</button><button v-else class="primary-button" type="button" :disabled="!seaTablePreview || seaTablePreview.conflictCount > 0 || seaTableExecuting" @click="confirmSeaTableSync">{{ seaTableExecuting ? '同步中...' : '确认同步' }}</button></template>
    </el-dialog>
    <el-dialog v-model="importDialogOpen" class="subject-create-dialog plan-import-dialog" title="从日报导入" width="min(760px, 94vw)" append-to-body :close-on-click-modal="false">
      <div class="plan-import-content">
        <div class="plan-import-summary">
          <label><span>主体</span><strong>{{ importSubject?.name || '未选择' }}</strong></label>
          <label><span>导入到</span><strong>{{ importTargetKind === 'backlog' ? '长期待办' : '今日实例' }}</strong></label>
          <label><span>日报日期</span><input v-model="importSourceDate" type="date" :disabled="importLoading || importSaving" @change="refreshDailyReportPreview" /></label>
        </div>
        <div v-if="importPreview" class="plan-import-source"><span>实际文件</span><strong :title="importPreview.sourcePath">{{ importPreview.sourcePath }}</strong></div>
        <div v-if="importError" class="plan-import-error">
          <p>{{ importError }}</p>
          <div><button class="secondary-button compact" type="button" @click="openImportSubjectSettings">打开主体设置</button><button class="secondary-button compact" type="button" @click="refreshDailyReportPreview">重试</button></div>
        </div>
        <div v-if="importPreview?.warnings.length" class="plan-import-warnings">
          <p v-for="warning in importPreview.warnings" :key="warning">{{ warning }}</p>
        </div>
        <div v-if="importLoading" class="plan-import-empty">正在读取日报…</div>
        <div v-else-if="importPreview" class="plan-import-items">
          <label v-for="item in importItems" :key="item.id" class="plan-import-item" :class="{ imported: item.alreadyImported }" :style="{ paddingLeft: `${2 + importItemDepth(item) * 24}px` }">
            <input v-model="item.selected" type="checkbox" :disabled="item.alreadyImported" />
            <span class="plan-import-item-main">
              <strong>{{ item.title }}</strong>
              <span class="plan-import-item-meta">
                <small :class="item.status">{{ item.status === 'done' ? '已完成' : '未完成' }}</small>
                <small v-if="item.estimateMinutes">预计 {{ formatMinutes(item.estimateMinutes) }}</small>
                <small v-if="item.importActualMinutes">实际 {{ formatMinutes(item.importActualMinutes) }}</small>
                <small v-if="item.alreadyImported">已导入</small>
              </span>
              <small v-if="item.warning" class="plan-import-row-warning">{{ item.warning }}</small>
            </span>
          </label>
          <p v-if="!importItems.length" class="plan-import-empty">日报顶部没有可导入事项。</p>
        </div>
        <p v-if="importItems.some((item) => item.selected && item.parentId)" class="plan-import-parent-note">选择子事项时，会自动补齐保持层级所需的父项。</p>
      </div>
      <template #footer>
        <button class="secondary-button" type="button" @click="importDialogOpen = false">取消</button>
        <button class="primary-button" type="button" :disabled="importLoading || importSaving || !importPreview || !importItems.some((item) => item.selected && !item.alreadyImported)" @click="confirmPlanImport">{{ importSaving ? '导入中...' : '确认导入' }}</button>
      </template>
    </el-dialog>
    <el-dialog v-model="subjectDialogOpen" class="subject-create-dialog subject-settings-dialog" :title="subjectDialogTitle" width="min(720px, 94vw)" append-to-body>
      <div class="subject-settings-content">
        <label class="subject-name-field"><span>主体名称</span><input v-model="subjectNameDraft" autofocus placeholder="例如：研发支持、个人事项" /></label>
        <label class="subject-name-field subject-salary-field"><span>工资时薪（元/小时）</span><input v-model.number="subjectSalaryHourlyRate" min="0" step="0.01" type="number" placeholder="例如：145" /><small>周报、月报按这个主体的实际工时计算工资；0 表示不计算。</small></label>
        <label class="subject-name-field subject-daily-report-field"><span>本机日报目录</span><div><input v-model="subjectDailyReportDirectory" placeholder="选择包含 YYYYMMDD.md 的目录" /><button class="secondary-button compact" type="button" @click="chooseSubjectDailyReportDirectory">选择文件夹</button><button class="secondary-button compact" type="button" :disabled="!subjectDailyReportDirectory" @click="subjectDailyReportDirectory = ''">清空</button></div><small>仅保存在当前设备；从日报导入时按日期读取，例如 20261022.md。</small></label>
        <section class="subject-schedule-editor">
          <header class="subject-schedule-head">
            <div><strong>每周工作时段</strong><span>日报会按主体和日期自动使用当天时段</span></div>
            <div>
              <button class="secondary-button compact" type="button" @click="applyMondayToWorkdays">周一应用到工作日</button>
              <button class="secondary-button compact" type="button" @click="scheduleCopyOpen = !scheduleCopyOpen"><Copy :size="12" />复制</button>
              <button class="secondary-button compact" type="button" @click="restoreDefaultSchedule"><RefreshCw :size="12" />恢复默认</button>
            </div>
          </header>
          <div v-if="scheduleCopyOpen" class="subject-schedule-copy">
            <label><span>复制</span><select v-model.number="scheduleCopySource"><option v-for="(label, index) in weekdayLabels" :key="label" :value="index">{{ label }}</option></select></label>
            <span>到</span>
            <div><label v-for="(label, index) in weekdayLabels" :key="label"><input v-model="scheduleCopyTargets" type="checkbox" :value="index" :disabled="index === scheduleCopySource" />{{ label }}</label></div>
            <button class="primary-button compact" type="button" :disabled="!scheduleCopyTargets.length" @click="copyScheduleToTargets">应用</button>
          </div>
          <div class="subject-schedule-days">
            <article v-for="day in subjectScheduleDraft" :key="day.weekday" class="subject-schedule-day" :class="{ resting: !day.enabled }">
              <label class="subject-schedule-day-toggle"><input v-model="day.enabled" type="checkbox" @change="toggleScheduleDay(day)" /><strong>{{ weekdayLabels[day.weekday] }}</strong><span>{{ day.enabled ? `${day.segments.length} 个时段` : '休息' }}</span></label>
              <div v-if="day.enabled" class="subject-schedule-segments">
                <div v-for="(segment, index) in day.segments" :key="index" class="subject-schedule-segment">
                  <input v-model="segment.start" type="time" aria-label="开始时间" @input="subjectScheduleError = ''" /><span>至</span><input v-model="segment.end" type="time" aria-label="结束时间" @input="subjectScheduleError = ''" />
                  <button type="button" title="删除时段" @click="removeScheduleSegment(day, index)"><X :size="13" /></button>
                </div>
                <button class="subject-schedule-add" type="button" @click="addScheduleSegment(day)"><Plus :size="12" />添加时段</button>
              </div>
              <span v-else class="subject-schedule-rest">当天不安排工作</span>
            </article>
          </div>
          <p v-if="subjectScheduleError" class="subject-schedule-error">{{ subjectScheduleError }}</p>
          <p class="subject-schedule-preview-note">{{ subjectScheduleStorageNote }}</p>
        </section>
      </div>
      <template #footer>
        <button class="secondary-button" type="button" @click="subjectDialogOpen = false">取消</button>
        <button class="primary-button" type="button" @click="saveSubject">{{ editingSubjectId ? '保存设置' : '添加主体' }}</button>
      </template>
    </el-dialog>
  </main>
</template>
