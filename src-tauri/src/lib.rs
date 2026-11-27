#[cfg(target_os = "windows")]
use std::sync::atomic::AtomicIsize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tauri::menu::{CheckMenuItem, Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, PhysicalPosition, Rect};
use tauri_plugin_global_shortcut::{Code, GlobalShortcutExt, Modifiers, Shortcut, ShortcutState};
use tauri_plugin_updater::UpdaterExt;
use uuid::Uuid;

mod database;
use database::Database;
mod actual_time_adjustments;
mod automation_hooks;
#[cfg(test)]
mod cloud_e2e;
mod cloud_executor;
mod cloud_read_cache;
mod cloud_sync;
mod daily_report_import;
mod data_protection;
mod direct_cloud_observability;
mod direct_cloud_realtime;
#[cfg(target_os = "windows")]
mod native_tray;
mod obsidian;
mod recurring;
mod reports;
mod seatable;
mod settings;
mod storage_contract;
mod subject_work_schedules;
mod subjects;
mod supabase;
mod tasks;
mod time_allocation_export;
mod time_tracking;
mod today_overview;
mod today_plans;
mod tray_presentation;
mod unassigned;
mod work_calendar;

#[cfg(target_os = "windows")]
use windows_sys::Win32::Foundation::{HWND, POINT, RECT};
#[cfg(target_os = "windows")]
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, VK_LBUTTON, VK_MBUTTON, VK_RBUTTON,
};
#[cfg(target_os = "windows")]
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, DispatchMessageW, EnumWindows, GetAncestor, GetCursorPos, GetForegroundWindow,
    GetMessageW, GetWindowRect, GetWindowThreadProcessId, IsWindowVisible, SetForegroundWindow,
    SetWindowPos, SetWindowsHookExW, ShowWindow, ShowWindowAsync, TranslateMessage,
    UnhookWindowsHookEx, GA_ROOT, KBDLLHOOKSTRUCT, MSG, SWP_NOACTIVATE, SWP_NOZORDER, SW_HIDE,
    SW_RESTORE, WH_KEYBOARD_LL, WM_KEYDOWN, WM_SYSKEYDOWN,
};

const HOVER_SHOW_DELAY: Duration = Duration::from_millis(300);
const HOVER_HIDE_DELAY: Duration = Duration::from_secs(3);
const HOVER_POSITION_CHECK_INTERVAL: Duration = Duration::from_millis(25);
const HOVER_WINDOW_GAP: i32 = 8;
const HOVER_WINDOW_LOGICAL_WIDTH: f64 = 420.0;
const HOVER_WINDOW_LOGICAL_HEIGHT: f64 = 360.0;
const TRAY_MENU_SUPPRESS: Duration = Duration::from_millis(1200);
const UPDATE_CHECK_MENU_LABEL: &str = "检查更新";
const APP_UPDATE_EVENT: &str = "app-update-event";
const TRAY_CHECK_UPDATE_EVENT: &str = "tray-check-update";
const SHORTCUTS_CHANGED_EVENT: &str = "shortcuts-changed";
const DEFAULT_UPDATER_ENDPOINT: &str =
    "https://github.com/OWNER/REPO/releases/latest/download/latest.json";
const DEFAULT_UPDATER_PUBKEY: &str = "REPLACE_WITH_TAURI_UPDATER_PUBLIC_KEY";
static HOVER_STATE: OnceLock<Arc<Mutex<HoverState>>> = OnceLock::new();
static UPDATE_CHECK_RUNNING: AtomicBool = AtomicBool::new(false);
#[cfg(target_os = "windows")]
static MAIN_WINDOW_HWND: AtomicIsize = AtomicIsize::new(0);

struct MainWindowShortcut(Mutex<String>);
struct ShortcutsEnabled(AtomicBool);

#[derive(Debug)]
struct HoverState {
    generation: u64,
    pending: bool,
    shown: bool,
    suppress_until: Instant,
    tray_bounds: Option<PhysicalBounds>,
    window_bounds: Option<PhysicalBounds>,
}

#[derive(Clone)]
struct TrayTimerMenu {
    start: MenuItem<tauri::Wry>,
    pause: MenuItem<tauri::Wry>,
    resume: MenuItem<tauri::Wry>,
    stop: MenuItem<tauri::Wry>,
}

struct AppTrayIcon {
    _icon: TrayIcon<tauri::Wry>,
    default_icon: tauri::image::Image<'static>,
    timer_menu: TrayTimerMenu,
    shortcuts_enabled: CheckMenuItem<tauri::Wry>,
    last_presentation_key: Mutex<String>,
}

