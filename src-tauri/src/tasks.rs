use std::collections::{HashMap, HashSet};

use chrono::NaiveDate;
use rusqlite::{params, OptionalExtension, Transaction};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::database::Database;
use crate::recurring::{RecurrenceRuleDto, TaskOccurrenceDto};

#[derive(Debug, Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct TaskDto {
    pub id: String,
    pub subject_id: String,
    pub parent_id: Option<String>,
    pub day_instance_date: Option<String>,
    pub day_instance_kind: Option<String>,
    pub day_instance_source_task_id: Option<String>,
    pub title: String,
    pub priority: String,
    pub status: String,
    pub planned_date: Option<String>,
    pub estimate_minutes: Option<i64>,
    pub today_estimate_minutes: Option<i64>,
    pub daily_estimate_version: Option<i64>,
    pub day_plan_state: Option<String>,
    pub day_plan_version: Option<i64>,
    pub today_member: bool,
    pub today_context: bool,
    pub note: Option<String>,
    pub project_name: Option<String>,
    pub solution_name: Option<String>,
    pub sort_order: i64,
    pub completed_at: Option<i64>,
    pub depth: usize,
    pub path_label: String,
    pub selectable: bool,
    pub direct_minutes: i64,
    pub total_minutes: i64,
    pub execution_state: String,
    pub recurrence: Option<RecurrenceRuleDto>,
    pub occurrence_date: Option<String>,
    pub occurrence_origin: Option<String>,
    pub occurrence_version: Option<i64>,
    pub version: i64,
}