#[derive(Clone, Copy)]
enum TrayTimerAction {
    Start,
    Pause,
    Resume,
    Stop,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AppUpdateSummary {
    version: String,
    current_version: String,
    notes: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AppUpdateCheckResult {
    available: bool,
    current_version: String,
    update: Option<AppUpdateSummary>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct AppUpdateEventPayload {
    stage: String,
    downloaded_bytes: Option<u64>,
    chunk_length: Option<u64>,
    content_length: Option<u64>,
    message: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdaterPluginRuntimeConfig {
    #[serde(default)]
    endpoints: Vec<String>,
    #[serde(default)]
    pubkey: String,
}

struct UpdateCheckPermit;

impl Drop for UpdateCheckPermit {
    fn drop(&mut self) {
        UPDATE_CHECK_RUNNING.store(false, Ordering::SeqCst);
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct PhysicalBounds {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
}

#[derive(Clone, Copy, Default)]
struct PointerButtonState {
    left: bool,
    middle: bool,
    right: bool,
}

impl PointerButtonState {
    fn pressed_after(self, previous: Self) -> bool {
        (self.left && !previous.left)
            || (self.middle && !previous.middle)
            || (self.right && !previous.right)
    }
}

impl PhysicalBounds {
    fn contains(self, point: PhysicalPosition<i32>) -> bool {
        let x = i64::from(point.x);
        let y = i64::from(point.y);
        let left = i64::from(self.x);
        let top = i64::from(self.y);
        x >= left
            && x < left + i64::from(self.width)
            && y >= top
            && y < top + i64::from(self.height)
    }
}

fn pointer_inside_hover_regions(
    point: PhysicalPosition<i32>,
    tray_bounds: Option<PhysicalBounds>,
    window_bounds: Option<PhysicalBounds>,
) -> bool {
    tray_bounds.is_some_and(|bounds| bounds.contains(point))
        || window_bounds.is_some_and(|bounds| bounds.contains(point))
}

fn hover_window_position(
    tray: PhysicalBounds,
    window_size: tauri::PhysicalSize<u32>,
    work_area: PhysicalBounds,
) -> PhysicalPosition<i32> {
    let window_width = i64::from(window_size.width);
    let window_height = i64::from(window_size.height);
    let gap = i64::from(HOVER_WINDOW_GAP);
    let tray_left = i64::from(tray.x);
    let tray_top = i64::from(tray.y);
    let tray_right = tray_left + i64::from(tray.width);
    let tray_bottom = tray_top + i64::from(tray.height);
    let centered_x = tray_left + (i64::from(tray.width) - window_width) / 2;
    let centered_y = tray_top + (i64::from(tray.height) - window_height) / 2;

    let candidates = [
        (centered_x, tray_top - window_height - gap),
        (centered_x, tray_bottom + gap),
        (tray_left - window_width - gap, centered_y),
        (tray_right + gap, centered_y),
    ];
    let (x, y) = candidates
        .into_iter()
        .find(|&(x, y)| bounds_contain_window(work_area, x, y, window_width, window_height))
        .unwrap_or(candidates[0]);

    let min_x = i64::from(work_area.x);
    let min_y = i64::from(work_area.y);
    let max_x = min_x + i64::from(work_area.width) - window_width;
    let max_y = min_y + i64::from(work_area.height) - window_height;
    PhysicalPosition::new(
        clamp_coordinate(x, min_x, max_x),
        clamp_coordinate(y, min_y, max_y),
    )
}

fn bounds_contain_window(bounds: PhysicalBounds, x: i64, y: i64, width: i64, height: i64) -> bool {
    let left = i64::from(bounds.x);
    let top = i64::from(bounds.y);
    x >= left
        && y >= top
        && x + width <= left + i64::from(bounds.width)
        && y + height <= top + i64::from(bounds.height)
}

fn clamp_coordinate(value: i64, min: i64, max: i64) -> i32 {
    value.clamp(min, max.max(min)) as i32
}

pub fn run() {
    let builder = tauri::Builder::default();
    let builder = if cfg!(debug_assertions)
        && std::env::var_os("TG_DEV_ALLOW_MULTIPLE_INSTANCES").is_some()
    {
        builder
    } else {
        builder.plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            show(app, "main");
        }))
    };
    builder
        .plugin(tauri_plugin_dialog::init())
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, _shortcut, event| {
                    if event.state == ShortcutState::Pressed {
                        show(app, "main");
                    }
                })
                .build(),
        )
        .plugin(tauri_plugin_updater::Builder::new().build())
        .setup(|app| {
            let app_data_dir = app.path().app_data_dir()?;
            let database = initialize_database(&app_data_dir)?;
            #[cfg(debug_assertions)]
            supabase::configure_dev_cloud_from_env(&database).map_err(std::io::Error::other)?;
            automation_hooks::recover_interrupted_runs(&database).map_err(std::io::Error::other)?;
            cloud_sync::spawn_background_services(database.clone(), app.handle().clone());
            app.manage(database.clone());
            let main_window_shortcut = settings::main_window_shortcut(&database);
            let shortcuts_enabled = settings::shortcuts_enabled(&database);
            app.manage(MainWindowShortcut(Mutex::new(main_window_shortcut.clone())));
            app.manage(ShortcutsEnabled(AtomicBool::new(shortcuts_enabled)));
            if shortcuts_enabled {
                if let Err(error) = register_app_shortcuts(app.handle()) {
                    eprintln!("应用快捷键注册失败: {error}");
                }
            }
            #[cfg(target_os = "windows")]
            install_main_window_escape_handler(app.handle());
            let state = Arc::new(Mutex::new(HoverState {
                generation: 0,
                pending: false,
                shown: false,
                suppress_until: Instant::now(),
                tray_bounds: None,
                window_bounds: None,
            }));
            let _ = HOVER_STATE.set(Arc::clone(&state));
            let show_main = MenuItem::with_id(app, "show_main", "打开工作台", true, None::<&str>)?;
            let shortcuts_enabled_item = CheckMenuItem::with_id(
                app,
                "toggle_shortcuts",
                "启用快捷键",
                true,
                shortcuts_enabled,
                None::<&str>,
            )?;
            let timer_menu = TrayTimerMenu {
                start: MenuItem::with_id(app, "start_timer", "开始计时", true, None::<&str>)?,
                pause: MenuItem::with_id(app, "pause_timer", "暂停计时", false, None::<&str>)?,
                resume: MenuItem::with_id(app, "resume_timer", "继续计时", false, None::<&str>)?,
                stop: MenuItem::with_id(app, "stop_timer", "结束本段", false, None::<&str>)?,
            };
            let show_today = MenuItem::with_id(app, "show_today", "查看今日", true, None::<&str>)?;
            let check_update = MenuItem::with_id(
                app,
                "check_update",
                UPDATE_CHECK_MENU_LABEL,
                true,
                None::<&str>,
            )?;
            let quit = MenuItem::with_id(app, "quit", "退出", true, None::<&str>)?;
            let menu = Menu::with_items(
                app,
                &[
                    &show_main,
                    &shortcuts_enabled_item,
                    &timer_menu.start,
                    &timer_menu.pause,
                    &timer_menu.resume,
                    &timer_menu.stop,
                    &show_today,
                    &check_update,
                    &quit,
                ],
            )?;
            let default_tray_icon = app
                .default_window_icon()
                .cloned()
                .ok_or_else(|| std::io::Error::other("应用默认图标未配置"))?;
            let initial_timer = time_tracking::timer_state_for_storage(&database)
                .ok()
                .flatten();
            let initial_style = settings::tray_icon_style(&database);
            let initial_presentation = tray_presentation::TrayPresentation::from_timer(
                initial_timer.as_ref(),
                Some(&initial_style),
            );
            let tray_icon_image = initial_presentation
                .image()
                .unwrap_or_else(|| default_tray_icon.clone());
            let tray_icon = TrayIconBuilder::with_id("timegenie")
                .icon(tray_icon_image)
                .menu(&menu)
                .tooltip(&initial_presentation.tooltip)
                .show_menu_on_left_click(false)
                .on_menu_event({
                    let database = database.clone();
                    let check_update = check_update.clone();
                    move |app, event| {
                        suppress_hover();
                        hide(app, "hover");
                        match event.id().as_ref() {
                            "show_main" | "show_today" => show(app, "main"),
                            "toggle_shortcuts" => toggle_shortcuts_from_tray(app),
                            "check_update" => {
                                run_tray_update_check(app.clone(), check_update.clone())
                            }
                            "start_timer" => run_tray_timer_action(
                                app.clone(),
                                database.clone(),
                                TrayTimerAction::Start,
                            ),
                            "pause_timer" => run_tray_timer_action(
                                app.clone(),
                                database.clone(),
                                TrayTimerAction::Pause,
                            ),
                            "resume_timer" => run_tray_timer_action(
                                app.clone(),
                                database.clone(),
                                TrayTimerAction::Resume,
                            ),
                            "stop_timer" => run_tray_timer_action(
                                app.clone(),
                                database.clone(),
                                TrayTimerAction::Stop,
                            ),
                            "quit" => app.exit(0),
                            _ => {}
                        }
                    }
                })
                .on_tray_icon_event({
                    let state = Arc::clone(&state);
                    move |tray, event| match event {
                        TrayIconEvent::Click {
                            button: MouseButton::Left,
                            button_state: MouseButtonState::Up,
                            ..
                        } => {
                            cancel_hover(&state);
                            hide(tray.app_handle(), "hover");
                            show(tray.app_handle(), "main");
                        }
                        TrayIconEvent::Click {
                            button: MouseButton::Right,
                            ..
                        } => {
                            let _ = refresh_tray_presentation(
                                tray.app_handle(),
                                tray.app_handle().state::<Database>().inner(),
                            );
                            suppress_hover();
                            hide(tray.app_handle(), "hover");
                        }
                        TrayIconEvent::Enter { position, rect, .. } => {
                            schedule_hover(tray.app_handle().clone(), state.clone(), rect, position)
                        }
                        TrayIconEvent::Move { position, rect, .. } => {
                            schedule_hover(tray.app_handle().clone(), state.clone(), rect, position)
                        }
                        TrayIconEvent::Leave { .. } => cancel_pending_hover(&state),
                        _ => {}
                    }
                })
                .build(app)?;
            app.manage(AppTrayIcon {
                _icon: tray_icon,
                default_icon: default_tray_icon.to_owned(),
                timer_menu,
                shortcuts_enabled: shortcuts_enabled_item,
                last_presentation_key: Mutex::new(initial_presentation.cache_key()),
            });
            let _ = refresh_tray_presentation(app.handle(), &database);
            spawn_tray_presentation_refresh(app.handle().clone(), database.clone());
            retry_tray_registration(app.handle().clone());
            #[cfg(target_os = "windows")]
            native_tray::start_if_tauri_tray_missing(app.handle().clone());
            verify_tray_registered(app.handle().clone());
            show(app.handle(), "main");
            show_main_after_startup(app.handle().clone());
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            window_show,
            window_hide,
            window_close_main,
            window_start_dragging_main,
            window_minimize_main,
            window_toggle_maximize_main,
            window_is_main_maximized,
            window_open_main_overview,
            window_open_main_timer_task_selection,
            window_open_main_unassigned,
            window_hide_hover_after_keyboard_close,
            get_app_version,
            check_app_update,
            download_and_install_update,
            restart_app,
            database::database_status,
            data_protection::data_backup_export,
            data_protection::data_backup_preview,
            data_protection::data_backup_import,
            data_protection::data_backup_history_list,
            data_protection::data_backup_open,
            automation_hooks::automation_hook_list,
            automation_hooks::automation_hook_create,
            automation_hooks::automation_hook_update,
            automation_hooks::automation_hook_set_enabled,
            automation_hooks::automation_hook_reorder,
            automation_hooks::automation_hook_delete,
            automation_hooks::automation_hook_run_list,
            automation_hooks::automation_hook_run_get,
            automation_hooks::automation_hook_test,
            settings::settings_get,
            work_calendar::work_calendar_get_context,
            work_calendar::workbench_bootstrap_get,
            settings::settings_update,
            settings::integration_config_update,
            settings::integration_secret_set,
            settings::integration_secret_clear,
            supabase::storage_mode_get,
            cloud_sync::cloud_connection_wake,
            supabase::direct_cloud_release_metrics_get,
            supabase::direct_cloud_client_metric_record,
            supabase::storage_mode_set_local,
            supabase::storage_mode_set_cloud,
            supabase::cloud_read_cache_clear,
            supabase::direct_cloud_force_refresh_prepare,
            supabase::cloud_configure,
            supabase::cloud_project_probe,
            supabase::cloud_sign_in_password,
            supabase::cloud_sign_out,
            supabase::cloud_sign_out_all,
            supabase::cloud_session_get,
            supabase::cloud_workspace_bootstrap,
            supabase::cloud_device_register,
            supabase::cloud_device_list,
            supabase::cloud_device_revoke,
            supabase::cloud_operation_history_list,
            supabase::cloud_operation_history_detail,
            supabase::cloud_workspace_snapshot_create,
            supabase::cloud_workspace_snapshot_list,
            supabase::cloud_workspace_snapshot_set_protected,
            supabase::cloud_workspace_snapshot_delete,
            supabase::cloud_workspace_snapshot_preview,
            supabase::cloud_workspace_snapshot_settings_get,
            supabase::cloud_workspace_snapshot_settings_update,
            supabase::cloud_workspace_restore_prepare,
            supabase::cloud_workspace_restore_commit,
            supabase::cloud_workspace_restore_cancel,
            supabase::storage_migration_preview,
            supabase::storage_copy_stage_local_to_cloud,
            supabase::storage_copy_replace_cloud,
            supabase::storage_copy_export_cloud_begin,
            supabase::storage_copy_export_cloud_chunk,
            supabase::storage_copy_export_cloud_discard,
            supabase::storage_copy_replace_local,
            subjects::subject_list,
            subjects::subject_create,
            subjects::subject_rename,
            subject_work_schedules::subject_work_schedule_get,
            subject_work_schedules::subject_work_schedule_save,
            tasks::task_list,
            tasks::task_list_completed_page,
            tasks::task_daily_estimate_set,
            tasks::task_daily_estimate_batch_set,
            today_plans::task_day_plan_snapshot,
            today_plans::task_day_plan_set,
            today_plans::task_day_plan_batch_set,
            tasks::task_plan_batch_apply,
            tasks::task_recurring_estimate_set,
            tasks::task_create,
            tasks::task_create_positioned,
            tasks::task_create_quick,
            tasks::task_update,
            tasks::task_table_date_set,
            tasks::task_today_recurring_update,
            tasks::task_set_completed,
            tasks::task_delete_subtree,
            tasks::task_reorder_subtree,
            tasks::task_move,
            tasks::task_change_parent,
            tasks::task_duplicate_subtree,
            actual_time_adjustments::actual_adjustment_snapshot,
            actual_time_adjustments::actual_adjustment_batch_apply,
            actual_time_adjustments::actual_adjustment_delete,
            today_overview::today_work_overview_get,
            recurring::task_recurrence_save,
            recurring::task_recurrence_close,
            tasks::plan_import_preview,
            obsidian::obsidian_plan_import_preview,
            obsidian::obsidian_plan_import_confirm,
            daily_report_import::daily_report_import_preview,
            daily_report_import::daily_report_import_confirm,
            obsidian::obsidian_report_write_preview,
            obsidian::obsidian_report_write_execute,
            time_tracking::timer_get_state,
            time_tracking::timer_start,
            time_tracking::timer_transition,
            time_tracking::timer_pause,
            time_tracking::timer_resume,
            time_tracking::timer_stop,
            time_tracking::timer_recover,
            time_tracking::timer_takeover,
            time_tracking::time_entry_list,
            time_tracking::time_entry_history_list,
            time_tracking::time_entry_create_manual,
            time_tracking::time_entry_update,
            time_tracking::time_entry_update_disposition,
            time_tracking::time_allocation_replace,
            time_allocation_export::time_allocation_export_preview,
            time_allocation_export::time_allocation_export_execute,
            unassigned::unassigned_get_state,
            unassigned::unassigned_get_state_snapshot,
            unassigned::unassigned_get_session,
            unassigned::unassigned_resolve_work,
            unassigned::unassigned_resolve_break,
            unassigned::unassigned_discard,
            reports::report_list,
            reports::report_task_suggestions,
            reports::report_work_period_preview,
            reports::report_preview,
            reports::report_create,
            reports::report_update_scope,
            reports::report_save_content,
            reports::report_regenerate,
            reports::report_delete,
            reports::report_public_text,
            reports::report_template_get,
            reports::report_template_save,
            reports::report_template_list,
            reports::report_template_get_by_id,
            reports::report_template_create,
            reports::report_template_update,
            reports::report_template_duplicate,
            reports::report_template_set_default,
            reports::report_template_delete,
            reports::report_template_reorder,
            reports::report_template_placeholders,
            seatable::seatable_connection_test,
            seatable::seatable_task_sync_preview,
            seatable::seatable_task_sync_execute,
            seatable::seatable_sync_retry_failed,
            seatable::seatable_reimbursements_query
        ])
        .build(tauri::generate_context!())
        .expect("error while building TimeGenie")
        .run(|_app, _event| {
            #[cfg(target_os = "macos")]
            if let tauri::RunEvent::Reopen { .. } = _event {
                show(_app, "main");
            }
        });
}

fn initialize_database(app_data_dir: &std::path::Path) -> Result<Database, std::io::Error> {
    if cfg!(debug_assertions) {
        if let Some(dev_dir) = std::env::var_os("TG_DEV_DATA_DIR") {
            let dev_dir = std::path::PathBuf::from(dev_dir);
            return Database::initialize(&dev_dir).map_err(|error| {
                std::io::Error::other(format!(
                    "数据库初始化失败: 指定开发目录 {} 失败: {error}",
                    dev_dir.display()
                ))
            });
        }
    }
    if cfg!(debug_assertions) && std::env::var_os("TG_USE_APP_DATA_DIR").is_none() {
        let dev_dir = std::env::current_dir()
            .unwrap_or_else(|_| std::path::PathBuf::from("."))
            .join("target")
            .join("dev-data");
        return Database::initialize(&dev_dir).map_err(|error| {
            std::io::Error::other(format!(
                "数据库初始化失败: 开发目录 {} 失败: {error}",
                dev_dir.display()
            ))
        });
    }

    match Database::initialize(app_data_dir) {
        Ok(database) => Ok(database),
        Err(error) if cfg!(debug_assertions) => {
            let fallback_dir = std::env::current_dir()
                .unwrap_or_else(|_| std::path::PathBuf::from("."))
                .join("target")
                .join("dev-data");
            eprintln!(
                "数据库初始化失败，开发模式改用临时目录 {}。原错误: {error}",
                fallback_dir.display()
            );
            Database::initialize(&fallback_dir).map_err(|fallback_error| {
                std::io::Error::other(format!(
                    "数据库初始化失败: 默认目录 {} 失败: {error}; 开发临时目录 {} 也失败: {fallback_error}",
                    app_data_dir.display(),
                    fallback_dir.display()
                ))
            })
        }
        Err(error) => Err(std::io::Error::other(format!(
            "数据库初始化失败: 默认目录 {} 失败: {error}",
            app_data_dir.display()
        ))),
    }
}

#[tauri::command]
fn window_show(app: AppHandle, label: String) {
    show(&app, &label);
}

#[tauri::command]
fn window_hide(app: AppHandle, label: String) {
    hide(&app, &label);
}

#[tauri::command]
fn window_close_main(app: AppHandle) {
    hide(&app, "main");
}

#[tauri::command]
fn window_start_dragging_main(app: AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.start_dragging();
    }
}