#[derive(Debug, Serialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct TaskListResult {
    pub tasks: Vec<TaskDto>,
    pub revision: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompletedTaskPageRequest {
    pub subject_id: Option<String>,
    pub query: Option<String>,
    pub page: Option<i64>,
    pub page_size: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskTableDateRequest {
    pub id: String,
    pub expected_version: i64,
    pub date: Option<String>,
    pub today_date: String,
}

pub fn set_task_table_date(
    database: &Database,
    request: TaskTableDateRequest,
) -> Result<TaskDto, String> {
    validate_date(&request.today_date)?;
    if let Some(date) = request.date.as_deref() {
        validate_date(date)?;
    }
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let transaction = connection
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .map_err(|error| error.to_string())?;
    let current = load_task(&transaction, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".into());
    }
    let now = now_millis();
    let mut dated_ids = vec![current.id.clone()];
    if let Some(instance_date) = current.day_instance_date.as_deref() {
        if request.date.as_deref() == Some(instance_date) {
            return Ok(current);
        }
        let descendants = {
            let mut statement = transaction.prepare("WITH RECURSIVE subtree(id) AS (SELECT id FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL UNION ALL SELECT child.id FROM tasks child JOIN subtree parent ON child.parent_id=parent.id WHERE child.workspace_id=?2 AND child.deleted_at IS NULL) SELECT id FROM subtree").map_err(|error| error.to_string())?;
            let result = statement
                .query_map(params![current.id, workspace_id], |row| {
                    row.get::<_, String>(0)
                })
                .map_err(|error| error.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|error| error.to_string())?;
            result
        };
        dated_ids.clear();
        for id in descendants {
            let item = load_task(&transaction, &id)?;
            if item.day_instance_kind.as_deref() == Some("member") {
                dated_ids.push(id.clone());
            }
            let source_id = item.day_instance_source_task_id.as_deref().unwrap_or(&id);
            transaction.execute("INSERT INTO task_day_plans(workspace_id,task_id,work_date,state,created_at,updated_at,version) VALUES(?1,?2,?3,'excluded',?4,?4,1) ON CONFLICT(task_id,work_date) DO UPDATE SET state='excluded',instance_task_id=NULL,updated_at=excluded.updated_at,version=task_day_plans.version+1", params![workspace_id, source_id, instance_date, now]).map_err(|error| error.to_string())?;
            transaction.execute("UPDATE tasks SET day_instance_date=NULL,day_instance_kind=NULL,day_instance_source_task_id=NULL,parent_id=CASE WHEN id=?1 THEN NULL ELSE parent_id END,planned_date=?2,updated_at=?3,version=version+1 WHERE id=?4 AND workspace_id=?5", params![current.id, request.date, now, id, workspace_id]).map_err(|error| error.to_string())?;
        }
        if let Some(parent_id) = current.parent_id.as_deref() {
            let empty_context: bool = transaction.query_row("SELECT EXISTS(SELECT 1 FROM tasks parent WHERE parent.workspace_id=?1 AND parent.id=?2 AND parent.day_instance_kind='context' AND parent.deleted_at IS NULL AND NOT EXISTS(SELECT 1 FROM tasks child WHERE child.workspace_id=?1 AND child.parent_id=parent.id AND child.deleted_at IS NULL))", params![workspace_id, parent_id], |row| row.get(0)).map_err(|error| error.to_string())?;
            if empty_context {
                crate::today_plans::archive_day_instance_subtree_in_transaction(
                    &transaction,
                    &workspace_id,
                    parent_id,
                    instance_date,
                    now,
                    None,
                )?;
            }
        }
    } else {
        let mut old_dates = vec![request.today_date.clone()];
        if let Some(date) = current.planned_date.as_ref() {
            if !old_dates.contains(date) {
                old_dates.push(date.clone());
            }
        }
        for date in old_dates {
            if request.date.as_deref() == Some(date.as_str()) {
                continue;
            }
            let version: Option<i64> = transaction.query_row("SELECT version FROM task_day_plans WHERE workspace_id=?1 AND task_id=?2 AND work_date=?3", params![workspace_id, current.id, date], |row| row.get(0)).optional().map_err(|error| error.to_string())?;
            crate::today_plans::write_day_plan_in_transaction(
                &transaction,
                &workspace_id,
                &current.id,
                &date,
                crate::today_plans::EXCLUDED,
                version,
                now,
                None,
                None,
            )?;
        }
        transaction.execute("UPDATE tasks SET planned_date=?1,updated_at=?2,version=version+1 WHERE id=?3 AND workspace_id=?4", params![request.date, now, current.id, workspace_id]).map_err(|error| error.to_string())?;
    }
    if let Some(date) = request.date.as_deref() {
        for id in dated_ids {
            let version: Option<i64> = transaction.query_row("SELECT version FROM task_day_plans WHERE workspace_id=?1 AND task_id=?2 AND work_date=?3", params![workspace_id, id, date], |row| row.get(0)).optional().map_err(|error| error.to_string())?;
            crate::today_plans::write_day_plan_in_transaction(
                &transaction,
                &workspace_id,
                &id,
                date,
                crate::today_plans::INCLUDED,
                version,
                now,
                None,
                None,
            )?;
        }
    }
    bump_revision(&transaction)?;
    let updated = load_task(&transaction, &current.id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(updated)
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CompletedTaskPageResult {
    pub tasks: Vec<TaskDto>,
    pub page: i64,
    pub page_size: i64,
    pub total: i64,
    pub total_pages: i64,
}

#[derive(Debug, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct TaskListRequest {
    pub subject_id: Option<String>,
    pub include_completed: Option<bool>,
    pub planned_date: Option<String>,
    pub today_date: Option<String>,
    pub today_only: Option<bool>,
    pub daily_estimate_date: Option<String>,
    pub query: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDailyEstimateSetRequest {
    pub task_id: String,
    pub work_date: String,
    pub estimate_minutes: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RecurringTaskEstimateSetRequest {
    pub task_id: String,
    pub expected_version: i64,
    pub work_date: String,
    pub estimate_minutes: i64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDailyEstimateDto {
    pub task_id: String,
    pub work_date: String,
    pub estimate_minutes: Option<i64>,
    pub version: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDailyEstimateBatchItem {
    pub task_id: String,
    pub expected_task_version: i64,
    pub expected_daily_estimate_version: Option<i64>,
    pub estimate_minutes: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDailyEstimateBatchSetRequest {
    pub subject_id: String,
    pub work_date: String,
    pub items: Vec<TaskDailyEstimateBatchItem>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDailyEstimateBatchSetResult {
    pub changed_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchBaselineItem {
    pub task_id: String,
    pub expected_version: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchFinalItem {
    pub line_key: String,
    pub task_id: Option<String>,
    pub title: String,
    pub parent_line_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchApplyRequest {
    pub subject_id: String,
    #[serde(default)]
    pub day_instance_date: Option<String>,
    pub baseline_tasks: Vec<TaskPlanBatchBaselineItem>,
    pub final_items: Vec<TaskPlanBatchFinalItem>,
    pub confirmed_delete_task_ids: Vec<String>,
    pub today_plan_change: Option<TaskPlanBatchTodayPlanChange>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchTodayPlanChange {
    pub work_date: String,
    pub include_line_keys: Vec<String>,
    pub exclude_items: Vec<TaskPlanBatchTodayPlanExcludeItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchTodayPlanExcludeItem {
    pub task_id: String,
    pub expected_version: Option<i64>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchApplyResult {
    pub created_count: usize,
    pub updated_count: usize,
    pub deleted_count: usize,
    pub today_plan_changed_count: usize,
    pub created_items: Vec<TaskPlanBatchCreatedItem>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskPlanBatchCreatedItem {
    pub line_key: String,
    pub task_id: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskCreateRequest {
    pub subject_id: String,
    pub parent_id: Option<String>,
    #[serde(default)]
    pub day_instance_date: Option<String>,
    pub title: String,
    pub planned_date: Option<String>,
    pub estimate_minutes: Option<i64>,
    pub note: Option<String>,
    pub project_name: Option<String>,
    pub solution_name: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskUpdateRequest {
    pub id: String,
    pub expected_version: i64,
    pub title: Option<String>,
    pub priority: Option<String>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub parent_id: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub planned_date: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub estimate_minutes: Option<Option<i64>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub note: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub project_name: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub solution_name: Option<Option<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TodayRecurringInstanceUpdateRequest {
    pub instance_id: String,
    pub instance_expected_version: i64,
    pub source_expected_version: i64,
    pub title: Option<String>,
    pub priority: Option<String>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub planned_date: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub estimate_minutes: Option<Option<i64>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub note: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    pub project_name: Option<Option<String>>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TodayRecurringInstanceUpdateResult {
    pub instance: TaskDto,
    pub source: TaskDto,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskStatusRequest {
    pub id: String,
    pub expected_version: i64,
    pub done: bool,
    pub occurrence_date: Option<String>,
    pub occurrence_expected_version: Option<i64>,
}

pub(crate) fn task_is_completed(
    database: &Database,
    task_id: &str,
    occurrence_date: Option<&str>,
) -> Result<bool, String> {
    let connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    if let Some(date) = occurrence_date {
        if crate::recurring::get_active_rule(&connection, &workspace_id, task_id)?.is_some()
            || crate::recurring::get_rule_for_date(&connection, &workspace_id, task_id, date)?
                .is_some()
        {
            return Ok(crate::recurring::occurrence_for_date(
                &connection,
                &workspace_id,
                task_id,
                date,
            )?
            .is_some_and(|occurrence| occurrence.status == "done"));
        }
    }
    let status: String = connection
        .query_row(
            "SELECT status FROM tasks WHERE id = ?1 AND workspace_id = ?2 AND deleted_at IS NULL",
            params![task_id, workspace_id],
            |row| row.get(0),
        )
        .map_err(|error| error.to_string())?;
    Ok(status == "done")
}

pub(crate) fn load_task_for_hook(
    database: &Database,
    task_id: &str,
    occurrence_date: Option<&str>,
) -> Result<TaskDto, String> {
    let connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let mut task = load_task(&connection, task_id)?;
    apply_recurrence_context(
        &connection,
        &workspace_id,
        occurrence_date,
        std::slice::from_mut(&mut task),
    )?;
    let tasks = list_tasks(
        database,
        TaskListRequest {
            subject_id: Some(task.subject_id.clone()),
            include_completed: Some(true),
            planned_date: None,
            today_date: occurrence_date.map(ToOwned::to_owned),
            today_only: Some(false),
            daily_estimate_date: None,
            query: None,
        },
    )?
    .tasks;
    tasks
        .into_iter()
        .find(|candidate| candidate.id == task_id)
        .ok_or_else(|| "NOT_FOUND: 事项不存在".to_string())
}

pub(crate) fn publish_task_completed_hook(
    database: &Database,
    task_id: &str,
    occurrence_date: Option<&str>,
    operation_id: Option<&str>,
) {
    let result = load_task_for_hook(database, task_id, occurrence_date)
        .and_then(|task| publish_task_completed_snapshot_hook(database, &task, operation_id));
    if let Err(error) = result {
        eprintln!("事项完成 Hook 调度失败，不影响事项结果: {error}");
    }
}

fn publish_task_completed_snapshot_hook(
    database: &Database,
    task: &TaskDto,
    operation_id: Option<&str>,
) -> Result<(), String> {
    let version = task.occurrence_version.unwrap_or(task.version);
    let event_id = operation_id
        .map(|value| format!("task.completed:{value}:{}", task.id))
        .unwrap_or_else(|| {
            format!(
                "task.completed:{}:{}:{version}",
                task.id,
                task.occurrence_date.as_deref().unwrap_or("global")
            )
        });
    crate::automation_hooks::task_completed_event(database, event_id, task)
        .and_then(|event| crate::automation_hooks::publish(database.clone(), event).map(|_| ()))
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDeleteRequest {
    pub id: String,
    pub expected_version: i64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskReorderRequest {
    pub id: String,
    pub expected_version: i64,
    pub parent_id: Option<String>,
    pub sort_order: i64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskMoveRequest {
    pub id: String,
    pub expected_version: i64,
    pub parent_id: Option<String>,
    pub previous_sibling_id: Option<String>,
    pub next_sibling_id: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskCreatePositionedRequest {
    pub subject_id: String,
    pub parent_id: Option<String>,
    #[serde(default)]
    pub day_instance_date: Option<String>,
    pub title: String,
    pub planned_date: Option<String>,
    pub estimate_minutes: Option<i64>,
    pub note: Option<String>,
    pub project_name: Option<String>,
    pub solution_name: Option<String>,
    pub previous_sibling_id: Option<String>,
    pub next_sibling_id: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskChangeParentRequest {
    pub id: String,
    pub expected_version: i64,
    pub new_parent_id: Option<String>,
    pub sort_order: Option<i64>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDuplicateRequest {
    pub id: String,
    pub expected_version: i64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskDuplicateResult {
    pub root_id: String,
    pub tasks: Vec<TaskDto>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PlanImportPreview {
    pub source_markdown: String,
    pub items: Vec<PlanImportItemDto>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PlanImportItemDto {
    pub client_id: String,
    pub parent_client_id: Option<String>,
    pub title: String,
    pub estimate_minutes: Option<i64>,
    pub sort_order: i64,
    pub source_line_no: usize,
    pub source_text: String,
    pub parse_status: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlanImportPreviewRequest {
    pub markdown: String,
}

pub fn list_tasks(database: &Database, request: TaskListRequest) -> Result<TaskListResult, String> {
    let connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let include_completed = request.include_completed.unwrap_or(true);
    let query = request
        .query
        .as_ref()
        .map(|value| format!("%{}%", value.trim()))
        .filter(|value| value != "%%");
    let mut statement = connection
        .prepare(
            "SELECT id, subject_id, parent_id, title, status, planned_date,
                    estimate_minutes, note, project_name, solution_name, sort_order, completed_at, version,
                    day_instance_date, day_instance_kind, day_instance_source_task_id, priority
             FROM tasks
             WHERE workspace_id = ?1 AND deleted_at IS NULL
               AND day_instance_date IS NULL
               AND (?2 IS NULL OR subject_id = ?2)
               AND (?3 IS NULL OR planned_date = ?3)
               AND (?4 = 1 OR status = 'open')
               AND (?5 IS NULL OR title LIKE ?5)
             ORDER BY subject_id, sort_order, created_at",
        )
        .map_err(|error| error.to_string())?;
    let mut rows = statement
        .query_map(
            params![
                workspace_id,
                request.subject_id,
                request.planned_date,
                include_completed,
                query
            ],
            task_from_row,
        )
        .map_err(|error| error.to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    if let Some(work_date) = request.daily_estimate_date.as_deref() {
        apply_daily_estimates(&connection, &workspace_id, work_date, &mut rows)?;
    }
    if let Some(work_date) = request.today_date.as_deref() {
        apply_day_plan_context(&connection, &workspace_id, work_date, &mut rows)?;
    }
    apply_recurrence_context(
        &connection,
        &workspace_id,
        request.today_date.as_deref(),
        &mut rows,
    )?;
    for task in &mut rows {
        if task.recurrence.is_some() && task.today_estimate_minutes.is_none() {
            task.today_estimate_minutes = task.estimate_minutes;
        }
    }
    enrich_and_order_tasks(
        &connection,
        &workspace_id,
        request.today_date.as_deref(),
        &mut rows,
    )?;
    if request.today_only.unwrap_or(false) {
        let today_date = request
            .today_date
            .as_deref()
            .ok_or_else(|| "VALIDATION_ERROR: 今日事项筛选缺少日期".to_string())?;
        filter_today_tasks(
            &connection,
            &workspace_id,
            request.subject_id.as_deref(),
            today_date,
            &mut rows,
        )?;
    }
    let revision = connection
        .query_row(
            "SELECT CAST(value AS INTEGER) FROM app_metadata WHERE key = 'global_revision'",
            [],
            |row| row.get(0),
        )
        .unwrap_or(0);
    Ok(TaskListResult {
        tasks: rows,
        revision,
    })
}

pub(crate) fn list_day_instance_tasks(
    database: &Database,
    subject_id: &str,
    work_date: &str,
) -> Result<TaskListResult, String> {
    validate_date(work_date)?;
    let connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let mut statement = connection
        .prepare(
            "SELECT id, subject_id, parent_id, title, status, planned_date,
                    estimate_minutes, note, project_name, solution_name, sort_order, completed_at, version,
                    day_instance_date, day_instance_kind, day_instance_source_task_id, priority
             FROM tasks
             WHERE workspace_id = ?1 AND subject_id = ?2 AND deleted_at IS NULL
               AND day_instance_date = ?3
             ORDER BY sort_order, created_at, id",
        )
        .map_err(|error| error.to_string())?;
    let mut rows = statement
        .query_map(params![workspace_id, subject_id, work_date], task_from_row)
        .map_err(|error| error.to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    apply_daily_estimates(&connection, &workspace_id, work_date, &mut rows)?;
    enrich_and_order_tasks(&connection, &workspace_id, Some(work_date), &mut rows)?;
    let revision = connection
        .query_row(
            "SELECT CAST(value AS INTEGER) FROM app_metadata WHERE key = 'global_revision'",
            [],
            |row| row.get(0),
        )
        .unwrap_or(0);
    Ok(TaskListResult {
        tasks: rows,
        revision,
    })
}

pub fn list_completed_task_page(
    database: &Database,
    request: CompletedTaskPageRequest,
) -> Result<CompletedTaskPageResult, String> {
    let page = request.page.unwrap_or(1);
    if page < 1 {
        return Err("VALIDATION_ERROR: 页码必须大于等于 1".to_string());
    }
    let page_size = request.page_size.unwrap_or(20);
    if !(1..=100).contains(&page_size) {
        return Err("VALIDATION_ERROR: 每页条数必须在 1 到 100 之间".to_string());
    }

    let connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    if let Some(subject_id) = request.subject_id.as_deref() {
        ensure_subject(&connection, &workspace_id, subject_id)?;
    }
    let query = request.query.as_deref().unwrap_or("").trim();
    let total: i64 = connection
        .query_row(
            "SELECT COUNT(*) FROM tasks
             WHERE workspace_id = ?1 AND (?2 IS NULL OR subject_id = ?2)
               AND instr(lower(title), lower(?3)) > 0
               AND status = 'done' AND deleted_at IS NULL AND day_instance_date IS NULL",
            params![workspace_id, request.subject_id, query],
            |row| row.get(0),
        )
        .map_err(|error| error.to_string())?;
    let total_pages = if total == 0 {
        0
    } else {
        (total + page_size - 1) / page_size
    };
    let mut statement = connection
        .prepare(
            "SELECT t.id, t.subject_id, t.parent_id, t.title, t.status, t.planned_date,
                    t.estimate_minutes, t.note, t.project_name, t.solution_name, t.sort_order,
                    t.completed_at, t.version, t.day_instance_date, t.day_instance_kind,
                    t.day_instance_source_task_id, t.priority
             FROM tasks t
             WHERE t.workspace_id = ?1 AND (?2 IS NULL OR t.subject_id = ?2)
               AND instr(lower(t.title), lower(?3)) > 0
               AND t.status = 'done' AND t.deleted_at IS NULL AND t.day_instance_date IS NULL
             ORDER BY t.completed_at DESC, t.id DESC
             LIMIT ?4 OFFSET ?5",
        )
        .map_err(|error| error.to_string())?;
    let mut tasks = statement
        .query_map(
            params![
                workspace_id,
                request.subject_id,
                query,
                page_size,
                (page - 1).saturating_mul(page_size)
            ],
            task_from_row,
        )
        .map_err(|error| error.to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    enrich_completed_task_page(&connection, &workspace_id, &mut tasks)?;

    Ok(CompletedTaskPageResult {
        tasks,
        page,
        page_size,
        total,
        total_pages,
    })
}

#[cfg(test)]
pub fn set_task_daily_estimate(
    database: &Database,
    request: TaskDailyEstimateSetRequest,
) -> Result<TaskDailyEstimateDto, String> {
    set_task_daily_estimate_with_cloud_operation(database, request, None)
}

fn set_task_daily_estimate_with_cloud_operation(
    database: &Database,
    request: TaskDailyEstimateSetRequest,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
) -> Result<TaskDailyEstimateDto, String> {
    validate_date(&request.work_date)?;
    validate_estimate(request.estimate_minutes)?;
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let exists: Option<i64> = connection
        .query_row(
            "SELECT 1 FROM tasks WHERE id = ?1 AND workspace_id = ?2 AND deleted_at IS NULL",
            params![request.task_id, workspace_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|error| error.to_string())?;
    if exists.is_none() {
        return Err("NOT_FOUND: 事项不存在".to_string());
    }

    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    write_daily_estimate_in_transaction(
        &transaction,
        &workspace_id,
        &request.task_id,
        &request.work_date,
        request.estimate_minutes,
        now,
        cloud_state,
        None,
        true,
    )?;
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(TaskDailyEstimateDto {
        task_id: request.task_id,
        work_date: request.work_date,
        estimate_minutes: request.estimate_minutes,
        version: None,
    })
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn write_daily_estimate_in_transaction(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    task_id: &str,
    work_date: &str,
    estimate_minutes: Option<i64>,
    now: i64,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
    dependency_operation_id: Option<&str>,
    ensure_occurrence: bool,
) -> Result<(), String> {
    let day_instance_date: Option<String> = transaction
        .query_row(
            "SELECT day_instance_date FROM tasks WHERE workspace_id=?1 AND id=?2 AND deleted_at IS NULL",
            params![workspace_id, task_id],
            |row| row.get(0),
        )
        .map_err(|error| error.to_string())?;
    let is_day_instance = day_instance_date.is_some();
    if day_instance_date
        .as_deref()
        .is_some_and(|date| date != work_date)
    {
        return Err("VALIDATION_ERROR: 今日预计必须属于实例日期".to_string());
    }
    let estimate_task_id = task_id.to_string();
    let previous_occurrence = if is_day_instance {
        None
    } else {
        crate::recurring::occurrence_for_date(transaction, workspace_id, task_id, work_date)?
    };
    let occurrence = if !is_day_instance && estimate_minutes.is_some() && ensure_occurrence {
        crate::recurring::ensure_occurrence_if_recurring(
            transaction,
            workspace_id,
            task_id,
            work_date,
            now,
        )?
    } else {
        previous_occurrence.clone()
    };
    let previous_estimate: Option<(i64, i64)> = transaction
        .query_row(
            "SELECT version,created_at FROM task_daily_estimates
             WHERE workspace_id=?1 AND task_id=?2 AND work_date=?3",
            params![workspace_id, estimate_task_id, work_date],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|error| error.to_string())?;
    if let Some(minutes) = estimate_minutes {
        transaction
            .execute(
                "INSERT INTO task_daily_estimates(workspace_id,task_id,work_date,estimate_minutes,created_at,updated_at,version)
                 VALUES(?1,?2,?3,?4,?5,?5,1) ON CONFLICT(task_id,work_date) DO UPDATE SET
                 estimate_minutes=excluded.estimate_minutes,updated_at=excluded.updated_at,version=task_daily_estimates.version+1",
                params![workspace_id, estimate_task_id, work_date, minutes, now],
            )
            .map_err(|error| error.to_string())?;
    } else {
        transaction
            .execute(
                "DELETE FROM task_daily_estimates WHERE workspace_id=?1 AND task_id=?2 AND work_date=?3",
                params![workspace_id, estimate_task_id, work_date],
            )
            .map_err(|error| error.to_string())?;
    }
    let _ = (
        cloud_state,
        dependency_operation_id,
        previous_occurrence,
        occurrence,
        previous_estimate,
    );
    Ok(())
}

pub(crate) fn clear_daily_estimate_for_day_plan_in_transaction(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    task_id: &str,
    work_date: &str,
    _now: i64,
    _cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
    _dependency_operation_id: Option<&str>,
) -> Result<(), String> {
    transaction
        .execute(
            "DELETE FROM task_daily_estimates WHERE workspace_id=?1 AND task_id=?2 AND work_date=?3",
            params![workspace_id, task_id, work_date],
        )
        .map_err(|error| error.to_string())?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn write_recurring_estimate_in_transaction(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    task_id: &str,
    expected_version: i64,
    work_date: &str,
    estimate_minutes: i64,
    now: i64,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
) -> Result<(), String> {
    let changed = transaction
        .execute(
            "UPDATE tasks SET estimate_minutes=?1,updated_at=?2,version=version+1
             WHERE id=?3 AND workspace_id=?4 AND version=?5 AND deleted_at IS NULL",
            params![
                estimate_minutes,
                now,
                task_id,
                workspace_id,
                expected_version
            ],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    write_daily_estimate_in_transaction(
        transaction,
        workspace_id,
        task_id,
        work_date,
        Some(estimate_minutes),
        now,
        cloud_state,
        None,
        false,
    )
}

fn set_task_daily_estimate_batch_with_cloud_operation(
    database: &Database,
    request: TaskDailyEstimateBatchSetRequest,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
) -> Result<TaskDailyEstimateBatchSetResult, String> {
    validate_date(&request.work_date)?;
    if request.items.is_empty() {
        return Ok(TaskDailyEstimateBatchSetResult { changed_count: 0 });
    }
    let mut seen = HashSet::new();
    for item in &request.items {
        if !seen.insert(item.task_id.as_str()) {
            return Err("VALIDATION_ERROR: 批量预计不能包含重复事项".to_string());
        }
        validate_estimate(item.estimate_minutes)?;
        if item.estimate_minutes.is_some_and(|minutes| minutes > 1440) {
            return Err("VALIDATION_ERROR: 单项预计不能超过 24 小时".to_string());
        }
    }
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    ensure_subject(&connection, &workspace_id, &request.subject_id)?;
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let now = now_millis();

    for item in &request.items {
        let task: Option<(String, i64, Option<i64>, bool)> = transaction
            .query_row(
                "SELECT subject_id,version,estimate_minutes,
                        EXISTS(SELECT 1 FROM task_recurrence_rules r WHERE r.task_id=tasks.id AND r.effective_start<=?3 AND (r.effective_end IS NULL OR r.effective_end>=?3))
                 FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
                params![item.task_id, workspace_id, request.work_date],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get::<_, i64>(3)? != 0)),
            )
            .optional()
            .map_err(|error| error.to_string())?;
        let Some((subject_id, version, recurring_estimate, recurring)) = task else {
            return Err("NOT_FOUND: 事项不存在".to_string());
        };
        if subject_id != request.subject_id {
            return Err("VALIDATION_ERROR: 事项不属于当前主体".to_string());
        }
        if version != item.expected_task_version {
            return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
        }
        let current_daily_version: Option<i64> = transaction
            .query_row(
                "SELECT version FROM task_daily_estimates WHERE workspace_id=?1 AND task_id=?2 AND work_date=?3",
                params![workspace_id, item.task_id, request.work_date],
                |row| row.get(0),
            )
            .optional()
            .map_err(|error| error.to_string())?;
        if current_daily_version != item.expected_daily_estimate_version {
            return Err("VERSION_CONFLICT: 今日预计已被其他窗口或设备更新".to_string());
        }
        if recurring && item.estimate_minutes.is_none() && recurring_estimate.is_some() {
            return Err("VALIDATION_ERROR: 重复事项仍有每次预计，请在单项编辑中调整".to_string());
        }
        if recurring && item.estimate_minutes.is_some() {
            let minutes = item.estimate_minutes.unwrap_or_default();
            write_recurring_estimate_in_transaction(
                &transaction,
                &workspace_id,
                &item.task_id,
                item.expected_task_version,
                &request.work_date,
                minutes,
                now,
                cloud_state,
            )?;
        } else {
            write_daily_estimate_in_transaction(
                &transaction,
                &workspace_id,
                &item.task_id,
                &request.work_date,
                item.estimate_minutes,
                now,
                cloud_state,
                None,
                true,
            )?;
        }
    }
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(TaskDailyEstimateBatchSetResult {
        changed_count: request.items.len(),
    })
}

fn set_recurring_task_estimate_with_cloud_operation(
    database: &Database,
    request: RecurringTaskEstimateSetRequest,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
) -> Result<TaskDto, String> {
    validate_date(&request.work_date)?;
    validate_estimate(Some(request.estimate_minutes))?;
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.task_id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    if crate::recurring::get_rule_for_date(
        &connection,
        &workspace_id,
        &request.task_id,
        &request.work_date,
    )?
    .is_none()
    {
        return Err("VALIDATION_ERROR: 当前日期不是重复事项的有效轮次".to_string());
    }
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    write_recurring_estimate_in_transaction(
        &transaction,
        &workspace_id,
        &request.task_id,
        request.expected_version,
        &request.work_date,
        request.estimate_minutes,
        now,
        cloud_state,
    )?;
    bump_revision(&transaction)?;
    let result = load_task(&transaction, &request.task_id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

#[cfg(test)]
pub fn create_task(database: &Database, request: TaskCreateRequest) -> Result<TaskDto, String> {
    create_task_with_source(database, request, "manual", None)
}

#[cfg(test)]
pub fn create_quick_task(
    database: &Database,
    request: TaskCreateRequest,
) -> Result<TaskDto, String> {
    create_task_with_source(database, request, "timer_quick_create", None)
}

fn create_task_with_source(
    database: &Database,
    request: TaskCreateRequest,
    source_type: &str,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDto, String> {
    validate_title(&request.title)?;
    validate_estimate(request.estimate_minutes)?;
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let (result, _) = create_task_in_transaction(
        &transaction,
        &workspace_id,
        &request,
        source_type,
        None,
        now,
        _cloud_operation.map(|value| value.0),
        _cloud_operation.map(|value| value.1),
        None,
    )?;
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn create_task_in_transaction(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    request: &TaskCreateRequest,
    source_type: &str,
    expected_parent_version: Option<i64>,
    now: i64,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
    operation_type: Option<&str>,
    dependency_operation_id: Option<&str>,
) -> Result<(TaskDto, Option<String>), String> {
    create_task_in_transaction_with_id(
        transaction,
        workspace_id,
        request,
        source_type,
        expected_parent_version,
        now,
        cloud_state,
        operation_type,
        dependency_operation_id,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn create_task_in_transaction_with_id(
    transaction: &Transaction<'_>,
    workspace_id: &str,
    request: &TaskCreateRequest,
    source_type: &str,
    expected_parent_version: Option<i64>,
    now: i64,
    cloud_state: Option<&crate::supabase::StorageModeSnapshot>,
    operation_type: Option<&str>,
    dependency_operation_id: Option<&str>,
    client_task_id: Option<&str>,
) -> Result<(TaskDto, Option<String>), String> {
    if let Some(id) = client_task_id {
        Uuid::parse_str(id)
            .map_err(|_| "VALIDATION_ERROR: clientTaskId 必须是 UUID".to_string())?;
        let exists: bool = transaction.query_row("SELECT EXISTS(SELECT 1 FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL)", params![id, workspace_id], |row| row.get(0)).map_err(|error| error.to_string())?;
        if exists {
            return Ok((load_task(transaction, id)?, None));
        }
    }
    validate_title(&request.title)?;
    validate_estimate(request.estimate_minutes)?;
    if let Some(date) = request.day_instance_date.as_deref() {
        validate_date(date)?;
    }
    ensure_subject(transaction, workspace_id, &request.subject_id)?;
    let parent_day_instance_date = if let Some(parent_id) = request.parent_id.as_deref() {
        transaction
            .query_row(
                "SELECT day_instance_date FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
                params![parent_id, workspace_id],
                |row| row.get::<_, Option<String>>(0),
            )
            .optional()
            .map_err(|error| error.to_string())?
            .flatten()
    } else {
        None
    };
    let day_instance_date = request
        .day_instance_date
        .clone()
        .or(parent_day_instance_date.clone());
    if request.parent_id.is_some()
        && request.day_instance_date.is_some()
        && parent_day_instance_date.is_none()
    {
        return Err("VALIDATION_ERROR: 今日子事项的父项也必须是当日实例".to_string());
    }
    if let (Some(requested), Some(parent_date)) = (
        request.day_instance_date.as_deref(),
        parent_day_instance_date.as_deref(),
    ) {
        if requested != parent_date {
            return Err("VALIDATION_ERROR: 今日子事项必须属于同一实例日期".to_string());
        }
    }
    if let Some(parent_id) = request.parent_id.as_deref() {
        if expected_parent_version.is_some() {
            validate_quick_child_parent(
                transaction,
                workspace_id,
                &request.subject_id,
                parent_id,
                expected_parent_version,
            )?;
        } else {
            ensure_parent(transaction, workspace_id, parent_id, &request.subject_id)?;
            ensure_no_direct_time(transaction, parent_id)?;
            ensure_not_recurring(transaction, workspace_id, parent_id)?;
        }
    }
    let id = client_task_id
        .map(str::to_string)
        .unwrap_or_else(|| Uuid::now_v7().to_string());
    let sort_order = next_sort_order_in_scope(
        transaction,
        workspace_id,
        &request.subject_id,
        request.parent_id.as_deref(),
        day_instance_date.as_deref(),
    )?;
    let day_instance_kind = day_instance_date.as_ref().map(|_| "member");
    transaction
        .execute(
            "INSERT INTO tasks(
                id,workspace_id,subject_id,parent_id,title,status,planned_date,estimate_minutes,note,
                project_name,solution_name,source_type,sort_order,created_at,updated_at,version,
                day_instance_date,day_instance_kind
             ) VALUES(?1,?2,?3,?4,?5,'open',?6,?7,?8,?9,?10,?11,?12,?13,?13,1,?14,?15)",
            params![
                id,
                workspace_id,
                request.subject_id,
                request.parent_id,
                request.title.trim(),
                request.planned_date,
                request.estimate_minutes,
                request.note,
                request.project_name,
                request.solution_name,
                source_type,
                sort_order,
                now,
                day_instance_date,
                day_instance_kind
            ],
        )
        .map_err(|error| error.to_string())?;
    let _ = (cloud_state, operation_type, dependency_operation_id);
    Ok((load_task(transaction, &id)?, None))
}

fn create_positioned_task_with_cloud_operation(
    database: &Database,
    request: TaskCreatePositionedRequest,
) -> Result<TaskDto, String> {
    validate_title(&request.title)?;
    validate_estimate(request.estimate_minutes)?;
    if let Some(date) = request.day_instance_date.as_deref() {
        validate_date(date)?;
    }
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    ensure_subject(&connection, &workspace_id, &request.subject_id)?;
    let parent_day_instance_date = if let Some(parent_id) = request.parent_id.as_deref() {
        connection
            .query_row(
                "SELECT day_instance_date FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
                params![parent_id, workspace_id],
                |row| row.get::<_, Option<String>>(0),
            )
            .optional()
            .map_err(|error| error.to_string())?
            .flatten()
    } else {
        None
    };
    let day_instance_date = request
        .day_instance_date
        .clone()
        .or(parent_day_instance_date.clone());
    if request.parent_id.is_some()
        && request.day_instance_date.is_some()
        && parent_day_instance_date.is_none()
    {
        return Err("VALIDATION_ERROR: 今日子事项的父项也必须是当日实例".to_string());
    }
    if let (Some(requested), Some(parent_date)) = (
        request.day_instance_date.as_deref(),
        parent_day_instance_date.as_deref(),
    ) {
        if requested != parent_date {
            return Err("VALIDATION_ERROR: 今日子事项必须属于同一实例日期".to_string());
        }
    }
    if let Some(parent_id) = request.parent_id.as_deref() {
        ensure_parent(&connection, &workspace_id, parent_id, &request.subject_id)?;
        let parent_parent: Option<String> = connection
            .query_row(
                "SELECT parent_id FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
                params![parent_id, workspace_id],
                |row| row.get(0),
            )
            .map_err(|error| error.to_string())?;
        if parent_parent.is_some() {
            return Err("TASK_DEPTH_LIMIT: 待办事项最多支持两级".to_string());
        }
        ensure_no_direct_time(&connection, parent_id)?;
        ensure_not_recurring(&connection, &workspace_id, parent_id)?;
    }
    let id = Uuid::now_v7().to_string();
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let sort_result = sibling_sort_order(
        &transaction,
        &workspace_id,
        &request.subject_id,
        request.parent_id.as_deref(),
        day_instance_date.as_deref(),
        None,
        request.previous_sibling_id.as_deref(),
        request.next_sibling_id.as_deref(),
    )?;
    let day_instance_kind = day_instance_date.as_ref().map(|_| "member");
    transaction.execute(
        "INSERT INTO tasks(id,workspace_id,subject_id,parent_id,title,status,planned_date,estimate_minutes,note,project_name,solution_name,source_type,sort_order,created_at,updated_at,version,day_instance_date,day_instance_kind)
         VALUES(?1,?2,?3,?4,?5,'open',?6,?7,?8,?9,?10,'manual',?11,?12,?12,1,?13,?14)",
        params![id,workspace_id,request.subject_id,request.parent_id,request.title.trim(),request.planned_date,request.estimate_minutes,request.note,request.project_name,request.solution_name,sort_result.sort_order,now,day_instance_date,day_instance_kind],
    ).map_err(|error| error.to_string())?;
    bump_revision(&transaction)?;
    let result = load_task(&transaction, &id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

#[cfg(test)]
pub fn update_task(database: &Database, request: TaskUpdateRequest) -> Result<TaskDto, String> {
    update_task_with_cloud_operation(database, request, None)
}

fn update_task_with_cloud_operation(
    database: &Database,
    mut request: TaskUpdateRequest,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDto, String> {
    if let Some(note) = request.note.as_mut() {
        *note = note.take().and_then(|value| {
            let normalized = value.trim().to_string();
            (!normalized.is_empty()).then_some(normalized)
        });
    }
    if let Some(title) = &request.title {
        validate_title(title)?;
    }
    if let Some(priority) = &request.priority {
        validate_priority(priority)?;
    }
    if let Some(estimate) = request.estimate_minutes.flatten() {
        validate_estimate(Some(estimate))?;
    }
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    if let Some(parent_id) = request.parent_id.as_ref().and_then(Clone::clone) {
        ensure_parent(&connection, &workspace_id, &parent_id, &current.subject_id)?;
        ensure_parent_day_scope(
            &connection,
            &workspace_id,
            &parent_id,
            current.day_instance_date.as_deref(),
        )?;
        if parent_id == current.id || is_descendant(&connection, &current.id, &parent_id)? {
            return Err("TASK_TREE_CYCLE: 事项层级不能形成循环".to_string());
        }
        ensure_not_recurring(&connection, &workspace_id, &parent_id)?;
    }
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let changed = transaction
        .execute(
            "UPDATE tasks SET
               title = COALESCE(?1, title),
               priority = COALESCE(?2, priority),
               parent_id = CASE WHEN ?3 THEN ?4 ELSE parent_id END,
               planned_date = CASE WHEN ?5 THEN ?6 ELSE planned_date END,
               estimate_minutes = CASE WHEN ?7 THEN ?8 ELSE estimate_minutes END,
               note = CASE WHEN ?9 THEN ?10 ELSE note END,
               project_name = CASE WHEN ?11 THEN ?12 ELSE project_name END,
               solution_name = CASE WHEN ?13 THEN ?14 ELSE solution_name END,
               updated_at = ?15, version = version + 1
             WHERE id = ?16 AND workspace_id = ?17 AND deleted_at IS NULL AND version = ?18",
            params![
                request.title,
                request.priority,
                request.parent_id.is_some(),
                request.parent_id.flatten(),
                request.planned_date.is_some(),
                request.planned_date.flatten(),
                request.estimate_minutes.is_some(),
                request.estimate_minutes.flatten(),
                request.note.is_some(),
                request.note.flatten(),
                request.project_name.is_some(),
                request.project_name.flatten(),
                request.solution_name.is_some(),
                request.solution_name.flatten(),
                now,
                request.id,
                workspace_id,
                request.expected_version
            ],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    bump_revision(&transaction)?;
    let result = load_task(&transaction, &request.id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

fn update_today_recurring_instance_with_cloud_operation(
    database: &Database,
    mut request: TodayRecurringInstanceUpdateRequest,
) -> Result<TodayRecurringInstanceUpdateResult, String> {
    if let Some(note) = request.note.as_mut() {
        *note = note.take().and_then(|value| {
            let normalized = value.trim().to_string();
            (!normalized.is_empty()).then_some(normalized)
        });
    }
    if let Some(title) = &request.title {
        validate_title(title)?;
    }
    if let Some(priority) = &request.priority {
        validate_priority(priority)?;
    }
    if let Some(estimate) = request.estimate_minutes.flatten() {
        validate_estimate(Some(estimate))?;
    }

    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let instance = load_task(&connection, &request.instance_id)?;
    if instance.version != request.instance_expected_version {
        return Err("VERSION_CONFLICT: 今日事项已被其他窗口或设备更新".to_string());
    }
    let source_id = instance
        .day_instance_source_task_id
        .clone()
        .ok_or_else(|| "VALIDATION_ERROR: 当前事项不是来源于重复计划的今日实例".to_string())?;
    if instance.day_instance_kind.as_deref() != Some("member") {
        return Err("VALIDATION_ERROR: 今日上下文事项不能修改未来重复计划".to_string());
    }
    let source = load_task(&connection, &source_id)?;
    if source.version != request.source_expected_version {
        return Err("VERSION_CONFLICT: 重复事项模板已被其他窗口或设备更新".to_string());
    }
    if source.day_instance_date.is_some()
        || !crate::recurring::task_has_active_rule(&connection, &workspace_id, &source_id)?
    {
        return Err("VALIDATION_ERROR: 来源事项不是有效的重复计划".to_string());
    }

    let now = now_millis();
    let title = request.title.as_deref();
    let priority = request.priority.as_deref();
    let planned_date = request
        .planned_date
        .as_ref()
        .and_then(|value| value.as_deref());
    let estimate_minutes = request.estimate_minutes.flatten();
    let note = request.note.as_ref().and_then(|value| value.as_deref());
    let project_name = request
        .project_name
        .as_ref()
        .and_then(|value| value.as_deref());
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let instance_changed = transaction
        .execute(
            "UPDATE tasks SET
               title = COALESCE(?1, title),
               priority = COALESCE(?2, priority),
               planned_date = CASE WHEN ?3 THEN ?4 ELSE planned_date END,
               estimate_minutes = CASE WHEN ?5 THEN ?6 ELSE estimate_minutes END,
               note = CASE WHEN ?7 THEN ?8 ELSE note END,
               project_name = CASE WHEN ?9 THEN ?10 ELSE project_name END,
               updated_at = ?11, version = version + 1
             WHERE id = ?12 AND workspace_id = ?13 AND version = ?14 AND deleted_at IS NULL",
            params![
                title,
                priority,
                request.planned_date.is_some(),
                planned_date,
                request.estimate_minutes.is_some(),
                estimate_minutes,
                request.note.is_some(),
                note,
                request.project_name.is_some(),
                project_name,
                now,
                request.instance_id,
                workspace_id,
                request.instance_expected_version,
            ],
        )
        .map_err(|error| error.to_string())?;
    if instance_changed == 0 {
        return Err("VERSION_CONFLICT: 今日事项已被其他窗口或设备更新".to_string());
    }
    let source_changed = transaction
        .execute(
            "UPDATE tasks SET
               title = COALESCE(?1, title),
               estimate_minutes = CASE WHEN ?2 THEN ?3 ELSE estimate_minutes END,
               note = CASE WHEN ?4 THEN ?5 ELSE note END,
               updated_at = ?6, version = version + 1
             WHERE id = ?7 AND workspace_id = ?8 AND version = ?9 AND deleted_at IS NULL",
            params![
                title,
                request.estimate_minutes.is_some(),
                estimate_minutes,
                request.note.is_some(),
                note,
                now,
                source_id,
                workspace_id,
                request.source_expected_version,
            ],
        )
        .map_err(|error| error.to_string())?;
    if source_changed == 0 {
        return Err("VERSION_CONFLICT: 重复事项模板已被其他窗口或设备更新".to_string());
    }
    bump_revision(&transaction)?;
    let instance = load_task(&transaction, &request.instance_id)?;
    let source = load_task(&transaction, &source_id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(TodayRecurringInstanceUpdateResult { instance, source })
}

#[cfg(test)]
pub fn set_task_status(database: &Database, request: TaskStatusRequest) -> Result<TaskDto, String> {
    set_task_status_with_cloud_operation(database, request, None)
}

fn set_task_status_with_cloud_operation(
    database: &Database,
    request: TaskStatusRequest,
    cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDto, String> {
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    if current.day_instance_kind.as_deref() == Some("context") {
        return Err("VALIDATION_ERROR: 今日上下文父事项不能直接完成".to_string());
    }
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    if current.day_instance_date.is_none() {
        if let Some(occurrence_date) = request.occurrence_date.as_deref() {
            if crate::recurring::get_active_rule(&transaction, &workspace_id, &request.id)?
                .is_some()
                || crate::recurring::get_rule_for_date(
                    &transaction,
                    &workspace_id,
                    &request.id,
                    occurrence_date,
                )?
                .is_some()
            {
                let previous_occurrence = crate::recurring::occurrence_for_date(
                    &transaction,
                    &workspace_id,
                    &request.id,
                    occurrence_date,
                )?;
                crate::recurring::set_occurrence_status(
                    &transaction,
                    &workspace_id,
                    &request.id,
                    occurrence_date,
                    request.done,
                    request.occurrence_expected_version,
                    now,
                )?;
                if request.done {
                    crate::today_plans::ensure_included_in_transaction(
                        &transaction,
                        &workspace_id,
                        &request.id,
                        occurrence_date,
                        now,
                        None,
                    )?;
                }
                bump_revision(&transaction)?;
                if let Some((state, operation_type)) = cloud_operation {
                    let entity_id =
                        crate::recurring::occurrence_entity_id(&request.id, occurrence_date);
                    let base_version = previous_occurrence.as_ref().map(|item| item.version);
                    let current_occurrence = crate::recurring::occurrence_for_date(
                        &transaction,
                        &workspace_id,
                        &request.id,
                        occurrence_date,
                    )?;
                    if current_occurrence.as_ref().is_some_and(|item| {
                        previous_occurrence
                            .as_ref()
                            .is_none_or(|previous| item.version > previous.version)
                    }) {
                        let _ = (state, operation_type, entity_id, base_version);
                    }
                }
                transaction.commit().map_err(|error| error.to_string())?;
                let connection = database.open()?;
                let mut task = load_task(&connection, &current.id)?;
                apply_recurrence_context(
                    &connection,
                    &workspace_id,
                    Some(occurrence_date),
                    std::slice::from_mut(&mut task),
                )?;
                return Ok(task);
            }
        }
    }
    if crate::recurring::task_has_active_rule(&transaction, &workspace_id, &request.id)? {
        return Err("VALIDATION_ERROR: 重复事项完成操作必须指定轮次日期".to_string());
    }
    let changed = transaction
        .execute(
            "UPDATE tasks SET status = ?1, completed_at = ?2, updated_at = ?3, version = version + 1
             WHERE id = ?4 AND workspace_id = ?5 AND version = ?6 AND deleted_at IS NULL",
            params![if request.done { "done" } else { "open" }, if request.done { Some(now) } else { None }, now, request.id, workspace_id, request.expected_version],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    transaction
        .execute(
            "INSERT INTO task_status_events(id, workspace_id, task_id, status, occurred_at, source_type, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, 'user', ?5)",
            params![Uuid::now_v7().to_string(), workspace_id, request.id, if request.done { "done" } else { "open" }, now],
        )
        .map_err(|error| error.to_string())?;
    if request.done && current.day_instance_date.is_none() {
        let work_date = crate::work_calendar::current_work_date(&transaction, now)?;
        let plan = crate::today_plans::ensure_included_in_transaction(
            &transaction,
            &workspace_id,
            &request.id,
            &work_date,
            now,
            None,
        )?;
        if let Some(instance_id) = plan.plan.instance_task_id.clone() {
            let changed = transaction
                .execute(
                    "UPDATE tasks SET status = 'done', completed_at = COALESCE(completed_at, ?1),
                       updated_at = ?1, version = version + 1
                     WHERE workspace_id = ?2 AND id = ?3 AND status = 'open' AND deleted_at IS NULL",
                    params![now, workspace_id, instance_id],
                )
                .map_err(|error| error.to_string())?;
            if changed > 0 {
                transaction
                    .execute(
                        "INSERT INTO task_status_events(id, workspace_id, task_id, status, occurred_at, source_type, created_at)
                         VALUES (?1, ?2, ?3, 'done', ?4, 'user', ?4)",
                        params![Uuid::now_v7().to_string(), workspace_id, instance_id, now],
                    )
                    .map_err(|error| error.to_string())?;
            }
        }
    }
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    let connection = database.open()?;
    load_task(&connection, &current.id)
}

#[cfg(test)]
pub fn delete_task(
    database: &Database,
    request: TaskDeleteRequest,
) -> Result<Vec<(String, i64)>, String> {
    delete_task_with_cloud_operation(database, request, None)
}

fn delete_task_with_cloud_operation(
    database: &Database,
    request: TaskDeleteRequest,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<Vec<(String, i64)>, String> {
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    if current.day_instance_date.is_some() {
        let archived = crate::today_plans::archive_day_instance_subtree_in_transaction(
            &transaction,
            &workspace_id,
            &request.id,
            current.day_instance_date.as_deref().unwrap_or_default(),
            now,
            _cloud_operation.map(|value| value.0),
        )?;
        bump_revision(&transaction)?;
        transaction.commit().map_err(|error| error.to_string())?;
        return Ok(archived);
    }
    let subtree_versions = {
        let mut statement = transaction
            .prepare(
                "WITH RECURSIVE subtree(id, version) AS (
                   SELECT id, version FROM tasks
                   WHERE workspace_id = ?1 AND id = ?2 AND deleted_at IS NULL
                   UNION ALL
                   SELECT child.id, child.version FROM tasks child
                   JOIN subtree parent ON child.parent_id = parent.id
                   WHERE child.workspace_id = ?1 AND child.deleted_at IS NULL
                 ) SELECT id, version FROM subtree",
            )
            .map_err(|error| error.to_string())?;
        let versions = statement
            .query_map(params![workspace_id, request.id], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
            })
            .map_err(|error| error.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|error| error.to_string())?;
        versions
    };
    let changed = transaction
        .execute(
            "UPDATE tasks SET deleted_at = ?1, updated_at = ?1, version = version + 1
             WHERE workspace_id = ?2 AND id = ?3 AND version = ?4 AND deleted_at IS NULL",
            params![now, workspace_id, request.id, request.expected_version],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    transaction
        .execute(
            "WITH RECURSIVE subtree(id) AS (
               SELECT id FROM tasks WHERE workspace_id = ?2 AND parent_id = ?3 AND deleted_at IS NULL
               UNION ALL
               SELECT child.id FROM tasks child JOIN subtree parent ON child.parent_id = parent.id
               WHERE child.workspace_id = ?2 AND child.deleted_at IS NULL
             )
             UPDATE tasks SET deleted_at = ?1, updated_at = ?1, version = version + 1
             WHERE id IN (SELECT id FROM subtree)",
            params![now, workspace_id, request.id],
        )
        .map_err(|error| error.to_string())?;
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(subtree_versions)
}

#[cfg(test)]
pub fn reorder_task(database: &Database, request: TaskReorderRequest) -> Result<TaskDto, String> {
    reorder_task_with_cloud_operation(database, request, None)
}

fn reorder_task_with_cloud_operation(
    database: &Database,
    request: TaskReorderRequest,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDto, String> {
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    if current.parent_id != request.parent_id {
        return Err("VALIDATION_ERROR: 拖动排序不能改变事项层级".to_string());
    }
    let now = now_millis();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let changed = transaction
        .execute(
            "UPDATE tasks SET parent_id = ?1, sort_order = ?2, updated_at = ?3, version = version + 1
             WHERE id = ?4 AND workspace_id = ?5 AND version = ?6 AND deleted_at IS NULL",
            params![request.parent_id, request.sort_order, now, request.id, workspace_id, request.expected_version],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    bump_revision(&transaction)?;
    let result = load_task(&transaction, &request.id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

struct SiblingSortResult {
    sort_order: i64,
    normalized_siblings: Vec<(String, i64)>,
}

fn sibling_sort_order(
    transaction: &rusqlite::Transaction<'_>,
    workspace_id: &str,
    subject_id: &str,
    parent_id: Option<&str>,
    day_instance_date: Option<&str>,
    moving_id: Option<&str>,
    previous_sibling_id: Option<&str>,
    next_sibling_id: Option<&str>,
) -> Result<SiblingSortResult, String> {
    if previous_sibling_id.is_some_and(|id| Some(id) == moving_id)
        || next_sibling_id.is_some_and(|id| Some(id) == moving_id)
    {
        return Err("VALIDATION_ERROR: 排序锚点不能是移动事项自身".to_string());
    }
    let load_anchor = |id: &str| -> Result<i64, String> {
        transaction
            .query_row(
                "SELECT sort_order FROM tasks WHERE id=?1 AND workspace_id=?2 AND subject_id=?3
                 AND deleted_at IS NULL AND ((parent_id=?4) OR (parent_id IS NULL AND ?4 IS NULL))
                 AND ((?5 IS NULL AND day_instance_date IS NULL) OR day_instance_date=?5)",
                params![id, workspace_id, subject_id, parent_id, day_instance_date],
                |row| row.get(0),
            )
            .map_err(|_| "VALIDATION_ERROR: 排序锚点不属于目标层级".to_string())
    };
    let previous = previous_sibling_id.map(load_anchor).transpose()?;
    let next = next_sibling_id.map(load_anchor).transpose()?;
    if previous.is_some_and(|value| next.is_some_and(|next| value >= next)) {
        return Err("VALIDATION_ERROR: 排序锚点顺序无效".to_string());
    }
    let has_room = match (previous, next) {
        (Some(before), Some(after)) => after - before > 1,
        _ => true,
    };
    if !has_room {
        let now = now_millis();
        let mut statement = transaction
            .prepare(
                "SELECT id,version FROM tasks WHERE workspace_id=?1 AND subject_id=?2 AND deleted_at IS NULL
                 AND ((parent_id=?3) OR (parent_id IS NULL AND ?3 IS NULL))
                 AND ((?5 IS NULL AND day_instance_date IS NULL) OR day_instance_date=?5)
                 AND (?4 IS NULL OR id<>?4) ORDER BY sort_order,id",
            )
            .map_err(|error| error.to_string())?;
        let ids = statement
            .query_map(
                params![
                    workspace_id,
                    subject_id,
                    parent_id,
                    moving_id,
                    day_instance_date
                ],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)),
            )
            .map_err(|error| error.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|error| error.to_string())?;
        drop(statement);
        for (index, (id, version)) in ids.iter().enumerate() {
            transaction
                .execute(
                    "UPDATE tasks SET sort_order=?1,updated_at=?2,version=version+1 WHERE id=?3 AND version=?4",
                    params![(index as i64 + 1) * 10, now, id, version],
                )
                .map_err(|error| error.to_string())?;
        }
        let mut result = sibling_sort_order(
            transaction,
            workspace_id,
            subject_id,
            parent_id,
            day_instance_date,
            moving_id,
            previous_sibling_id,
            next_sibling_id,
        )?;
        result.normalized_siblings = ids;
        return Ok(result);
    }
    Ok(SiblingSortResult {
        sort_order: match (previous, next) {
            (Some(before), Some(after)) => before + (after - before) / 2,
            (Some(before), None) => before + 10,
            (None, Some(after)) => after - 10,
            (None, None) => 10,
        },
        normalized_siblings: Vec::new(),
    })
}

fn move_task_with_cloud_operation(
    database: &Database,
    request: TaskMoveRequest,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDto, String> {
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    if let Some(parent_id) = request.parent_id.as_deref() {
        ensure_parent(&connection, &workspace_id, parent_id, &current.subject_id)?;
        ensure_parent_day_scope(
            &connection,
            &workspace_id,
            parent_id,
            current.day_instance_date.as_deref(),
        )?;
        let parent: Option<String> = connection
            .query_row(
                "SELECT parent_id FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
                params![parent_id, workspace_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(|error| error.to_string())?
            .flatten();
        if parent.is_some() {
            return Err("TASK_DEPTH_LIMIT: 待办事项最多支持两级".to_string());
        }
        if parent_id == request.id || is_descendant(&connection, &request.id, parent_id)? {
            return Err("TASK_TREE_CYCLE: 事项层级不能形成循环".to_string());
        }
        let child_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM tasks WHERE parent_id=?1 AND deleted_at IS NULL",
                [&request.id],
                |row| row.get(0),
            )
            .map_err(|error| error.to_string())?;
        if child_count > 0 {
            return Err("TASK_DEPTH_LIMIT: 包含子事项的事项不能变为二级".to_string());
        }
        ensure_no_direct_time(&connection, parent_id)?;
        ensure_not_recurring(&connection, &workspace_id, parent_id)?;
    }
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let sort_result = sibling_sort_order(
        &transaction,
        &workspace_id,
        &current.subject_id,
        request.parent_id.as_deref(),
        current.day_instance_date.as_deref(),
        Some(&request.id),
        request.previous_sibling_id.as_deref(),
        request.next_sibling_id.as_deref(),
    )?;
    let now = now_millis();
    let changed = transaction
        .execute(
            "UPDATE tasks SET parent_id=?1,sort_order=?2,updated_at=?3,version=version+1
             WHERE id=?4 AND workspace_id=?5 AND version=?6 AND deleted_at IS NULL",
            params![
                request.parent_id,
                sort_result.sort_order,
                now,
                request.id,
                workspace_id,
                request.expected_version
            ],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    bump_revision(&transaction)?;
    let result = load_task(&transaction, &request.id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

fn change_task_parent_with_cloud_operation(
    database: &Database,
    request: TaskChangeParentRequest,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDto, String> {
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let current = load_task(&connection, &request.id)?;
    if current.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    if let Some(parent_id) = &request.new_parent_id {
        ensure_parent(&connection, &workspace_id, parent_id, &current.subject_id)?;
        ensure_parent_day_scope(
            &connection,
            &workspace_id,
            parent_id,
            current.day_instance_date.as_deref(),
        )?;
        if parent_id == &request.id || is_descendant(&connection, &request.id, parent_id)? {
            return Err("TASK_TREE_CYCLE: 事项层级不能形成循环".to_string());
        }
        ensure_no_direct_time(&connection, parent_id)?;
        ensure_not_recurring(&connection, &workspace_id, parent_id)?;
    }
    let sort_order = request.sort_order.unwrap_or(next_sort_order(
        &connection,
        &workspace_id,
        &current.subject_id,
        request.new_parent_id.as_deref(),
    )?);
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let changed = transaction
        .execute(
            "UPDATE tasks SET parent_id = ?1, sort_order = ?2, updated_at = ?3, version = version + 1
             WHERE id = ?4 AND workspace_id = ?5 AND version = ?6 AND deleted_at IS NULL",
            params![request.new_parent_id, sort_order, now_millis(), request.id, workspace_id, request.expected_version],
        )
        .map_err(|error| error.to_string())?;
    if changed == 0 {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    bump_revision(&transaction)?;
    let result = load_task(&transaction, &current.id)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(result)
}

#[cfg(test)]
pub fn duplicate_task_subtree(
    database: &Database,
    request: TaskDuplicateRequest,
) -> Result<TaskDuplicateResult, String> {
    duplicate_task_subtree_with_cloud_operation(database, request, None)
}

fn duplicate_task_subtree_with_cloud_operation(
    database: &Database,
    request: TaskDuplicateRequest,
    _cloud_operation: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskDuplicateResult, String> {
    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    let root = load_task(&connection, &request.id)?;
    if root.version != request.expected_version {
        return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
    }
    let all = if let Some(day_instance_date) = root.day_instance_date.as_deref() {
        list_day_instance_tasks(database, &root.subject_id, day_instance_date)?.tasks
    } else {
        list_tasks(
            database,
            TaskListRequest {
                subject_id: Some(root.subject_id.clone()),
                include_completed: Some(true),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )?
        .tasks
    };
    let subtree_ids = collect_subtree_ids(&root.id, &all);
    let source = all
        .into_iter()
        .filter(|task| subtree_ids.contains(&task.id))
        .collect::<Vec<_>>();
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;
    let now = now_millis();
    let mut id_map = HashMap::new();
    let mut created_ids = Vec::new();
    for task in &source {
        let id = Uuid::now_v7().to_string();
        let parent_id = if task.id == root.id {
            task.parent_id.clone()
        } else {
            task.parent_id
                .as_ref()
                .and_then(|parent_id| id_map.get(parent_id).cloned())
        };
        let title = if task.id == root.id {
            format!("{} - 副本", task.title)
        } else {
            task.title.clone()
        };
        transaction
            .execute(
                "INSERT INTO tasks(
                    id, workspace_id, subject_id, parent_id, title, status, planned_date,
                    estimate_minutes, note, project_name, solution_name, source_type, source_ref,
                    sort_order, completed_at, created_at, updated_at, version,
                    day_instance_date, day_instance_kind, priority
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 'manual', ?12, ?13, NULL, ?14, ?14, 1, ?15, ?16, ?17)",
                params![
                    id, workspace_id, task.subject_id, parent_id, title, "open", task.planned_date,
                    task.estimate_minutes, task.note, task.project_name, task.solution_name, task.id,
                    task.sort_order + 1, now, root.day_instance_date,
                    root.day_instance_date.as_ref().map(|_| "member"), task.priority
                ],
            )
            .map_err(|error| error.to_string())?;
        id_map.insert(task.id.clone(), id.clone());
        created_ids.push(id);
    }
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    let connection = database.open()?;
    let tasks = created_ids
        .iter()
        .map(|id| load_task(&connection, id))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(TaskDuplicateResult {
        root_id: id_map[&root.id].clone(),
        tasks,
    })
}

fn apply_task_plan_batch_with_cloud_operation(
    database: &Database,
    request: TaskPlanBatchApplyRequest,
    cloud_state: Option<(&crate::supabase::StorageModeSnapshot, &str)>,
) -> Result<TaskPlanBatchApplyResult, String> {
    if let Some(day_instance_date) = request.day_instance_date.as_deref() {
        validate_date(day_instance_date)?;
        if request.today_plan_change.is_some() {
            return Err("VALIDATION_ERROR: 今日实例编辑不能同时修改来源今日计划".to_string());
        }
    }
    if request
        .final_items
        .iter()
        .any(|item| item.title.trim().is_empty())
    {
        return Err("VALIDATION_ERROR: 事项名称不能为空".to_string());
    }
    let mut baseline_seen = HashSet::new();
    for item in &request.baseline_tasks {
        if !baseline_seen.insert(item.task_id.as_str()) {
            return Err("VALIDATION_ERROR: 基线事项不能重复".to_string());
        }
    }
    let mut line_seen = HashSet::new();
    let mut task_seen = HashSet::new();
    for item in &request.final_items {
        if !line_seen.insert(item.line_key.as_str()) {
            return Err("VALIDATION_ERROR: 事项行身份不能重复".to_string());
        }
        if let Some(task_id) = item.task_id.as_deref() {
            if !task_seen.insert(task_id) {
                return Err("VALIDATION_ERROR: 同一事项不能出现两次".to_string());
            }
        }
    }
    let confirmed_delete: HashSet<&str> = request
        .confirmed_delete_task_ids
        .iter()
        .map(String::as_str)
        .collect();
    if confirmed_delete.len() != request.confirmed_delete_task_ids.len() {
        return Err("VALIDATION_ERROR: 删除确认事项不能重复".to_string());
    }
    let mut today_plan_changed_count = 0;
    if let Some(change) = request.today_plan_change.as_ref() {
        validate_date(&change.work_date)?;
        let include_seen: HashSet<&str> = change
            .include_line_keys
            .iter()
            .map(String::as_str)
            .collect();
        if include_seen.len() != change.include_line_keys.len() {
            return Err("VALIDATION_ERROR: 今日计划新增行不能重复".to_string());
        }
        let exclude_seen: HashSet<&str> = change
            .exclude_items
            .iter()
            .map(|item| item.task_id.as_str())
            .collect();
        if exclude_seen.len() != change.exclude_items.len() {
            return Err("VALIDATION_ERROR: 移出今日事项不能重复".to_string());
        }
    }

    let mut connection = database.open()?;
    let workspace_id = workspace_id(&connection)?;
    ensure_subject(&connection, &workspace_id, &request.subject_id)?;
    let transaction = connection
        .transaction()
        .map_err(|error| error.to_string())?;

    let mut current = HashMap::<String, (i64, String, Option<String>, String, i64)>::new();
    let mut statement = transaction
        .prepare(
            "SELECT id,version,title,parent_id,status,sort_order FROM tasks
             WHERE workspace_id=?1 AND subject_id=?2 AND deleted_at IS NULL
               AND (?3 IS NOT NULL OR status='open')
               AND ((?3 IS NULL AND day_instance_date IS NULL) OR day_instance_date=?3)",
        )
        .map_err(|error| error.to_string())?;
    for row in statement
        .query_map(
            params![workspace_id, request.subject_id, request.day_instance_date],
            |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, String>(4)?,
                    row.get::<_, i64>(5)?,
                ))
            },
        )
        .map_err(|error| error.to_string())?
    {
        let (id, version, title, parent_id, status, sort_order) =
            row.map_err(|error| error.to_string())?;
        current.insert(id, (version, title, parent_id, status, sort_order));
    }
    drop(statement);
    for baseline_item in &request.baseline_tasks {
        let Some((version, _, _, _, _)) = current.get(&baseline_item.task_id) else {
            return Err("VERSION_CONFLICT: 基线事项已不存在".to_string());
        };
        if *version != baseline_item.expected_version {
            return Err("VERSION_CONFLICT: 事项已被其他窗口或设备更新".to_string());
        }
    }

    let final_line_keys: HashSet<&str> = request
        .final_items
        .iter()
        .map(|item| item.line_key.as_str())
        .collect();
    let mut parent_by_line = HashMap::<String, Option<String>>::new();
    let mut depth_by_line = HashMap::<String, usize>::new();
    for item in &request.final_items {
        let depth = if let Some(parent_line_key) = item.parent_line_key.as_deref() {
            if !final_line_keys.contains(parent_line_key) {
                return Err("VALIDATION_ERROR: 父事项行不存在".to_string());
            }
            let parent_depth = *depth_by_line.get(parent_line_key).unwrap_or(&2);
            if parent_depth >= 1 {
                return Err("TASK_DEPTH_LIMIT: 待办事项最多支持两级".to_string());
            }
            1
        } else {
            0
        };
        parent_by_line.insert(item.line_key.clone(), item.parent_line_key.clone());
        depth_by_line.insert(item.line_key.clone(), depth);
        if let Some(task_id) = item.task_id.as_deref() {
            if !baseline_seen.contains(task_id) || !current.contains_key(task_id) {
                return Err("VERSION_CONFLICT: 最终事项不属于打开时的主体".to_string());
            }
        }
    }
    let mut line_to_task = HashMap::<String, String>::new();
    let mut created_ids = Vec::new();
    let mut created_items = Vec::new();
    let now = now_millis();
    let mut created_count = 0;
    for item in &request.final_items {
        if let Some(task_id) = item.task_id.as_deref() {
            line_to_task.insert(item.line_key.clone(), task_id.to_string());
            continue;
        }
        let id = Uuid::now_v7().to_string();
        let parent_id = item
            .parent_line_key
            .as_ref()
            .and_then(|key| line_to_task.get(key).cloned());
        if let Some(parent_id) = parent_id.as_deref() {
            ensure_no_direct_time(&transaction, parent_id)?;
            ensure_not_recurring(&transaction, &workspace_id, parent_id)?;
        }
        let day_instance_kind = request.day_instance_date.as_ref().map(|_| "member");
        transaction
            .execute(
                "INSERT INTO tasks(id,workspace_id,subject_id,parent_id,title,status,source_type,sort_order,created_at,updated_at,version,day_instance_date,day_instance_kind)
                 VALUES(?1,?2,?3,?4,?5,'open','manual',?6,?7,?7,1,?8,?9)",
                params![id, workspace_id, request.subject_id, parent_id, item.title.trim(), (created_count as i64 + 1) * 10, now, request.day_instance_date, day_instance_kind],
            )
            .map_err(|error| error.to_string())?;
        line_to_task.insert(item.line_key.clone(), id.clone());
        created_ids.push(id);
        created_items.push(TaskPlanBatchCreatedItem {
            line_key: item.line_key.clone(),
            task_id: line_to_task[&item.line_key].clone(),
        });
        created_count += 1;
    }

    let mut changed_count = 0;
    let mut updated_ids = Vec::new();
    let mut siblings = HashMap::<Option<String>, i64>::new();
    for item in &request.final_items {
        let Some(task_id) = line_to_task.get(&item.line_key) else {
            continue;
        };
        let parent_id = item
            .parent_line_key
            .as_ref()
            .and_then(|key| line_to_task.get(key).cloned());
        if let Some(parent_id) = parent_id.as_deref() {
            if parent_id == task_id || is_descendant(&transaction, task_id, parent_id)? {
                return Err("TASK_TREE_CYCLE: 事项层级不能形成循环".to_string());
            }
            ensure_no_direct_time(&transaction, parent_id)?;
            ensure_not_recurring(&transaction, &workspace_id, parent_id)?;
        }
        let order = {
            let entry = siblings.entry(parent_id.clone()).or_insert(0);
            *entry += 10;
            *entry
        };
        let Some((version, title, current_parent, status, current_order)) =
            current.get(task_id).cloned()
        else {
            transaction.execute(
                "UPDATE tasks SET parent_id=?1,sort_order=?2,updated_at=?3 WHERE id=?4 AND workspace_id=?5 AND deleted_at IS NULL",
                params![parent_id, order, now, task_id, workspace_id],
            ).map_err(|error| error.to_string())?;
            continue;
        };
        if request.day_instance_date.is_none() && status != "open" {
            return Err("VERSION_CONFLICT: 事项状态已变化".to_string());
        }
        if title != item.title.trim() || current_parent != parent_id || current_order != order {
            transaction.execute(
                "UPDATE tasks SET title=?1,parent_id=?2,sort_order=?3,updated_at=?4,version=version+1 WHERE id=?5 AND workspace_id=?6 AND deleted_at IS NULL AND version=?7",
                params![item.title.trim(), parent_id, order, now, task_id, workspace_id, version],
            ).map_err(|error| error.to_string())?;
            changed_count += 1;
            updated_ids.push(task_id.clone());
        }
    }

    if let Some(change) = request.today_plan_change.as_ref() {
        let include_line_keys: HashSet<&str> = change
            .include_line_keys
            .iter()
            .map(String::as_str)
            .collect();
        for line_key in &include_line_keys {
            let Some(task_id) = line_to_task.get(*line_key) else {
                return Err("VALIDATION_ERROR: 今日计划新增行不存在".to_string());
            };
            crate::today_plans::write_day_plan_in_transaction(
                &transaction,
                &workspace_id,
                task_id,
                &change.work_date,
                crate::today_plans::INCLUDED,
                None,
                now,
                cloud_state.map(|value| value.0),
                None,
            )?;
            today_plan_changed_count += 1;
        }
        for item in &change.exclude_items {
            if !current.contains_key(&item.task_id) {
                return Err("VERSION_CONFLICT: 移出今日事项已不存在".to_string());
            }
            crate::today_plans::write_day_plan_in_transaction(
                &transaction,
                &workspace_id,
                &item.task_id,
                &change.work_date,
                crate::today_plans::EXCLUDED,
                item.expected_version,
                now,
                cloud_state.map(|value| value.0),
                None,
            )?;
            today_plan_changed_count += 1;
        }
    }

    // Only the editor baseline can be deleted; later additions must be preserved.
    let actual_deleted: HashSet<String> = request
        .baseline_tasks
        .iter()
        .filter(|item| !task_seen.contains(item.task_id.as_str()))
        .map(|item| item.task_id.clone())
        .collect();
    if actual_deleted
        .iter()
        .map(String::as_str)
        .collect::<HashSet<_>>()
        != confirmed_delete
    {
        return Err("VALIDATION_ERROR: 删除确认范围已变化，请重新预览".to_string());
    }
    for task_id in &actual_deleted {
        let mut statement = transaction.prepare(
            "SELECT id FROM tasks WHERE workspace_id=?1 AND parent_id=?2 AND deleted_at IS NULL",
        ).map_err(|error| error.to_string())?;
        for row in statement
            .query_map(params![workspace_id, task_id], |row| {
                row.get::<_, String>(0)
            })
            .map_err(|error| error.to_string())?
        {
            if !actual_deleted.contains(&row.map_err(|error| error.to_string())?) {
                return Err(
                    "VERSION_CONFLICT: 待删除父事项存在未确认删除的子事项，请重新预览".to_string(),
                );
            }
        }
    }
    for task_id in &actual_deleted {
        let Some((version, _, _, _, _)) = current.get(task_id) else {
            continue;
        };
        if let Some(day_instance_date) = request.day_instance_date.as_deref() {
            crate::today_plans::archive_day_instance_subtree_in_transaction(
                &transaction,
                &workspace_id,
                task_id,
                day_instance_date,
                now,
                cloud_state.map(|value| value.0),
            )?;
            continue;
        }
        transaction.execute(
            "UPDATE tasks SET deleted_at=?1,updated_at=?1,version=version+1 WHERE id=?2 AND workspace_id=?3 AND deleted_at IS NULL AND version=?4",
            params![now, task_id, workspace_id, version],
        ).map_err(|error| error.to_string())?;
    }
    let today_plan_changed = request.today_plan_change.as_ref().is_some_and(|change| {
        !change.include_line_keys.is_empty() || !change.exclude_items.is_empty()
    });
    if created_count == 0 && changed_count == 0 && actual_deleted.is_empty() && !today_plan_changed
    {
        transaction.commit().map_err(|error| error.to_string())?;
        return Ok(TaskPlanBatchApplyResult {
            created_count,
            updated_count: changed_count,
            deleted_count: 0,
            today_plan_changed_count,
            created_items,
        });
    }
    bump_revision(&transaction)?;
    transaction.commit().map_err(|error| error.to_string())?;
    Ok(TaskPlanBatchApplyResult {
        created_count,
        updated_count: changed_count,
        deleted_count: actual_deleted.len(),
        today_plan_changed_count,
        created_items,
    })
}

pub fn preview_plan_import(request: PlanImportPreviewRequest) -> Result<PlanImportPreview, String> {
    Ok(parse_plan_markdown(&request.markdown))
}

pub(crate) fn parse_plan_markdown(markdown: &str) -> PlanImportPreview {
    let mut items = Vec::new();
    let mut warnings = Vec::new();
    let mut stack: Vec<(usize, String)> = Vec::new();
    let mut root_order = 0_i64;
    let mut child_orders: HashMap<String, i64> = HashMap::new();
    let mut in_tomorrow_section = false;

    for (line_index, raw_line) in markdown.lines().enumerate() {
        let trimmed = raw_line.trim();
        let is_heading = trimmed.starts_with('#');
        if is_heading {
            let heading = trimmed.trim_start_matches('#').trim();
            in_tomorrow_section = heading.contains("明日计划")
                || heading.contains("下周")
                || heading.contains("下一工作日");
            continue;
        }
        if !in_tomorrow_section || trimmed.is_empty() {
            continue;
        }
        let indent = raw_line
            .chars()
            .take_while(|character| character.is_whitespace())
            .count();
        let Some(title) = strip_list_marker(trimmed) else {
            warnings.push(format!("第 {} 行未识别为事项：{}", line_index + 1, trimmed));
            items.push(PlanImportItemDto {
                client_id: format!("import-{}", items.len() + 1),
                parent_client_id: None,
                title: trimmed.to_string(),
                estimate_minutes: None,
                sort_order: root_order + 10,
                source_line_no: line_index + 1,
                source_text: raw_line.to_string(),
                parse_status: "unrecognized".to_string(),
            });
            continue;
        };
        let (title, estimate_minutes) = parse_estimate(title);
        let client_id = format!("import-{}", items.len() + 1);
        while stack
            .last()
            .is_some_and(|(previous_indent, _)| *previous_indent >= indent)
        {
            stack.pop();
        }
        let parent_client_id = stack.last().map(|(_, id)| id.clone());
        let sort_order = if let Some(parent) = &parent_client_id {
            let order = child_orders.entry(parent.clone()).or_insert(0);
            *order += 10;
            *order
        } else {
            root_order += 10;
            root_order
        };
        items.push(PlanImportItemDto {
            client_id: client_id.clone(),
            parent_client_id,
            title,
            estimate_minutes,
            sort_order,
            source_line_no: line_index + 1,
            source_text: raw_line.to_string(),
            parse_status: "recognized".to_string(),
        });
        stack.push((indent, client_id));
    }
    if in_tomorrow_section && items.is_empty() {
        warnings.push("找到明日计划标题，但没有识别到事项".to_string());
    }
    PlanImportPreview {
        source_markdown: markdown.to_string(),
        items,
        warnings,
    }
}

fn deserialize_double_option<'de, D, T>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de>,
{
    Ok(Some(Option::<T>::deserialize(deserializer)?))
}

fn collect_subtree_ids(root_id: &str, tasks: &[TaskDto]) -> std::collections::HashSet<String> {
    let mut ids = std::collections::HashSet::from([root_id.to_string()]);
    let mut changed = true;
    while changed {
        changed = false;
        for task in tasks {
            if task
                .parent_id
                .as_ref()
                .is_some_and(|parent_id| ids.contains(parent_id))
                && ids.insert(task.id.clone())
            {
                changed = true;
            }
        }
    }
    ids
}

fn strip_list_marker(value: &str) -> Option<String> {
    let value = value.trim_start();
    if let Some((number, title)) = value.split_once('.') {
        if !number.is_empty() && number.chars().all(|character| character.is_ascii_digit()) {
            return non_empty_title(title);
        }
    }
    for marker in ["- ", "* ", "+ "] {
        if let Some(title) = value.strip_prefix(marker) {
            return non_empty_title(title);
        }
    }
    None
}

fn non_empty_title(value: &str) -> Option<String> {
    let title = value.trim().to_string();
    (!title.is_empty()).then_some(title)
}

fn parse_estimate(title: String) -> (String, Option<i64>) {
    let Some(start) = title.rfind('<') else {
        return (title, None);
    };
    let Some(end) = title[start..].find('>') else {
        return (title, None);
    };
    let end = start + end;
    let metadata = &title[start + 1..end];
    let normalized = metadata.replace('：', ":");
    let Some(value) = normalized.strip_prefix("预计:").map(str::trim) else {
        return (title, None);
    };
    let minutes = if let Some(hours) = value.strip_suffix('h') {
        hours
            .trim()
            .parse::<f64>()
            .ok()
            .map(|hours| (hours * 60.0).round() as i64)
    } else if let Some(minutes) = value.strip_suffix("min") {
        minutes.trim().parse::<i64>().ok()
    } else {
        None
    };
    let clean_title = title[..start].trim_end().to_string();
    (clean_title, minutes.filter(|minutes| *minutes > 0))
}

fn task_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<TaskDto> {
    Ok(TaskDto {
        id: row.get(0)?,
        subject_id: row.get(1)?,
        parent_id: row.get(2)?,
        day_instance_date: row.get(13)?,
        day_instance_kind: row.get(14)?,
        day_instance_source_task_id: row.get(15)?,
        title: row.get(3)?,
        priority: row.get(16)?,
        status: row.get(4)?,
        planned_date: row.get(5)?,
        estimate_minutes: row.get(6)?,
        today_estimate_minutes: None,
        daily_estimate_version: None,
        day_plan_state: None,
        day_plan_version: None,
        today_member: false,
        today_context: false,
        note: row.get(7)?,
        project_name: row.get(8)?,
        solution_name: row.get(9)?,
        sort_order: row.get(10)?,
        completed_at: row.get(11)?,
        depth: 0,
        path_label: String::new(),
        selectable: true,
        direct_minutes: 0,
        total_minutes: 0,
        execution_state: "not_started".to_string(),
        recurrence: None,
        occurrence_date: None,
        occurrence_origin: None,
        occurrence_version: None,
        version: row.get(12)?,
    })
}

fn enrich_completed_task_page(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    tasks: &mut [TaskDto],
) -> Result<(), String> {
    if tasks.is_empty() {
        return Ok(());
    }
    let page_task_ids = tasks.iter().map(|task| task.id.clone()).collect::<Vec<_>>();
    let hierarchy = completed_task_hierarchy(connection, workspace_id, &page_task_ids)?;
    let nodes = hierarchy
        .iter()
        .map(|(id, parent_id, title)| (id.clone(), (parent_id.clone(), title.clone())))
        .collect::<HashMap<_, _>>();
    let mut children = HashMap::<Option<String>, Vec<String>>::new();
    for (id, parent_id, _) in &hierarchy {
        children
            .entry(parent_id.clone())
            .or_default()
            .push(id.clone());
    }
    let mut relevant_ids = HashSet::new();
    for task in tasks.iter() {
        collect_descendant_ids(&task.id, &children, &mut relevant_ids);
    }
    let relevant_task_ids = relevant_ids.into_iter().collect::<Vec<_>>();
    let direct_minutes = completed_task_minutes(connection, workspace_id, &relevant_task_ids)?;

    for task in tasks {
        let path = completed_task_path(&task.id, &nodes);
        task.depth = path.len().saturating_sub(1);
        task.path_label = path.join(" / ");
        task.direct_minutes = *direct_minutes.get(&task.id).unwrap_or(&0);
        task.total_minutes = subtree_minutes(&task.id, &children, &direct_minutes);
        task.selectable = !children.contains_key(&Some(task.id.clone()));
        task.execution_state = "done".to_string();
    }
    Ok(())
}

fn completed_task_hierarchy(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    task_ids: &[String],
) -> Result<Vec<(String, Option<String>, String)>, String> {
    if task_ids.is_empty() {
        return Ok(Vec::new());
    }
    let placeholders = (0..task_ids.len())
        .map(|index| format!("?{}", index + 2))
        .collect::<Vec<_>>()
        .join(", ");
    let sql = format!(
        "WITH RECURSIVE
         ancestors(id, parent_id, title, subject_id) AS (
           SELECT id, parent_id, title, subject_id FROM tasks
           WHERE workspace_id = ?1 AND deleted_at IS NULL
             AND id IN ({placeholders})
           UNION
           SELECT parent.id, parent.parent_id, parent.title, parent.subject_id
           FROM tasks parent
           JOIN ancestors child ON child.parent_id = parent.id
           WHERE parent.workspace_id = ?1 AND parent.subject_id = child.subject_id
             AND parent.deleted_at IS NULL
         ),
         descendants(id, parent_id, title, subject_id) AS (
           SELECT id, parent_id, title, subject_id FROM tasks
           WHERE workspace_id = ?1 AND deleted_at IS NULL
             AND id IN ({placeholders})
           UNION
           SELECT child.id, child.parent_id, child.title, child.subject_id
           FROM tasks child
           JOIN descendants parent ON child.parent_id = parent.id
           WHERE child.workspace_id = ?1 AND child.subject_id = parent.subject_id
             AND child.deleted_at IS NULL
         )
         SELECT id, parent_id, title FROM ancestors
         UNION
         SELECT id, parent_id, title FROM descendants"
    );
    let mut values = Vec::<rusqlite::types::Value>::with_capacity(task_ids.len() + 1);
    values.push(workspace_id.to_string().into());
    values.extend(task_ids.iter().cloned().map(Into::into));
    let mut statement = connection
        .prepare(&sql)
        .map_err(|error| error.to_string())?;
    let result = statement
        .query_map(rusqlite::params_from_iter(values), |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, String>(2)?,
            ))
        })
        .map_err(|error| error.to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string());
    result
}

fn completed_task_minutes(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    task_ids: &[String],
) -> Result<HashMap<String, i64>, String> {
    if task_ids.is_empty() {
        return Ok(HashMap::new());
    }
    let placeholders = (0..task_ids.len())
        .map(|index| format!("?{}", index + 2))
        .collect::<Vec<_>>()
        .join(", ");
    let sql = format!(
        "SELECT a.task_id, COALESCE(SUM(a.minutes), 0)
         FROM time_allocations a
         JOIN time_entries e ON e.id = a.entry_id
         WHERE a.workspace_id = ?1 AND e.deleted_at IS NULL
           AND a.task_id IN ({placeholders})
         GROUP BY a.task_id"
    );
    let mut values = Vec::<rusqlite::types::Value>::with_capacity(task_ids.len() + 1);
    values.push(workspace_id.to_string().into());
    values.extend(task_ids.iter().cloned().map(Into::into));
    let mut statement = connection
        .prepare(&sql)
        .map_err(|error| error.to_string())?;
    let result = statement
        .query_map(rusqlite::params_from_iter(values), |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
        })
        .map_err(|error| error.to_string())?
        .collect::<Result<HashMap<_, _>, _>>()
        .map_err(|error| error.to_string());
    result
}

fn collect_descendant_ids(
    task_id: &str,
    children: &HashMap<Option<String>, Vec<String>>,
    output: &mut HashSet<String>,
) {
    if !output.insert(task_id.to_string()) {
        return;
    }
    for child_id in children
        .get(&Some(task_id.to_string()))
        .into_iter()
        .flatten()
    {
        collect_descendant_ids(child_id, children, output);
    }
}

fn completed_task_path(
    task_id: &str,
    nodes: &HashMap<String, (Option<String>, String)>,
) -> Vec<String> {
    let mut path = Vec::new();
    let mut current_id = Some(task_id.to_string());
    let mut visited = HashSet::new();
    while let Some(id) = current_id {
        if !visited.insert(id.clone()) {
            break;
        }
        let Some((parent_id, title)) = nodes.get(&id) else {
            break;
        };
        path.push(title.clone());
        current_id = parent_id.clone();
    }
    path.reverse();
    path
}

fn apply_recurrence_context(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    context_date: Option<&str>,
    tasks: &mut [TaskDto],
) -> Result<(), String> {
    if let Some(date) = context_date {
        validate_date(date)?;
    }
    for task in tasks {
        let active_rule = crate::recurring::get_active_rule(connection, workspace_id, &task.id)?;
        let dated_rule = context_date
            .map(|date| {
                crate::recurring::get_rule_for_date(connection, workspace_id, &task.id, date)
            })
            .transpose()?
            .flatten();
        task.recurrence = active_rule.or_else(|| dated_rule.clone());
        let Some(date) = context_date else { continue };
        let occurrence =
            crate::recurring::occurrence_for_date(connection, workspace_id, &task.id, date)?;
        let scheduled = dated_rule
            .as_ref()
            .map(|rule| crate::recurring::rule_matches_date(rule, date))
            .transpose()?
            .unwrap_or(false);
        if !scheduled && occurrence.is_none() {
            continue;
        }
        let occurrence = occurrence.unwrap_or(TaskOccurrenceDto {
            task_id: task.id.clone(),
            occurrence_date: date.to_string(),
            origin: "scheduled".to_string(),
            status: "open".to_string(),
            completed_at: None,
            version: 0,
        });
        task.status = occurrence.status.clone();
        task.occurrence_date = Some(occurrence.occurrence_date);
        task.occurrence_origin = Some(occurrence.origin);
        task.occurrence_version = Some(occurrence.version);
    }
    Ok(())
}

fn apply_daily_estimates(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    work_date: &str,
    tasks: &mut [TaskDto],
) -> Result<(), String> {
    validate_date(work_date)?;
    let mut statement = connection
        .prepare(
            "SELECT task_id, estimate_minutes, version FROM task_daily_estimates
             WHERE workspace_id = ?1 AND work_date = ?2",
        )
        .map_err(|error| error.to_string())?;
    let estimates = statement
        .query_map(params![workspace_id, work_date], |row| {
            Ok((
                row.get::<_, String>(0)?,
                (row.get::<_, i64>(1)?, row.get::<_, i64>(2)?),
            ))
        })
        .map_err(|error| error.to_string())?
        .collect::<Result<HashMap<_, _>, _>>()
        .map_err(|error| error.to_string())?;
    for task in tasks {
        if let Some((minutes, version)) = estimates.get(&task.id).copied() {
            task.today_estimate_minutes = Some(minutes);
            task.daily_estimate_version = Some(version);
        } else {
            task.today_estimate_minutes = None;
            task.daily_estimate_version = None;
        }
    }
    Ok(())
}

fn apply_day_plan_context(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    work_date: &str,
    tasks: &mut [TaskDto],
) -> Result<(), String> {
    validate_date(work_date)?;
    let mut statement = connection
        .prepare(
            "SELECT task_id, state, version FROM task_day_plans
             WHERE workspace_id = ?1 AND work_date = ?2",
        )
        .map_err(|error| error.to_string())?;
    let plans = statement
        .query_map(params![workspace_id, work_date], |row| {
            Ok((
                row.get::<_, String>(0)?,
                (row.get::<_, String>(1)?, row.get::<_, i64>(2)?),
            ))
        })
        .map_err(|error| error.to_string())?
        .collect::<Result<HashMap<_, _>, _>>()
        .map_err(|error| error.to_string())?;
    for task in tasks {
        if let Some((state, version)) = plans.get(&task.id) {
            task.day_plan_state = Some(state.clone());
            task.day_plan_version = Some(*version);
        } else {
            task.day_plan_state = None;
            task.day_plan_version = None;
        }
    }
    Ok(())
}

fn enrich_and_order_tasks(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    context_date: Option<&str>,
    tasks: &mut Vec<TaskDto>,
) -> Result<(), String> {
    let direct_minutes = crate::actual_time_adjustments::direct_actual_minutes_map(
        connection,
        workspace_id,
        context_date,
    )?;

    let active_states = connection
        .prepare(
            "SELECT default_task_id, state FROM time_entries
             WHERE workspace_id = ?1 AND default_task_id IS NOT NULL
               AND state IN ('running', 'paused') AND deleted_at IS NULL",
        )
        .and_then(|mut statement| {
            statement
                .query_map([workspace_id], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                })?
                .collect::<Result<HashMap<_, _>, _>>()
        })
        .map_err(|error| error.to_string())?;

    let mut children = HashMap::<Option<String>, Vec<String>>::new();
    let by_id = tasks
        .iter()
        .map(|task| (task.id.clone(), task.clone()))
        .collect::<HashMap<_, _>>();
    for task in tasks.iter() {
        let parent = task
            .parent_id
            .as_ref()
            .filter(|parent_id| by_id.contains_key(*parent_id))
            .cloned();
        children.entry(parent).or_default().push(task.id.clone());
    }
    for task_ids in children.values_mut() {
        task_ids.sort_by_key(|id| {
            by_id
                .get(id)
                .map(|task| (task.sort_order, task.id.clone()))
                .unwrap_or_default()
        });
    }

    let total_minutes = tasks
        .iter()
        .map(|task| {
            (
                task.id.clone(),
                subtree_minutes(&task.id, &children, &direct_minutes),
            )
        })
        .collect::<HashMap<_, _>>();
    let mut ordered_ids = Vec::new();
    flatten_tree(None, &children, &mut ordered_ids);
    let mut enriched = Vec::with_capacity(tasks.len());
    for id in ordered_ids {
        let Some(mut task) = by_id.get(&id).cloned() else {
            continue;
        };
        let path = task_path(&task.id, &by_id);
        let has_children = children
            .get(&Some(task.id.clone()))
            .is_some_and(|items| !items.is_empty());
        task.depth = path.len().saturating_sub(1);
        task.path_label = path.join(" / ");
        task.selectable = !has_children;
        task.direct_minutes = *direct_minutes.get(&task.id).unwrap_or(&0);
        task.total_minutes = *total_minutes.get(&task.id).unwrap_or(&task.direct_minutes);
        task.execution_state = if task.status == "done" {
            "done".to_string()
        } else if let Some(state) = active_states.get(&task.id) {
            state.clone()
        } else if task.total_minutes > 0 {
            "started".to_string()
        } else {
            "not_started".to_string()
        };
        enriched.push(task);
    }
    *tasks = enriched;
    Ok(())
}

fn filter_today_tasks(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    subject_id: Option<&str>,
    today_date: &str,
    tasks: &mut Vec<TaskDto>,
) -> Result<(), String> {
    let mut candidate_ids = HashSet::new();
    for task in tasks.iter() {
        if task.occurrence_date.as_deref() == Some(today_date) {
            candidate_ids.insert(task.id.clone());
        }
    }
    let mut statement = connection
        .prepare(
            "SELECT t.id
             FROM tasks t
             WHERE t.workspace_id = ?1 AND t.deleted_at IS NULL
               AND (?2 IS NULL OR t.subject_id = ?2)
               AND (
                 (NOT EXISTS (
                    SELECT 1 FROM task_recurrence_rules rr
                    WHERE rr.task_id = t.id AND rr.effective_end IS NULL
                  ) AND t.status = 'open' AND t.planned_date IS NOT NULL AND t.planned_date <= ?3)
                 OR EXISTS (
                   SELECT 1 FROM time_allocations a
                   JOIN time_entries e ON e.id = a.entry_id
                   WHERE a.task_id = t.id AND e.workspace_id = ?1
                     AND e.work_date = ?3 AND e.deleted_at IS NULL
                 )
                 OR (
                   t.source_type = 'timer_quick_create'
                   AND date(t.created_at / 1000, 'unixepoch', 'localtime') = ?3
                 )
               )",
        )
        .map_err(|error| error.to_string())?;
    for id in statement
        .query_map(params![workspace_id, subject_id, today_date], |row| {
            row.get::<_, String>(0)
        })
        .map_err(|error| error.to_string())?
    {
        candidate_ids.insert(id.map_err(|error| error.to_string())?);
    }

    let by_id = tasks
        .iter()
        .map(|task| (task.id.clone(), task))
        .collect::<HashMap<_, _>>();
    let mut visible_ids = candidate_ids.clone();
    for candidate_id in candidate_ids {
        let mut parent_id = by_id
            .get(&candidate_id)
            .and_then(|task| task.parent_id.clone());
        while let Some(id) = parent_id {
            if !visible_ids.insert(id.clone()) {
                break;
            }
            parent_id = by_id.get(&id).and_then(|task| task.parent_id.clone());
        }
    }
    tasks.retain(|task| visible_ids.contains(&task.id));
    Ok(())
}

fn flatten_tree(
    parent_id: Option<String>,
    children: &HashMap<Option<String>, Vec<String>>,
    output: &mut Vec<String>,
) {
    for id in children.get(&parent_id).into_iter().flatten() {
        output.push(id.clone());
        flatten_tree(Some(id.clone()), children, output);
    }
}

fn subtree_minutes(
    task_id: &str,
    children: &HashMap<Option<String>, Vec<String>>,
    direct_minutes: &HashMap<String, i64>,
) -> i64 {
    let descendants = children.get(&Some(task_id.to_string()));
    if descendants.is_none_or(Vec::is_empty) {
        return *direct_minutes.get(task_id).unwrap_or(&0);
    }
    descendants
        .into_iter()
        .flatten()
        .map(|child_id| subtree_minutes(child_id, children, direct_minutes))
        .sum()
}

fn task_path(task_id: &str, tasks: &HashMap<String, TaskDto>) -> Vec<String> {
    let mut path = Vec::new();
    let mut current_id = Some(task_id.to_string());
    let mut visited = std::collections::HashSet::new();
    while let Some(id) = current_id {
        if !visited.insert(id.clone()) {
            break;
        }
        let Some(task) = tasks.get(&id) else { break };
        path.push(task.title.clone());
        current_id = task.parent_id.clone();
    }
    path.reverse();
    path
}

fn load_task(connection: &rusqlite::Connection, id: &str) -> Result<TaskDto, String> {
    connection
        .query_row(
            "SELECT id, subject_id, parent_id, title, status, planned_date,
                    estimate_minutes, note, project_name, solution_name, sort_order, completed_at, version,
                    day_instance_date, day_instance_kind, day_instance_source_task_id, priority
             FROM tasks WHERE id = ?1 AND deleted_at IS NULL",
            [id],
            task_from_row,
        )
        .optional()
        .map_err(|error| error.to_string())?
        .ok_or_else(|| "NOT_FOUND: 事项不存在".to_string())
}

pub(crate) fn load_task_for_import(
    connection: &rusqlite::Connection,
    id: &str,
) -> Result<TaskDto, String> {
    load_task(connection, id)
}

pub(crate) fn bump_revision_for_import(connection: &rusqlite::Connection) -> Result<(), String> {
    bump_revision(connection)
}

fn ensure_subject(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    subject_id: &str,
) -> Result<(), String> {
    let exists: Option<i64> = connection
        .query_row(
            "SELECT 1 FROM subjects WHERE id = ?1 AND workspace_id = ?2 AND deleted_at IS NULL",
            params![subject_id, workspace_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|error| error.to_string())?;
    exists
        .map(|_| ())
        .ok_or_else(|| "NOT_FOUND: 主体不存在".to_string())
}

fn ensure_parent(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    parent_id: &str,
    subject_id: &str,
) -> Result<(), String> {
    let parent_subject: Option<String> = connection
        .query_row("SELECT subject_id FROM tasks WHERE id = ?1 AND workspace_id = ?2 AND deleted_at IS NULL", params![parent_id, workspace_id], |row| row.get(0))
        .optional()
        .map_err(|error| error.to_string())?;
    match parent_subject {
        Some(value) if value == subject_id => Ok(()),
        Some(_) => Err("VALIDATION_ERROR: 父事项必须属于同一主体".to_string()),
        None => Err("NOT_FOUND: 父事项不存在".to_string()),
    }
}

fn ensure_parent_day_scope(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    parent_id: &str,
    day_instance_date: Option<&str>,
) -> Result<(), String> {
    let parent_date: Option<Option<String>> = connection
        .query_row(
            "SELECT day_instance_date FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
            params![parent_id, workspace_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|error| error.to_string())?;
    match parent_date {
        None => Err("NOT_FOUND: 父事项不存在".to_string()),
        Some(parent_date) if parent_date.as_deref() == day_instance_date => Ok(()),
        Some(_) => Err("VALIDATION_ERROR: 父事项必须属于同一今日实例日期".to_string()),
    }
}

fn ensure_no_direct_time(connection: &rusqlite::Connection, task_id: &str) -> Result<(), String> {
    let workspace_id = workspace_id(connection)?;
    let direct_minutes = crate::actual_time_adjustments::direct_actual_minutes(
        connection,
        &workspace_id,
        task_id,
        None,
    )?;
    if direct_minutes > 0 {
        Err("TASK_HAS_DIRECT_TIME: 有直接工时的事项不能成为父事项".to_string())
    } else {
        Ok(())
    }
}

fn ensure_not_recurring(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    task_id: &str,
) -> Result<(), String> {
    if crate::recurring::task_has_active_rule(connection, workspace_id, task_id)? {
        Err("TASK_RECURRING: 重复事项新增子项前必须先关闭重复".to_string())
    } else {
        Ok(())
    }
}

fn is_descendant(
    connection: &rusqlite::Connection,
    ancestor_id: &str,
    candidate_id: &str,
) -> Result<bool, String> {
    let mut current = Some(candidate_id.to_string());
    for _ in 0..128 {
        let Some(id) = current else { return Ok(false) };
        if id == ancestor_id {
            return Ok(true);
        }
        current = connection
            .query_row(
                "SELECT parent_id FROM tasks WHERE id = ?1 AND deleted_at IS NULL",
                [id],
                |row| row.get(0),
            )
            .optional()
            .map_err(|error| error.to_string())?
            .flatten();
    }
    Err("TASK_TREE_CYCLE: 事项层级过深或存在循环".to_string())
}

pub(crate) fn next_sort_order(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    subject_id: &str,
    parent_id: Option<&str>,
) -> Result<i64, String> {
    next_sort_order_in_scope(connection, workspace_id, subject_id, parent_id, None)
}

fn next_sort_order_in_scope(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    subject_id: &str,
    parent_id: Option<&str>,
    day_instance_date: Option<&str>,
) -> Result<i64, String> {
    connection
        .query_row(
            "SELECT COALESCE(MAX(sort_order), 0) + 10 FROM tasks
             WHERE workspace_id = ?1 AND subject_id = ?2 AND deleted_at IS NULL
               AND ((parent_id = ?3) OR (parent_id IS NULL AND ?3 IS NULL))
               AND ((?4 IS NULL AND day_instance_date IS NULL) OR day_instance_date = ?4)",
            params![workspace_id, subject_id, parent_id, day_instance_date],
            |row| row.get(0),
        )
        .map_err(|error| error.to_string())
}

fn workspace_id(connection: &rusqlite::Connection) -> Result<String, String> {
    connection
        .query_row(
            "SELECT id FROM workspaces WHERE deleted_at IS NULL ORDER BY created_at LIMIT 1",
            [],
            |row| row.get(0),
        )
        .map_err(|error| error.to_string())
}

fn bump_revision(connection: &rusqlite::Connection) -> Result<(), String> {
    connection
        .execute("UPDATE app_metadata SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'global_revision'", [])
        .map(|_| ())
        .map_err(|error| error.to_string())
}

pub(crate) fn validate_title(title: &str) -> Result<(), String> {
    if title.trim().is_empty() {
        Err("VALIDATION_ERROR: 事项名称不能为空".to_string())
    } else {
        Ok(())
    }
}

fn validate_priority(priority: &str) -> Result<(), String> {
    if matches!(priority, "urgent" | "high" | "normal" | "low") {
        Ok(())
    } else {
        Err("VALIDATION_ERROR: 事项优先级无效".to_string())
    }
}

pub(crate) fn validate_quick_child_parent(
    connection: &rusqlite::Connection,
    workspace_id: &str,
    subject_id: &str,
    parent_id: &str,
    expected_version: Option<i64>,
) -> Result<(), String> {
    ensure_parent(connection, workspace_id, parent_id, subject_id)?;
    let (parent_parent, status, version): (Option<String>, String, i64) = connection
        .query_row(
            "SELECT parent_id,status,version FROM tasks WHERE id=?1 AND workspace_id=?2 AND deleted_at IS NULL",
            params![parent_id, workspace_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .map_err(|error| error.to_string())?;
    if parent_parent.is_some() {
        return Err("TASK_DEPTH_LIMIT: 待办事项最多支持两级".to_string());
    }
    if status != "open" {
        return Err("VALIDATION_ERROR: 已完成事项不能新增子事项".to_string());
    }
    if expected_version != Some(version) {
        return Err("VERSION_CONFLICT: 父事项已变化，请重新加载".to_string());
    }
    ensure_no_direct_time(connection, parent_id)?;
    ensure_not_recurring(connection, workspace_id, parent_id)
}

fn validate_estimate(estimate: Option<i64>) -> Result<(), String> {
    if estimate.is_some_and(|minutes| minutes <= 0) {
        Err("VALIDATION_ERROR: 预计用时必须大于 0 分钟".to_string())
    } else {
        Ok(())
    }
}

fn validate_date(value: &str) -> Result<(), String> {
    NaiveDate::parse_from_str(value, "%Y-%m-%d")
        .map(|_| ())
        .map_err(|_| "VALIDATION_ERROR: 日期格式必须为 YYYY-MM-DD".to_string())
}

fn now_millis() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

#[tauri::command]
pub async fn task_list(
    database: tauri::State<'_, Database>,
    request: TaskListRequest,
) -> Result<TaskListResult, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Query,
        |database| {
            if !request.today_only.unwrap_or(false) {
                return list_tasks(database, request);
            }
            let work_date = request
                .today_date
                .ok_or_else(|| "VALIDATION_ERROR: 今日事项筛选缺少日期".to_string())?;
            let subject_ids = match request.subject_id {
                Some(id) => vec![id],
                None => crate::subjects::list_subjects(database)?
                    .into_iter()
                    .map(|subject| subject.id)
                    .collect(),
            };
            let mut tasks = Vec::new();
            let mut revision = 0;
            for subject_id in subject_ids {
                let snapshot = crate::today_plans::snapshot(
                    database,
                    crate::today_plans::TaskDayPlanSnapshotRequest {
                        subject_id,
                        work_date: work_date.clone(),
                    },
                )?;
                revision = revision.max(snapshot.revision);
                tasks.extend(snapshot.tasks);
            }
            Ok(TaskListResult { tasks, revision })
        },
        |database| crate::supabase::direct_cloud_task_list_for_command(database, direct_request),
    )
    .await
}

#[tauri::command]
pub async fn task_table_date_set(
    database: tauri::State<'_, Database>,
    request: TaskTableDateRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            set_task_table_date(database, request)
        },
        |database| {
            crate::supabase::direct_cloud_task_table_date_for_command(database, direct_request)
        },
    )
    .await
}

#[tauri::command]
pub async fn task_list_completed_page(
    database: tauri::State<'_, Database>,
    request: CompletedTaskPageRequest,
) -> Result<CompletedTaskPageResult, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Query,
        |database| list_completed_task_page(database, request),
        |database| {
            crate::supabase::direct_cloud_completed_task_page_for_command(database, direct_request)
        },
    )
    .await
}

#[tauri::command]
pub async fn task_daily_estimate_set(
    database: tauri::State<'_, Database>,
    request: TaskDailyEstimateSetRequest,
    expected_daily_estimate_version: Option<i64>,
) -> Result<TaskDailyEstimateDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result =
                set_task_daily_estimate_with_cloud_operation(database, request, Some(&state))?;
            Ok(result)
        },
        move |database| {
            crate::supabase::direct_cloud_daily_estimate_set_for_command(
                database,
                direct_request,
                expected_daily_estimate_version,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_daily_estimate_batch_set(
    database: tauri::State<'_, Database>,
    request: TaskDailyEstimateBatchSetRequest,
) -> Result<TaskDailyEstimateBatchSetResult, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result = set_task_daily_estimate_batch_with_cloud_operation(
                database,
                request,
                Some(&state),
            )?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_daily_estimate_batch_set_for_command(
                database,
                direct_request,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_plan_batch_apply(
    database: tauri::State<'_, Database>,
    request: TaskPlanBatchApplyRequest,
) -> Result<TaskPlanBatchApplyResult, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result = apply_task_plan_batch_with_cloud_operation(
                database,
                request,
                Some((&state, "task_plan_batch_apply")),
            )?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_task_plan_batch_apply_for_command(
                database,
                direct_request,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_recurring_estimate_set(
    database: tauri::State<'_, Database>,
    request: RecurringTaskEstimateSetRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result =
                set_recurring_task_estimate_with_cloud_operation(database, request, Some(&state))?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_recurring_estimate_set_for_command(
                database,
                direct_request,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_create(
    database: tauri::State<'_, Database>,
    request: TaskCreateRequest,
    client_task_id: Option<String>,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    let direct_id = client_task_id.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            if let Some(id) = client_task_id {
                let mut connection = database.open()?;
                let workspace_id = workspace_id(&connection)?;
                let transaction = connection
                    .transaction()
                    .map_err(|error| error.to_string())?;
                let (result, _) = create_task_in_transaction_with_id(
                    &transaction,
                    &workspace_id,
                    &request,
                    "manual",
                    None,
                    now_millis(),
                    Some(&state),
                    Some("task_create"),
                    None,
                    Some(&id),
                )?;
                bump_revision(&transaction)?;
                transaction.commit().map_err(|error| error.to_string())?;
                return Ok(result);
            }
            let result = create_task_with_source(
                database,
                request,
                "manual",
                Some((&state, "task_create")),
            )?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_task_create_for_command(
                database,
                direct_request,
                "manual",
                direct_id,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_create_positioned(
    database: tauri::State<'_, Database>,
    request: TaskCreatePositionedRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let result = create_positioned_task_with_cloud_operation(database, request)?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_task_create_positioned_for_command(
                database,
                direct_request,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_create_quick(
    database: tauri::State<'_, Database>,
    request: TaskCreateRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result = create_task_with_source(
                database,
                request,
                "timer_quick_create",
                Some((&state, "task_create_quick")),
            )?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_task_create_for_command(
                database,
                direct_request,
                "timer_quick_create",
                None,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_update(
    database: tauri::State<'_, Database>,
    request: TaskUpdateRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result =
                update_task_with_cloud_operation(database, request, Some((&state, "task_update")))?;
            Ok(result)
        },
        |database| crate::supabase::direct_cloud_task_update_for_command(database, direct_request),
    )
    .await
}

#[tauri::command]
pub async fn task_today_recurring_update(
    database: tauri::State<'_, Database>,
    request: TodayRecurringInstanceUpdateRequest,
) -> Result<TodayRecurringInstanceUpdateResult, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let result = update_today_recurring_instance_with_cloud_operation(database, request)?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_today_recurring_update_for_command(
                database,
                direct_request,
            )
        },
    )
    .await
}

#[tauri::command]
pub async fn task_set_completed(
    database: tauri::State<'_, Database>,
    request: TaskStatusRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    crate::cloud_executor::run_for_storage(database, move |database| {
        set_task_completed_for_command(database, request)
    })
    .await
}

pub(crate) fn set_task_completed_for_command(
    database: &Database,
    request: TaskStatusRequest,
) -> Result<TaskDto, String> {
    let direct_request = request.clone();
    let (task, should_publish) = crate::storage_contract::route(
        database,
        crate::storage_contract::BusinessDomain::Planning,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let should_publish = request.done
                && !task_is_completed(database, &request.id, request.occurrence_date.as_deref())?;
            let state = crate::supabase::storage_mode(database)?;
            let result = set_task_status_with_cloud_operation(
                database,
                request,
                Some((&state, "task_set_completed")),
            )?;
            Ok((result, should_publish))
        },
        |database| {
            let should_publish = direct_request.done;
            let result =
                crate::supabase::direct_cloud_task_status_for_command(database, direct_request)?;
            Ok((result, should_publish))
        },
    )?;
    if should_publish && task.status == "done" {
        if let Err(error) = publish_task_completed_snapshot_hook(database, &task, None) {
            eprintln!("事项完成 Hook 调度失败，不影响事项结果: {error}");
        }
    }
    Ok(task)
}

#[tauri::command]
pub async fn task_delete_subtree(
    database: tauri::State<'_, Database>,
    request: TaskDeleteRequest,
) -> Result<(), String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            delete_task_with_cloud_operation(database, request, Some((&state, "task_delete")))?;
            Ok(())
        },
        |database| crate::supabase::direct_cloud_task_delete_for_command(database, direct_request),
    )
    .await
}

#[tauri::command]
pub async fn task_reorder_subtree(
    database: tauri::State<'_, Database>,
    request: TaskReorderRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result = reorder_task_with_cloud_operation(
                database,
                request,
                Some((&state, "task_reorder")),
            )?;
            Ok(result)
        },
        |database| crate::supabase::direct_cloud_task_reorder_for_command(database, direct_request),
    )
    .await
}

#[tauri::command]
pub async fn task_move(
    database: tauri::State<'_, Database>,
    request: TaskMoveRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result =
                move_task_with_cloud_operation(database, request, Some((&state, "task_move")))?;
            Ok(result)
        },
        |database| crate::supabase::direct_cloud_task_move_for_command(database, direct_request),
    )
    .await
}

#[tauri::command]
pub async fn task_change_parent(
    database: tauri::State<'_, Database>,
    request: TaskChangeParentRequest,
) -> Result<TaskDto, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result = change_task_parent_with_cloud_operation(
                database,
                request,
                Some((&state, "task_change_parent")),
            )?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_task_change_parent_for_command(database, direct_request)
        },
    )
    .await
}

#[tauri::command]
pub async fn task_duplicate_subtree(
    database: tauri::State<'_, Database>,
    request: TaskDuplicateRequest,
) -> Result<TaskDuplicateResult, String> {
    let database = database.inner().clone();
    let direct_request = request.clone();
    crate::storage_contract::route_async(
        database,
        crate::storage_contract::BusinessDomain::Tasks,
        crate::storage_contract::StorageOperation::Mutation,
        |database| {
            crate::supabase::ensure_repository_write_mode(database)?;
            let state = crate::supabase::storage_mode(database)?;
            let result = duplicate_task_subtree_with_cloud_operation(
                database,
                request,
                Some((&state, "task_duplicate")),
            )?;
            Ok(result)
        },
        |database| {
            crate::supabase::direct_cloud_task_duplicate_for_command(database, direct_request)
        },
    )
    .await
}

#[tauri::command]
pub fn plan_import_preview(request: PlanImportPreviewRequest) -> Result<PlanImportPreview, String> {
    preview_plan_import(request)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::database::Database;
    use crate::settings::{self, SettingsScope, SettingsUpdate};
    use chrono::{Datelike, Local};
    use serde_json::json;
    use tempfile::tempdir;

    fn database() -> Database {
        let directory = tempdir().unwrap();
        let path = directory.path().join("tasks.sqlite3");
        let database = Database::initialize_at(path).unwrap();
        std::mem::forget(directory);
        database
    }

    fn configure_cloud_mode(database: &Database) -> crate::supabase::StorageModeSnapshot {
        settings::update_setting(
            database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "cloud_workspace_id".to_string(),
                value: json!(Uuid::now_v7().to_string()),
            },
        )
        .unwrap();
        settings::update_setting(
            database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "storage_mode".to_string(),
                value: json!("cloud"),
            },
        )
        .unwrap();
        crate::supabase::storage_mode(database).unwrap()
    }

    #[test]
    fn recurring_timer_then_complete_and_reopen_keeps_a_continuous_occurrence_chain() {
        let database = database();
        let state = configure_cloud_mode(&database);
        let recurring_task = create_leaf_task(&database, "周期计时链");
        let other_task = create_leaf_task(&database, "普通切换目标");
        let work_date =
            crate::work_calendar::current_work_date(&database.open().unwrap(), now_millis())
                .unwrap();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: recurring_task.id.clone(),
                task_expected_version: recurring_task.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: work_date.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let recurring_task_version: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT version FROM tasks WHERE id=?1",
                [&recurring_task.id],
                |row| row.get(0),
            )
            .unwrap();
        let first_transition_id = Uuid::now_v7().to_string();
        let started = crate::time_tracking::transition_timer_for_cloud_test(
            &database,
            crate::time_tracking::TimerTransitionRequest {
                client_request_id: first_transition_id.clone(),
                current_entry_id: None,
                current_entry_expected_version: None,
                task_id: Some(recurring_task.id.clone()),
                reopen_completed_task_version: None,
                new_task: None,
                note: None,
            },
            &state,
        )
        .unwrap();
        set_task_status_with_cloud_operation(
            &database,
            TaskStatusRequest {
                id: recurring_task.id.clone(),
                expected_version: recurring_task_version,
                done: true,
                occurrence_date: Some(work_date.clone()),
                occurrence_expected_version: Some(1),
            },
            Some((&state, "task_set_completed")),
        )
        .unwrap();
        set_task_status_with_cloud_operation(
            &database,
            TaskStatusRequest {
                id: recurring_task.id.clone(),
                expected_version: recurring_task_version,
                done: false,
                occurrence_date: Some(work_date.clone()),
                occurrence_expected_version: Some(2),
            },
            Some((&state, "task_set_completed")),
        )
        .unwrap();
        let second_transition_id = Uuid::now_v7().to_string();
        crate::time_tracking::transition_timer_for_cloud_test(
            &database,
            crate::time_tracking::TimerTransitionRequest {
                client_request_id: second_transition_id.clone(),
                current_entry_id: Some(started.active_entry.id),
                current_entry_expected_version: Some(started.active_entry.version),
                task_id: Some(other_task.id),
                reopen_completed_task_version: None,
                new_task: None,
                note: None,
            },
            &state,
        )
        .unwrap();

        let connection = database.open().unwrap();
        let occurrence: (String, i64) = connection
            .query_row(
                "SELECT status,version FROM task_occurrences WHERE task_id=?1 AND occurrence_date=?2",
                params![recurring_task.id, work_date],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert_eq!(occurrence, ("open".to_string(), 3));
        let outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(outbox_count, 0);
    }

    fn create_leaf_task(database: &Database, title: &str) -> TaskDto {
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        create_task(
            database,
            TaskCreateRequest {
                subject_id,
                day_instance_date: None,
                parent_id: None,
                title: title.to_string(),
                planned_date: None,
                estimate_minutes: Some(20),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap()
    }

    #[test]
    fn parses_nested_tomorrow_plan_and_estimates() {
        let preview = parse_plan_markdown("## 明日计划：\n\n1. 运维相关\n   - 处理异常 <预计：0.5h>\n   - 整理文档 <预计: 20min>\n");
        assert_eq!(preview.items.len(), 3);
        assert_eq!(
            preview.items[1].parent_client_id.as_deref(),
            Some("import-1")
        );
        assert_eq!(preview.items[1].estimate_minutes, Some(30));
        assert_eq!(preview.items[2].estimate_minutes, Some(20));
    }

    #[test]
    fn legacy_cloud_task_create_helper_does_not_create_outbox() {
        let database = database();
        let cloud_workspace_id = Uuid::now_v7().to_string();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "cloud_workspace_id".to_string(),
                value: json!(cloud_workspace_id),
            },
        )
        .unwrap();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "storage_mode".to_string(),
                value: json!("cloud"),
            },
        )
        .unwrap();
        let state = crate::supabase::storage_mode(&database).unwrap();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();

        let task = create_task_with_source(
            &database,
            TaskCreateRequest {
                subject_id,
                day_instance_date: None,
                parent_id: None,
                title: "云端模式事务入队事项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
            "manual",
            Some((&state, "task_create")),
        )
        .unwrap();

        let connection = database.open().unwrap();
        let outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(task.title, "云端模式事务入队事项");
        assert_eq!(outbox_count, 0);
    }

    #[test]
    fn legacy_cloud_daily_estimate_helper_does_not_create_outbox() {
        let database = database();
        let cloud_workspace_id = Uuid::now_v7().to_string();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "cloud_workspace_id".to_string(),
                value: json!(cloud_workspace_id),
            },
        )
        .unwrap();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "storage_mode".to_string(),
                value: json!("cloud"),
            },
        )
        .unwrap();

        let connection = database.open().unwrap();
        let task_id: String = connection
            .query_row("SELECT id FROM tasks LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);
        let state = crate::supabase::storage_mode(&database).unwrap();
        set_task_daily_estimate_with_cloud_operation(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task_id.clone(),
                work_date: "2026-10-05".to_string(),
                estimate_minutes: Some(45),
            },
            Some(&state),
        )
        .unwrap();
        set_task_daily_estimate_with_cloud_operation(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task_id.clone(),
                work_date: "2026-10-05".to_string(),
                estimate_minutes: None,
            },
            Some(&state),
        )
        .unwrap();
        let connection = database.open().unwrap();
        let outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let estimate_count: i64 = connection
            .query_row("SELECT COUNT(*) FROM task_daily_estimates WHERE task_id=?1 AND work_date='2026-10-05'", [&task_id], |row| row.get(0))
            .unwrap();
        assert_eq!(estimate_count, 0);
        assert_eq!(outbox_count, 0);
    }

    #[test]
    fn local_daily_estimate_does_not_queue_cloud_operation() {
        let database = database();
        let task = create_leaf_task(&database, "本地按日预估");
        set_task_daily_estimate(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id,
                work_date: Local::now().format("%Y-%m-%d").to_string(),
                estimate_minutes: Some(25),
            },
        )
        .unwrap();

        let count: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
    }

    #[test]
    fn recurring_daily_estimate_materializes_without_outbox() {
        let database = database();
        let task = create_leaf_task(&database, "计划日预估");
        let today = Local::now().format("%Y-%m-%d").to_string();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: task.id.clone(),
                task_expected_version: task.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: today.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let state = configure_cloud_mode(&database);

        set_task_daily_estimate_with_cloud_operation(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: today.clone(),
                estimate_minutes: Some(35),
            },
            Some(&state),
        )
        .unwrap();

        let connection = database.open().unwrap();
        let occurrence: (String, String) = connection
            .query_row(
                "SELECT origin, status FROM task_occurrences WHERE task_id = ?1 AND occurrence_date = ?2",
                params![task.id, today],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert_eq!(occurrence, ("scheduled".to_string(), "open".to_string()));
        let outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(outbox_count, 0);
    }

    #[test]
    fn recurring_daily_estimate_on_non_plan_day_creates_manual_occurrence() {
        let database = database();
        let task = create_leaf_task(&database, "非计划日预估");
        let today = Local::now().date_naive();
        let today_text = today.format("%Y-%m-%d").to_string();
        let another_weekday = (today.weekday().num_days_from_monday() + 1) % 7;
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: task.id.clone(),
                task_expected_version: task.version,
                frequency: "weekly".to_string(),
                weekdays_mask: Some(1_i64 << another_weekday),
                effective_start: today_text.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let state = configure_cloud_mode(&database);
        set_task_daily_estimate_with_cloud_operation(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: today_text.clone(),
                estimate_minutes: Some(15),
            },
            Some(&state),
        )
        .unwrap();

        let origin: String = database
            .open()
            .unwrap()
            .query_row(
                "SELECT origin FROM task_occurrences WHERE task_id = ?1 AND occurrence_date = ?2",
                params![task.id, today_text],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(origin, "manual");
    }

    #[test]
    fn daily_estimate_preserves_completed_occurrence_and_clear_does_not_materialize() {
        let database = database();
        let task = create_leaf_task(&database, "已完成轮次预估");
        let today = Local::now().date_naive();
        let today_text = today.format("%Y-%m-%d").to_string();
        let tomorrow_text = today.succ_opt().unwrap().format("%Y-%m-%d").to_string();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: task.id.clone(),
                task_expected_version: task.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: today_text.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        {
            let mut connection = database.open().unwrap();
            let workspace_id: String = connection
                .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
                .unwrap();
            let transaction = connection.transaction().unwrap();
            crate::recurring::ensure_occurrence(
                &transaction,
                &workspace_id,
                &task.id,
                &today_text,
                1000,
            )
            .unwrap();
            transaction
                .execute(
                    "UPDATE task_occurrences SET status = 'done', completed_at = 2000, version = 2 WHERE task_id = ?1 AND occurrence_date = ?2",
                    params![task.id, today_text],
                )
                .unwrap();
            transaction.commit().unwrap();
        }
        let state = configure_cloud_mode(&database);
        set_task_daily_estimate_with_cloud_operation(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: today_text.clone(),
                estimate_minutes: Some(40),
            },
            Some(&state),
        )
        .unwrap();
        set_task_daily_estimate_with_cloud_operation(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: tomorrow_text.clone(),
                estimate_minutes: None,
            },
            Some(&state),
        )
        .unwrap();

        let connection = database.open().unwrap();
        let completed: (String, Option<i64>, i64) = connection
            .query_row(
                "SELECT status, completed_at, version FROM task_occurrences WHERE task_id = ?1 AND occurrence_date = ?2",
                params![task.id, today_text],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        assert_eq!(completed, ("done".to_string(), Some(2000), 2));
        let tomorrow_occurrence_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM task_occurrences WHERE task_id = ?1 AND occurrence_date = ?2",
                params![task.id, tomorrow_text],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(tomorrow_occurrence_count, 0);
        let occurrence_outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(occurrence_outbox_count, 0);
        let estimate_outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(estimate_outbox_count, 0);
    }

    #[test]
    fn legacy_cloud_task_mutation_helpers_do_not_create_outbox() {
        let database = database();
        let occurrence_date = Local::now().format("%Y-%m-%d").to_string();
        let cloud_workspace_id = Uuid::now_v7().to_string();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "cloud_workspace_id".to_string(),
                value: json!(cloud_workspace_id),
            },
        )
        .unwrap();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "storage_mode".to_string(),
                value: json!("cloud"),
            },
        )
        .unwrap();
        let state = crate::supabase::storage_mode(&database).unwrap();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let task = create_task(
            &database,
            TaskCreateRequest {
                subject_id,
                day_instance_date: None,
                parent_id: None,
                title: "云端事务修改事项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();

        let updated = update_task_with_cloud_operation(
            &database,
            TaskUpdateRequest {
                id: task.id.clone(),
                expected_version: task.version,
                title: Some("云端事务修改事项 - 已更新".to_string()),
                priority: None,
                parent_id: None,
                planned_date: None,
                estimate_minutes: Some(Some(45)),
                note: None,
                project_name: None,
                solution_name: None,
            },
            Some((&state, "task_update")),
        )
        .unwrap();
        let done = set_task_status_with_cloud_operation(
            &database,
            TaskStatusRequest {
                id: task.id.clone(),
                expected_version: updated.version,
                done: true,
                occurrence_date: None,
                occurrence_expected_version: None,
            },
            Some((&state, "task_set_completed")),
        )
        .unwrap();
        let duplicate = duplicate_task_subtree_with_cloud_operation(
            &database,
            TaskDuplicateRequest {
                id: task.id.clone(),
                expected_version: done.version,
            },
            Some((&state, "task_duplicate")),
        )
        .unwrap();
        delete_task_with_cloud_operation(
            &database,
            TaskDeleteRequest {
                id: task.id.clone(),
                expected_version: done.version,
            },
            Some((&state, "task_delete")),
        )
        .unwrap();
        let recurring_task = create_task(
            &database,
            TaskCreateRequest {
                subject_id: done.subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "云端事务重复事项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let rule = crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: recurring_task.id.clone(),
                task_expected_version: recurring_task.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: occurrence_date.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        set_task_status_with_cloud_operation(
            &database,
            TaskStatusRequest {
                id: recurring_task.id.clone(),
                expected_version: recurring_task.version + 1,
                done: true,
                occurrence_date: Some(occurrence_date.clone()),
                occurrence_expected_version: None,
            },
            Some((&state, "task_set_completed")),
        )
        .unwrap();

        let connection = database.open().unwrap();
        let outbox_count: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let deleted_at: Option<i64> = connection
            .query_row(
                "SELECT deleted_at FROM tasks WHERE id=?1",
                [&task.id],
                |row| row.get(0),
            )
            .unwrap();
        let occurrence_status: String = connection
            .query_row(
                "SELECT status FROM task_occurrences WHERE task_id=?1 AND occurrence_date=?2",
                params![recurring_task.id, occurrence_date],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(updated.title, "云端事务修改事项 - 已更新");
        assert_eq!(done.status, "done");
        assert_eq!(duplicate.tasks[0].title, "云端事务修改事项 - 已更新 - 副本");
        assert!(deleted_at.is_some());
        assert_eq!(occurrence_status, "done");
        assert_eq!(outbox_count, 0);
        assert_eq!(rule.version, 1);
    }

    #[test]
    fn completing_a_task_adds_a_completed_today_instance() {
        let database = database();
        let connection = database.open().unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let work_date = crate::work_calendar::current_work_date(&connection, now_millis()).unwrap();
        drop(connection);
        let task = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "完成后进入今日".to_string(),
                planned_date: None,
                estimate_minutes: Some(30),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let done = set_task_status(
            &database,
            TaskStatusRequest {
                id: task.id.clone(),
                expected_version: task.version,
                done: true,
                occurrence_date: None,
                occurrence_expected_version: None,
            },
        )
        .unwrap();
        assert_eq!(done.status, "done");

        let connection = database.open().unwrap();
        let (state, instance_id): (String, Option<String>) = connection
            .query_row(
                "SELECT state, instance_task_id FROM task_day_plans WHERE task_id = ?1",
                params![task.id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert_eq!(state, "included");
        let instance_id = instance_id.expect("完成后应创建今日实例");
        let (status, instance_date, source_id): (String, Option<String>, Option<String>) =
            connection
                .query_row(
                    "SELECT status, day_instance_date, day_instance_source_task_id
                     FROM tasks WHERE id = ?1",
                    params![instance_id],
                    |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                )
                .unwrap();
        assert_eq!(status, "done");
        assert!(instance_date.is_some());
        assert_eq!(source_id.as_deref(), Some(task.id.as_str()));
        drop(connection);

        let suggestions = crate::reports::suggest_report_tasks(
            &database,
            crate::reports::ReportTaskSuggestionRequest {
                report_type: "daily".to_string(),
                reference_date: work_date,
                subject_id,
                include_task_ids: Vec::new(),
            },
        )
        .unwrap();
        let suggestion = suggestions
            .iter()
            .find(|suggestion| suggestion.task_id == instance_id)
            .expect("完成事项的今日实例应进入当天日报候选");
        assert!(!suggestions
            .iter()
            .any(|suggestion| suggestion.task_id == task.id));
        assert_eq!(suggestion.period_status, "completed");
        assert!(suggestion.default_selected);
    }

    #[test]
    fn task_crud_checks_version_and_status_history() {
        let database = database();
        let connection = database.open().unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let task = create_task(
            &database,
            TaskCreateRequest {
                subject_id,
                day_instance_date: None,
                parent_id: None,
                title: "测试事项".to_string(),
                planned_date: Some("2026-09-24".to_string()),
                estimate_minutes: Some(30),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let scheduled = update_task(
            &database,
            TaskUpdateRequest {
                id: task.id.clone(),
                expected_version: task.version,
                title: None,
                priority: None,
                parent_id: None,
                planned_date: Some(Some("2026-09-28".to_string())),
                estimate_minutes: Some(Some(90)),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        assert_eq!(scheduled.planned_date.as_deref(), Some("2026-09-28"));
        assert_eq!(scheduled.estimate_minutes, Some(90));
        let cleared = update_task(
            &database,
            TaskUpdateRequest {
                id: task.id.clone(),
                expected_version: scheduled.version,
                title: None,
                priority: None,
                parent_id: None,
                planned_date: Some(None),
                estimate_minutes: Some(None),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        assert_eq!(cleared.planned_date, None);
        assert_eq!(cleared.estimate_minutes, None);
        let done = set_task_status(
            &database,
            TaskStatusRequest {
                id: task.id.clone(),
                expected_version: cleared.version,
                done: true,
                occurrence_date: None,
                occurrence_expected_version: None,
            },
        )
        .unwrap();
        assert_eq!(done.status, "done");
        assert_eq!(done.version, cleared.version + 1);
        let status_events: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM task_status_events WHERE task_id = ?1",
                [&task.id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(status_events, 1);
        let completed = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: Some(done.subject_id.clone()),
                query: None,
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert!(completed.tasks.iter().any(|item| item.id == task.id));
        let reopened = set_task_status(
            &database,
            TaskStatusRequest {
                id: task.id.clone(),
                expected_version: done.version,
                done: false,
                occurrence_date: None,
                occurrence_expected_version: None,
            },
        )
        .unwrap();
        assert_eq!(reopened.id, task.id);
        assert_eq!(reopened.status, "open");
        let count: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM tasks WHERE id = ?1",
                [&task.id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 1);
        let completed = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: Some(reopened.subject_id.clone()),
                query: None,
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert!(!completed.tasks.iter().any(|item| item.id == task.id));
        assert!(set_task_status(
            &database,
            TaskStatusRequest {
                id: task.id,
                expected_version: done.version,
                done: true,
                occurrence_date: None,
                occurrence_expected_version: None,
            }
        )
        .is_err());
    }

    #[test]
    fn daily_estimate_is_scoped_by_date_and_does_not_change_overall_estimate() {
        let database = database();
        let connection = database.open().unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);
        let task = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "按日预计事项".to_string(),
                planned_date: Some("2026-09-29".to_string()),
                estimate_minutes: Some(240),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();

        set_task_daily_estimate(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: "2026-09-29".to_string(),
                estimate_minutes: Some(60),
            },
        )
        .unwrap();
        let today = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(true),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: Some("2026-09-29".to_string()),
                query: None,
            },
        )
        .unwrap();
        let today_task = today.tasks.iter().find(|item| item.id == task.id).unwrap();
        assert_eq!(today_task.today_estimate_minutes, Some(60));
        assert_eq!(today_task.estimate_minutes, Some(240));

        let next_day = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id),
                include_completed: Some(true),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: Some("2026-09-30".to_string()),
                query: None,
            },
        )
        .unwrap();
        assert_eq!(
            next_day
                .tasks
                .iter()
                .find(|item| item.id == task.id)
                .unwrap()
                .today_estimate_minutes,
            None
        );

        set_task_daily_estimate(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: "2026-09-29".to_string(),
                estimate_minutes: None,
            },
        )
        .unwrap();
        let count: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM task_daily_estimates WHERE task_id = ?1",
                [&task.id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
    }

    #[test]
    fn daily_estimate_list_exposes_record_version_without_faking_recurring_fallback() {
        let database = database();
        let task = create_leaf_task(&database, "版本预计");
        let work_date = Local::now().format("%Y-%m-%d").to_string();
        set_task_daily_estimate(
            &database,
            TaskDailyEstimateSetRequest {
                task_id: task.id.clone(),
                work_date: work_date.clone(),
                estimate_minutes: Some(45),
            },
        )
        .unwrap();
        let listed = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(task.subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: Some(work_date.clone()),
                today_only: Some(false),
                daily_estimate_date: Some(work_date.clone()),
                query: None,
            },
        )
        .unwrap();
        let row = listed.tasks.iter().find(|item| item.id == task.id).unwrap();
        assert_eq!(row.today_estimate_minutes, Some(45));
        assert_eq!(row.daily_estimate_version, Some(1));

        let recurring_base = create_leaf_task(&database, "重复版本预计");
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: recurring_base.id.clone(),
                task_expected_version: recurring_base.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: work_date.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let recurring = update_task(
            &database,
            TaskUpdateRequest {
                id: recurring_base.id,
                expected_version: recurring_base.version + 1,
                title: None,
                priority: None,
                parent_id: None,
                planned_date: None,
                estimate_minutes: Some(Some(30)),
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let listed = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(task.subject_id),
                include_completed: Some(false),
                planned_date: None,
                today_date: Some(work_date.clone()),
                today_only: Some(false),
                daily_estimate_date: Some(work_date),
                query: None,
            },
        )
        .unwrap();
        let row = listed
            .tasks
            .iter()
            .find(|item| item.id == recurring.id)
            .unwrap();
        assert_eq!(row.today_estimate_minutes, Some(30));
        assert_eq!(row.daily_estimate_version, None);
    }

    #[test]
    fn active_task_list_exposes_latest_day_plan_version_after_today_instance_is_removed() {
        let database = database();
        let task = create_leaf_task(&database, "移出后再次加入");
        let work_date = Local::now().format("%Y-%m-%d").to_string();
        let included = crate::today_plans::set_day_plan_for_test(
            &database,
            crate::today_plans::TaskDayPlanSetRequest {
                task_id: task.id.clone(),
                work_date: work_date.clone(),
                state: crate::today_plans::INCLUDED.to_string(),
                expected_version: None,
            },
        )
        .unwrap();
        let instance_id = included.instance_task_id.unwrap();
        let excluded = crate::today_plans::set_day_plan_for_test(
            &database,
            crate::today_plans::TaskDayPlanSetRequest {
                task_id: instance_id,
                work_date: work_date.clone(),
                state: crate::today_plans::EXCLUDED.to_string(),
                expected_version: Some(included.version),
            },
        )
        .unwrap();

        let listed = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(task.subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: Some(work_date.clone()),
                today_only: Some(false),
                daily_estimate_date: Some(work_date),
                query: None,
            },
        )
        .unwrap();
        let source = listed.tasks.iter().find(|item| item.id == task.id).unwrap();
        assert_eq!(
            source.day_plan_state.as_deref(),
            Some(crate::today_plans::EXCLUDED)
        );
        assert_eq!(source.day_plan_version, Some(excluded.version));
    }

    #[test]
    fn daily_estimate_batch_is_atomic_and_checks_versions() {
        let database = database();
        let first = create_leaf_task(&database, "批量一");
        let second = create_leaf_task(&database, "批量二");
        let saved = set_task_daily_estimate_batch_with_cloud_operation(
            &database,
            TaskDailyEstimateBatchSetRequest {
                subject_id: first.subject_id.clone(),
                work_date: "2026-10-21".to_string(),
                items: vec![
                    TaskDailyEstimateBatchItem {
                        task_id: first.id.clone(),
                        expected_task_version: first.version,
                        expected_daily_estimate_version: None,
                        estimate_minutes: Some(30),
                    },
                    TaskDailyEstimateBatchItem {
                        task_id: second.id.clone(),
                        expected_task_version: second.version,
                        expected_daily_estimate_version: None,
                        estimate_minutes: Some(60),
                    },
                ],
            },
            None,
        )
        .unwrap();
        assert_eq!(saved.changed_count, 2);

        let error = set_task_daily_estimate_batch_with_cloud_operation(
            &database,
            TaskDailyEstimateBatchSetRequest {
                subject_id: first.subject_id,
                work_date: "2026-10-21".to_string(),
                items: vec![
                    TaskDailyEstimateBatchItem {
                        task_id: first.id.clone(),
                        expected_task_version: first.version,
                        expected_daily_estimate_version: Some(1),
                        estimate_minutes: Some(45),
                    },
                    TaskDailyEstimateBatchItem {
                        task_id: second.id.clone(),
                        expected_task_version: second.version + 1,
                        expected_daily_estimate_version: Some(1),
                        estimate_minutes: None,
                    },
                ],
            },
            None,
        )
        .unwrap_err();
        assert!(error.contains("VERSION_CONFLICT"));
        let connection = database.open().unwrap();
        let values = [&first.id, &second.id]
            .into_iter()
            .map(|task_id| {
                connection
                    .query_row(
                        "SELECT estimate_minutes FROM task_daily_estimates WHERE task_id=?1 AND work_date='2026-10-21'",
                        [task_id],
                        |row| row.get::<_, i64>(0),
                    )
                    .unwrap()
            })
            .collect::<Vec<_>>();
        assert_eq!(values, vec![30, 60]);

        let duplicate_error = set_task_daily_estimate_batch_with_cloud_operation(
            &database,
            TaskDailyEstimateBatchSetRequest {
                subject_id: second.subject_id,
                work_date: "2026-10-22".to_string(),
                items: vec![
                    TaskDailyEstimateBatchItem {
                        task_id: second.id.clone(),
                        expected_task_version: second.version,
                        expected_daily_estimate_version: None,
                        estimate_minutes: Some(15),
                    },
                    TaskDailyEstimateBatchItem {
                        task_id: second.id,
                        expected_task_version: second.version,
                        expected_daily_estimate_version: None,
                        estimate_minutes: None,
                    },
                ],
            },
            None,
        )
        .unwrap_err();
        assert!(duplicate_error.contains("重复事项"));
    }

    #[test]
    fn tree_operations_preserve_hierarchy_and_delete_full_subtree() {
        let database = database();
        let connection = database.open().unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);
        let root = create_test_task(&database, &subject_id, None, "根事项");
        let child = create_test_task(&database, &subject_id, Some(root.id.clone()), "子事项");
        let grandchild = create_test_task(&database, &subject_id, Some(child.id.clone()), "孙事项");
        let root = update_task(
            &database,
            TaskUpdateRequest {
                id: root.id,
                expected_version: root.version,
                title: None,
                priority: Some("urgent".to_string()),
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let child = update_task(
            &database,
            TaskUpdateRequest {
                id: child.id,
                expected_version: child.version,
                title: None,
                priority: Some("low".to_string()),
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();

        let duplicate = duplicate_task_subtree(
            &database,
            TaskDuplicateRequest {
                id: root.id.clone(),
                expected_version: root.version,
            },
        )
        .unwrap();
        assert_eq!(duplicate.tasks.len(), 3);
        assert_eq!(duplicate.tasks[0].title, "根事项 - 副本");
        assert_eq!(duplicate.tasks[0].priority, "urgent");
        assert_eq!(duplicate.tasks[1].priority, "low");

        assert!(reorder_task(
            &database,
            TaskReorderRequest {
                id: child.id.clone(),
                expected_version: child.version,
                parent_id: None,
                sort_order: 10,
            }
        )
        .is_err());

        let updated_child = update_task(
            &database,
            TaskUpdateRequest {
                id: child.id.clone(),
                expected_version: child.version,
                title: Some("更新后的子事项".to_string()),
                priority: None,
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let deleted_versions = delete_task(
            &database,
            TaskDeleteRequest {
                id: root.id.clone(),
                expected_version: root.version,
            },
        )
        .unwrap();
        let deleted_versions = deleted_versions.into_iter().collect::<HashMap<_, _>>();
        assert_eq!(deleted_versions.get(&root.id), Some(&root.version));
        assert_eq!(
            deleted_versions.get(&child.id),
            Some(&updated_child.version)
        );
        assert_eq!(
            deleted_versions.get(&grandchild.id),
            Some(&grandchild.version)
        );
        let remaining: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM tasks WHERE id IN (?1, ?2, ?3) AND deleted_at IS NULL",
                params![root.id, child.id, grandchild.id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(remaining, 0);
    }

    #[test]
    fn task_list_derives_parent_totals_and_selectability() {
        let database = database();
        let connection = database.open().unwrap();
        let workspace_id: String = connection
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);
        let root = create_test_task(&database, &subject_id, None, "汇总事项");
        let child = create_test_task(&database, &subject_id, Some(root.id.clone()), "叶子事项");
        let connection = database.open().unwrap();
        let now = now_millis();
        let entry_id = Uuid::now_v7().to_string();
        connection
            .execute(
                "INSERT INTO time_entries(id, workspace_id, work_date, kind, source_type, state, label_snapshot, started_at, ended_at, duration_seconds, created_at, updated_at, version)
                 VALUES (?1, ?2, '2026-09-24', 'work', 'manual', 'ended', '测试', ?3, ?3, 1800, ?3, ?3, 1)",
                params![entry_id, workspace_id, now],
            )
            .unwrap();
        connection
            .execute(
                "INSERT INTO time_allocations(id, workspace_id, entry_id, task_id, minutes, created_at, updated_at, version)
                 VALUES (?1, ?2, ?3, ?4, 30, ?5, ?5, 1)",
                params![Uuid::now_v7().to_string(), workspace_id, entry_id, child.id, now],
            )
            .unwrap();
        drop(connection);

        let result = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id),
                include_completed: Some(true),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap();
        let root_result = result.tasks.iter().find(|task| task.id == root.id).unwrap();
        let child_result = result
            .tasks
            .iter()
            .find(|task| task.id == child.id)
            .unwrap();
        assert!(!root_result.selectable);
        assert_eq!(root_result.total_minutes, 30);
        assert_eq!(root_result.direct_minutes, 0);
        assert!(child_result.selectable);
        assert_eq!(child_result.direct_minutes, 30);
        assert_eq!(child_result.path_label, "汇总事项 / 叶子事项");
    }

    #[test]
    fn open_task_list_keeps_hierarchy_and_minutes_without_completed_rows() {
        let database = database();
        let connection = database.open().unwrap();
        let workspace_id: String = connection
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);
        let root = create_test_task(&database, &subject_id, None, "进行中父项");
        let child = create_test_task(&database, &subject_id, Some(root.id.clone()), "进行中子项");
        let completed = create_test_task(&database, &subject_id, None, "已完成事项");
        let connection = database.open().unwrap();
        let now = now_millis();
        let entry_id = Uuid::now_v7().to_string();
        connection
            .execute(
                "INSERT INTO time_entries(id, workspace_id, work_date, kind, source_type, state, label_snapshot, started_at, ended_at, duration_seconds, created_at, updated_at, version)
                 VALUES (?1, ?2, '2026-10-14', 'work', 'manual', 'ended', '进行中子项', ?3, ?3, 1500, ?3, ?3, 1)",
                params![entry_id, workspace_id, now],
            )
            .unwrap();
        connection
            .execute(
                "INSERT INTO time_allocations(id, workspace_id, entry_id, task_id, minutes, created_at, updated_at, version)
                 VALUES (?1, ?2, ?3, ?4, 25, ?5, ?5, 1)",
                params![Uuid::now_v7().to_string(), workspace_id, entry_id, child.id, now],
            )
            .unwrap();
        connection
            .execute(
                "UPDATE tasks SET status = 'done', completed_at = ?1 WHERE id = ?2",
                params![now, completed.id],
            )
            .unwrap();
        drop(connection);

        let result = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap();
        let root_index = result
            .tasks
            .iter()
            .position(|task| task.id == root.id)
            .unwrap();
        let child_index = result
            .tasks
            .iter()
            .position(|task| task.id == child.id)
            .unwrap();
        assert_eq!(child_index, root_index + 1);
        assert!(!result.tasks.iter().any(|task| task.id == completed.id));
        assert_eq!(result.tasks[root_index].total_minutes, 25);
        assert_eq!(
            result.tasks[child_index].path_label,
            "进行中父项 / 进行中子项"
        );
        assert!(result.tasks.iter().all(|task| task.status == "open"));
    }

    #[test]
    fn regular_task_list_keeps_undated_new_tasks_when_today_context_is_present() {
        let database = database();
        let connection = database.open().unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);

        let root = create_test_task(&database, &subject_id, None, "新建一级事项");
        let child = create_test_task(&database, &subject_id, Some(root.id.clone()), "新建子事项");
        let today = chrono::Local::now().format("%Y-%m-%d").to_string();

        let regular = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(true),
                planned_date: None,
                today_date: Some(today.clone()),
                today_only: Some(false),
                daily_estimate_date: Some(today.clone()),
                query: None,
            },
        )
        .unwrap();
        let regular_ids = regular
            .tasks
            .iter()
            .map(|task| task.id.as_str())
            .collect::<HashSet<_>>();
        assert!(regular_ids.contains(root.id.as_str()));
        assert!(regular_ids.contains(child.id.as_str()));

        let today_only = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id),
                include_completed: Some(true),
                planned_date: None,
                today_date: Some(today.clone()),
                today_only: Some(true),
                daily_estimate_date: Some(today),
                query: None,
            },
        )
        .unwrap();
        let today_ids = today_only
            .tasks
            .iter()
            .map(|task| task.id.as_str())
            .collect::<HashSet<_>>();
        assert!(!today_ids.contains(root.id.as_str()));
        assert!(!today_ids.contains(child.id.as_str()));
    }

    #[test]
    fn completed_task_page_is_stable_paginated_and_subject_scoped() {
        let database = database();
        let connection = database.open().unwrap();
        let workspace_id: String = connection
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let other_subject_id = Uuid::now_v7().to_string();
        connection
            .execute(
                "INSERT INTO subjects(id, workspace_id, name, sort_order, created_at, updated_at, version)
                 VALUES (?1, ?2, '其他主体', 20, 1, 1, 1)",
                params![other_subject_id, workspace_id],
            )
            .unwrap();
        drop(connection);

        let mut expected = Vec::new();
        for index in 0..25 {
            let task = create_test_task(&database, &subject_id, None, &format!("完成事项 {index}"));
            let completed_at = if index < 2 { 5_000 } else { 1_000 + index };
            database
                .open()
                .unwrap()
                .execute(
                    "UPDATE tasks SET status = 'done', completed_at = ?1 WHERE id = ?2",
                    params![completed_at, task.id],
                )
                .unwrap();
            expected.push((task.id, completed_at));
        }
        let other_task = create_test_task(&database, &other_subject_id, None, "其他主体已完成");
        database
            .open()
            .unwrap()
            .execute(
                "UPDATE tasks SET status = 'done', completed_at = 9000 WHERE id = ?1",
                [&other_task.id],
            )
            .unwrap();
        expected.sort_by(|left, right| right.1.cmp(&left.1).then_with(|| right.0.cmp(&left.0)));

        let all_subjects = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: None,
                query: None,
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert_eq!(all_subjects.total, 26);
        assert_eq!(all_subjects.tasks[0].id, other_task.id);
        let matched = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: None,
                query: Some("其他主体".into()),
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert_eq!(matched.total, 1);
        assert_eq!(matched.tasks[0].id, other_task.id);
        let literal = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: None,
                query: Some("%_".into()),
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert_eq!(literal.total, 0);

        let first = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: Some(subject_id.clone()),
                query: None,
                page: None,
                page_size: None,
            },
        )
        .unwrap();
        assert_eq!(first.page, 1);
        assert_eq!(first.page_size, 20);
        assert_eq!(first.total, 25);
        assert_eq!(first.total_pages, 2);
        assert_eq!(first.tasks.len(), 20);
        assert_eq!(
            first
                .tasks
                .iter()
                .map(|task| task.id.as_str())
                .collect::<Vec<_>>(),
            expected[..20]
                .iter()
                .map(|(id, _)| id.as_str())
                .collect::<Vec<_>>()
        );
        assert!(first
            .tasks
            .iter()
            .all(|task| task.subject_id == subject_id && task.completed_at.is_some()));

        let second = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: Some(subject_id),
                query: None,
                page: Some(2),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert_eq!(second.tasks.len(), 5);
        assert_eq!(
            second
                .tasks
                .iter()
                .map(|task| task.id.as_str())
                .collect::<Vec<_>>(),
            expected[20..]
                .iter()
                .map(|(id, _)| id.as_str())
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn flat_task_creation_retries_keep_one_identity() {
        let database = database();
        let mut connection = database.open().unwrap();
        let workspace_id = workspace_id(&connection).unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let request = TaskCreateRequest {
            subject_id,
            parent_id: None,
            day_instance_date: None,
            title: "重试创建".into(),
            planned_date: None,
            estimate_minutes: None,
            note: None,
            project_name: None,
            solution_name: None,
        };
        let client_id = Uuid::now_v7().to_string();
        for _ in 0..2 {
            let transaction = connection.transaction().unwrap();
            let (task, _) = create_task_in_transaction_with_id(
                &transaction,
                &workspace_id,
                &request,
                "manual",
                None,
                now_millis(),
                None,
                None,
                None,
                Some(&client_id),
            )
            .unwrap();
            assert_eq!(task.id, client_id);
            transaction.commit().unwrap();
        }
        let count: i64 = connection
            .query_row(
                "SELECT count(*) FROM tasks WHERE id=?1",
                [&client_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 1);
    }

    #[test]
    fn table_date_controls_membership_and_keeps_standalone_task() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let source = create_test_task(&database, &subject_id, None, "日期事项");
        let today = "2026-11-27";
        let assigned = set_task_table_date(
            &database,
            TaskTableDateRequest {
                id: source.id.clone(),
                expected_version: source.version,
                date: Some(today.into()),
                today_date: today.into(),
            },
        )
        .unwrap();
        assert_eq!(assigned.planned_date.as_deref(), Some(today));
        let snapshot = crate::today_plans::snapshot(
            &database,
            crate::today_plans::TaskDayPlanSnapshotRequest {
                subject_id: subject_id.clone(),
                work_date: today.into(),
            },
        )
        .unwrap();
        assert!(snapshot
            .tasks
            .iter()
            .any(
                |task| task.day_instance_source_task_id.as_deref() == Some(source.id.as_str())
                    && task.today_member
            ));
        let cleared = set_task_table_date(
            &database,
            TaskTableDateRequest {
                id: source.id.clone(),
                expected_version: assigned.version,
                date: None,
                today_date: today.into(),
            },
        )
        .unwrap();
        assert!(cleared.planned_date.is_none());
        let snapshot = crate::today_plans::snapshot(
            &database,
            crate::today_plans::TaskDayPlanSnapshotRequest {
                subject_id: subject_id.clone(),
                work_date: today.into(),
            },
        )
        .unwrap();
        assert!(!snapshot
            .tasks
            .iter()
            .any(
                |task| task.day_instance_source_task_id.as_deref() == Some(source.id.as_str())
                    && task.today_member
            ));
        let future = set_task_table_date(
            &database,
            TaskTableDateRequest {
                id: source.id.clone(),
                expected_version: cleared.version,
                date: Some("2026-11-28".into()),
                today_date: today.into(),
            },
        )
        .unwrap();
        assert_eq!(future.planned_date.as_deref(), Some("2026-11-28"));
        let count: i64 = database.open().unwrap().query_row("SELECT count(*) FROM tasks WHERE day_instance_source_task_id=?1 AND day_instance_date='2026-11-28' AND deleted_at IS NULL", [&source.id], |row| row.get(0)).unwrap();
        assert_eq!(count, 1);
        let standalone = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                parent_id: None,
                day_instance_date: Some(today.into()),
                title: "仅今日".into(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let standalone_child = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                parent_id: Some(standalone.id.clone()),
                day_instance_date: Some(today.into()),
                title: "仅今日子项".into(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let converted = set_task_table_date(
            &database,
            TaskTableDateRequest {
                id: standalone.id.clone(),
                expected_version: standalone.version,
                date: None,
                today_date: today.into(),
            },
        )
        .unwrap();
        assert_eq!(converted.id, standalone.id);
        assert!(converted.day_instance_date.is_none());
        assert!(converted.planned_date.is_none());
        let child = load_task(&database.open().unwrap(), &standalone_child.id).unwrap();
        assert!(child.day_instance_date.is_none());
        assert_eq!(child.parent_id.as_deref(), Some(converted.id.as_str()));
        let dated_root = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                parent_id: None,
                day_instance_date: Some(today.into()),
                title: "改期父项".into(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let dated_child = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                parent_id: Some(dated_root.id.clone()),
                day_instance_date: Some(today.into()),
                title: "改期子项".into(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        set_task_table_date(
            &database,
            TaskTableDateRequest {
                id: dated_root.id.clone(),
                expected_version: dated_root.version,
                date: Some("2026-11-28".into()),
                today_date: today.into(),
            },
        )
        .unwrap();
        let snapshot = crate::today_plans::snapshot(
            &database,
            crate::today_plans::TaskDayPlanSnapshotRequest {
                subject_id: subject_id.clone(),
                work_date: "2026-11-28".into(),
            },
        )
        .unwrap();
        for id in [&dated_root.id, &dated_child.id] {
            assert!(snapshot
                .tasks
                .iter()
                .any(|task| task.today_member
                    && task.day_instance_source_task_id.as_ref() == Some(id)));
        }
        assert!(set_task_table_date(
            &database,
            TaskTableDateRequest {
                id: standalone.id,
                expected_version: standalone.version,
                date: Some(today.into()),
                today_date: today.into()
            }
        )
        .unwrap_err()
        .contains("VERSION_CONFLICT"));
    }

    #[test]
    fn completed_task_page_keeps_path_and_excludes_recurring_occurrences() {
        let database = database();
        let connection = database.open().unwrap();
        let workspace_id: String = connection
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);

        let parent = create_test_task(&database, &subject_id, None, "历史父项");
        let child = create_test_task(&database, &subject_id, Some(parent.id.clone()), "历史子项");
        database
            .open()
            .unwrap()
            .execute(
                "UPDATE tasks SET status = 'done', completed_at = 3000 WHERE id = ?1",
                [&child.id],
            )
            .unwrap();

        let recurring = create_test_task(&database, &subject_id, None, "每日重复事项");
        let occurrence_date = Local::now().format("%Y-%m-%d").to_string();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: recurring.id.clone(),
                task_expected_version: recurring.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: occurrence_date.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let mut connection = database.open().unwrap();
        let transaction = connection.transaction().unwrap();
        crate::recurring::ensure_occurrence(
            &transaction,
            &workspace_id,
            &recurring.id,
            &occurrence_date,
            1000,
        )
        .unwrap();
        transaction
            .execute(
                "UPDATE task_occurrences SET status = 'done', completed_at = 4000
                 WHERE task_id = ?1 AND occurrence_date = ?2",
                params![recurring.id, occurrence_date],
            )
            .unwrap();
        transaction.commit().unwrap();

        let result = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: Some(subject_id),
                query: None,
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();
        assert_eq!(result.total, 1);
        assert_eq!(result.tasks.len(), 1);
        assert_eq!(result.tasks[0].id, child.id);
        assert_eq!(result.tasks[0].path_label, "历史父项 / 历史子项");
        let recurring_status: String = database
            .open()
            .unwrap()
            .query_row(
                "SELECT status FROM tasks WHERE id = ?1",
                [&recurring.id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(recurring_status, "open");
    }

    #[test]
    fn completed_task_page_sorts_by_completed_at_descending() {
        let database = database();
        let connection = database.open().unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);

        let parent_a = create_test_task(&database, &subject_id, None, "父项 A");
        let child_a = create_test_task(&database, &subject_id, Some(parent_a.id.clone()), "子项 A");
        let parent_b = create_test_task(&database, &subject_id, None, "父项 B");
        let child_b = create_test_task(&database, &subject_id, Some(parent_b.id.clone()), "子项 B");
        for (completed_at, task) in [
            (4000, &child_b),
            (3000, &parent_b),
            (2000, &child_a),
            (1000, &parent_a),
        ] {
            database
                .open()
                .unwrap()
                .execute(
                    "UPDATE tasks SET status = 'done', completed_at = ?1 WHERE id = ?2",
                    params![completed_at, task.id],
                )
                .unwrap();
        }

        let result = list_completed_task_page(
            &database,
            CompletedTaskPageRequest {
                subject_id: Some(subject_id),
                query: None,
                page: Some(1),
                page_size: Some(20),
            },
        )
        .unwrap();

        assert_eq!(
            result
                .tasks
                .iter()
                .map(|task| task.title.as_str())
                .collect::<Vec<_>>(),
            vec!["子项 B", "父项 B", "子项 A", "父项 A"]
        );
    }

    #[test]
    fn today_task_filter_keeps_overdue_and_today_work_but_excludes_future() {
        let database = database();
        let connection = database.open().unwrap();
        let workspace_id: String = connection
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let subject_id: String = connection
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        drop(connection);

        let today = chrono::Local::now().format("%Y-%m-%d").to_string();
        let yesterday = (chrono::Local::now() - chrono::Duration::days(1))
            .format("%Y-%m-%d")
            .to_string();
        let tomorrow = (chrono::Local::now() + chrono::Duration::days(1))
            .format("%Y-%m-%d")
            .to_string();
        let overdue = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "逾期未完成".to_string(),
                planned_date: Some(yesterday),
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let current = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "今天开始".to_string(),
                planned_date: Some(today.clone()),
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let future = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "未来事项".to_string(),
                planned_date: Some(tomorrow),
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let actual_only = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "今天提前执行".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let ordinary_without_date = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "无日期普通事项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let quick = create_quick_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "今天临时事项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();

        let connection = database.open().unwrap();
        let now = now_millis();
        let entry_id = Uuid::now_v7().to_string();
        connection
            .execute(
                "INSERT INTO time_entries(id, workspace_id, work_date, kind, source_type, state, label_snapshot, started_at, ended_at, duration_seconds, created_at, updated_at, version)
                 VALUES (?1, ?2, ?3, 'work', 'manual', 'ended', '今天提前执行', ?4, ?4, 1800, ?4, ?4, 1)",
                params![entry_id, workspace_id, today, now],
            )
            .unwrap();
        connection
            .execute(
                "INSERT INTO time_allocations(id, workspace_id, entry_id, task_id, minutes, created_at, updated_at, version)
                 VALUES (?1, ?2, ?3, ?4, 30, ?5, ?5, 1)",
                params![Uuid::now_v7().to_string(), workspace_id, entry_id, actual_only.id, now],
            )
            .unwrap();
        drop(connection);

        let result = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id),
                include_completed: Some(true),
                planned_date: None,
                today_date: Some(chrono::Local::now().format("%Y-%m-%d").to_string()),
                today_only: Some(true),
                daily_estimate_date: Some(chrono::Local::now().format("%Y-%m-%d").to_string()),
                query: None,
            },
        )
        .unwrap();
        let ids = result
            .tasks
            .iter()
            .map(|task| task.id.as_str())
            .collect::<HashSet<_>>();
        assert!(ids.contains(overdue.id.as_str()));
        assert!(ids.contains(current.id.as_str()));
        assert!(ids.contains(actual_only.id.as_str()));
        assert!(ids.contains(quick.id.as_str()));
        assert!(!ids.contains(future.id.as_str()));
        assert!(!ids.contains(ordinary_without_date.id.as_str()));
    }

    #[test]
    fn atomic_move_supports_first_position_and_two_level_changes() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let root = create_test_task(&database, &subject_id, None, "父事项");
        let first = create_test_task(&database, &subject_id, Some(root.id.clone()), "第一项");
        let second = create_test_task(&database, &subject_id, Some(root.id.clone()), "第二项");
        let other = create_test_task(&database, &subject_id, None, "另一项");

        let moved = move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: second.id.clone(),
                expected_version: second.version,
                parent_id: Some(root.id.clone()),
                previous_sibling_id: None,
                next_sibling_id: Some(first.id.clone()),
            },
            None,
        )
        .unwrap();
        let listed = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap();
        let child_ids = listed
            .tasks
            .iter()
            .filter(|task| task.parent_id.as_deref() == Some(root.id.as_str()))
            .map(|task| task.id.as_str())
            .collect::<Vec<_>>();
        assert_eq!(child_ids, vec![second.id.as_str(), first.id.as_str()]);

        let promoted = move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: moved.id.clone(),
                expected_version: moved.version,
                parent_id: None,
                previous_sibling_id: Some(other.id.clone()),
                next_sibling_id: None,
            },
            None,
        )
        .unwrap();
        assert_eq!(promoted.parent_id, None);
        let demoted = move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: other.id.clone(),
                expected_version: other.version,
                parent_id: Some(root.id.clone()),
                previous_sibling_id: Some(first.id.clone()),
                next_sibling_id: None,
            },
            None,
        )
        .unwrap();
        assert_eq!(demoted.parent_id.as_deref(), Some(root.id.as_str()));
        assert!(move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: root.id.clone(),
                expected_version: root.version,
                parent_id: Some(promoted.id),
                previous_sibling_id: None,
                next_sibling_id: None,
            },
            None,
        )
        .unwrap_err()
        .contains("包含子事项"));
    }

    #[test]
    fn atomic_move_rejects_cross_subject_cycle_recurring_and_direct_time_parent() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let other_subject = crate::subjects::create_subject(
            &database,
            crate::subjects::SubjectCreateRequest {
                name: "其他主体".to_string(),
            },
        )
        .unwrap()
        .subject;
        let root = create_test_task(&database, &subject_id, None, "根事项");
        let child = create_test_task(&database, &subject_id, Some(root.id.clone()), "子事项");
        let cross_parent = create_test_task(&database, &other_subject.id, None, "跨主体父项");
        let cross_error = move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: child.id.clone(),
                expected_version: child.version,
                parent_id: Some(cross_parent.id),
                previous_sibling_id: None,
                next_sibling_id: None,
            },
            None,
        )
        .unwrap_err();
        assert!(cross_error.contains("主体"));
        let cycle_error = move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: root.id.clone(),
                expected_version: root.version,
                parent_id: Some(child.id.clone()),
                previous_sibling_id: None,
                next_sibling_id: None,
            },
            None,
        )
        .unwrap_err();
        assert!(cycle_error.contains("两级") || cycle_error.contains("循环"));

        let recurring_parent = create_test_task(&database, &subject_id, None, "重复父项");
        let today = Local::now().format("%Y-%m-%d").to_string();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: recurring_parent.id.clone(),
                task_expected_version: recurring_parent.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: today,
                rule_expected_version: None,
            },
        )
        .unwrap();
        let leaf = create_test_task(&database, &subject_id, None, "待移动");
        assert!(move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: leaf.id.clone(),
                expected_version: leaf.version,
                parent_id: Some(recurring_parent.id),
                previous_sibling_id: None,
                next_sibling_id: None,
            },
            None
        )
        .unwrap_err()
        .contains("重复"));

        let timed_parent = create_test_task(&database, &subject_id, None, "直接计时父项");
        let connection = database.open().unwrap();
        let workspace_id: String = connection
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let entry_id = Uuid::now_v7().to_string();
        let now = now_millis();
        connection.execute("INSERT INTO time_entries(id,workspace_id,work_date,kind,source_type,state,label_snapshot,started_at,ended_at,duration_seconds,created_at,updated_at,version) VALUES(?1,?2,'2026-10-15','work','manual','ended','直接计时',?3,?3,60,?3,?3,1)", params![entry_id,workspace_id,now]).unwrap();
        connection.execute("INSERT INTO time_allocations(id,workspace_id,entry_id,task_id,minutes,created_at,updated_at,version) VALUES(?1,?2,?3,?4,1,?5,?5,1)", params![Uuid::now_v7().to_string(),workspace_id,entry_id,timed_parent.id,now]).unwrap();
        drop(connection);
        assert!(move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: leaf.id,
                expected_version: leaf.version,
                parent_id: Some(timed_parent.id),
                previous_sibling_id: None,
                next_sibling_id: None,
            },
            None
        )
        .unwrap_err()
        .contains("工时"));
    }

    #[test]
    fn dense_sibling_order_is_normalized_without_outbox() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let first = create_test_task(&database, &subject_id, None, "甲");
        let second = create_test_task(&database, &subject_id, None, "乙");
        let moving = create_test_task(&database, &subject_id, None, "丙");
        let connection = database.open().unwrap();
        connection
            .execute("UPDATE tasks SET sort_order=10 WHERE id=?1", [&first.id])
            .unwrap();
        connection
            .execute("UPDATE tasks SET sort_order=11 WHERE id=?1", [&second.id])
            .unwrap();
        drop(connection);
        let state = configure_cloud_mode(&database);
        let result = move_task_with_cloud_operation(
            &database,
            TaskMoveRequest {
                id: moving.id.clone(),
                expected_version: moving.version,
                parent_id: None,
                previous_sibling_id: Some(first.id.clone()),
                next_sibling_id: Some(second.id.clone()),
            },
            Some((&state, "task_move")),
        )
        .unwrap();
        let connection = database.open().unwrap();
        let orders = connection
            .prepare("SELECT id,sort_order,version FROM tasks WHERE id IN (?1,?2,?3) ORDER BY sort_order")
            .unwrap()
            .query_map(params![first.id, second.id, moving.id], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?, row.get::<_, i64>(2)?))
            })
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(orders[1].0, result.id);
        assert!(orders[0].1 < result.sort_order && result.sort_order < orders[2].1);
        assert_eq!(
            orders.iter().map(|row| row.1).collect::<HashSet<_>>().len(),
            3
        );
        assert_eq!(
            orders.iter().map(|row| row.2).collect::<Vec<_>>(),
            vec![2, 2, 2]
        );
        let queued: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(queued, 0);
    }

    #[test]
    fn positioned_create_inserts_at_requested_root_and_child_locations() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let root = create_test_task(&database, &subject_id, None, "根");
        let after = create_test_task(&database, &subject_id, None, "后项");
        let inserted = create_positioned_task_with_cloud_operation(
            &database,
            TaskCreatePositionedRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: None,
                title: "中间项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
                previous_sibling_id: Some(root.id.clone()),
                next_sibling_id: Some(after.id.clone()),
            },
        )
        .unwrap();
        assert!(root.sort_order < inserted.sort_order && inserted.sort_order < after.sort_order);
        let child = create_positioned_task_with_cloud_operation(
            &database,
            TaskCreatePositionedRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                parent_id: Some(root.id.clone()),
                title: "子项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
                previous_sibling_id: None,
                next_sibling_id: None,
            },
        )
        .unwrap();
        assert_eq!(child.parent_id.as_deref(), Some(root.id.as_str()));
        assert!(create_positioned_task_with_cloud_operation(
            &database,
            TaskCreatePositionedRequest {
                subject_id,
                day_instance_date: None,
                parent_id: Some(child.id),
                title: "非法三级".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
                previous_sibling_id: None,
                next_sibling_id: None,
            },
        )
        .unwrap_err()
        .contains("最多支持两级"));
    }

    #[test]
    fn task_note_update_normalizes_clear_without_outbox() {
        let database = database();
        let task = create_leaf_task(&database, "备注事项");
        let state = configure_cloud_mode(&database);
        let added = update_task_with_cloud_operation(
            &database,
            TaskUpdateRequest {
                id: task.id.clone(),
                expected_version: task.version,
                title: None,
                priority: None,
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: Some(Some("完整备注".to_string())),
                project_name: None,
                solution_name: None,
            },
            Some((&state, "task_update")),
        )
        .unwrap();
        assert_eq!(added.note.as_deref(), Some("完整备注"));
        assert!(update_task_with_cloud_operation(
            &database,
            TaskUpdateRequest {
                id: task.id.clone(),
                expected_version: task.version,
                title: None,
                priority: None,
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: Some(Some("旧版本".to_string())),
                project_name: None,
                solution_name: None,
            },
            None,
        )
        .unwrap_err()
        .contains("VERSION_CONFLICT"));
        let cleared = update_task_with_cloud_operation(
            &database,
            TaskUpdateRequest {
                id: task.id.clone(),
                expected_version: added.version,
                title: None,
                priority: None,
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: Some(None),
                project_name: None,
                solution_name: None,
            },
            Some((&state, "task_update")),
        )
        .unwrap();
        assert_eq!(cleared.note, None);
        let outbox_count: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(outbox_count, 0);
    }

    #[test]
    fn plan_batch_applies_mixed_changes_and_preserves_identity() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let parent = create_test_task(&database, &subject_id, None, "父项");
        let child = create_test_task(&database, &subject_id, Some(parent.id.clone()), "子项");
        let deleted = create_test_task(&database, &subject_id, None, "待删除");
        let all = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap()
        .tasks;
        let baseline_tasks = all
            .iter()
            .map(|task| TaskPlanBatchBaselineItem {
                task_id: task.id.clone(),
                expected_version: task.version,
            })
            .collect();
        let mut final_items = all
            .iter()
            .filter(|task| {
                ![parent.id.as_str(), child.id.as_str(), deleted.id.as_str()]
                    .contains(&task.id.as_str())
            })
            .map(|task| TaskPlanBatchFinalItem {
                line_key: format!("existing:{}", task.id),
                task_id: Some(task.id.clone()),
                title: task.title.clone(),
                parent_line_key: None,
            })
            .collect::<Vec<_>>();
        final_items.extend([
            TaskPlanBatchFinalItem {
                line_key: "parent".to_string(),
                task_id: Some(parent.id.clone()),
                title: "改名父项".to_string(),
                parent_line_key: None,
            },
            TaskPlanBatchFinalItem {
                line_key: "new-child".to_string(),
                task_id: None,
                title: "新子项".to_string(),
                parent_line_key: Some("parent".to_string()),
            },
            TaskPlanBatchFinalItem {
                line_key: "child".to_string(),
                task_id: Some(child.id.clone()),
                title: child.title.clone(),
                parent_line_key: None,
            },
        ]);
        let result = apply_task_plan_batch_with_cloud_operation(
            &database,
            TaskPlanBatchApplyRequest {
                subject_id: subject_id.clone(),
                day_instance_date: None,
                baseline_tasks,
                final_items,
                confirmed_delete_task_ids: vec![deleted.id.clone()],
                today_plan_change: None,
            },
            None,
        )
        .unwrap();
        assert_eq!(result.created_count, 1);
        assert!(result.updated_count >= 2);
        assert_eq!(result.deleted_count, 1);
        let parent_after = load_task(&database.open().unwrap(), &parent.id).unwrap();
        let child_after = load_task(&database.open().unwrap(), &child.id).unwrap();
        assert_eq!(parent_after.title, "改名父项");
        assert_eq!(child_after.id, child.id);
        assert_eq!(child_after.parent_id, None);
        let deleted_at: Option<i64> = database
            .open()
            .unwrap()
            .query_row(
                "SELECT deleted_at FROM tasks WHERE id=?1",
                [&deleted.id],
                |row| row.get(0),
            )
            .unwrap();
        assert!(deleted_at.is_some());
    }

    #[test]
    fn scoped_today_plan_batch_adds_and_excludes_without_deleting_tasks() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let existing = create_test_task(&database, &subject_id, None, "今日已有");
        let hidden = create_test_task(&database, &subject_id, None, "长期事项");
        let work_date = "2026-10-20";
        let workspace_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM workspaces LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let mut connection = database.open().unwrap();
        let transaction = connection.transaction().unwrap();
        let plan = crate::today_plans::write_day_plan_in_transaction(
            &transaction,
            &workspace_id,
            &existing.id,
            work_date,
            crate::today_plans::INCLUDED,
            None,
            now_millis(),
            None,
            None,
        )
        .unwrap();
        transaction.commit().unwrap();
        let all = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap()
        .tasks;
        let result = apply_task_plan_batch_with_cloud_operation(
            &database,
            TaskPlanBatchApplyRequest {
                subject_id,
                day_instance_date: None,
                baseline_tasks: all
                    .iter()
                    .map(|task| TaskPlanBatchBaselineItem {
                        task_id: task.id.clone(),
                        expected_version: task.version,
                    })
                    .collect(),
                final_items: all
                    .iter()
                    .map(|task| TaskPlanBatchFinalItem {
                        line_key: format!("task:{}", task.id),
                        task_id: Some(task.id.clone()),
                        title: task.title.clone(),
                        parent_line_key: None,
                    })
                    .chain(std::iter::once(TaskPlanBatchFinalItem {
                        line_key: "today-new".to_string(),
                        task_id: None,
                        title: "今日新增".to_string(),
                        parent_line_key: None,
                    }))
                    .collect(),
                confirmed_delete_task_ids: vec![],
                today_plan_change: Some(TaskPlanBatchTodayPlanChange {
                    work_date: work_date.to_string(),
                    include_line_keys: vec!["today-new".to_string()],
                    exclude_items: vec![TaskPlanBatchTodayPlanExcludeItem {
                        task_id: existing.id.clone(),
                        expected_version: Some(plan.plan.version),
                    }],
                }),
            },
            None,
        )
        .unwrap();
        assert_eq!(result.created_count, 1);
        assert_eq!(result.deleted_count, 0);
        assert_eq!(result.today_plan_changed_count, 2);
        let created_id = &result.created_items[0].task_id;
        let connection = database.open().unwrap();
        let existing_state: String = connection
            .query_row(
                "SELECT state FROM task_day_plans WHERE task_id=?1 AND work_date=?2",
                params![existing.id, work_date],
                |row| row.get(0),
            )
            .unwrap();
        let created_state: String = connection
            .query_row(
                "SELECT state FROM task_day_plans WHERE task_id=?1 AND work_date=?2",
                params![created_id, work_date],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(existing_state, crate::today_plans::EXCLUDED);
        assert_eq!(created_state, crate::today_plans::INCLUDED);
        let remaining: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM tasks WHERE id IN (?1,?2) AND deleted_at IS NULL",
                params![existing.id, hidden.id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(remaining, 2);
    }

    #[test]
    fn plan_batch_preserves_tasks_added_after_the_editor_baseline() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let kept = create_test_task(&database, &subject_id, None, "保留事项");
        let removed = create_test_task(&database, &subject_id, None, "确认删除事项");
        let request = TaskPlanBatchApplyRequest {
            subject_id: subject_id.clone(),
            day_instance_date: None,
            baseline_tasks: vec![&kept, &removed]
                .into_iter()
                .map(|task| TaskPlanBatchBaselineItem {
                    task_id: task.id.clone(),
                    expected_version: task.version,
                })
                .collect(),
            final_items: vec![TaskPlanBatchFinalItem {
                line_key: "keep".to_string(),
                task_id: Some(kept.id.clone()),
                title: "保留事项改名".to_string(),
                parent_line_key: None,
            }],
            confirmed_delete_task_ids: vec![removed.id.clone()],
            today_plan_change: None,
        };
        let added = create_test_task(&database, &subject_id, None, "后台新增事项");
        let added_child = create_test_task(
            &database,
            &subject_id,
            Some(kept.id.clone()),
            "后台新增子项",
        );
        let result = apply_task_plan_batch_with_cloud_operation(&database, request, None).unwrap();
        assert_eq!(result.deleted_count, 1);
        let connection = database.open().unwrap();
        assert_eq!(
            load_task(&connection, &kept.id).unwrap().title,
            "保留事项改名"
        );
        for task in [&added, &added_child] {
            let after = load_task(&connection, &task.id).unwrap();
            assert_eq!(after.title, task.title);
            assert_eq!(after.parent_id, task.parent_id);
            assert_eq!(after.version, task.version);
        }
    }

    #[test]
    fn plan_batch_allows_completed_today_items_and_unrelated_actual_changes() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let work_date = Local::now().format("%Y-%m-%d").to_string();
        let instance = create_task(
            &database,
            TaskCreateRequest {
                subject_id: subject_id.clone(),
                parent_id: None,
                day_instance_date: Some(work_date.clone()),
                title: "今日事项".to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        let completed = set_task_status(
            &database,
            TaskStatusRequest {
                id: instance.id.clone(),
                expected_version: instance.version,
                done: true,
                occurrence_date: None,
                occurrence_expected_version: None,
            },
        )
        .unwrap();
        let request = TaskPlanBatchApplyRequest {
            subject_id: subject_id.clone(),
            day_instance_date: Some(work_date.clone()),
            baseline_tasks: vec![TaskPlanBatchBaselineItem {
                task_id: completed.id.clone(),
                expected_version: completed.version,
            }],
            final_items: vec![TaskPlanBatchFinalItem {
                line_key: "done".to_string(),
                task_id: Some(completed.id.clone()),
                title: "今日已完成事项改名".to_string(),
                parent_line_key: None,
            }],
            confirmed_delete_task_ids: vec![],
            today_plan_change: None,
        };
        let connection = database.open().unwrap();
        let workspace_id = workspace_id(&connection).unwrap();
        let fingerprint = crate::actual_time_adjustments::snapshot(
            &database,
            crate::actual_time_adjustments::ActualAdjustmentSnapshotRequest {
                subject_id: subject_id.clone(),
                work_date: work_date.clone(),
                execution_only: Some(true),
            },
        )
        .unwrap()
        .tasks
        .into_iter()
        .find(|task| task.id == completed.id)
        .unwrap()
        .adjustment_fingerprint;
        drop(connection);
        crate::actual_time_adjustments::apply_batch(
            &database,
            crate::actual_time_adjustments::ActualAdjustmentBatchRequest {
                subject_id: subject_id.clone(),
                work_date: work_date.clone(),
                client_request_id: Uuid::now_v7().to_string(),
                batch_id: Uuid::now_v7().to_string(),
                note: None,
                day_instance_date: Some(work_date.clone()),
                items: vec![crate::actual_time_adjustments::ActualAdjustmentBatchItem {
                    task_id: completed.id.clone(),
                    expected_task_version: completed.version,
                    baseline_minutes: 0,
                    target_minutes: 35,
                    delta_minutes: 35,
                    adjustment_fingerprint: fingerprint,
                }],
                new_tasks: vec![],
            },
        )
        .unwrap();
        let result = apply_task_plan_batch_with_cloud_operation(&database, request, None).unwrap();
        assert_eq!(result.deleted_count, 0);
        let connection = database.open().unwrap();
        let after = load_task(&connection, &completed.id).unwrap();
        assert_eq!(after.title, "今日已完成事项改名");
        assert_eq!(after.status, "done");
        assert_eq!(after.completed_at, completed.completed_at);
        assert_eq!(
            crate::actual_time_adjustments::direct_actual_minutes(
                &connection,
                &workspace_id,
                &completed.id,
                Some(&work_date),
            )
            .unwrap(),
            35
        );
    }

    #[test]
    fn plan_batch_rejects_real_baseline_changes_and_unconfirmed_new_children() {
        for mutation in [
            "UPDATE tasks SET title='其他窗口改名',version=version+1 WHERE id=?1",
            "UPDATE tasks SET subject_id='subject-other',version=version+1 WHERE id=?1",
            "UPDATE tasks SET status='done',completed_at=1,version=version+1 WHERE id=?1",
            "UPDATE tasks SET deleted_at=1,version=version+1 WHERE id=?1",
        ] {
            let database = database();
            let subject_id: String = database
                .open()
                .unwrap()
                .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
                .unwrap();
            let task = create_test_task(&database, &subject_id, None, "基线事项");
            // A move to another subject is also a real edit, not an unrelated set change.
            database.open().unwrap().execute(
                "INSERT INTO subjects(id,workspace_id,name,created_at,updated_at,version) SELECT 'subject-other',workspace_id,'其他主体',0,0,1 FROM tasks WHERE id=?1",
                [&task.id],
            ).unwrap();
            let request = TaskPlanBatchApplyRequest {
                subject_id,
                day_instance_date: None,
                baseline_tasks: vec![TaskPlanBatchBaselineItem {
                    task_id: task.id.clone(),
                    expected_version: task.version,
                }],
                final_items: vec![],
                confirmed_delete_task_ids: vec![task.id.clone()],
                today_plan_change: None,
            };
            database
                .open()
                .unwrap()
                .execute(mutation, [&task.id])
                .unwrap();
            let error =
                apply_task_plan_batch_with_cloud_operation(&database, request, None).unwrap_err();
            assert!(error.starts_with("VERSION_CONFLICT:"), "{error}");
        }
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let parent = create_test_task(&database, &subject_id, None, "待删除父项");
        let child = create_test_task(
            &database,
            &subject_id,
            Some(parent.id.clone()),
            "未确认的新子项",
        );
        let error = apply_task_plan_batch_with_cloud_operation(
            &database,
            TaskPlanBatchApplyRequest {
                subject_id,
                day_instance_date: None,
                baseline_tasks: vec![TaskPlanBatchBaselineItem {
                    task_id: parent.id.clone(),
                    expected_version: parent.version,
                }],
                final_items: vec![],
                confirmed_delete_task_ids: vec![parent.id.clone()],
                today_plan_change: None,
            },
            None,
        )
        .unwrap_err();
        assert!(error.starts_with("VERSION_CONFLICT:"), "{error}");
        let connection = database.open().unwrap();
        assert!(load_task(&connection, &parent.id).is_ok());
        assert!(load_task(&connection, &child.id).is_ok());
    }

    #[test]
    fn plan_batch_rejects_conflicts_and_delete_scope_mismatch() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let first = create_test_task(&database, &subject_id, None, "甲");
        let second = create_test_task(&database, &subject_id, None, "乙");
        let all = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap()
        .tasks;
        let make_request = |confirmed_delete_task_ids: Vec<String>| TaskPlanBatchApplyRequest {
            subject_id: subject_id.clone(),
            day_instance_date: None,
            baseline_tasks: all
                .iter()
                .map(|task| TaskPlanBatchBaselineItem {
                    task_id: task.id.clone(),
                    expected_version: task.version,
                })
                .collect(),
            final_items: all
                .iter()
                .filter(|task| task.id != second.id)
                .map(|task| TaskPlanBatchFinalItem {
                    line_key: format!("existing:{}", task.id),
                    task_id: Some(task.id.clone()),
                    title: if task.id == first.id {
                        "修改但应回滚".to_string()
                    } else {
                        task.title.clone()
                    },
                    parent_line_key: None,
                })
                .collect(),
            confirmed_delete_task_ids,
            today_plan_change: None,
        };
        let mismatch =
            apply_task_plan_batch_with_cloud_operation(&database, make_request(vec![]), None)
                .unwrap_err();
        assert!(mismatch.contains("删除确认"));
        assert_eq!(
            load_task(&database.open().unwrap(), &first.id)
                .unwrap()
                .title,
            "甲"
        );
        let conflict = apply_task_plan_batch_with_cloud_operation(
            &database,
            TaskPlanBatchApplyRequest {
                subject_id,
                day_instance_date: None,
                baseline_tasks: vec![TaskPlanBatchBaselineItem {
                    task_id: first.id.clone(),
                    expected_version: first.version + 1,
                }],
                final_items: vec![],
                confirmed_delete_task_ids: vec![first.id],
                today_plan_change: None,
            },
            None,
        )
        .unwrap_err();
        assert!(conflict.starts_with("VERSION_CONFLICT:"));
    }

    #[test]
    fn legacy_cloud_plan_batch_helper_does_not_create_outbox() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let updated = create_test_task(&database, &subject_id, None, "更新前");
        let deleted = create_test_task(&database, &subject_id, None, "删除项");
        let all = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: Some(false),
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap()
        .tasks;
        let state = configure_cloud_mode(&database);
        let final_items = all
            .iter()
            .filter(|task| task.id != deleted.id)
            .map(|task| TaskPlanBatchFinalItem {
                line_key: format!("existing:{}", task.id),
                task_id: Some(task.id.clone()),
                title: if task.id == updated.id {
                    "更新后".to_string()
                } else {
                    task.title.clone()
                },
                parent_line_key: None,
            })
            .chain(std::iter::once(TaskPlanBatchFinalItem {
                line_key: "new".to_string(),
                task_id: None,
                title: "新增项".to_string(),
                parent_line_key: None,
            }))
            .collect();
        apply_task_plan_batch_with_cloud_operation(
            &database,
            TaskPlanBatchApplyRequest {
                subject_id,
                day_instance_date: None,
                baseline_tasks: all
                    .iter()
                    .map(|task| TaskPlanBatchBaselineItem {
                        task_id: task.id.clone(),
                        expected_version: task.version,
                    })
                    .collect(),
                final_items,
                confirmed_delete_task_ids: vec![deleted.id.clone()],
                today_plan_change: None,
            },
            Some((&state, "task_plan_batch_apply")),
        )
        .unwrap();
        let connection = database.open().unwrap();
        let queued: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(queued, 0);
        let deleted_at: Option<i64> = connection
            .query_row(
                "SELECT deleted_at FROM tasks WHERE id=?1",
                [&deleted.id],
                |row| row.get(0),
            )
            .unwrap();
        assert!(deleted_at.is_some());
    }

    #[test]
    fn recurring_estimate_updates_template_daily_override_and_dependency() {
        let database = database();
        let task = create_leaf_task(&database, "重复预计");
        let first_day = chrono::Local::now().date_naive();
        let first_date = first_day.format("%Y-%m-%d").to_string();
        let second_date = first_day.succ_opt().unwrap().format("%Y-%m-%d").to_string();
        let third_date = first_day
            .checked_add_days(chrono::Days::new(2))
            .unwrap()
            .format("%Y-%m-%d")
            .to_string();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: task.id.clone(),
                task_expected_version: task.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: first_date.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let current = load_task(&database.open().unwrap(), &task.id).unwrap();
        let state = configure_cloud_mode(&database);
        let saved = set_recurring_task_estimate_with_cloud_operation(
            &database,
            RecurringTaskEstimateSetRequest {
                task_id: task.id.clone(),
                expected_version: current.version,
                work_date: first_date.clone(),
                estimate_minutes: 10,
            },
            Some(&state),
        )
        .unwrap();
        assert_eq!(saved.estimate_minutes, Some(10));
        let next_day = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(task.subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: Some(second_date.clone()),
                today_only: Some(false),
                daily_estimate_date: Some(second_date.clone()),
                query: None,
            },
        )
        .unwrap();
        assert_eq!(
            next_day
                .tasks
                .iter()
                .find(|item| item.id == task.id)
                .unwrap()
                .today_estimate_minutes,
            Some(10)
        );
        assert!(set_recurring_task_estimate_with_cloud_operation(
            &database,
            RecurringTaskEstimateSetRequest {
                task_id: task.id.clone(),
                expected_version: current.version,
                work_date: second_date.clone(),
                estimate_minutes: 20,
            },
            None,
        )
        .unwrap_err()
        .contains("VERSION_CONFLICT"));
        let row: (Option<i64>, i64) = database.open().unwrap().query_row(
            "SELECT estimate_minutes,(SELECT COUNT(*) FROM task_daily_estimates WHERE task_id=?1 AND work_date=?2) FROM tasks WHERE id=?1",
            params![task.id, second_date], |row| Ok((row.get(0)?, row.get(1)?)),
        ).unwrap();
        assert_eq!(row, (Some(10), 0));
        let updated = set_recurring_task_estimate_with_cloud_operation(
            &database,
            RecurringTaskEstimateSetRequest {
                task_id: task.id.clone(),
                expected_version: saved.version,
                work_date: second_date,
                estimate_minutes: 20,
            },
            Some(&state),
        )
        .unwrap();
        assert_eq!(updated.estimate_minutes, Some(20));
        let later = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(task.subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: Some(third_date.clone()),
                today_only: Some(false),
                daily_estimate_date: Some(third_date),
                query: None,
            },
        )
        .unwrap();
        assert_eq!(
            later
                .tasks
                .iter()
                .find(|item| item.id == task.id)
                .unwrap()
                .today_estimate_minutes,
            Some(20)
        );
        let outbox_count: i64 = database
            .open()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(outbox_count, 0);
    }

    #[test]
    fn recurring_today_future_update_is_atomic_and_preserves_past_instances() {
        let database = database();
        let source = create_leaf_task(&database, "重复模板");
        let first_day = Local::now().date_naive();
        let first_date = first_day.format("%Y-%m-%d").to_string();
        let second_date = first_day.succ_opt().unwrap().format("%Y-%m-%d").to_string();
        crate::recurring::save_rule(
            &database,
            crate::recurring::RecurrenceSaveRequest {
                task_id: source.id.clone(),
                task_expected_version: source.version,
                frequency: "daily".to_string(),
                weekdays_mask: None,
                effective_start: first_date.clone(),
                rule_expected_version: None,
            },
        )
        .unwrap();
        let source = load_task(&database.open().unwrap(), &source.id).unwrap();
        let first_plan = crate::today_plans::set_day_plan_for_test(
            &database,
            crate::today_plans::TaskDayPlanSetRequest {
                task_id: source.id.clone(),
                work_date: first_date,
                state: crate::today_plans::INCLUDED.to_string(),
                expected_version: None,
            },
        )
        .unwrap();
        let second_plan = crate::today_plans::set_day_plan_for_test(
            &database,
            crate::today_plans::TaskDayPlanSetRequest {
                task_id: source.id.clone(),
                work_date: second_date,
                state: crate::today_plans::INCLUDED.to_string(),
                expected_version: None,
            },
        )
        .unwrap();
        let first_instance_id = first_plan.instance_task_id.unwrap();
        let second_instance_id = second_plan.instance_task_id.unwrap();
        let first_instance = load_task(&database.open().unwrap(), &first_instance_id).unwrap();
        let second_instance = load_task(&database.open().unwrap(), &second_instance_id).unwrap();

        let conflict = update_today_recurring_instance_with_cloud_operation(
            &database,
            TodayRecurringInstanceUpdateRequest {
                instance_id: second_instance_id.clone(),
                instance_expected_version: second_instance.version,
                source_expected_version: source.version + 1,
                title: Some("不应保存".to_string()),
                priority: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
            },
        )
        .unwrap_err();
        assert!(conflict.contains("VERSION_CONFLICT"));
        assert_eq!(
            load_task(&database.open().unwrap(), &second_instance_id)
                .unwrap()
                .title,
            "重复模板"
        );

        let result = update_today_recurring_instance_with_cloud_operation(
            &database,
            TodayRecurringInstanceUpdateRequest {
                instance_id: second_instance_id.clone(),
                instance_expected_version: second_instance.version,
                source_expected_version: source.version,
                title: Some("未来新标题".to_string()),
                priority: None,
                planned_date: Some(Some("2099-01-02".to_string())),
                estimate_minutes: Some(Some(75)),
                note: Some(Some("未来备注".to_string())),
                project_name: Some(Some("只改今天的项目".to_string())),
            },
        )
        .unwrap();
        assert_eq!(result.instance.title, "未来新标题");
        assert_eq!(result.instance.planned_date.as_deref(), Some("2099-01-02"));
        assert_eq!(
            result.instance.project_name.as_deref(),
            Some("只改今天的项目")
        );
        assert_eq!(result.source.title, "未来新标题");
        assert_eq!(result.source.estimate_minutes, Some(75));
        assert_eq!(result.source.note.as_deref(), Some("未来备注"));
        assert_eq!(result.source.planned_date, source.planned_date);
        assert_eq!(result.source.project_name, source.project_name);
        assert_eq!(
            load_task(&database.open().unwrap(), &first_instance_id)
                .unwrap()
                .title,
            first_instance.title
        );
    }

    fn create_test_task(
        database: &Database,
        subject_id: &str,
        parent_id: Option<String>,
        title: &str,
    ) -> TaskDto {
        create_task(
            database,
            TaskCreateRequest {
                subject_id: subject_id.to_string(),
                day_instance_date: None,
                parent_id,
                title: title.to_string(),
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap()
    }

    #[test]
    fn task_priority_updates_are_validated_and_preserve_manual_order() {
        let database = database();
        let subject_id: String = database
            .open()
            .unwrap()
            .query_row("SELECT id FROM subjects LIMIT 1", [], |row| row.get(0))
            .unwrap();
        let first = create_test_task(&database, &subject_id, None, "第一项");
        let second = create_test_task(&database, &subject_id, None, "第二项");
        assert_eq!(first.priority, "normal");
        let before_ids = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id.clone()),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: None,
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap()
        .tasks
        .into_iter()
        .map(|task| task.id)
        .collect::<Vec<_>>();
        let updated = update_task(
            &database,
            TaskUpdateRequest {
                id: second.id.clone(),
                expected_version: second.version,
                title: None,
                priority: Some("urgent".to_string()),
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None,
            },
        )
        .unwrap();
        assert_eq!(updated.priority, "urgent");
        assert_eq!(updated.sort_order, second.sort_order);
        let after_ids = list_tasks(
            &database,
            TaskListRequest {
                subject_id: Some(subject_id),
                include_completed: Some(false),
                planned_date: None,
                today_date: None,
                today_only: None,
                daily_estimate_date: None,
                query: None,
            },
        )
        .unwrap()
        .tasks
        .into_iter()
        .map(|task| task.id)
        .collect::<Vec<_>>();
        assert_eq!(before_ids, after_ids);
        assert!(update_task(
            &database,
            TaskUpdateRequest {
                id: updated.id.clone(),
                expected_version: updated.version,
                title: None,
                priority: Some("invalid".to_string()),
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None
            }
        )
        .unwrap_err()
        .contains("优先级无效"));
        assert!(update_task(
            &database,
            TaskUpdateRequest {
                id: updated.id,
                expected_version: second.version,
                title: None,
                priority: Some("low".to_string()),
                parent_id: None,
                planned_date: None,
                estimate_minutes: None,
                note: None,
                project_name: None,
                solution_name: None
            }
        )
        .unwrap_err()
        .contains("VERSION_CONFLICT"));
    }
}