#[tauri::command]
fn window_minimize_main(app: AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.minimize();
    }
}

#[tauri::command]
fn window_toggle_maximize_main(app: AppHandle) -> bool {
    let Some(window) = app.get_webview_window("main") else {
        return false;
    };
    if window.is_maximized().unwrap_or(false) {
        let _ = window.unmaximize();
    } else {
        let _ = window.maximize();
    }
    window.is_maximized().unwrap_or(false)
}

#[tauri::command]
fn window_is_main_maximized(app: AppHandle) -> bool {
    app.get_webview_window("main")
        .and_then(|window| window.is_maximized().ok())
        .unwrap_or(false)
}

#[tauri::command]
fn window_open_main_overview(app: AppHandle) {
    hide(&app, "hover");
    show(&app, "main");
}

#[tauri::command]
fn window_open_main_timer_task_selection(app: AppHandle) {
    hide(&app, "hover");
    show(&app, "main");
    let _ = app.emit("open-timer-task-selection", ());
}

#[tauri::command]
fn window_open_main_unassigned(app: AppHandle) {
    hide(&app, "hover");
    show(&app, "main");
    let _ = app.emit("open-unassigned-resolution", ());
}

#[tauri::command]
fn window_hide_hover_after_keyboard_close(app: AppHandle) {
    suppress_hover();
    hide(&app, "hover");
}

#[tauri::command]
fn get_app_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

#[tauri::command]
async fn check_app_update(app: AppHandle) -> Result<AppUpdateCheckResult, String> {
    let _permit = acquire_update_check_permit("已有更新检查正在进行，请稍后再试")?;
    check_app_update_impl(&app).await
}

#[tauri::command]
async fn download_and_install_update(app: AppHandle) -> Result<(), String> {
    let _permit = acquire_update_check_permit("已有更新任务正在进行，请稍后再试")?;
    download_and_install_update_impl(&app).await
}

#[tauri::command]
fn restart_app(app: AppHandle) {
    app.restart();
}

fn show_main_after_startup(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        for delay in [350, 850, 1_500, 2_400, 3_600] {
            tokio::time::sleep(Duration::from_millis(delay)).await;
            let app_for_show = app.clone();
            if let Err(error) = app.run_on_main_thread(move || show(&app_for_show, "main")) {
                eprintln!("调度主窗口显示失败: {error}");
            }
        }
    });
}

fn verify_tray_registered(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(Duration::from_millis(600)).await;
        if app.tray_by_id("timegenie").is_none() {
            eprintln!("托盘图标创建后无法从应用中取回");
        }
    });
}

fn retry_tray_registration(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        for delay in [300_u64, 1_000, 2_000, 4_000] {
            tokio::time::sleep(Duration::from_millis(delay)).await;
            let Some(tray) = app.tray_by_id("timegenie") else {
                eprintln!("托盘对象不存在，无法重新注册");
                continue;
            };
            match tray.set_visible(true) {
                Ok(()) => eprintln!("托盘图标重新注册请求已发送 ({delay}ms)"),
                Err(error) => eprintln!("托盘图标重新注册失败 ({delay}ms): {error}"),
            }
        }
    });
}

fn run_tray_update_check(app: AppHandle, menu_item: MenuItem<tauri::Wry>) {
    let _ = menu_item.set_enabled(false);
    let _ = menu_item.set_text("正在检查更新...");
    tauri::async_runtime::spawn(async move {
        show(&app, "main");
        let result = app.emit(TRAY_CHECK_UPDATE_EVENT, serde_json::json!({}));
        if let Err(error) = result {
            eprintln!("触发托盘检查更新失败: {error}");
        }
        set_update_menu_status(menu_item, UPDATE_CHECK_MENU_LABEL, true, false);
    });
}

fn set_update_menu_status(
    menu_item: MenuItem<tauri::Wry>,
    text: impl Into<String>,
    enabled: bool,
    reset_text_later: bool,
) {
    let _ = menu_item.set_enabled(enabled);
    let _ = menu_item.set_text(text.into());
    if reset_text_later {
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(Duration::from_secs(4)).await;
            let _ = menu_item.set_text(UPDATE_CHECK_MENU_LABEL);
        });
    }
}

fn acquire_update_check_permit(message: &str) -> Result<UpdateCheckPermit, String> {
    UPDATE_CHECK_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .map(|_| UpdateCheckPermit)
        .map_err(|_| message.to_string())
}

fn updater_runtime_config(app: &AppHandle) -> Result<UpdaterPluginRuntimeConfig, String> {
    let value = app
        .config()
        .plugins
        .0
        .get("updater")
        .cloned()
        .ok_or_else(|| "未找到 updater 配置".to_string())?;
    serde_json::from_value(value).map_err(|error| format!("解析 updater 配置失败: {error}"))
}

fn ensure_updater_is_configured(app: &AppHandle) -> Result<(), String> {
    let config = updater_runtime_config(app)?;
    let endpoints_ready = !config.endpoints.is_empty()
        && config.endpoints.iter().all(|endpoint| {
            let trimmed = endpoint.trim();
            !trimmed.is_empty()
                && trimmed != DEFAULT_UPDATER_ENDPOINT
                && !trimmed.contains("github.com/OWNER/REPO")
                && !trimmed.contains('<')
                && !trimmed.contains('>')
        });
    let pubkey_ready = {
        let trimmed = config.pubkey.trim();
        !trimmed.is_empty() && trimmed != DEFAULT_UPDATER_PUBKEY
    };
    if endpoints_ready && pubkey_ready {
        Ok(())
    } else {
        Err(
            "更新功能尚未完成发布配置，请先填写 GitHub/Gitee Releases 地址和 updater 公钥。"
                .to_string(),
        )
    }
}

async fn check_app_update_impl(app: &AppHandle) -> Result<AppUpdateCheckResult, String> {
    ensure_updater_is_configured(app)?;

    let current_version = app.package_info().version.to_string();
    let updater = app
        .updater_builder()
        .build()
        .map_err(|error| format!("初始化更新器失败: {error}"))?;
    let update = updater
        .check()
        .await
        .map_err(|error| format!("检查更新失败: {error}"))?;

    let update = update.map(|update| AppUpdateSummary {
        version: update.version,
        current_version: update.current_version,
        notes: update.body,
    });

    Ok(AppUpdateCheckResult {
        available: update.is_some(),
        current_version,
        update,
    })
}

fn emit_app_update_event(app: &AppHandle, payload: AppUpdateEventPayload) {
    if let Err(error) = app.emit(APP_UPDATE_EVENT, payload) {
        eprintln!("发送更新状态失败: {error}");
    }
}

async fn download_and_install_update_impl(app: &AppHandle) -> Result<(), String> {
    ensure_updater_is_configured(app)?;

    let updater = app
        .updater_builder()
        .build()
        .map_err(|error| format!("初始化更新器失败: {error}"))?;
    let update = updater
        .check()
        .await
        .map_err(|error| format!("检查更新失败: {error}"))?
        .ok_or_else(|| "当前已是最新版本，无需更新".to_string())?;

    let mut first_chunk = true;
    let mut downloaded_bytes = 0_u64;
    let app_handle = app.clone();

    update
        .download_and_install(
            move |chunk_length, content_length| {
                downloaded_bytes = downloaded_bytes.saturating_add(chunk_length as u64);
                if first_chunk {
                    first_chunk = false;
                    emit_app_update_event(
                        &app_handle,
                        AppUpdateEventPayload {
                            stage: "download_started".to_string(),
                            downloaded_bytes: Some(0),
                            chunk_length: None,
                            content_length,
                            message: Some("开始下载更新".to_string()),
                        },
                    );
                }
                emit_app_update_event(
                    &app_handle,
                    AppUpdateEventPayload {
                        stage: "download_progress".to_string(),
                        downloaded_bytes: Some(downloaded_bytes),
                        chunk_length: Some(chunk_length as u64),
                        content_length,
                        message: None,
                    },
                );
            },
            {
                let app_handle = app.clone();
                move || {
                    emit_app_update_event(
                        &app_handle,
                        AppUpdateEventPayload {
                            stage: "download_finished".to_string(),
                            downloaded_bytes: None,
                            chunk_length: None,
                            content_length: None,
                            message: Some("下载完成，正在安装更新".to_string()),
                        },
                    );
                }
            },
        )
        .await
        .map_err(|error| {
            emit_app_update_event(
                app,
                AppUpdateEventPayload {
                    stage: "failed".to_string(),
                    downloaded_bytes: None,
                    chunk_length: None,
                    content_length: None,
                    message: Some(format!("安装更新失败: {error}")),
                },
            );
            format!("安装更新失败: {error}")
        })?;

    emit_app_update_event(
        app,
        AppUpdateEventPayload {
            stage: "installed".to_string(),
            downloaded_bytes: None,
            chunk_length: None,
            content_length: None,
            message: Some("更新已安装完成".to_string()),
        },
    );

    Ok(())
}

fn spawn_tray_presentation_refresh(app: AppHandle, database: Database) {
    tauri::async_runtime::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_secs(2)).await;
            let _ = refresh_tray_presentation(&app, &database);
        }
    });
}

pub(crate) fn refresh_tray_presentation(
    app: &AppHandle,
    database: &Database,
) -> Result<(), String> {
    refresh_tray_presentation_with_timer_result(
        app,
        database,
        time_tracking::timer_state_for_storage(database),
    )
}

pub(crate) fn refresh_tray_presentation_with_timer(
    app: &AppHandle,
    database: &Database,
    timer: Option<time_tracking::TimeEntryDto>,
) -> Result<(), String> {
    refresh_tray_presentation_with_timer_result(app, database, Ok(timer))
}

fn refresh_tray_presentation_with_timer_result(
    app: &AppHandle,
    database: &Database,
    timer_result: Result<Option<time_tracking::TimeEntryDto>, String>,
) -> Result<(), String> {
    let style = settings::tray_icon_style(database);
    let presentation =
        tray_presentation::TrayPresentation::from_timer_result(timer_result.clone(), Some(&style))?;
    let timer = timer_result?;
    let Some(managed) = app.try_state::<AppTrayIcon>() else {
        #[cfg(target_os = "windows")]
        native_tray::update_presentation(&presentation);
        return Ok(());
    };

    let _ = managed.timer_menu.start.set_enabled(timer.is_none());
    let _ = managed.timer_menu.pause.set_enabled(presentation.running);
    let _ = managed.timer_menu.resume.set_enabled(presentation.paused);
    let _ = managed
        .timer_menu
        .stop
        .set_enabled(presentation.running || presentation.paused);

    let key = presentation.cache_key();
    let mut last_key = managed
        .last_presentation_key
        .lock()
        .map_err(|_| "托盘展示缓存已损坏".to_string())?;
    if *last_key != key {
        let tray = app
            .tray_by_id("timegenie")
            .ok_or_else(|| "托盘对象不存在".to_string())?;
        let icon = presentation
            .image()
            .unwrap_or_else(|| managed.default_icon.clone());
        tray.set_icon(Some(icon))
            .map_err(|error| format!("更新托盘图标失败: {error}"))?;
        tray.set_tooltip(Some(&presentation.tooltip))
            .map_err(|error| format!("更新托盘提示失败: {error}"))?;
        *last_key = key;
    }
    drop(last_key);
    #[cfg(target_os = "windows")]
    native_tray::update_presentation(&presentation);

    Ok(())
}

fn run_tray_timer_action(app: AppHandle, database: Database, action: TrayTimerAction) {
    tauri::async_runtime::spawn_blocking(move || {
        let result = execute_tray_timer_action(&database, action);
        match result {
            Ok(timer) => {
                let _ = refresh_tray_presentation(&app, &database);
                if matches!(action, TrayTimerAction::Stop) {
                    show(&app, "main");
                }
                let timer_stopped_entry_id = matches!(action, TrayTimerAction::Stop)
                    .then(|| timer.get("id").and_then(serde_json::Value::as_str))
                    .flatten()
                    .map(str::to_string);
                let _ = app.emit("timer-state-changed", timer);
                let _ = app.emit(
                    "work-data-changed",
                    serde_json::json!({
                        "revision": 0,
                        "domains": ["tasks", "time", "unassigned"],
                        "source": "tray",
                        "timerStoppedEntryId": timer_stopped_entry_id
                    }),
                );
            }
            Err(error) => {
                let _ = app.emit("tray-action-error", error);
            }
        }
    });
}

#[cfg(target_os = "windows")]
fn run_native_tray_timer_action(app: &AppHandle, action: TrayTimerAction) {
    let app = app.clone();
    let database = app.state::<Database>().inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        match execute_tray_timer_action(&database, action) {
            Ok(timer) => {
                let _ = refresh_tray_presentation(&app, &database);
                if matches!(action, TrayTimerAction::Stop) {
                    show(&app, "main");
                }
                let timer_stopped_entry_id = matches!(action, TrayTimerAction::Stop)
                    .then(|| timer.get("id").and_then(serde_json::Value::as_str))
                    .flatten()
                    .map(str::to_string);
                let _ = app.emit("timer-state-changed", timer);
                let _ = app.emit(
                    "work-data-changed",
                    serde_json::json!({
                        "revision": 0,
                        "domains": ["tasks", "time", "unassigned"],
                        "source": "native-tray",
                        "timerStoppedEntryId": timer_stopped_entry_id
                    }),
                );
            }
            Err(error) => {
                let _ = app.emit("tray-action-error", error);
            }
        }
    });
}

fn execute_tray_timer_action(
    database: &Database,
    action: TrayTimerAction,
) -> Result<serde_json::Value, String> {
    let current = time_tracking::timer_state_for_storage(database)?;
    let result = match action {
        TrayTimerAction::Start => time_tracking::timer_start_for_storage(
            database,
            time_tracking::TimerStartRequest {
                task_id: None,
                note: None,
                client_request_id: Uuid::now_v7().to_string(),
            },
        )?,
        TrayTimerAction::Pause => {
            let entry =
                current.ok_or_else(|| "TIMER_NOT_RUNNING: 当前没有正在运行的计时".to_string())?;
            time_tracking::timer_pause_for_storage(
                database,
                time_tracking::TimerVersionRequest {
                    entry_id: entry.id,
                    expected_version: entry.version,
                },
            )?
        }
        TrayTimerAction::Resume => {
            let entry =
                current.ok_or_else(|| "TIMER_NOT_PAUSED: 当前没有已暂停的计时".to_string())?;
            time_tracking::timer_resume_for_storage(
                database,
                time_tracking::TimerResumeRequest {
                    entry_id: entry.id,
                    expected_version: entry.version,
                    operation_id: Uuid::now_v7().to_string(),
                },
            )?
        }
        TrayTimerAction::Stop => {
            let entry =
                current.ok_or_else(|| "TIMER_NOT_RUNNING: 当前没有可结束的计时".to_string())?;
            time_tracking::timer_stop_for_storage(
                database,
                time_tracking::TimerStopRequest {
                    entry_id: entry.id,
                    expected_version: entry.version,
                    create_default_allocation: false,
                },
            )?
            .current_entry
        }
    };
    serde_json::to_value(result).map_err(|error| error.to_string())
}

fn show(app: &AppHandle, label: &str) {
    if let Some(window) = app.get_webview_window(label) {
        if let Err(error) = window.unminimize() {
            eprintln!("窗口 {label} 取消最小化失败: {error}");
        }
        if let Err(error) = window.show() {
            eprintln!("窗口 {label} 显示失败: {error}");
        }
        if label == "main" {
            force_show_main_window(&window);
            if let Err(error) = window.set_focus() {
                eprintln!("窗口 {label} 聚焦失败: {error}");
            }
        }
    } else {
        eprintln!("窗口 {label} 不存在，无法显示");
    }
}

pub(crate) fn current_main_window_shortcut(app: &AppHandle) -> String {
    app.state::<MainWindowShortcut>()
        .0
        .lock()
        .map(|shortcut| shortcut.clone())
        .unwrap_or_else(|_| "Alt+T".to_string())
}

pub(crate) fn current_shortcuts_enabled(app: &AppHandle) -> bool {
    app.state::<ShortcutsEnabled>().0.load(Ordering::Acquire)
}

fn sync_shortcuts_ui(app: &AppHandle) {
    let shortcut = current_main_window_shortcut(app);
    let enabled = current_shortcuts_enabled(app);
    if let Some(tray) = app.try_state::<AppTrayIcon>() {
        let _ = tray.shortcuts_enabled.set_checked(enabled);
    }
    let _ = app.emit(
        SHORTCUTS_CHANGED_EVENT,
        serde_json::json!({ "enabled": enabled, "mainWindowShortcut": shortcut }),
    );
}

fn toggle_shortcuts_from_tray(app: &AppHandle) {
    let previous = current_shortcuts_enabled(app);
    let enabled = !previous;
    if let Err(error) = set_shortcuts_enabled(app, enabled) {
        eprintln!("切换应用快捷键失败: {error}");
        sync_shortcuts_ui(app);
        return;
    }
    let database = app.state::<Database>();
    if let Err(error) = settings::update_setting(
        database.inner(),
        settings::SettingsUpdate {
            scope: settings::SettingsScope::Device,
            key: "shortcuts_enabled".to_string(),
            value: serde_json::json!(enabled),
        },
    ) {
        let _ = set_shortcuts_enabled(app, previous);
        eprintln!("保存应用快捷键启用状态失败: {error}");
    }
    sync_shortcuts_ui(app);
}

fn register_app_shortcuts(app: &AppHandle) -> Result<(), String> {
    let shortcut = current_main_window_shortcut(app);
    app.global_shortcut()
        .register(shortcut.as_str())
        .map_err(|error| format!("快捷键 {shortcut} 无效或已被占用: {error}"))
}

fn unregister_app_shortcuts(app: &AppHandle) -> Result<(), String> {
    let shortcut = current_main_window_shortcut(app);
    app.global_shortcut()
        .unregister(shortcut.as_str())
        .map_err(|error| format!("停用快捷键 {shortcut} 失败: {error}"))
}

fn is_escape_shortcut(shortcut: &Shortcut) -> bool {
    shortcut.matches(Modifiers::empty(), Code::Escape)
}

#[cfg(target_os = "windows")]
fn install_main_window_escape_handler(app: &AppHandle) {
    let Some(window) = app.get_webview_window("main") else {
        eprintln!("主窗口 Esc 处理器安装失败: 找不到主窗口");
        return;
    };
    let Ok(hwnd) = window.hwnd() else {
        eprintln!("主窗口 Esc 处理器安装失败: 无法获取主窗口句柄");
        return;
    };
    MAIN_WINDOW_HWND.store(hwnd.0 as isize, Ordering::Release);
    if let Err(error) = std::thread::Builder::new()
        .name("main-window-escape".to_string())
        .spawn(run_main_window_escape_hook)
    {
        eprintln!("主窗口 Esc 处理线程启动失败: {error}");
    }
}

#[cfg(target_os = "windows")]
fn run_main_window_escape_hook() {
    unsafe {
        let hook = SetWindowsHookExW(
            WH_KEYBOARD_LL,
            Some(main_window_escape_hook),
            std::ptr::null_mut(),
            0,
        );
        if hook.is_null() {
            eprintln!(
                "主窗口 Esc 处理器安装失败: {}",
                std::io::Error::last_os_error()
            );
            return;
        }
        let mut message: MSG = std::mem::zeroed();
        while GetMessageW(&mut message, std::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        UnhookWindowsHookEx(hook);
    }
}

#[cfg(target_os = "windows")]
unsafe extern "system" fn main_window_escape_hook(
    code: i32,
    wparam: usize,
    lparam: isize,
) -> isize {
    if code >= 0 && (wparam as u32 == WM_KEYDOWN || wparam as u32 == WM_SYSKEYDOWN) {
        let keyboard = unsafe { &*(lparam as *const KBDLLHOOKSTRUCT) };
        let main_hwnd = MAIN_WINDOW_HWND.load(Ordering::Acquire) as HWND;
        if keyboard.vkCode == 0x1B && !main_hwnd.is_null() {
            let foreground = unsafe { GetForegroundWindow() };
            let foreground_root = unsafe { GetAncestor(foreground, GA_ROOT) };
            if foreground_root == main_hwnd && unsafe { IsWindowVisible(main_hwnd) } != 0 {
                unsafe { ShowWindowAsync(main_hwnd, SW_HIDE) };
                return 1;
            }
        }
    }
    unsafe { CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam) }
}

pub(crate) fn set_main_window_shortcut(app: &AppHandle, shortcut: &str) -> Result<(), String> {
    let shortcut = shortcut.trim();
    if shortcut.is_empty() {
        return Err("打开主窗口快捷键不能为空".to_string());
    }
    if shortcut
        .parse::<Shortcut>()
        .is_ok_and(|shortcut| is_escape_shortcut(&shortcut))
    {
        return Err("Esc 固定用于关闭主窗口，不能设为打开快捷键".to_string());
    }
    let current = current_main_window_shortcut(app);
    if current.eq_ignore_ascii_case(shortcut) {
        sync_shortcuts_ui(app);
        return Ok(());
    }
    if current_shortcuts_enabled(app) {
        let manager = app.global_shortcut();
        let _ = manager.unregister(current.as_str());
        if let Err(error) = manager.register(shortcut) {
            let _ = manager.register(current.as_str());
            return Err(format!("快捷键 {shortcut} 无效或已被占用: {error}"));
        }
    }
    *app.state::<MainWindowShortcut>()
        .0
        .lock()
        .map_err(|_| "快捷键状态不可用".to_string())? = shortcut.to_string();
    sync_shortcuts_ui(app);
    Ok(())
}

pub(crate) fn set_shortcuts_enabled(app: &AppHandle, enabled: bool) -> Result<(), String> {
    let state = app.state::<ShortcutsEnabled>();
    let previous = state.0.load(Ordering::Acquire);
    if previous == enabled {
        sync_shortcuts_ui(app);
        return Ok(());
    }
    if enabled {
        register_app_shortcuts(app)?;
    } else {
        unregister_app_shortcuts(app)?;
    }
    state.0.store(enabled, Ordering::Release);
    sync_shortcuts_ui(app);
    Ok(())
}

#[cfg(target_os = "windows")]
fn force_show_main_window(_: &tauri::WebviewWindow) -> bool {
    struct MainWindowSearch {
        process_id: u32,
        hwnd: HWND,
        area: i64,
    }

    unsafe extern "system" fn collect_window(window: HWND, data: isize) -> i32 {
        let context = &mut *(data as *mut MainWindowSearch);
        let mut owner_process_id = 0_u32;
        GetWindowThreadProcessId(window, &mut owner_process_id);
        if owner_process_id != context.process_id {
            return 1;
        }

        let mut rect = RECT::default();
        if GetWindowRect(window, &mut rect) == 0 {
            return 1;
        }

        let width = i64::from(rect.right - rect.left);
        let height = i64::from(rect.bottom - rect.top);
        let area = width * height;
        if width > 300 && height > 300 && area > context.area {
            context.hwnd = window;
            context.area = area;
        }
        1
    }

    let mut context = MainWindowSearch {
        process_id: std::process::id(),
        hwnd: std::ptr::null_mut(),
        area: 0,
    };
    unsafe {
        EnumWindows(Some(collect_window), &mut context as *mut _ as isize);
        if !context.hwnd.is_null() {
            ShowWindow(context.hwnd, SW_RESTORE);
            SetForegroundWindow(context.hwnd);
            return true;
        }
    }
    false
}

#[cfg(not(target_os = "windows"))]
fn force_show_main_window(_: &tauri::WebviewWindow) -> bool {
    true
}

fn hide(app: &AppHandle, label: &str) {
    if label == "hover" {
        mark_hover_hidden();
    }
    if let Some(window) = app.get_webview_window(label) {
        let _ = window.hide();
    }
}

fn cancel_pending_hover(state: &Arc<Mutex<HoverState>>) {
    if let Ok(mut state) = state.lock() {
        if state.pending {
            state.generation = state.generation.wrapping_add(1);
            state.pending = false;
        }
    }
}

fn cancel_hover(state: &Arc<Mutex<HoverState>>) {
    if let Ok(mut state) = state.lock() {
        state.generation = state.generation.wrapping_add(1);
        state.pending = false;
        state.shown = false;
        state.tray_bounds = None;
        state.window_bounds = None;
    }
}

fn mark_hover_hidden() {
    if let Some(state) = HOVER_STATE.get() {
        cancel_hover(state);
    }
}

fn suppress_hover() {
    if let Some(state) = HOVER_STATE.get() {
        if let Ok(mut state) = state.lock() {
            state.generation = state.generation.wrapping_add(1);
            state.pending = false;
            state.shown = false;
            state.tray_bounds = None;
            state.window_bounds = None;
            state.suppress_until = Instant::now() + TRAY_MENU_SUPPRESS;
        }
    }
}

fn set_hover_window_bounds(
    window: &tauri::WebviewWindow,
    bounds: PhysicalBounds,
    _scale_factor: f64,
) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let hwnd = window.hwnd().map_err(|error| error.to_string())?;
        let succeeded = unsafe {
            SetWindowPos(
                hwnd.0 as HWND,
                std::ptr::null_mut(),
                bounds.x,
                bounds.y,
                bounds.width as i32,
                bounds.height as i32,
                SWP_NOACTIVATE | SWP_NOZORDER,
            )
        };
        if succeeded == 0 {
            return Err(std::io::Error::last_os_error().to_string());
        }
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        window
            .set_size(tauri::LogicalSize::new(
                f64::from(bounds.width) / _scale_factor,
                f64::from(bounds.height) / _scale_factor,
            ))
            .map_err(|error| error.to_string())?;
        window
            .set_position(tauri::LogicalPosition::new(
                f64::from(bounds.x) / _scale_factor,
                f64::from(bounds.y) / _scale_factor,
            ))
            .map_err(|error| error.to_string())
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        window
            .set_size(tauri::PhysicalSize::new(bounds.width, bounds.height))
            .map_err(|error| error.to_string())?;
        window
            .set_position(PhysicalPosition::new(bounds.x, bounds.y))
            .map_err(|error| error.to_string())
    }
}

fn schedule_hover(
    app: AppHandle,
    state: Arc<Mutex<HoverState>>,
    rect: Rect,
    fallback: PhysicalPosition<f64>,
) {
    #[cfg(target_os = "macos")]
    let (rect, fallback) = normalize_macos_tray_coordinates(&app, rect, fallback);
    let generation = {
        let Ok(mut state) = state.lock() else {
            return;
        };
        if Instant::now() < state.suppress_until || state.pending || state.shown {
            return;
        }
        state.generation = state.generation.wrapping_add(1);
        state.pending = true;
        state.generation
    };
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(HOVER_SHOW_DELAY).await;
        let Some(window) = app.get_webview_window("hover") else {
            cancel_pending_hover(&state);
            return;
        };
        #[cfg(not(target_os = "macos"))]
        let monitor = window
            .monitor_from_point(fallback.x, fallback.y)
            .ok()
            .flatten()
            .or_else(|| window.primary_monitor().ok().flatten());
        #[cfg(target_os = "macos")]
        let monitor = app.available_monitors().ok().and_then(|monitors| {
            let point = objc2_app_kit::NSEvent::mouseLocation();
            let primary = app.primary_monitor().ok().flatten()?;
            let y = f64::from(primary.size().height) / primary.scale_factor() - point.y;
            monitors.into_iter().find(|monitor| {
                let scale = monitor.scale_factor();
                let left = f64::from(monitor.position().x) / scale;
                let top = f64::from(monitor.position().y) / scale;
                point.x >= left
                    && y >= top
                    && point.x < left + f64::from(monitor.size().width) / scale
                    && y < top + f64::from(monitor.size().height) / scale
            })
        });
        let tray_scale_factor = monitor
            .as_ref()
            .map(|monitor| monitor.scale_factor())
            .unwrap_or(window.scale_factor().unwrap_or(1.0));
        let anchor = rect.position.to_physical::<i32>(1.0);
        let anchor_size = rect.size.to_physical::<u32>(1.0);
        let tray_bounds = if anchor_size.width > 0 && anchor_size.height > 0 {
            PhysicalBounds {
                x: anchor.x,
                y: anchor.y,
                width: anchor_size.width,
                height: anchor_size.height,
            }
        } else {
            PhysicalBounds {
                x: fallback.x as i32 - 16,
                y: fallback.y as i32 - 16,
                width: 32,
                height: 32,
            }
        };

        if cursor_position(&app).is_some_and(|position| !tray_bounds.contains(position)) {
            cancel_pending_hover(&state);
            return;
        }

        let window_size = tauri::PhysicalSize::new(
            (HOVER_WINDOW_LOGICAL_WIDTH * tray_scale_factor).round() as u32,
            (HOVER_WINDOW_LOGICAL_HEIGHT * tray_scale_factor).round() as u32,
        );
        let window_position = monitor
            .map(|monitor| {
                let work_area = monitor.work_area();
                let work_bounds = PhysicalBounds {
                    x: work_area.position.x,
                    y: work_area.position.y,
                    width: work_area.size.width,
                    height: work_area.size.height,
                };
                hover_window_position(tray_bounds, window_size, work_bounds)
            })
            .unwrap_or_else(|| {
                PhysicalPosition::new(
                    tray_bounds.x - window_size.width as i32,
                    tray_bounds.y - window_size.height as i32 - HOVER_WINDOW_GAP,
                )
            });
        let window_bounds = PhysicalBounds {
            x: window_position.x,
            y: window_position.y,
            width: window_size.width,
            height: window_size.height,
        };
        if let Err(error) = set_hover_window_bounds(&window, window_bounds, tray_scale_factor) {
            #[cfg(debug_assertions)]
            eprintln!("取消托盘面板显示：设置窗口边界失败：{error}");
            cancel_pending_hover(&state);
            return;
        }

        let should_show = state
            .lock()
            .map(|state| state.generation == generation && state.pending)
            .unwrap_or(false);
        if !should_show {
            return;
        }

        let show_succeeded = window.show().is_ok();
        let keep_visible = state
            .lock()
            .map(|mut state| {
                let valid = state.generation == generation && state.pending;
                if valid {
                    state.pending = false;
                    state.shown = show_succeeded;
                    state.tray_bounds = show_succeeded.then_some(tray_bounds);
                    state.window_bounds = show_succeeded.then_some(window_bounds);
                }
                valid && show_succeeded
            })
            .unwrap_or(false);
        if !keep_visible {
            let _ = window.hide();
            return;
        }
        #[cfg(target_os = "macos")]
        if let Err(error) = window.set_focus() {
            eprintln!("托盘面板聚焦失败: {error}");
        }
        let _ = app.emit("tray-hover-shown", ());
        monitor_hover_position(app, state, generation);
    });
}

fn monitor_hover_position(app: AppHandle, state: Arc<Mutex<HoverState>>, generation: u64) {
    tauri::async_runtime::spawn(async move {
        let mut generation = generation;
        let mut outside_since = None;
        let mut previous_buttons = pointer_button_state();
        let Some(window) = app.get_webview_window("hover") else {
            mark_hover_hidden();
            return;
        };
        loop {
            let snapshot = state
                .lock()
                .map(|state| {
                    (
                        state.generation == generation && state.shown,
                        state.tray_bounds,
                        state.window_bounds,
                    )
                })
                .unwrap_or((false, None, None));
            if !snapshot.0 {
                return;
            }

            let Some(cursor_position) = cursor_position(&app) else {
                outside_since = None;
                previous_buttons = pointer_button_state();
                tokio::time::sleep(HOVER_POSITION_CHECK_INTERVAL).await;
                continue;
            };
            let current_buttons = pointer_button_state();
            let pointer_was_pressed = current_buttons.pressed_after(previous_buttons);
            previous_buttons = current_buttons;
            let pointer_is_inside =
                pointer_inside_hover_regions(cursor_position, snapshot.1, snapshot.2);

            if pointer_is_inside {
                outside_since = None;
                tokio::time::sleep(HOVER_POSITION_CHECK_INTERVAL).await;
                continue;
            }

            let started_at = outside_since.get_or_insert_with(Instant::now);
            let remaining = HOVER_HIDE_DELAY.saturating_sub(started_at.elapsed());
            if !pointer_was_pressed && !remaining.is_zero() {
                tokio::time::sleep(remaining.min(HOVER_POSITION_CHECK_INTERVAL)).await;
                continue;
            }

            let hide_generation = state
                .lock()
                .map(|mut state| {
                    if state.generation != generation || !state.shown {
                        return None;
                    }
                    state.generation = state.generation.wrapping_add(1);
                    state.shown = false;
                    Some(state.generation)
                })
                .unwrap_or(None);
            let Some(next_generation) = hide_generation else {
                return;
            };
            if window.hide().is_ok() {
                if let Ok(mut hidden) = state.lock() {
                    if hidden.generation == next_generation && !hidden.shown {
                        hidden.tray_bounds = None;
                        hidden.window_bounds = None;
                    }
                }
                return;
            }

            let restored = state
                .lock()
                .map(|mut state| {
                    if state.generation != next_generation || state.pending {
                        return false;
                    }
                    state.shown = true;
                    true
                })
                .unwrap_or(false);
            if !restored {
                return;
            }
            generation = next_generation;
            outside_since = Some(Instant::now() - HOVER_HIDE_DELAY);
            tokio::time::sleep(HOVER_POSITION_CHECK_INTERVAL).await;
        }
    });
}

#[cfg(target_os = "windows")]
fn cursor_position(_: &AppHandle) -> Option<PhysicalPosition<i32>> {
    let mut point = POINT { x: 0, y: 0 };
    if unsafe { GetCursorPos(&mut point) } == 0 {
        return None;
    }
    Some(PhysicalPosition::new(point.x, point.y))
}

#[cfg(target_os = "windows")]
fn pointer_button_state() -> PointerButtonState {
    fn is_pressed(key: u16) -> bool {
        (unsafe { GetAsyncKeyState(i32::from(key)) }) < 0
    }

    PointerButtonState {
        left: is_pressed(VK_LBUTTON),
        middle: is_pressed(VK_MBUTTON),
        right: is_pressed(VK_RBUTTON),
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
fn cursor_position(app: &AppHandle) -> Option<PhysicalPosition<i32>> {
    app.cursor_position().ok().map(|position| position.cast())
}

#[cfg(target_os = "macos")]
fn cursor_position(app: &AppHandle) -> Option<PhysicalPosition<i32>> {
    let primary = app.primary_monitor().ok().flatten()?;
    let point = objc2_app_kit::NSEvent::mouseLocation();
    let x = point.x;
    let y = f64::from(primary.size().height) / primary.scale_factor() - point.y;
    let monitor = app.available_monitors().ok()?.into_iter().find(|monitor| {
        let scale = monitor.scale_factor();
        let left = f64::from(monitor.position().x) / scale;
        let top = f64::from(monitor.position().y) / scale;
        x >= left
            && y >= top
            && x < left + f64::from(monitor.size().width) / scale
            && y < top + f64::from(monitor.size().height) / scale
    })?;
    let scale = monitor.scale_factor();
    Some(PhysicalPosition::new(
        (x * scale).round() as i32,
        (y * scale).round() as i32,
    ))
}

#[cfg(target_os = "macos")]
fn normalize_macos_tray_coordinates(
    app: &AppHandle,
    rect: Rect,
    fallback: PhysicalPosition<f64>,
) -> (Rect, PhysicalPosition<f64>) {
    // tray-icon 0.24 flips AppKit Y using the primary display's pixel height.
    // Recover the event's screen scale from its mouse position, then correct
    // the shared Y offset without changing the tray's actual size or X.
    let Some(primary) = app.primary_monitor().ok().flatten() else {
        return (rect, fallback);
    };
    let primary_height = f64::from(primary.size().height) / primary.scale_factor();
    let point = objc2_app_kit::NSEvent::mouseLocation();
    // CGDisplayPixelsHigh is the height used by tray-icon. Obtain it directly
    // rather than assuming it equals the monitor's logical height.
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGMainDisplayID() -> u32;
        fn CGDisplayPixelsHigh(display: u32) -> usize;
    }
    let event_height = unsafe { CGDisplayPixelsHigh(CGMainDisplayID()) } as f64;
    let scale = app
        .available_monitors()
        .ok()
        .and_then(|monitors| {
            monitors
                .into_iter()
                .map(|monitor| monitor.scale_factor())
                .min_by(|a, b| {
                    let error = |scale: f64| {
                        (fallback.x / scale - point.x)
                            .hypot(event_height - fallback.y / scale - point.y)
                    };
                    error(*a).total_cmp(&error(*b))
                })
        })
        .unwrap_or(primary.scale_factor());
    let offset = (event_height - primary_height) * scale;
    let position = rect.position.to_physical::<f64>(1.0);
    (
        Rect {
            position: PhysicalPosition::new(position.x, position.y - offset).into(),
            size: rect.size,
        },
        PhysicalPosition::new(fallback.x, fallback.y - offset),
    )
}

#[cfg(target_os = "macos")]
fn pointer_button_state() -> PointerButtonState {
    let pressed = objc2_app_kit::NSEvent::pressedMouseButtons();
    PointerButtonState {
        left: pressed & 1 != 0,
        right: pressed & 2 != 0,
        middle: pressed & 4 != 0,
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
fn pointer_button_state() -> PointerButtonState {
    PointerButtonState::default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::settings::{self, SettingsScope, SettingsUpdate};
    use serde_json::json;

    #[test]
    fn physical_bounds_use_exclusive_bottom_and_right_edges() {
        let bounds = PhysicalBounds {
            x: 10,
            y: 20,
            width: 30,
            height: 40,
        };
        assert!(bounds.contains(PhysicalPosition::new(10, 20)));
        assert!(bounds.contains(PhysicalPosition::new(39, 59)));
        assert!(!bounds.contains(PhysicalPosition::new(40, 59)));
        assert!(!bounds.contains(PhysicalPosition::new(39, 60)));
    }

    #[test]
    fn hover_window_is_placed_above_bottom_right_tray() {
        let position = hover_window_position(
            PhysicalBounds {
                x: 1880,
                y: 1040,
                width: 24,
                height: 24,
            },
            tauri::PhysicalSize::new(420, 360),
            PhysicalBounds {
                x: 0,
                y: 0,
                width: 1920,
                height: 1040,
            },
        );
        assert_eq!(position, PhysicalPosition::new(1500, 672));
    }

    #[test]
    fn hover_window_stays_inside_negative_coordinate_monitor() {
        let work_area = PhysicalBounds {
            x: -1920,
            y: 0,
            width: 1920,
            height: 1040,
        };
        let position = hover_window_position(
            PhysicalBounds {
                x: -40,
                y: 1040,
                width: 24,
                height: 24,
            },
            tauri::PhysicalSize::new(420, 360),
            work_area,
        );
        assert!(bounds_contain_window(
            work_area,
            i64::from(position.x),
            i64::from(position.y),
            420,
            360,
        ));
    }

    #[test]
    fn hover_window_interaction_uses_tray_and_fixed_window_bounds() {
        let tray = PhysicalBounds {
            x: 1880,
            y: 1040,
            width: 24,
            height: 24,
        };
        let window = PhysicalBounds {
            x: 1500,
            y: 672,
            width: 420,
            height: 360,
        };
        assert!(pointer_inside_hover_regions(
            PhysicalPosition::new(1600, 700),
            Some(tray),
            Some(window)
        ));
        assert!(pointer_inside_hover_regions(
            PhysicalPosition::new(1885, 1045),
            Some(tray),
            Some(window)
        ));
        assert!(!pointer_inside_hover_regions(
            PhysicalPosition::new(900, 400),
            Some(tray),
            Some(window)
        ));
    }

    #[test]
    fn tray_timer_actions_cover_the_full_local_timer_lifecycle() {
        let directory = tempfile::tempdir().unwrap();
        let database =
            Database::initialize_at(directory.path().join("tray-timer.sqlite3")).unwrap();

        let started = execute_tray_timer_action(&database, TrayTimerAction::Start).unwrap();
        assert_eq!(started["state"], "running");
        let running = tray_presentation::TrayPresentation::from_timer(
            time_tracking::get_timer_state(&database).unwrap().as_ref(),
            Some("status-orb"),
        );
        assert_eq!(running.state, tray_presentation::TrayTimerState::Running);

        let paused = execute_tray_timer_action(&database, TrayTimerAction::Pause).unwrap();
        assert_eq!(paused["state"], "paused");
        let paused_presentation = tray_presentation::TrayPresentation::from_timer(
            time_tracking::get_timer_state(&database).unwrap().as_ref(),
            Some("status-orb"),
        );
        assert_eq!(
            paused_presentation.state,
            tray_presentation::TrayTimerState::Paused
        );

        let resumed = execute_tray_timer_action(&database, TrayTimerAction::Resume).unwrap();
        assert_eq!(resumed["state"], "running");

        let stopped = execute_tray_timer_action(&database, TrayTimerAction::Stop).unwrap();
        assert_eq!(stopped["state"], "ended");
        assert_eq!(stopped["allocatedMinutes"], 0);
        assert!(time_tracking::get_timer_state(&database).unwrap().is_none());
        let idle = tray_presentation::TrayPresentation::from_timer(None, Some("status-orb"));
        assert_eq!(idle.state, tray_presentation::TrayTimerState::Idle);
    }

    #[test]
    fn cloud_tray_timer_actions_never_write_local_business_tables() {
        let directory = tempfile::tempdir().unwrap();
        let database =
            Database::initialize_at(directory.path().join("cloud-tray-timer.sqlite3")).unwrap();
        let cloud_workspace_id = uuid::Uuid::now_v7().to_string();
        settings::update_setting(
            &database,
            SettingsUpdate {
                scope: SettingsScope::Device,
                key: "cloud_workspace_id".to_string(),
                value: json!(cloud_workspace_id.clone()),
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

        assert!(execute_tray_timer_action(&database, TrayTimerAction::Start).is_err());

        let connection = database.open().unwrap();
        let local_time_entries: i64 = connection
            .query_row("SELECT COUNT(*) FROM time_entries", [], |row| row.get(0))
            .unwrap();
        let legacy_tables: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_outbox'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(local_time_entries, 0);
        assert_eq!(legacy_tables, 0);
        assert!(cloud_workspace_id.parse::<uuid::Uuid>().is_ok());
    }
}
