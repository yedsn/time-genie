-- TimeGenie Supabase schema.
-- Run this file in a Supabase project with the anon key only in the desktop client.
-- The Supabase Data API/PostgREST exposed schemas must include `timegenie`.

create schema if not exists extensions;
create schema if not exists timegenie;
create extension if not exists pgcrypto with schema extensions;
alter extension pgcrypto set schema extensions;

create table if not exists timegenie.workspaces (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  name text not null default '我的工作台',
  timezone text not null default 'Asia/Shanghai',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  deleted_at timestamptz
);
create unique index if not exists uq_workspaces_owner_active
  on timegenie.workspaces(owner_user_id) where deleted_at is null;

create table if not exists timegenie.devices (
  id uuid primary key,
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  device_name text not null,
  platform text not null,
  app_version text not null,
  last_seen_at timestamptz not null default now(),
  authorized_at timestamptz not null default now(),
  reauthorized_at timestamptz,
  auth_session_id text,
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);
alter table timegenie.devices add column if not exists authorized_at timestamptz not null default now();
alter table timegenie.devices add column if not exists reauthorized_at timestamptz;
alter table timegenie.devices add column if not exists auth_session_id text;
create index if not exists idx_devices_workspace on timegenie.devices(workspace_id, revoked_at);

create table if not exists timegenie.tracking_leases (
  workspace_id uuid primary key references timegenie.workspaces(id) on delete cascade,
  holder_device_id uuid references timegenie.devices(id),
  lease_token uuid,
  expires_at timestamptz,
  updated_at timestamptz not null default now(),
  version bigint not null default 1
);

create table if not exists timegenie.workspace_changes (
  change_seq bigint generated always as identity primary key,
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  entity_type text not null,
  entity_id text not null,
  operation text not null check (operation in ('insert', 'update', 'delete')),
  entity_version bigint not null,
  changed_by_device_id uuid references timegenie.devices(id),
  changed_at timestamptz not null default now()
);
alter table timegenie.workspace_changes alter column entity_id type text using entity_id::text;
create index if not exists idx_workspace_changes_pull on timegenie.workspace_changes(workspace_id, change_seq);

create table if not exists timegenie.processed_operations (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  operation_id uuid not null,
  device_id uuid not null references timegenie.devices(id),
  operation_type text not null,
  request_hash text,
  result_json jsonb not null,
  processed_at timestamptz not null default now(),
  primary key (workspace_id, operation_id)
);
alter table timegenie.processed_operations add column if not exists request_hash text;

create table if not exists timegenie.subjects (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  name text not null check (length(trim(name)) > 0),
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  created_by_device_id uuid references timegenie.devices(id),
  updated_by_device_id uuid references timegenie.devices(id),
  deleted_at timestamptz
);
create unique index if not exists uq_subjects_active_name on timegenie.subjects(workspace_id, lower(name)) where deleted_at is null;

create table if not exists timegenie.work_days (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  work_date date not null,
  timezone text not null default 'Asia/Shanghai',
  work_period_text text,
  note text,
  settled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  primary key(workspace_id, work_date)
);

create table if not exists timegenie.app_settings (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  key text not null,
  value_json jsonb not null,
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  primary key(workspace_id, key)
);

create table if not exists timegenie.tasks (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  subject_id uuid not null references timegenie.subjects(id),
  parent_id uuid references timegenie.tasks(id),
  title text not null check (length(trim(title)) > 0),
  priority text not null default 'normal' check (priority in ('urgent','high','normal','low')),
  status text not null default 'open' check (status in ('open', 'done')),
  planned_date date,
  planned_time time,
  estimate_minutes integer check (estimate_minutes is null or estimate_minutes > 0),
  note text,
  project_name text,
  solution_name text,
  source_type text not null check (source_type in ('manual', 'obsidian_import', 'timer_quick_create', 'migration')),
  source_ref text,
  sort_order integer not null,
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  created_by_device_id uuid references timegenie.devices(id),
  updated_by_device_id uuid references timegenie.devices(id),
  deleted_at timestamptz,
  day_instance_date date,
  day_instance_kind text check (day_instance_kind in ('member', 'context')),
  day_instance_source_task_id uuid references timegenie.tasks(id),
  check ((day_instance_date is null) = (day_instance_kind is null)),
  check (day_instance_source_task_id is null or day_instance_date is not null),
  check ((status = 'done' and completed_at is not null) or status = 'open')
);
create index if not exists idx_tasks_tree on timegenie.tasks(workspace_id, subject_id, parent_id, sort_order);
create index if not exists idx_tasks_day_instances on timegenie.tasks(workspace_id, subject_id, day_instance_date, parent_id, sort_order);
create unique index if not exists uq_tasks_day_instance_source on timegenie.tasks(workspace_id, day_instance_source_task_id, day_instance_date) where deleted_at is null and day_instance_source_task_id is not null and day_instance_date is not null;

create or replace function timegenie.validate_task_day_instance_scope() returns trigger
language plpgsql set search_path = timegenie, pg_catalog as $$
begin
  if new.parent_id is not null and not exists (
    select 1 from timegenie.tasks parent
    where parent.id = new.parent_id
      and parent.workspace_id = new.workspace_id
      and parent.subject_id = new.subject_id
      and (new.deleted_at is not null or parent.deleted_at is null)
      and parent.day_instance_date is not distinct from new.day_instance_date
  ) then
    raise exception 'task parent must be in the same day instance scope';
  end if;
  return new;
end $$;
drop trigger if exists trg_tasks_day_instance_scope on timegenie.tasks;
create trigger trg_tasks_day_instance_scope before insert or update of parent_id, day_instance_date, day_instance_kind, subject_id, deleted_at
on timegenie.tasks for each row execute function timegenie.validate_task_day_instance_scope();

create or replace function timegenie.validate_task_day_instance_source() returns trigger
language plpgsql set search_path=timegenie,pg_catalog as $$
begin
  if new.day_instance_source_task_id is not null and not exists(
    select 1 from timegenie.tasks source
    where source.id=new.day_instance_source_task_id
      and source.workspace_id=new.workspace_id
      and source.subject_id=new.subject_id
      and source.day_instance_date is null
  ) then
    raise exception 'day instance source must be an ordinary task in the same workspace and subject';
  end if;
  return new;
end $$;
drop trigger if exists trg_tasks_day_instance_source on timegenie.tasks;
create trigger trg_tasks_day_instance_source
before insert or update of workspace_id,subject_id,day_instance_date,day_instance_source_task_id
on timegenie.tasks for each row execute function timegenie.validate_task_day_instance_source();
revoke execute on function timegenie.validate_task_day_instance_source() from public,anon,authenticated;

create table if not exists timegenie.task_status_events (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id),
  status text not null check (status in ('open', 'done')),
  occurred_at timestamptz not null default now(),
  source_type text not null check (source_type in ('user', 'import', 'migration')),
  created_at timestamptz not null default now()
);

create table if not exists timegenie.task_daily_estimates (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id) on delete cascade,
  work_date date not null,
  estimate_minutes integer not null check (estimate_minutes > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  primary key(task_id, work_date)
);
create index if not exists idx_task_daily_estimates_date on timegenie.task_daily_estimates(workspace_id, work_date, task_id);

create table if not exists timegenie.task_day_plans (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id) on delete cascade,
  work_date date not null,
  state text not null check (state in ('included', 'excluded')),
  instance_task_id uuid references timegenie.tasks(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  primary key(task_id, work_date)
);
create index if not exists idx_task_day_plans_date on timegenie.task_day_plans(workspace_id, work_date, state, task_id);

create table if not exists timegenie.task_recurrence_rules (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id) on delete cascade,
  frequency text not null check (frequency in ('daily', 'weekdays', 'weekly')),
  weekdays_mask integer check (weekdays_mask is null or weekdays_mask between 1 and 127),
  effective_start date not null,
  effective_end date,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  check (frequency = 'weekly' or weekdays_mask is null),
  check (frequency <> 'weekly' or weekdays_mask is not null),
  check (effective_end is null or effective_end >= effective_start),
  unique(task_id, effective_start)
);
create unique index if not exists uq_task_recurrence_rules_open on timegenie.task_recurrence_rules(task_id) where effective_end is null;
create index if not exists idx_task_recurrence_rules_workspace_dates on timegenie.task_recurrence_rules(workspace_id, effective_start, effective_end, task_id);
create index if not exists idx_task_recurrence_rules_task_dates on timegenie.task_recurrence_rules(task_id, effective_start, effective_end);

create table if not exists timegenie.task_occurrences (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id) on delete cascade,
  occurrence_date date not null,
  origin text not null check (origin in ('scheduled', 'manual')),
  status text not null default 'open' check (status in ('open', 'done')),
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  primary key(task_id, occurrence_date),
  check ((status = 'done' and completed_at is not null) or status = 'open')
);
create index if not exists idx_task_occurrences_workspace_date on timegenie.task_occurrences(workspace_id, occurrence_date, status, task_id);

create table if not exists timegenie.time_entries (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  work_date date not null,
  kind text not null check (kind in ('work', 'break')),
  source_type text not null check (source_type in ('timer', 'manual', 'unassigned')),
  state text not null check (state in ('running', 'paused', 'ended')),
  default_task_id uuid references timegenie.tasks(id),
  label_snapshot text not null,
  started_at timestamptz not null,
  ended_at timestamptz,
  duration_seconds bigint not null default 0 check (duration_seconds >= 0),
  note text,
  origin_unassigned_session_id uuid unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  created_by_device_id uuid references timegenie.devices(id),
  updated_by_device_id uuid references timegenie.devices(id),
  deleted_at timestamptz,
  check ((state = 'ended' and ended_at is not null) or (state in ('running', 'paused') and ended_at is null))
);
create unique index if not exists uq_time_entries_active on timegenie.time_entries(workspace_id) where state in ('running', 'paused') and deleted_at is null;

create table if not exists timegenie.time_segments (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  entry_id uuid not null references timegenie.time_entries(id) on delete cascade,
  sequence_no integer not null,
  started_at timestamptz not null,
  ended_at timestamptz,
  duration_seconds bigint not null default 0,
  unique(entry_id, sequence_no)
);

create table if not exists timegenie.time_allocations (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  entry_id uuid not null references timegenie.time_entries(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id),
  minutes integer not null check (minutes > 0),
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  unique(entry_id, task_id)
);

create table if not exists timegenie.actual_time_adjustments (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  subject_id uuid not null references timegenie.subjects(id),
  task_id uuid not null references timegenie.tasks(id),
  work_date date not null,
  delta_minutes integer not null check (delta_minutes <> 0),
  baseline_minutes integer not null check (baseline_minutes >= 0),
  target_minutes integer not null check (target_minutes between 0 and 1440),
  note text,
  source_type text not null default 'quick_actual_adjustment' check (source_type in ('quick_actual_adjustment','daily_report_import')),
  batch_id uuid not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  created_by_device_id uuid references timegenie.devices(id),
  updated_by_device_id uuid references timegenie.devices(id),
  deleted_at timestamptz
);
create index if not exists idx_actual_adjustments_task_date on timegenie.actual_time_adjustments(workspace_id,task_id,work_date,deleted_at);

create table if not exists timegenie.actual_adjustment_batches (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  client_request_id uuid not null,
  batch_id uuid not null,
  request_hash text not null,
  result_json jsonb not null,
  created_at timestamptz not null default now(),
  primary key(workspace_id,client_request_id),
  unique(workspace_id,batch_id)
);

create table if not exists timegenie.unassigned_sessions (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  work_date date not null,
  state text not null check (state in ('collecting', 'awaiting_resolution', 'resolved', 'discarded')),
  threshold_seconds integer not null default 300,
  duration_seconds bigint not null default 0,
  first_started_at timestamptz not null,
  last_ended_at timestamptz,
  prompted_at timestamptz,
  resolution_type text,
  generated_entry_id uuid references timegenie.time_entries(id),
  resolved_at timestamptz,
  shared_source text not null default 'cloud' check (shared_source in ('legacy_local','local','cloud')),
  predecessor_session_id uuid,
  migration_state text not null default 'ready' check (migration_state in ('ready','candidate','adopted','superseded')),
  resolution_operation_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1
);
create unique index if not exists uq_unassigned_active on timegenie.unassigned_sessions(workspace_id) where state in ('collecting', 'awaiting_resolution');
create unique index if not exists uq_unassigned_next_session on timegenie.unassigned_sessions(workspace_id, predecessor_session_id) where predecessor_session_id is not null;
create unique index if not exists uq_unassigned_resolution_operation on timegenie.unassigned_sessions(workspace_id, resolution_operation_id) where resolution_operation_id is not null;

create table if not exists timegenie.unassigned_segments (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  session_id uuid not null references timegenie.unassigned_sessions(id) on delete cascade,
  sequence_no integer not null,
  started_at timestamptz not null,
  ended_at timestamptz,
  duration_seconds bigint not null default 0,
  lease_token uuid,
  unique(session_id, sequence_no)
);

create table if not exists timegenie.report_templates (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  report_type text not null check (report_type in ('daily', 'weekly', 'monthly')),
  subject_id uuid references timegenie.subjects(id),
  name text not null check (length(btrim(name)) > 0),
  description text,
  content text not null,
  is_default boolean not null default false,
  is_builtin boolean not null default false,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  deleted_at timestamptz
);
create unique index if not exists uq_report_templates_active_name on timegenie.report_templates(workspace_id, report_type, lower(btrim(name))) where deleted_at is null;
create unique index if not exists uq_report_templates_active_default on timegenie.report_templates(workspace_id, report_type) where is_default and deleted_at is null;
create index if not exists idx_report_templates_active_order on timegenie.report_templates(workspace_id, report_type, sort_order, name) where deleted_at is null;

create table if not exists timegenie.reports (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  report_type text not null check (report_type in ('daily', 'weekly', 'monthly')),
  subject_id uuid not null references timegenie.subjects(id),
  period_start date not null,
  period_end date not null,
  reference_date date not null,
  template_id uuid references timegenie.report_templates(id),
  markdown_content text not null,
  content_source text not null check (content_source in ('generated', 'edited')),
  generation_count integer not null default 1,
  input_revision_hash text,
  generated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  created_by_device_id uuid references timegenie.devices(id),
  updated_by_device_id uuid references timegenie.devices(id),
  deleted_at timestamptz,
  check(period_start <= period_end)
);
create unique index if not exists uq_reports_active_period on timegenie.reports(workspace_id, report_type, subject_id, period_start, period_end) where deleted_at is null;

create table if not exists timegenie.report_tasks (
  report_id uuid not null references timegenie.reports(id) on delete cascade,
  task_id uuid not null references timegenie.tasks(id),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  sort_order integer not null,
  title_snapshot text not null,
  path_snapshot text not null,
  primary key(report_id, task_id)
);

create table if not exists timegenie.integration_configs (
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  provider text not null,
  enabled boolean not null default false,
  config_json jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  primary key(workspace_id, provider)
);

create table if not exists timegenie.external_bindings (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  provider text not null,
  entity_type text not null,
  entity_id uuid not null,
  external_id text not null,
  external_revision text,
  last_synced_hash text,
  last_synced_at timestamptz,
  version bigint not null default 1,
  unique(workspace_id, provider, entity_type, entity_id),
  unique(workspace_id, provider, external_id)
);

create or replace function timegenie.is_workspace_owner(target_workspace_id uuid)
returns boolean language sql stable security definer set search_path = timegenie, extensions, pg_catalog
as $$ select exists(select 1 from timegenie.workspaces where id = target_workspace_id and owner_user_id = auth.uid() and deleted_at is null); $$;

create or replace function timegenie.is_registered_device(target_workspace_id uuid, target_device_id uuid)
returns boolean language sql stable security definer set search_path = timegenie, extensions, pg_catalog
as $$
  select timegenie.is_workspace_owner(target_workspace_id)
    and exists(
      select 1
      from timegenie.devices
      where id = target_device_id
        and workspace_id = target_workspace_id
        and revoked_at is null
    );
$$;

alter table timegenie.workspaces enable row level security;
alter table timegenie.devices enable row level security;
alter table timegenie.tracking_leases enable row level security;
alter table timegenie.workspace_changes enable row level security;
alter table timegenie.processed_operations enable row level security;
alter table timegenie.subjects enable row level security;
alter table timegenie.work_days enable row level security;
alter table timegenie.app_settings enable row level security;
alter table timegenie.tasks enable row level security;
alter table timegenie.task_status_events enable row level security;
alter table timegenie.task_daily_estimates enable row level security;
alter table timegenie.task_day_plans enable row level security;
alter table timegenie.task_recurrence_rules enable row level security;
alter table timegenie.task_occurrences enable row level security;
alter table timegenie.time_entries enable row level security;
alter table timegenie.time_segments enable row level security;
alter table timegenie.time_allocations enable row level security;
alter table timegenie.actual_time_adjustments enable row level security;
alter table timegenie.actual_adjustment_batches enable row level security;
alter table timegenie.unassigned_sessions enable row level security;
alter table timegenie.unassigned_segments enable row level security;
alter table timegenie.report_templates enable row level security;
alter table timegenie.reports enable row level security;
alter table timegenie.report_tasks enable row level security;
alter table timegenie.integration_configs enable row level security;
alter table timegenie.external_bindings enable row level security;

drop policy if exists workspaces_owner on timegenie.workspaces;
create policy workspaces_owner on timegenie.workspaces for all using(owner_user_id = auth.uid()) with check(owner_user_id = auth.uid());

do $$
declare table_name text;
begin
  foreach table_name in array array['devices','tracking_leases','workspace_changes','processed_operations','subjects','work_days','app_settings','tasks','task_status_events','task_day_plans','task_daily_estimates','task_recurrence_rules','task_occurrences','time_entries','time_segments','time_allocations','actual_time_adjustments','actual_adjustment_batches','unassigned_sessions','unassigned_segments','report_templates','reports','report_tasks','integration_configs','external_bindings'] loop
    execute format('drop policy if exists workspace_owner on timegenie.%I', table_name);
    execute format(
      'create policy workspace_owner on timegenie.%I for all using(
        exists(select 1 from timegenie.workspaces owner_workspace where owner_workspace.id = workspace_id and owner_workspace.owner_user_id = auth.uid() and owner_workspace.deleted_at is null)
      ) with check(
        exists(select 1 from timegenie.workspaces owner_workspace where owner_workspace.id = workspace_id and owner_workspace.owner_user_id = auth.uid() and owner_workspace.deleted_at is null)
      )',
      table_name
    );
  end loop;
end $$;

create or replace function timegenie.workspace_initialize_defaults(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare default_subject_id uuid;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  select id into default_subject_id from timegenie.subjects
  where workspace_id = p_workspace_id and deleted_at is null order by sort_order, created_at limit 1;
  if default_subject_id is null then
    insert into timegenie.subjects(workspace_id, name, sort_order)
    values(p_workspace_id, '默认', 10) returning id into default_subject_id;
  end if;
  insert into timegenie.app_settings(workspace_id, key, value_json) values
    (p_workspace_id, 'default_subject_id', to_jsonb(default_subject_id::text)),
    (p_workspace_id, 'timezone', '"Asia/Shanghai"'::jsonb),
    (p_workspace_id, 'unassigned_prompt_seconds', '300'::jsonb),
    (p_workspace_id, 'default_work_period_text', '""'::jsonb),
    (p_workspace_id, 'salary_hourly_rate', '0'::jsonb)
  on conflict(workspace_id, key) do nothing;
  insert into timegenie.report_templates(workspace_id, report_type, name, description, content, is_default, is_builtin, sort_order) values
    (p_workspace_id, 'daily', '标准日报', '系统内置模板', E'【{{姓名}}】{{日期}} {{星期}} {{工作时段}} {{总工时}}\n\n{{今日事项}}\n\n## 明日计划：\n\n{{明日计划}}\n', true, true, 10),
    (p_workspace_id, 'weekly', '标准周报', '合并周期内已保存日报的最终内容', E'{{统计信息}}\n\n{{日报合集}}\n', true, true, 10),
    (p_workspace_id, 'monthly', '标准月报', '合并周期内已保存日报的最终内容', E'{{统计信息}}\n\n{{日报合集}}\n', true, true, 10)
  on conflict do nothing;
  return jsonb_build_object('workspaceId', p_workspace_id, 'defaultSubjectId', default_subject_id);
end $$;

create or replace function timegenie.touch_workspace_change()
returns trigger language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare row_image jsonb;
declare changed_entity_id text;
begin
  row_image := to_jsonb(case when tg_op = 'DELETE' then old else new end);
  -- During a workspace cascade the parent row is already gone when child
  -- DELETE triggers run. Do not recreate an orphan change-log row that would
  -- violate workspace_changes.workspace_id.
  if not exists(
    select 1 from timegenie.workspaces
    where id=(row_image->>'workspace_id')::uuid
  ) then
    return coalesce(new, old);
  end if;
  changed_entity_id := case tg_table_name
    when 'work_days' then row_image->>'work_date'
    when 'app_settings' then row_image->>'key'
    when 'integration_configs' then row_image->>'provider'
    when 'external_bindings' then (row_image->>'provider') || '|' || (row_image->>'entity_type') || '|' || (row_image->>'entity_id')
    when 'time_segments' then row_image->>'entry_id'
    when 'time_allocations' then row_image->>'entry_id'
    when 'report_tasks' then row_image->>'report_id'
    when 'task_daily_estimates' then (row_image->>'task_id') || '|' || (row_image->>'work_date')
    when 'task_day_plans' then (row_image->>'task_id') || '|' || (row_image->>'work_date')
    when 'task_recurrence_rules' then row_image->>'task_id'
    when 'task_occurrences' then (row_image->>'task_id') || '|' || (row_image->>'occurrence_date')
    else coalesce(row_image->>'id', row_image->>'task_id')
  end;
  insert into timegenie.workspace_changes(workspace_id, entity_type, entity_id, operation, entity_version, changed_by_device_id, changed_at)
  values (
    (row_image->>'workspace_id')::uuid,
    tg_table_name,
    changed_entity_id,
    lower(tg_op),
    coalesce((row_image->>'version')::bigint, 1),
    nullif(coalesce(row_image->>'updated_by_device_id', row_image->>'created_by_device_id'), '')::uuid,
    now()
  );
  return coalesce(new, old);
end $$;

create or replace function timegenie.operation_request_hash(p_operation_type text, p_request jsonb)
returns text language sql immutable as $$
  select encode(extensions.digest(jsonb_build_object('operationType', p_operation_type, 'request', coalesce(p_request, '{}'::jsonb))::text, 'sha256'), 'hex');
$$;

create or replace function timegenie.current_auth_session_id()
returns text language sql stable security definer set search_path = timegenie, extensions, pg_catalog
as $$
  select coalesce(
    (nullif(current_setting('request.jwt.claims', true), '')::jsonb)->>'session_id',
    nullif(current_setting('request.jwt.claim.session_id', true), '')
  );
$$;

create or replace function timegenie.device_authorize(
  p_workspace_id uuid, p_device_id uuid, p_device_name text, p_platform text, p_app_version text
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare existing_device timegenie.devices; authorized_device timegenie.devices; current_session_id text;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  current_session_id := timegenie.current_auth_session_id();
  if current_session_id is null then raise exception 'AUTH_SESSION_REQUIRED'; end if;
  select * into existing_device from timegenie.devices where id = p_device_id for update;
  if found and existing_device.workspace_id <> p_workspace_id then raise exception 'AUTH_REQUIRED'; end if;
  if found and existing_device.revoked_at is not null and existing_device.auth_session_id = current_session_id then
    raise exception 'PASSWORD_REAUTH_REQUIRED';
  end if;
  insert into timegenie.devices(id, workspace_id, device_name, platform, app_version, last_seen_at, authorized_at, reauthorized_at, auth_session_id, revoked_at)
  values(p_device_id, p_workspace_id, nullif(trim(p_device_name), ''), p_platform, p_app_version, now(), now(), null, current_session_id, null)
  on conflict(id) do update set
    device_name = excluded.device_name,
    platform = excluded.platform,
    app_version = excluded.app_version,
    last_seen_at = now(),
    reauthorized_at = case when timegenie.devices.revoked_at is not null then now() else timegenie.devices.reauthorized_at end,
    auth_session_id = current_session_id,
    revoked_at = null
  returning * into authorized_device;
  return jsonb_build_object(
    'id', authorized_device.id, 'workspace_id', authorized_device.workspace_id,
    'device_name', authorized_device.device_name, 'platform', authorized_device.platform,
    'app_version', authorized_device.app_version, 'last_seen_at', authorized_device.last_seen_at,
    'authorized_at', authorized_device.authorized_at, 'reauthorized_at', authorized_device.reauthorized_at,
    'revoked_at', authorized_device.revoked_at
  );
end $$;

create or replace function timegenie.device_authorization_get(p_workspace_id uuid, p_device_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare device_row timegenie.devices;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  select * into device_row from timegenie.devices where workspace_id = p_workspace_id and id = p_device_id;
  if not found then return jsonb_build_object('authorized', false, 'reason', 'DEVICE_NOT_REGISTERED'); end if;
  return jsonb_build_object(
    'authorized', device_row.revoked_at is null,
    'reason', case when device_row.revoked_at is null then null else 'DEVICE_REVOKED' end,
    'revoked_at', device_row.revoked_at
  );
end $$;

create or replace function timegenie.device_list(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', d.id, 'workspace_id', d.workspace_id, 'device_name', d.device_name,
      'platform', d.platform, 'app_version', d.app_version, 'last_seen_at', d.last_seen_at,
      'authorized_at', d.authorized_at, 'reauthorized_at', d.reauthorized_at, 'revoked_at', d.revoked_at
    ) order by d.revoked_at is not null, d.last_seen_at desc)
    from timegenie.devices d where d.workspace_id = p_workspace_id
  ), '[]'::jsonb);
end $$;

create or replace function timegenie.device_revoke(p_workspace_id uuid, p_device_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare affected integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  update timegenie.devices set revoked_at = coalesce(revoked_at, now())
  where workspace_id = p_workspace_id and id = p_device_id;
  get diagnostics affected = row_count;
  if affected = 0 then raise exception 'DEVICE_NOT_FOUND'; end if;
  update timegenie.tracking_leases
  set holder_device_id = null, lease_token = null, expires_at = null, updated_at = now(), version = version + 1
  where workspace_id = p_workspace_id and holder_device_id = p_device_id;
  return jsonb_build_object('deviceId', p_device_id, 'revoked', true);
end $$;

create or replace function timegenie.device_revoke_all(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare affected integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  update timegenie.devices set revoked_at = coalesce(revoked_at, now()) where workspace_id = p_workspace_id;
  get diagnostics affected = row_count;
  update timegenie.tracking_leases
  set holder_device_id = null, lease_token = null, expires_at = null, updated_at = now(), version = version + 1
  where workspace_id = p_workspace_id;
  return jsonb_build_object('revokedCount', affected);
end $$;

create or replace function timegenie.processed_operation_result(
  p_workspace_id uuid,
  p_operation_id uuid,
  p_operation_type text,
  p_request jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare existing timegenie.processed_operations; expected_hash text;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':' || p_operation_id::text, 0));
  select * into existing
  from timegenie.processed_operations
  where workspace_id = p_workspace_id and operation_id = p_operation_id;
  if not found then
    return null;
  end if;
  expected_hash := timegenie.operation_request_hash(p_operation_type, p_request);
  if existing.operation_type <> p_operation_type
     or (existing.request_hash is not null and existing.request_hash <> expected_hash) then
    raise exception 'IDEMPOTENCY_CONFLICT: operation_id was already used for different content';
  end if;
  return existing.result_json;
end $$;

create or replace function timegenie.record_processed_operation(
  p_workspace_id uuid,
  p_operation_id uuid,
  p_device_id uuid,
  p_operation_type text,
  p_request jsonb,
  p_result_json jsonb
) returns void language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare expected_hash text; existing timegenie.processed_operations;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  expected_hash := timegenie.operation_request_hash(p_operation_type, p_request);
  insert into timegenie.processed_operations(workspace_id, operation_id, device_id, operation_type, request_hash, result_json)
  values(p_workspace_id, p_operation_id, p_device_id, p_operation_type, expected_hash, p_result_json)
  on conflict(workspace_id, operation_id) do nothing;
  if found then
    return;
  end if;

  select * into existing
  from timegenie.processed_operations
  where workspace_id = p_workspace_id and operation_id = p_operation_id;
  if existing.operation_type <> p_operation_type
     or (existing.request_hash is not null and existing.request_hash <> expected_hash) then
    raise exception 'IDEMPOTENCY_CONFLICT: operation_id was already used for different content';
  end if;
end $$;

do $$
declare table_name text;
begin
  foreach table_name in array array['subjects','work_days','app_settings','tasks','task_status_events','task_day_plans','task_daily_estimates','task_recurrence_rules','task_occurrences','time_entries','time_segments','time_allocations','actual_time_adjustments','unassigned_sessions','report_templates','reports','report_tasks','integration_configs','external_bindings'] loop
    execute format('drop trigger if exists workspace_change_trigger on timegenie.%I', table_name);
    execute format('create trigger workspace_change_trigger after insert or update or delete on timegenie.%I for each row execute function timegenie.touch_workspace_change()', table_name);
  end loop;
end $$;

create or replace function timegenie.unassigned_tick(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid
) returns void language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$ begin return; end $$;

create or replace function timegenie.tracking_lease_acquire(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare current_lease timegenie.tracking_leases;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  insert into timegenie.tracking_leases(workspace_id, holder_device_id, lease_token, expires_at, updated_at, version)
  values(p_workspace_id, p_device_id, p_lease_token, now() + interval '45 seconds', now(), 1)
  on conflict(workspace_id) do update set holder_device_id = excluded.holder_device_id, lease_token = excluded.lease_token, expires_at = excluded.expires_at, updated_at = excluded.updated_at, version = timegenie.tracking_leases.version + 1
  where timegenie.tracking_leases.expires_at is null or timegenie.tracking_leases.expires_at < now() or timegenie.tracking_leases.holder_device_id = p_device_id;
  select * into current_lease from timegenie.tracking_leases where workspace_id = p_workspace_id;
  if current_lease.holder_device_id <> p_device_id or current_lease.lease_token <> p_lease_token then
    return jsonb_build_object('acquired', false, 'holderDeviceId', current_lease.holder_device_id, 'expiresAt', current_lease.expires_at);
  end if;
  perform timegenie.unassigned_tick(p_workspace_id, p_device_id, p_lease_token);
  return jsonb_build_object('acquired', true, 'leaseToken', current_lease.lease_token, 'expiresAt', current_lease.expires_at, 'version', current_lease.version);
end $$;

create or replace function timegenie.tracking_lease_renew(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare updated_row timegenie.tracking_leases;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  update timegenie.tracking_leases set expires_at = now() + interval '45 seconds', updated_at = now(), version = version + 1
  where workspace_id = p_workspace_id and holder_device_id = p_device_id and lease_token = p_lease_token and expires_at > now()
  returning * into updated_row;
  if not found then raise exception 'LEASE_EXPIRED'; end if;
  perform timegenie.unassigned_tick(p_workspace_id, p_device_id, p_lease_token);
  return jsonb_build_object('renewed', true, 'expiresAt', updated_row.expires_at, 'version', updated_row.version);
end $$;

create or replace function timegenie.tracking_lease_release(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid
) returns boolean language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  update timegenie.tracking_leases set holder_device_id = null, lease_token = null, expires_at = null, updated_at = now(), version = version + 1 where workspace_id = p_workspace_id and holder_device_id = p_device_id and lease_token = p_lease_token;
  return found;
end $$;

create or replace function timegenie.unassigned_tick(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid
) returns void language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; current_segment timegenie.unassigned_segments; active_timer boolean; elapsed bigint; next_sequence integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  if not exists(select 1 from timegenie.tracking_leases where workspace_id = p_workspace_id and holder_device_id = p_device_id and lease_token = p_lease_token and expires_at > now()) then
    raise exception 'LEASE_EXPIRED';
  end if;
  select exists(select 1 from timegenie.time_entries where workspace_id = p_workspace_id and state in ('running','paused') and deleted_at is null) into active_timer;
  select * into session_row from timegenie.unassigned_sessions where workspace_id = p_workspace_id and state in ('collecting','awaiting_resolution') limit 1 for update;
  if active_timer then
    if found then
      update timegenie.unassigned_segments set ended_at = now(), duration_seconds = greatest(0, extract(epoch from (now() - started_at))::bigint)
      where session_id = session_row.id and ended_at is null;
      select coalesce(sum(duration_seconds),0) into elapsed from timegenie.unassigned_segments where session_id = session_row.id;
      update timegenie.unassigned_sessions set duration_seconds = elapsed, last_ended_at = now(), updated_at = now(), version = version + 1 where id = session_row.id;
    end if;
    return;
  end if;
  if session_row.id is null then
    insert into timegenie.unassigned_sessions(workspace_id, work_date, state, threshold_seconds, first_started_at)
    values(p_workspace_id, current_date, 'collecting', 300, now()) returning * into session_row;
  end if;
  select * into current_segment from timegenie.unassigned_segments where session_id = session_row.id and ended_at is null limit 1;
  if current_segment.id is null then
    select coalesce(max(sequence_no),0) + 1 into next_sequence from timegenie.unassigned_segments where session_id = session_row.id;
    insert into timegenie.unassigned_segments(workspace_id, session_id, sequence_no, started_at, lease_token)
    values(p_workspace_id, session_row.id, next_sequence, now(), p_lease_token);
  elsif current_segment.lease_token <> p_lease_token then
    update timegenie.unassigned_segments set ended_at = now(), duration_seconds = greatest(0, extract(epoch from (now() - started_at))::bigint) where id = current_segment.id;
    select coalesce(max(sequence_no),0) + 1 into next_sequence from timegenie.unassigned_segments where session_id = session_row.id;
    insert into timegenie.unassigned_segments(workspace_id, session_id, sequence_no, started_at, lease_token)
    values(p_workspace_id, session_row.id, next_sequence, now(), p_lease_token);
  end if;
  select coalesce(sum(duration_seconds + case when ended_at is null then greatest(0, extract(epoch from (now() - started_at))::bigint) else 0 end),0)
  into elapsed from timegenie.unassigned_segments where session_id = session_row.id;
  update timegenie.unassigned_sessions set duration_seconds = elapsed, state = case when elapsed > threshold_seconds then 'awaiting_resolution' else state end, prompted_at = case when elapsed > threshold_seconds then coalesce(prompted_at, now()) else prompted_at end, updated_at = now(), version = version + 1 where id = session_row.id;
end $$;

create or replace function timegenie.timer_start(
  p_workspace_id uuid, p_task_id uuid, p_device_id uuid, p_operation_id uuid, p_note text default null
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare existing timegenie.time_entries; created timegenie.time_entries; cached jsonb; task_label text;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'timer_start',
    jsonb_build_object('deviceId', p_device_id, 'taskId', p_task_id, 'note', p_note)
  );
  if cached is not null then return cached; end if;
  select * into existing from timegenie.time_entries where workspace_id = p_workspace_id and state in ('running','paused') and deleted_at is null limit 1;
  if found then raise exception 'REMOTE_TIMER_ACTIVE'; end if;
  if p_task_id is null then
    task_label := '未命名事项';
  else
    select title into task_label from timegenie.tasks t
    where t.id = p_task_id and t.workspace_id = p_workspace_id and t.deleted_at is null
      and not exists(select 1 from timegenie.tasks child where child.parent_id = t.id and child.deleted_at is null);
    if task_label is null then raise exception 'INVALID_TASK'; end if;
  end if;
  insert into timegenie.time_entries(workspace_id, work_date, kind, source_type, state, default_task_id, label_snapshot, started_at, note, created_by_device_id, updated_by_device_id)
  values(p_workspace_id, current_date, 'work', 'timer', 'running', p_task_id, task_label, now(), p_note, p_device_id, p_device_id)
  returning * into created;
  insert into timegenie.time_segments(workspace_id, entry_id, sequence_no, started_at)
  values(p_workspace_id, created.id, 1, created.started_at);
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'timer_start',
    jsonb_build_object('deviceId', p_device_id, 'taskId', p_task_id, 'note', p_note),
    to_jsonb(created)
  );
  if exists(select 1 from timegenie.tracking_leases where workspace_id = p_workspace_id and holder_device_id = p_device_id and expires_at > now()) then
    perform timegenie.unassigned_tick(p_workspace_id, p_device_id, (select lease_token from timegenie.tracking_leases where workspace_id = p_workspace_id));
  end if;
  return to_jsonb(created);
end $$;

create or replace function timegenie.timer_pause(
  p_workspace_id uuid, p_entry_id uuid, p_device_id uuid, p_expected_version bigint, p_operation_id uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare entry_row timegenie.time_entries; cached jsonb; segment_seconds bigint;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'timer_pause',
    jsonb_build_object('deviceId', p_device_id, 'entryId', p_entry_id, 'expectedVersion', p_expected_version)
  );
  if cached is not null then return cached; end if;
  select * into entry_row from timegenie.time_entries where id = p_entry_id and workspace_id = p_workspace_id for update;
  if not found or entry_row.state <> 'running' then raise exception 'TIMER_NOT_RUNNING'; end if;
  if entry_row.version <> p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  update timegenie.time_segments set ended_at = now(), duration_seconds = greatest(0, extract(epoch from (now() - started_at))::bigint)
  where entry_id = p_entry_id and ended_at is null returning duration_seconds into segment_seconds;
  update timegenie.time_entries set state = 'paused', duration_seconds = duration_seconds + coalesce(segment_seconds, 0), updated_at = now(), updated_by_device_id = p_device_id, version = version + 1
  where id = p_entry_id returning * into entry_row;
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'timer_pause',
    jsonb_build_object('deviceId', p_device_id, 'entryId', p_entry_id, 'expectedVersion', p_expected_version),
    to_jsonb(entry_row)
  );
  return to_jsonb(entry_row);
end $$;

create or replace function timegenie.timer_resume(
  p_workspace_id uuid, p_entry_id uuid, p_device_id uuid, p_expected_version bigint, p_operation_id uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare entry_row timegenie.time_entries; cached jsonb; next_sequence integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'timer_resume',
    jsonb_build_object('deviceId', p_device_id, 'entryId', p_entry_id, 'expectedVersion', p_expected_version)
  );
  if cached is not null then return cached; end if;
  select * into entry_row from timegenie.time_entries where id = p_entry_id and workspace_id = p_workspace_id for update;
  if not found or entry_row.state <> 'paused' then raise exception 'TIMER_NOT_PAUSED'; end if;
  if entry_row.version <> p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  select coalesce(max(sequence_no), 0) + 1 into next_sequence from timegenie.time_segments where entry_id = p_entry_id;
  insert into timegenie.time_segments(workspace_id, entry_id, sequence_no, started_at) values(p_workspace_id, p_entry_id, next_sequence, now());
  update timegenie.time_entries set state = 'running', updated_at = now(), updated_by_device_id = p_device_id, version = version + 1 where id = p_entry_id returning * into entry_row;
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'timer_resume',
    jsonb_build_object('deviceId', p_device_id, 'entryId', p_entry_id, 'expectedVersion', p_expected_version),
    to_jsonb(entry_row)
  );
  return to_jsonb(entry_row);
end $$;

create or replace function timegenie.timer_stop(
  p_workspace_id uuid, p_entry_id uuid, p_device_id uuid, p_expected_version bigint, p_operation_id uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare entry_row timegenie.time_entries; cached jsonb; segment_seconds bigint;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'timer_stop',
    jsonb_build_object('deviceId', p_device_id, 'entryId', p_entry_id, 'expectedVersion', p_expected_version)
  );
  if cached is not null then return cached; end if;
  select * into entry_row from timegenie.time_entries where id = p_entry_id and workspace_id = p_workspace_id for update;
  if not found or entry_row.state not in ('running','paused') then raise exception 'TIMER_NOT_ACTIVE'; end if;
  if entry_row.version <> p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  if entry_row.state = 'running' then
    update timegenie.time_segments set ended_at = now(), duration_seconds = greatest(0, extract(epoch from (now() - started_at))::bigint)
    where entry_id = p_entry_id and ended_at is null returning duration_seconds into segment_seconds;
  end if;
  update timegenie.time_entries set state = 'ended', ended_at = now(), duration_seconds = duration_seconds + coalesce(segment_seconds, 0), updated_at = now(), updated_by_device_id = p_device_id, version = version + 1
  where id = p_entry_id returning * into entry_row;
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'timer_stop',
    jsonb_build_object('deviceId', p_device_id, 'entryId', p_entry_id, 'expectedVersion', p_expected_version),
    to_jsonb(entry_row)
  );
  if exists(select 1 from timegenie.tracking_leases where workspace_id = p_workspace_id and holder_device_id = p_device_id and expires_at > now()) then
    perform timegenie.unassigned_tick(p_workspace_id, p_device_id, (select lease_token from timegenie.tracking_leases where workspace_id = p_workspace_id));
  end if;
  return to_jsonb(entry_row);
end $$;

create or replace function timegenie.unassigned_get_state(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; segment_started timestamptz; elapsed bigint;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  select * into session_row from timegenie.unassigned_sessions where workspace_id = p_workspace_id and state in ('collecting','awaiting_resolution') limit 1;
  if not found then return null; end if;
  select started_at into segment_started from timegenie.unassigned_segments where session_id = session_row.id and ended_at is null limit 1;
  select coalesce(sum(duration_seconds + case when ended_at is null then greatest(0, extract(epoch from (now() - started_at))::bigint) else 0 end),0)
  into elapsed from timegenie.unassigned_segments where session_id = session_row.id;
  return jsonb_build_object(
    'session_id', session_row.id,
    'state', case when elapsed > session_row.threshold_seconds then 'awaiting_resolution' else session_row.state end,
    'first_started_at', session_row.first_started_at,
    'last_ended_at', session_row.last_ended_at,
    'current_segment_started_at', segment_started,
    'elapsed_seconds', elapsed,
    'required_minutes', case when elapsed > 0 then greatest(1, ceil(elapsed / 60.0)::integer) else 0 end,
    'threshold_seconds', session_row.threshold_seconds,
    'must_resolve', elapsed > session_row.threshold_seconds,
    'version', session_row.version
  );
end $$;

create or replace function timegenie.unassigned_resolve_work(
  p_workspace_id uuid, p_session_id uuid, p_device_id uuid, p_expected_version bigint, p_allocations jsonb, p_operation_id uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; cached jsonb; elapsed bigint; required_minutes integer; supplied_minutes integer; entry_id uuid; allocation jsonb;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'unassigned_resolve_work',
    jsonb_build_object('deviceId', p_device_id, 'sessionId', p_session_id, 'expectedVersion', p_expected_version, 'allocations', coalesce(p_allocations, '[]'::jsonb))
  );
  if cached is not null then return cached; end if;
  select * into session_row from timegenie.unassigned_sessions where id = p_session_id and workspace_id = p_workspace_id for update;
  if not found or session_row.state not in ('collecting','awaiting_resolution') then raise exception 'SESSION_ALREADY_RESOLVED'; end if;
  if session_row.version <> p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  update timegenie.unassigned_segments set ended_at = now(), duration_seconds = greatest(0, extract(epoch from (now() - started_at))::bigint) where session_id = p_session_id and ended_at is null;
  select coalesce(sum(duration_seconds),0) into elapsed from timegenie.unassigned_segments where session_id = p_session_id;
  required_minutes := case when elapsed > 0 then greatest(1, ceil(elapsed / 60.0)::integer) else 0 end;
  if exists(select 1 from jsonb_array_elements(coalesce(p_allocations,'[]'::jsonb)) where (value->>'minutes')::integer < 0) then raise exception 'VALIDATION_ERROR: allocation minutes must be non-negative'; end if;
  select coalesce(sum((value->>'minutes')::integer),0) into supplied_minutes from jsonb_array_elements(coalesce(p_allocations,'[]'::jsonb));
  if supplied_minutes <= 0 then raise exception 'VALIDATION_ERROR: allocation required'; end if;
  if supplied_minutes > required_minutes then raise exception 'ALLOCATION_EXCEEDS_DURATION: required=% supplied=%', required_minutes, supplied_minutes; end if;
  insert into timegenie.time_entries(workspace_id, work_date, kind, source_type, state, label_snapshot, started_at, ended_at, duration_seconds, origin_unassigned_session_id, created_by_device_id, updated_by_device_id)
  values(p_workspace_id, session_row.work_date, 'work', 'unassigned', 'ended', '未归属工作时间', session_row.first_started_at, now(), elapsed, session_row.id, p_device_id, p_device_id) returning id into entry_id;
  for allocation in select value from jsonb_array_elements(p_allocations) loop
    if (allocation->>'minutes')::integer <= 0 then continue; end if;
    if not exists(select 1 from timegenie.tasks t where t.id = (allocation->>'taskId')::uuid and t.workspace_id = p_workspace_id and t.deleted_at is null and not exists(select 1 from timegenie.tasks c where c.parent_id = t.id and c.deleted_at is null)) then raise exception 'INVALID_TASK'; end if;
    insert into timegenie.time_allocations(workspace_id, entry_id, task_id, minutes) values(p_workspace_id, entry_id, (allocation->>'taskId')::uuid, (allocation->>'minutes')::integer);
  end loop;
  update timegenie.unassigned_sessions set state = 'resolved', resolution_type = 'work', generated_entry_id = entry_id, duration_seconds = elapsed, last_ended_at = now(), resolved_at = now(), updated_at = now(), version = version + 1 where id = p_session_id returning * into session_row;
  cached := jsonb_build_object('sessionId', p_session_id, 'generatedEntryId', entry_id, 'resolutionType', 'work', 'elapsedSeconds', elapsed, 'requiredMinutes', required_minutes);
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'unassigned_resolve_work',
    jsonb_build_object('deviceId', p_device_id, 'sessionId', p_session_id, 'expectedVersion', p_expected_version, 'allocations', coalesce(p_allocations, '[]'::jsonb)),
    cached
  );
  return cached;
end $$;

create or replace function timegenie.unassigned_get_or_create_shared(
  p_workspace_id uuid,
  p_device_id uuid,
  p_candidate jsonb default null,
  p_predecessor_session_id uuid default null,
  p_started_at timestamptz default null
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; boundary timestamptz; threshold integer; candidate_id uuid;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':shared-unassigned', 0));
  select * into session_row from timegenie.unassigned_sessions
  where workspace_id=p_workspace_id and state in ('collecting','awaiting_resolution')
  order by created_at limit 1 for update;
  if found then
    return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data';
  end if;
  if exists(select 1 from timegenie.time_entries where workspace_id=p_workspace_id and state in ('running','paused') and deleted_at is null) then
    return null;
  end if;
  if p_predecessor_session_id is not null then
    select resolved_at into boundary from timegenie.unassigned_sessions
    where workspace_id=p_workspace_id and id=p_predecessor_session_id;
  end if;
  boundary := coalesce(boundary,p_started_at,case when p_candidate is null then null else to_timestamp((p_candidate->>'first_started_at')::double precision/1000) end,now());
  threshold := coalesce((p_candidate->>'threshold_seconds')::integer,300);
  candidate_id := coalesce(nullif(p_candidate->>'id','')::uuid,gen_random_uuid());
  insert into timegenie.unassigned_sessions(
    id,workspace_id,work_date,state,threshold_seconds,duration_seconds,first_started_at,
    last_ended_at,prompted_at,resolution_type,generated_entry_id,resolved_at,
    shared_source,predecessor_session_id,migration_state,created_at,updated_at,version
  ) values(
    candidate_id,p_workspace_id,(boundary at time zone 'Asia/Shanghai')::date,
    case when p_candidate->>'state'='awaiting_resolution' then 'awaiting_resolution' else 'collecting' end,
    threshold,coalesce((p_candidate->>'duration_seconds')::bigint,0),boundary,
    null,null,null,null,null,'cloud',p_predecessor_session_id,'adopted',boundary,now(),1
  ) returning * into session_row;
  insert into timegenie.unassigned_segments(
    id,workspace_id,session_id,sequence_no,started_at,ended_at,duration_seconds,lease_token
  ) values(gen_random_uuid(),p_workspace_id,session_row.id,1,boundary,null,0,null);
  return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data';
end $$;

create or replace function timegenie.unassigned_resolve_shared(
  p_workspace_id uuid,
  p_device_id uuid,
  p_operation_id uuid,
  p_session_id uuid,
  p_expected_version bigint,
  p_resolution_type text,
  p_payload jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; cached jsonb; server_resolved_at timestamptz; result_value jsonb;
begin
  if p_resolution_type not in ('work','break','discard') then raise exception 'VALIDATION_ERROR: invalid unassigned resolution'; end if;
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,p_operation_id,'unassigned_resolve_shared',
    jsonb_build_object('deviceId',p_device_id,'sessionId',p_session_id,'expectedVersion',p_expected_version,'resolutionType',p_resolution_type,'payload',coalesce(p_payload,'{}'::jsonb))
  );
  if cached is not null then return cached; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':shared-unassigned:' || p_session_id::text,0));
  select * into session_row from timegenie.unassigned_sessions
  where workspace_id=p_workspace_id and id=p_session_id for update;
  if not found then raise exception 'NOT_FOUND: shared unassigned session'; end if;
  if session_row.state in ('resolved','discarded') then
    return jsonb_build_object(
      'accepted',false,
      'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_session_id::text)->'data'
    );
  end if;
  if session_row.version <> p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  server_resolved_at := clock_timestamp();
  update timegenie.unassigned_segments
  set ended_at=least(server_resolved_at,greatest(started_at,coalesce(ended_at,server_resolved_at))),
      duration_seconds=greatest(0,extract(epoch from (least(server_resolved_at,greatest(started_at,coalesce(ended_at,server_resolved_at)))-started_at))::bigint)
  where session_id=p_session_id;
  update timegenie.unassigned_sessions
  set state=case when p_resolution_type='discard' then 'discarded' else 'resolved' end,
      duration_seconds=(select coalesce(sum(duration_seconds),0) from timegenie.unassigned_segments where session_id=p_session_id),
      resolution_type=p_resolution_type,
      generated_entry_id=null,
      resolved_at=server_resolved_at,last_ended_at=server_resolved_at,updated_at=server_resolved_at,
      resolution_operation_id=p_operation_id,shared_source='cloud',migration_state='adopted',version=version+1
  where id=p_session_id;
  result_value := jsonb_build_object(
    'accepted',true,
    'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_session_id::text)->'data'
  );
  perform timegenie.record_processed_operation(
    p_workspace_id,p_operation_id,p_device_id,'unassigned_resolve_shared',
    jsonb_build_object('deviceId',p_device_id,'sessionId',p_session_id,'expectedVersion',p_expected_version,'resolutionType',p_resolution_type,'payload',coalesce(p_payload,'{}'::jsonb)),
    result_value
  );
  return result_value;
end $$;

create or replace function timegenie.unassigned_resolve_non_work(
  p_workspace_id uuid, p_session_id uuid, p_device_id uuid, p_expected_version bigint, p_operation_id uuid, p_resolution_type text
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; cached jsonb; elapsed bigint; entry_id uuid;
begin
  if p_resolution_type not in ('break','discard') then raise exception 'INVALID_RESOLUTION'; end if;
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'unassigned_resolve_' || p_resolution_type,
    jsonb_build_object('deviceId', p_device_id, 'sessionId', p_session_id, 'expectedVersion', p_expected_version)
  );
  if cached is not null then return cached; end if;
  select * into session_row from timegenie.unassigned_sessions where id = p_session_id and workspace_id = p_workspace_id for update;
  if not found or session_row.state not in ('collecting','awaiting_resolution') then raise exception 'SESSION_ALREADY_RESOLVED'; end if;
  if session_row.version <> p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  update timegenie.unassigned_segments set ended_at = now(), duration_seconds = greatest(0, extract(epoch from (now() - started_at))::bigint) where session_id = p_session_id and ended_at is null;
  select coalesce(sum(duration_seconds),0) into elapsed from timegenie.unassigned_segments where session_id = p_session_id;
  if p_resolution_type in ('break','discard') then
    insert into timegenie.time_entries(workspace_id, work_date, kind, source_type, state, label_snapshot, started_at, ended_at, duration_seconds, origin_unassigned_session_id, created_by_device_id, updated_by_device_id)
    values(p_workspace_id, session_row.work_date, 'break', 'unassigned', 'ended', case when p_resolution_type = 'break' then '休息时间' else '无效时间' end, session_row.first_started_at, now(), elapsed, session_row.id, p_device_id, p_device_id) returning id into entry_id;
  end if;
  update timegenie.unassigned_sessions set state = case when p_resolution_type = 'discard' then 'discarded' else 'resolved' end, resolution_type = p_resolution_type, generated_entry_id = entry_id, duration_seconds = elapsed, last_ended_at = now(), resolved_at = now(), updated_at = now(), version = version + 1 where id = p_session_id;
  cached := jsonb_build_object('sessionId', p_session_id, 'generatedEntryId', entry_id, 'resolutionType', p_resolution_type, 'elapsedSeconds', elapsed, 'requiredMinutes', case when elapsed > 0 then greatest(1, ceil(elapsed / 60.0)::integer) else 0 end);
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'unassigned_resolve_' || p_resolution_type,
    jsonb_build_object('deviceId', p_device_id, 'sessionId', p_session_id, 'expectedVersion', p_expected_version),
    cached
  );
  return cached;
end $$;

create or replace function timegenie.unassigned_resolve_break(p_workspace_id uuid, p_session_id uuid, p_device_id uuid, p_expected_version bigint, p_allocations jsonb, p_operation_id uuid)
returns jsonb language sql security definer set search_path = timegenie, extensions, pg_catalog as $$ select timegenie.unassigned_resolve_non_work(p_workspace_id, p_session_id, p_device_id, p_expected_version, p_operation_id, 'break'); $$;

create or replace function timegenie.unassigned_discard(p_workspace_id uuid, p_session_id uuid, p_device_id uuid, p_expected_version bigint, p_allocations jsonb, p_operation_id uuid)
returns jsonb language sql security definer set search_path = timegenie, extensions, pg_catalog as $$ select timegenie.unassigned_resolve_non_work(p_workspace_id, p_session_id, p_device_id, p_expected_version, p_operation_id, 'discard'); $$;

create or replace function timegenie.cloud_snapshot_get(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  return jsonb_build_object(
    'subjects', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.subjects where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'work_days', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.work_days where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'app_settings', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.app_settings where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'integration_configs', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.integration_configs where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'external_bindings', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.external_bindings where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'tasks', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.tasks where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'task_status_events', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.task_status_events where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'task_day_plans', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.task_day_plans where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'task_daily_estimates', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.task_daily_estimates where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'task_recurrence_rules', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.task_recurrence_rules where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'task_occurrences', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.task_occurrences where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'time_entries', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.time_entries where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'time_segments', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.time_segments where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'time_allocations', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.time_allocations where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'actual_time_adjustments', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.actual_time_adjustments where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'unassigned_sessions', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.unassigned_sessions where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'unassigned_segments', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.unassigned_segments where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'report_templates', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.report_templates where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'reports', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.reports where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'report_tasks', coalesce((select jsonb_agg(to_jsonb(row_value)) from (select * from timegenie.report_tasks where workspace_id = p_workspace_id) row_value), '[]'::jsonb),
    'latest_change_seq', coalesce((select max(change_seq) from timegenie.workspace_changes where workspace_id = p_workspace_id), 0)
  );
end $$;

create or replace function timegenie.migration_import_snapshot(
  p_workspace_id uuid, p_operation_id uuid, p_device_id uuid, p_snapshot jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare row_data jsonb; cached jsonb; imported_subjects integer := 0; imported_tasks integer := 0; imported_entries integer := 0; imported_reports integer := 0;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    'migration_import_snapshot',
    jsonb_build_object('deviceId', p_device_id, 'snapshot', coalesce(p_snapshot, '{}'::jsonb))
  );
  if cached is not null then return cached; end if;
  if not exists(select 1 from timegenie.devices where id = p_device_id and workspace_id = p_workspace_id and revoked_at is null) then
    raise exception 'DEVICE_NOT_REGISTERED';
  end if;
  if exists(select 1 from timegenie.tasks where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.task_day_plans where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.task_daily_estimates where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.task_recurrence_rules where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.task_occurrences where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.work_days where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.time_entries where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.unassigned_sessions where workspace_id = p_workspace_id)
     or exists(select 1 from timegenie.reports where workspace_id = p_workspace_id) then
    raise exception 'MIGRATION_TARGET_NOT_EMPTY';
  end if;
  delete from timegenie.report_templates where workspace_id = p_workspace_id;
  delete from timegenie.app_settings where workspace_id = p_workspace_id;
  delete from timegenie.subjects where workspace_id = p_workspace_id;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'subjects', '[]'::jsonb)) loop
    insert into timegenie.subjects(id, workspace_id, name, sort_order, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'name', coalesce((row_data->>'sort_order')::integer,0), to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set name = excluded.name, sort_order = excluded.sort_order, updated_at = excluded.updated_at, version = greatest(timegenie.subjects.version, excluded.version), deleted_at = excluded.deleted_at;
    imported_subjects := imported_subjects + 1;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'tasks', '[]'::jsonb)) loop
    insert into timegenie.tasks(id, workspace_id, subject_id, parent_id, title, status, planned_date, planned_time, estimate_minutes, note, project_name, solution_name, source_type, source_ref, sort_order, completed_at, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at, day_instance_date, day_instance_kind, day_instance_source_task_id)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'subject_id')::uuid, null, row_data->>'title', row_data->>'status', nullif(row_data->>'planned_date','')::date, nullif(row_data->>'planned_time','')::time, nullif(row_data->>'estimate_minutes','')::integer, row_data->>'note', row_data->>'project_name', row_data->>'solution_name', case when row_data->>'source_type' in ('manual','obsidian_import','timer_quick_create') then row_data->>'source_type' else 'migration' end, row_data->>'source_ref', coalesce((row_data->>'sort_order')::integer,0), case when row_data->>'completed_at' is null then null else to_timestamp((row_data->>'completed_at')::double precision / 1000) end, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end, nullif(row_data->>'day_instance_date','')::date, nullif(row_data->>'day_instance_kind',''), nullif(row_data->>'day_instance_source_task_id','')::uuid)
    on conflict(id) do update set parent_id = null, title = excluded.title, status = excluded.status, planned_date = excluded.planned_date, planned_time = excluded.planned_time, estimate_minutes = excluded.estimate_minutes, note = excluded.note, project_name = excluded.project_name, solution_name = excluded.solution_name, sort_order = excluded.sort_order, completed_at = excluded.completed_at, updated_at = excluded.updated_at, version = greatest(timegenie.tasks.version, excluded.version), deleted_at = excluded.deleted_at, day_instance_date = excluded.day_instance_date, day_instance_kind = excluded.day_instance_kind, day_instance_source_task_id = excluded.day_instance_source_task_id;
    imported_tasks := imported_tasks + 1;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'tasks', '[]'::jsonb)) loop
    if row_data->>'parent_id' is not null and row_data->>'parent_id' <> '' then
      update timegenie.tasks set parent_id = (row_data->>'parent_id')::uuid where id = (row_data->>'id')::uuid and workspace_id = p_workspace_id;
    end if;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'work_days', '[]'::jsonb)) loop
    insert into timegenie.work_days(workspace_id, work_date, timezone, work_period_text, note, settled_at, created_at, updated_at, version)
    values(p_workspace_id, (row_data->>'work_date')::date, row_data->>'timezone', row_data->>'work_period_text', row_data->>'note', case when row_data->>'settled_at' is null then null else to_timestamp((row_data->>'settled_at')::double precision / 1000) end, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(workspace_id, work_date) do update set timezone = excluded.timezone, work_period_text = excluded.work_period_text, note = excluded.note, settled_at = excluded.settled_at, updated_at = excluded.updated_at, version = greatest(timegenie.work_days.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'app_settings', '[]'::jsonb)) loop
    insert into timegenie.app_settings(workspace_id, key, value_json, updated_at, version)
    values(p_workspace_id, row_data->>'key', coalesce(row_data->'value_json', 'null'::jsonb), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(workspace_id, key) do update set value_json = excluded.value_json, updated_at = excluded.updated_at, version = greatest(timegenie.app_settings.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'integration_configs', '[]'::jsonb)) loop
    insert into timegenie.integration_configs(workspace_id, provider, enabled, config_json, updated_at, version)
    values(p_workspace_id, row_data->>'provider', coalesce((row_data->>'enabled')::integer,0) <> 0, coalesce(row_data->'config_json', '{}'::jsonb), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(workspace_id, provider) do update set enabled = excluded.enabled, config_json = excluded.config_json, updated_at = excluded.updated_at, version = greatest(timegenie.integration_configs.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'external_bindings', '[]'::jsonb)) loop
    insert into timegenie.external_bindings(id, workspace_id, provider, entity_type, entity_id, external_id, external_revision, last_synced_hash, last_synced_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'provider', row_data->>'entity_type', (row_data->>'entity_id')::uuid, row_data->>'external_id', row_data->>'external_revision', row_data->>'last_synced_hash', case when row_data->>'last_synced_at' is null then null else to_timestamp((row_data->>'last_synced_at')::double precision / 1000) end)
    on conflict(workspace_id, provider, entity_type, entity_id) do update set external_id = excluded.external_id, external_revision = excluded.external_revision, last_synced_hash = excluded.last_synced_hash, last_synced_at = excluded.last_synced_at;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'task_status_events', '[]'::jsonb)) loop
    insert into timegenie.task_status_events(id, workspace_id, task_id, status, occurred_at, source_type, created_at)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'task_id')::uuid, row_data->>'status', to_timestamp((row_data->>'occurred_at')::double precision / 1000), row_data->>'source_type', to_timestamp((row_data->>'created_at')::double precision / 1000))
    on conflict(id) do nothing;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'task_day_plans', '[]'::jsonb)) loop
    insert into timegenie.task_day_plans(workspace_id, task_id, work_date, state, instance_task_id, created_at, updated_at, version)
    values(p_workspace_id, (row_data->>'task_id')::uuid, (row_data->>'work_date')::date, row_data->>'state', nullif(row_data->>'instance_task_id','')::uuid, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(task_id, work_date) do update set state = excluded.state, instance_task_id = excluded.instance_task_id, updated_at = excluded.updated_at, version = greatest(timegenie.task_day_plans.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'task_daily_estimates', '[]'::jsonb)) loop
    insert into timegenie.task_daily_estimates(workspace_id, task_id, work_date, estimate_minutes, created_at, updated_at, version)
    values(p_workspace_id, (row_data->>'task_id')::uuid, (row_data->>'work_date')::date, (row_data->>'estimate_minutes')::integer, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(task_id, work_date) do update set estimate_minutes = excluded.estimate_minutes, updated_at = excluded.updated_at, version = greatest(timegenie.task_daily_estimates.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'task_recurrence_rules', '[]'::jsonb)) loop
    insert into timegenie.task_recurrence_rules(id, workspace_id, task_id, frequency, weekdays_mask, effective_start, effective_end, created_at, updated_at, version)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'task_id')::uuid, row_data->>'frequency', nullif(row_data->>'weekdays_mask','')::integer, (row_data->>'effective_start')::date, nullif(row_data->>'effective_end','')::date, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(id) do update set frequency = excluded.frequency, weekdays_mask = excluded.weekdays_mask, effective_start = excluded.effective_start, effective_end = excluded.effective_end, updated_at = excluded.updated_at, version = greatest(timegenie.task_recurrence_rules.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'task_occurrences', '[]'::jsonb)) loop
    insert into timegenie.task_occurrences(workspace_id, task_id, occurrence_date, origin, status, completed_at, created_at, updated_at, version)
    values(p_workspace_id, (row_data->>'task_id')::uuid, (row_data->>'occurrence_date')::date, row_data->>'origin', row_data->>'status', case when row_data->>'completed_at' is null then null else to_timestamp((row_data->>'completed_at')::double precision / 1000) end, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(task_id, occurrence_date) do update set origin = excluded.origin, status = excluded.status, completed_at = excluded.completed_at, updated_at = excluded.updated_at, version = greatest(timegenie.task_occurrences.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'time_entries', '[]'::jsonb)) loop
    insert into timegenie.time_entries(id, workspace_id, work_date, kind, source_type, state, default_task_id, label_snapshot, started_at, ended_at, duration_seconds, note, origin_unassigned_session_id, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'work_date')::date, row_data->>'kind', row_data->>'source_type', row_data->>'state', nullif(row_data->>'default_task_id','')::uuid, row_data->>'label_snapshot', to_timestamp((row_data->>'started_at')::double precision / 1000), case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision / 1000) end, coalesce((row_data->>'duration_seconds')::bigint,0), row_data->>'note', nullif(row_data->>'origin_unassigned_session_id','')::uuid, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set state = excluded.state, ended_at = excluded.ended_at, duration_seconds = excluded.duration_seconds, note = excluded.note, updated_at = excluded.updated_at, version = greatest(timegenie.time_entries.version, excluded.version), deleted_at = excluded.deleted_at;
    imported_entries := imported_entries + 1;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'time_segments', '[]'::jsonb)) loop
    insert into timegenie.time_segments(id, workspace_id, entry_id, sequence_no, started_at, ended_at, duration_seconds)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'entry_id')::uuid, (row_data->>'sequence_no')::integer, to_timestamp((row_data->>'started_at')::double precision / 1000), case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision / 1000) end, coalesce((row_data->>'duration_seconds')::bigint,0))
    on conflict(id) do update set ended_at = excluded.ended_at, duration_seconds = excluded.duration_seconds;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'time_allocations', '[]'::jsonb)) loop
    insert into timegenie.time_allocations(id, workspace_id, entry_id, task_id, minutes, note, created_at, updated_at, version)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'entry_id')::uuid, (row_data->>'task_id')::uuid, (row_data->>'minutes')::integer, row_data->>'note', to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(id) do update set task_id = excluded.task_id, minutes = excluded.minutes, note = excluded.note, updated_at = excluded.updated_at, version = greatest(timegenie.time_allocations.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'unassigned_sessions', '[]'::jsonb)) loop
    insert into timegenie.unassigned_sessions(id, workspace_id, work_date, state, threshold_seconds, duration_seconds, first_started_at, last_ended_at, prompted_at, resolution_type, generated_entry_id, resolved_at, created_at, updated_at, version)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'work_date')::date, row_data->>'state', coalesce((row_data->>'threshold_seconds')::integer,300), coalesce((row_data->>'duration_seconds')::bigint,0), to_timestamp((row_data->>'first_started_at')::double precision / 1000), case when row_data->>'last_ended_at' is null then null else to_timestamp((row_data->>'last_ended_at')::double precision / 1000) end, case when row_data->>'prompted_at' is null then null else to_timestamp((row_data->>'prompted_at')::double precision / 1000) end, row_data->>'resolution_type', nullif(row_data->>'generated_entry_id','')::uuid, case when row_data->>'resolved_at' is null then null else to_timestamp((row_data->>'resolved_at')::double precision / 1000) end, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(id) do update set state = excluded.state, duration_seconds = excluded.duration_seconds, last_ended_at = excluded.last_ended_at, prompted_at = excluded.prompted_at, resolution_type = excluded.resolution_type, generated_entry_id = excluded.generated_entry_id, resolved_at = excluded.resolved_at, updated_at = excluded.updated_at, version = greatest(timegenie.unassigned_sessions.version, excluded.version);
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'unassigned_segments', '[]'::jsonb)) loop
    insert into timegenie.unassigned_segments(id, workspace_id, session_id, sequence_no, started_at, ended_at, duration_seconds, lease_token)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'session_id')::uuid, (row_data->>'sequence_no')::integer, to_timestamp((row_data->>'started_at')::double precision / 1000), case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision / 1000) end, coalesce((row_data->>'duration_seconds')::bigint,0), nullif(row_data->>'lease_token','')::uuid)
    on conflict(id) do update set ended_at = excluded.ended_at, duration_seconds = excluded.duration_seconds, lease_token = excluded.lease_token;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'report_templates', '[]'::jsonb)) loop
    insert into timegenie.report_templates(id, workspace_id, report_type, subject_id, name, description, content, is_default, is_builtin, sort_order, created_at, updated_at, version, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'report_type', null, coalesce(nullif(btrim(row_data->>'name'),''), '迁移模板 - ' || left(row_data->>'id',8)), nullif(row_data->>'description',''), row_data->>'content', coalesce((row_data->>'is_default')::boolean,false), coalesce((row_data->>'is_builtin')::integer,0) <> 0, coalesce((row_data->>'sort_order')::integer,0), to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1), case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set report_type=excluded.report_type, subject_id=null, name=excluded.name, description=excluded.description, content=excluded.content, is_default=excluded.is_default, is_builtin=excluded.is_builtin, sort_order=excluded.sort_order, updated_at = excluded.updated_at, version = greatest(timegenie.report_templates.version, excluded.version), deleted_at = excluded.deleted_at;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'reports', '[]'::jsonb)) loop
    insert into timegenie.reports(id, workspace_id, report_type, subject_id, period_start, period_end, reference_date, template_id, markdown_content, content_source, generation_count, input_revision_hash, generated_at, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'report_type', (row_data->>'subject_id')::uuid, (row_data->>'period_start')::date, (row_data->>'period_end')::date, (row_data->>'reference_date')::date, nullif(row_data->>'template_id','')::uuid, row_data->>'markdown_content', row_data->>'content_source', coalesce((row_data->>'generation_count')::integer,1), row_data->>'input_revision_hash', case when row_data->>'generated_at' is null then null else to_timestamp((row_data->>'generated_at')::double precision / 1000) end, to_timestamp((row_data->>'created_at')::double precision / 1000), to_timestamp((row_data->>'updated_at')::double precision / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set markdown_content = excluded.markdown_content, content_source = excluded.content_source, generation_count = excluded.generation_count, input_revision_hash = excluded.input_revision_hash, generated_at = excluded.generated_at, updated_at = excluded.updated_at, version = greatest(timegenie.reports.version, excluded.version), deleted_at = excluded.deleted_at;
    imported_reports := imported_reports + 1;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'report_tasks', '[]'::jsonb)) loop
    insert into timegenie.report_tasks(report_id, task_id, workspace_id, sort_order, title_snapshot, path_snapshot)
    values((row_data->>'report_id')::uuid, (row_data->>'task_id')::uuid, p_workspace_id, (row_data->>'sort_order')::integer, row_data->>'title_snapshot', row_data->>'path_snapshot')
    on conflict(report_id, task_id) do update set sort_order = excluded.sort_order, title_snapshot = excluded.title_snapshot, path_snapshot = excluded.path_snapshot;
  end loop;
  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    'migration_import_snapshot',
    jsonb_build_object('deviceId', p_device_id, 'snapshot', coalesce(p_snapshot, '{}'::jsonb)),
    jsonb_build_object('accepted', true, 'subjects', imported_subjects, 'tasks', imported_tasks, 'timeEntries', imported_entries, 'reports', imported_reports)
  );
  return jsonb_build_object('accepted', true, 'subjects', imported_subjects, 'tasks', imported_tasks, 'timeEntries', imported_entries, 'reports', imported_reports);
end $$;

create or replace function timegenie.cloud_incremental_entity_get(
  p_workspace_id uuid, p_entity_type text, p_entity_id text
) returns jsonb language plpgsql stable security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare entity_value jsonb;
declare key_parts text[];
declare result_entity_type text := p_entity_type;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  key_parts := string_to_array(p_entity_id, '|');
  entity_value := case p_entity_type
    when 'subjects' then (select to_jsonb(row_value) from timegenie.subjects row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'work_days' then (select to_jsonb(row_value) from timegenie.work_days row_value where workspace_id = p_workspace_id and work_date::text = p_entity_id)
    when 'app_settings' then (select to_jsonb(row_value) from timegenie.app_settings row_value where workspace_id = p_workspace_id and key = p_entity_id)
    when 'tasks' then (select to_jsonb(row_value) from timegenie.tasks row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'task_status_events' then (select to_jsonb(row_value) from timegenie.task_status_events row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'task_day_plans' then (select to_jsonb(row_value) from timegenie.task_day_plans row_value where workspace_id = p_workspace_id and task_id::text = key_parts[1] and work_date::text = key_parts[2])
    when 'task_daily_estimates' then (select to_jsonb(row_value) from timegenie.task_daily_estimates row_value where workspace_id = p_workspace_id and task_id::text = key_parts[1] and work_date::text = key_parts[2])
    when 'task_recurrence_rules' then jsonb_build_object(
      'task_id', p_entity_id,
      'rules', coalesce((select jsonb_agg(to_jsonb(row_value) order by effective_start, id) from timegenie.task_recurrence_rules row_value where workspace_id = p_workspace_id and task_id::text = p_entity_id), '[]'::jsonb)
    )
    when 'task_occurrences' then (select to_jsonb(row_value) from timegenie.task_occurrences row_value where workspace_id = p_workspace_id and task_id::text = key_parts[1] and occurrence_date::text = key_parts[2])
    when 'unassigned_sessions' then (select to_jsonb(row_value) || jsonb_build_object(
      'segments', coalesce((select jsonb_agg(to_jsonb(segment_value) order by sequence_no, id) from timegenie.unassigned_segments segment_value where workspace_id = p_workspace_id and session_id = row_value.id), '[]'::jsonb)
    ) from timegenie.unassigned_sessions row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'time_entries' then (select to_jsonb(row_value) || jsonb_build_object(
      'segments', coalesce((select jsonb_agg(to_jsonb(segment_value) order by sequence_no, id) from timegenie.time_segments segment_value where workspace_id = p_workspace_id and entry_id = row_value.id), '[]'::jsonb),
      'allocations', coalesce((select jsonb_agg(to_jsonb(allocation_value) order by created_at, id) from timegenie.time_allocations allocation_value where workspace_id = p_workspace_id and entry_id = row_value.id), '[]'::jsonb)
    ) from timegenie.time_entries row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'time_segments' then (select to_jsonb(row_value) || jsonb_build_object(
      'segments', coalesce((select jsonb_agg(to_jsonb(segment_value) order by sequence_no, id) from timegenie.time_segments segment_value where workspace_id = p_workspace_id and entry_id = row_value.id), '[]'::jsonb),
      'allocations', coalesce((select jsonb_agg(to_jsonb(allocation_value) order by created_at, id) from timegenie.time_allocations allocation_value where workspace_id = p_workspace_id and entry_id = row_value.id), '[]'::jsonb)
    ) from timegenie.time_entries row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'time_allocations' then (select to_jsonb(row_value) || jsonb_build_object(
      'segments', coalesce((select jsonb_agg(to_jsonb(segment_value) order by sequence_no, id) from timegenie.time_segments segment_value where workspace_id = p_workspace_id and entry_id = row_value.id), '[]'::jsonb),
      'allocations', coalesce((select jsonb_agg(to_jsonb(allocation_value) order by created_at, id) from timegenie.time_allocations allocation_value where workspace_id = p_workspace_id and entry_id = row_value.id), '[]'::jsonb)
    ) from timegenie.time_entries row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'actual_time_adjustments' then (select to_jsonb(row_value) from timegenie.actual_time_adjustments row_value where workspace_id=p_workspace_id and id::text=p_entity_id)
    when 'report_templates' then (select to_jsonb(row_value) from timegenie.report_templates row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'reports' then (select to_jsonb(row_value) || jsonb_build_object(
      'report_tasks', coalesce((select jsonb_agg(to_jsonb(task_value) order by sort_order, task_id) from timegenie.report_tasks task_value where workspace_id = p_workspace_id and report_id = row_value.id), '[]'::jsonb)
    ) from timegenie.reports row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'report_tasks' then (select to_jsonb(row_value) || jsonb_build_object(
      'report_tasks', coalesce((select jsonb_agg(to_jsonb(task_value) order by sort_order, task_id) from timegenie.report_tasks task_value where workspace_id = p_workspace_id and report_id = row_value.id), '[]'::jsonb)
    ) from timegenie.reports row_value where workspace_id = p_workspace_id and id::text = p_entity_id)
    when 'integration_configs' then (select to_jsonb(row_value) from timegenie.integration_configs row_value where workspace_id = p_workspace_id and provider = p_entity_id)
    when 'external_bindings' then (select to_jsonb(row_value) from timegenie.external_bindings row_value where workspace_id = p_workspace_id and provider = key_parts[1] and entity_type = key_parts[2] and entity_id::text = key_parts[3])
    else null
  end;
  if p_entity_type in ('time_segments', 'time_allocations') then result_entity_type := 'time_entries'; end if;
  if p_entity_type = 'report_tasks' then result_entity_type := 'reports'; end if;
  return jsonb_build_object('entity_type', result_entity_type, 'source_entity_type', p_entity_type, 'entity_id', p_entity_id, 'deleted', entity_value is null, 'data', entity_value);
end $$;

create or replace function timegenie.cloud_incremental_pull(
  p_workspace_id uuid, p_device_id uuid, p_after_change_seq bigint default 0, p_limit integer default 200
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare normalized_limit integer := greatest(1, least(coalesce(p_limit, 200), 1000));
declare latest_seq bigint;
declare covered_seq bigint;
declare change_values jsonb;
declare entity_values jsonb;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_REVOKED'; end if;
  select coalesce(max(change_seq), 0) into latest_seq from timegenie.workspace_changes where workspace_id = p_workspace_id;
  with selected_changes as (
    select change_seq, workspace_id, entity_type, entity_id, operation, entity_version, changed_by_device_id, changed_at
    from timegenie.workspace_changes
    where workspace_id = p_workspace_id and change_seq > greatest(coalesce(p_after_change_seq, 0), 0)
    order by change_seq limit normalized_limit
  )
  select coalesce(jsonb_agg(to_jsonb(row_value) order by change_seq), '[]'::jsonb), coalesce(max(change_seq), greatest(coalesce(p_after_change_seq, 0), 0))
  into change_values, covered_seq from selected_changes row_value;
  with selected_changes as (
    select change_seq, entity_type, entity_id from timegenie.workspace_changes
    where workspace_id = p_workspace_id and change_seq > greatest(coalesce(p_after_change_seq, 0), 0)
    order by change_seq limit normalized_limit
  ), latest_entities as (
    select distinct on (entity_type, entity_id) entity_type, entity_id, change_seq
    from selected_changes order by entity_type, entity_id, change_seq desc
  )
  select coalesce(jsonb_agg(
    timegenie.cloud_incremental_entity_get(p_workspace_id, entity_type, entity_id)
      || jsonb_build_object('change_seq', change_seq)
    order by change_seq
  ), '[]'::jsonb)
  into entity_values from latest_entities;
  return jsonb_build_object(
    'changes', change_values, 'entities', entity_values,
    'covered_change_seq', covered_seq, 'latest_change_seq', latest_seq,
    'has_more', covered_seq < latest_seq, 'reset_required', false
  );
end $$;

-- Apply one complete entity image. The desktop client sends the image after
-- its local SQLite transaction commits. Keeping the operation idempotent and
-- version checked here prevents an offline retry from becoming last-write-wins.
create or replace function timegenie.cloud_apply_patch(
  p_workspace_id uuid,
  p_device_id uuid,
  p_operation_id uuid,
  p_operation_type text,
  p_entity_type text,
  p_entity_id text,
  p_base_version bigint,
  p_payload jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare current_version bigint; current_unassigned_state text; cached jsonb; result_value jsonb; row_data jsonb; payload_version bigint; current_task_version bigint; current_rule_version bigint; current_rule_id uuid; current_rule_start date; target_rule jsonb; expected_rule_count integer; actual_rule_count integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not exists(select 1 from timegenie.devices where id = p_device_id and workspace_id = p_workspace_id and revoked_at is null) then
    raise exception 'DEVICE_NOT_REGISTERED';
  end if;
  cached := timegenie.processed_operation_result(
    p_workspace_id,
    p_operation_id,
    p_operation_type,
    jsonb_build_object('deviceId', p_device_id, 'entityType', p_entity_type, 'entityId', p_entity_id, 'baseVersion', p_base_version, 'payload', coalesce(p_payload, '{}'::jsonb))
  );
  if cached is not null then return cached; end if;

  row_data := coalesce(p_payload, '{}'::jsonb);

  if p_entity_type in ('subject','task','time_entry','actual_time_adjustment','unassigned_session','report','report_template') then
    if p_entity_id is null or row_data->>'id' is distinct from p_entity_id then
      raise exception 'VALIDATION_ERROR: entity id does not match payload id';
    end if;
  elsif p_entity_type = 'app_setting' then
    if p_entity_id is null or row_data->>'key' is distinct from p_entity_id then
      raise exception 'VALIDATION_ERROR: entity id does not match setting key';
    end if;
  elsif p_entity_type = 'integration_config' then
    if p_entity_id is null or row_data->>'provider' is distinct from p_entity_id then
      raise exception 'VALIDATION_ERROR: entity id does not match integration provider';
    end if;
  elsif p_entity_type = 'task_occurrence' then
    if p_entity_id is null or p_entity_id is distinct from (row_data->>'task_id') || '|' || (row_data->>'occurrence_date') then
      raise exception 'VALIDATION_ERROR: entity id does not match task occurrence';
    end if;
  elsif p_entity_type = 'task_daily_estimate' then
    if p_entity_id is null or p_entity_id is distinct from (row_data->>'task_id') || '|' || (row_data->>'work_date') then
      raise exception 'VALIDATION_ERROR: entity id does not match task daily estimate';
    end if;
    if not exists(
      select 1 from timegenie.tasks
      where workspace_id = p_workspace_id and id = (row_data->>'task_id')::uuid and deleted_at is null
    ) then
      raise exception 'NOT_FOUND: task does not exist';
    end if;
    if not coalesce((row_data->>'deleted')::boolean, false)
       and coalesce((row_data->>'estimate_minutes')::integer, 0) <= 0 then
       raise exception 'VALIDATION_ERROR: daily estimate minutes must be positive';
    end if;
  elsif p_entity_type = 'task_day_plan' then
    if p_entity_id is null or p_entity_id is distinct from (row_data->>'task_id') || '|' || (row_data->>'work_date') then
      raise exception 'VALIDATION_ERROR: entity id does not match task day plan';
    end if;
    if not exists(
      select 1 from timegenie.tasks
      where workspace_id = p_workspace_id and id = (row_data->>'task_id')::uuid and deleted_at is null
    ) then
      raise exception 'NOT_FOUND: task does not exist';
    end if;
    if coalesce(row_data->>'state','') not in ('included','excluded') then
      raise exception 'VALIDATION_ERROR: invalid task day plan state';
    end if;
  elsif p_entity_type = 'task_recurrence_rule' then
    if p_entity_id is null or row_data->>'task_id' is distinct from p_entity_id then
      raise exception 'VALIDATION_ERROR: entity id does not match task recurrence rule';
    end if;
    if coalesce(row_data->>'action','') not in ('save', 'close') or jsonb_typeof(row_data->'rules') is distinct from 'array' then
      raise exception 'VALIDATION_ERROR: invalid task recurrence rule operation';
    end if;
  elsif p_entity_type = 'external_binding' then
    if p_entity_id is null or p_entity_id is distinct from (row_data->>'provider') || '|' || (row_data->>'entity_type') || '|' || (row_data->>'entity_id') then
      raise exception 'VALIDATION_ERROR: entity id does not match external binding identity';
    end if;
  end if;

  if p_entity_type in ('subject','task','time_entry','actual_time_adjustment','report','report_template','app_setting','integration_config','task_occurrence','task_day_plan','task_daily_estimate') then
    case p_entity_type
      when 'subject' then select version into current_version from timegenie.subjects where workspace_id = p_workspace_id and id = p_entity_id::uuid;
      when 'task' then select version into current_version from timegenie.tasks where workspace_id = p_workspace_id and id = p_entity_id::uuid;
      when 'time_entry' then select version into current_version from timegenie.time_entries where workspace_id = p_workspace_id and id = p_entity_id::uuid;
      when 'actual_time_adjustment' then select version into current_version from timegenie.actual_time_adjustments where workspace_id = p_workspace_id and id = p_entity_id::uuid;
      when 'report' then select version into current_version from timegenie.reports where workspace_id = p_workspace_id and id = p_entity_id::uuid;
      when 'report_template' then select version into current_version from timegenie.report_templates where workspace_id = p_workspace_id and id = p_entity_id::uuid;
      when 'app_setting' then select version into current_version from timegenie.app_settings where workspace_id = p_workspace_id and key = row_data->>'key';
      when 'integration_config' then select version into current_version from timegenie.integration_configs where workspace_id = p_workspace_id and provider = row_data->>'provider';
      when 'task_occurrence' then select version into current_version from timegenie.task_occurrences where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and occurrence_date = (row_data->>'occurrence_date')::date;
      when 'task_day_plan' then select version into current_version from timegenie.task_day_plans where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and work_date = (row_data->>'work_date')::date;
      when 'task_daily_estimate' then select version into current_version from timegenie.task_daily_estimates where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and work_date = (row_data->>'work_date')::date;
      else current_version := p_base_version;
    end case;

    payload_version := coalesce((row_data->>'version')::bigint, 1);
    if p_entity_type = 'task_daily_estimate' and coalesce((row_data->>'deleted')::boolean, false) and current_version is null then
      null;
    elsif p_base_version is null and current_version is not null then
      raise exception 'SYNC_CONFLICT: expected new entity, current version %', current_version;
    elsif p_base_version is not null and current_version is distinct from p_base_version then
      raise exception 'SYNC_CONFLICT: expected version %, current version %', p_base_version, current_version;
    elsif p_base_version is not null and payload_version <> p_base_version + 1 then
      raise exception 'VERSION_CONFLICT: payload version % must follow base version %', payload_version, p_base_version;
    elsif p_base_version is null and p_entity_type <> 'task_occurrence' and payload_version <> 1 then
      raise exception 'VERSION_CONFLICT: new entity payload version must be 1';
    end if;
  elsif p_entity_type = 'task_recurrence_rule' then
    select version into current_task_version from timegenie.tasks
    where workspace_id = p_workspace_id and id = (row_data->>'task_id')::uuid and deleted_at is null;
    if current_task_version is null then raise exception 'NOT_FOUND: task does not exist'; end if;
    if current_task_version is distinct from (row_data->>'task_expected_version')::bigint then
      raise exception 'SYNC_CONFLICT: expected task version %, current version %', row_data->>'task_expected_version', current_task_version;
    end if;
    if exists(select 1 from timegenie.tasks where workspace_id = p_workspace_id and parent_id = (row_data->>'task_id')::uuid and deleted_at is null) then
      raise exception 'TASK_NOT_LEAF: only leaf tasks can recur';
    end if;
    if exists(select 1 from timegenie.tasks where workspace_id = p_workspace_id and id = (row_data->>'task_id')::uuid and status = 'done') then
      raise exception 'TASK_COMPLETED: completed tasks cannot recur';
    end if;
    select id, version, effective_start into current_rule_id, current_rule_version, current_rule_start
    from timegenie.task_recurrence_rules
    where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and effective_end is null
    order by effective_start desc limit 1;
    if p_base_version is null and current_rule_version is not null then
      raise exception 'SYNC_CONFLICT: expected no active recurrence rule, current version %', current_rule_version;
    elsif p_base_version is not null and current_rule_version is distinct from p_base_version then
      raise exception 'SYNC_CONFLICT: expected recurrence version %, current version %', p_base_version, current_rule_version;
    end if;
    if (row_data->>'task_version')::bigint <> current_task_version + 1 then
      raise exception 'VERSION_CONFLICT: recurrence task version must follow current task version';
    end if;
    if row_data->>'action' = 'save' then
      if coalesce(row_data->>'frequency','') not in ('daily','weekdays','weekly') then
        raise exception 'VALIDATION_ERROR: invalid recurrence frequency';
      end if;
      if row_data->>'frequency' = 'weekly' then
        if coalesce((row_data->>'weekdays_mask')::integer, 0) not between 1 and 127 then
          raise exception 'VALIDATION_ERROR: weekly recurrence requires weekdays mask';
        end if;
      elsif row_data->'weekdays_mask' is not null and row_data->'weekdays_mask' <> 'null'::jsonb then
        raise exception 'VALIDATION_ERROR: non-weekly recurrence must not include weekdays mask';
      end if;
      target_rule := (
        select value from jsonb_array_elements(row_data->'rules') value
        where value->>'id' = row_data->>'rule_id' limit 1
      );
      if target_rule is null
         or target_rule->>'task_id' is distinct from row_data->>'task_id'
         or target_rule->>'frequency' is distinct from row_data->>'frequency'
         or target_rule->>'effective_start' is distinct from row_data->>'effective_start'
         or target_rule->>'version' is distinct from row_data->>'version'
         or coalesce(target_rule->>'weekdays_mask','') is distinct from coalesce(row_data->>'weekdays_mask','')
         or target_rule->>'effective_end' is not null then
        raise exception 'VALIDATION_ERROR: recurrence save result does not match rule snapshot';
      end if;
      if current_rule_id is null and (row_data->>'version')::bigint <> 1 then
        raise exception 'VERSION_CONFLICT: new recurrence rule version must be 1';
      elsif current_rule_id is not null and current_rule_id::text = row_data->>'rule_id'
            and (row_data->>'version')::bigint <> current_rule_version + 1 then
        raise exception 'VERSION_CONFLICT: updated recurrence rule version must follow current version';
      elsif current_rule_id is not null and current_rule_id::text <> row_data->>'rule_id'
            and (row_data->>'version')::bigint <> 1 then
        raise exception 'VERSION_CONFLICT: replacement recurrence rule version must be 1';
      end if;
    else
      if current_rule_id is null or row_data->>'rule_id' is distinct from current_rule_id::text then
        raise exception 'SYNC_CONFLICT: active recurrence rule changed';
      end if;
      if (row_data->>'version')::bigint <> current_rule_version + 1 then
        raise exception 'VERSION_CONFLICT: closed recurrence rule version must follow current version';
      end if;
      if exists(
        select 1 from jsonb_array_elements(row_data->'rules') value
        where value->>'id' = current_rule_id::text
          and (value->>'effective_end' is distinct from row_data->>'effective_end'
               or (value->>'version')::bigint <> (row_data->>'version')::bigint)
      ) then
        raise exception 'VALIDATION_ERROR: recurrence close result does not match rule snapshot';
      end if;
    end if;
  elsif p_entity_type = 'unassigned_session' then
    select version,state into current_version,current_unassigned_state from timegenie.unassigned_sessions where workspace_id = p_workspace_id and id = p_entity_id::uuid;
    payload_version := coalesce((row_data->>'version')::bigint, 1);
    if p_base_version is null and current_version is not null then
      raise exception 'SYNC_CONFLICT: expected new unassigned session, current version %', current_version;
    elsif p_base_version is not null and current_version is distinct from p_base_version then
      if p_operation_type in ('unassigned_session_pause','unassigned_session_resume','unassigned_session_awaiting_resolution')
         and current_unassigned_state is not null then
        result_value := jsonb_build_object(
          'superseded',true,
          'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_entity_id)->'data'
        );
        perform timegenie.record_processed_operation(
          p_workspace_id,p_operation_id,p_device_id,p_operation_type,
          jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payload',row_data),
          result_value
        );
        return result_value;
      end if;
      raise exception 'SYNC_CONFLICT: expected unassigned session version %, current version %', p_base_version, current_version;
    elsif p_base_version is not null and payload_version <= p_base_version then
      raise exception 'VERSION_CONFLICT: unassigned session payload version % must be above base version %', payload_version, p_base_version;
    elsif current_version is not null and payload_version <= current_version then
      raise exception 'SYNC_CONFLICT: expected unassigned session version above %, payload version %', current_version, payload_version;
    end if;
  end if;

  if p_entity_type = 'subject' then
    insert into timegenie.subjects(id, workspace_id, name, sort_order, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'name', coalesce((row_data->>'sort_order')::integer,0), to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set name = excluded.name, sort_order = excluded.sort_order, updated_at = excluded.updated_at, version = excluded.version, updated_by_device_id = p_device_id, deleted_at = excluded.deleted_at;
    result_value := jsonb_build_object('entityType','subject','entityId',p_entity_id,'version',(select version from timegenie.subjects where id = p_entity_id::uuid));
  elsif p_entity_type = 'task' then
    insert into timegenie.tasks(id, workspace_id, subject_id, parent_id, title, status, planned_date, planned_time, estimate_minutes, note, project_name, solution_name, source_type, source_ref, sort_order, completed_at, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at, day_instance_date, day_instance_kind, day_instance_source_task_id)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'subject_id')::uuid, nullif(row_data->>'parent_id','')::uuid, row_data->>'title', row_data->>'status', nullif(row_data->>'planned_date','')::date, nullif(row_data->>'planned_time','')::time, nullif(row_data->>'estimate_minutes','')::integer, row_data->>'note', row_data->>'project_name', row_data->>'solution_name', case when row_data->>'source_type' in ('manual','obsidian_import','timer_quick_create','migration') then row_data->>'source_type' else 'manual' end, row_data->>'source_ref', coalesce((row_data->>'sort_order')::integer,0), case when row_data->>'completed_at' is null then null else to_timestamp((row_data->>'completed_at')::double precision / 1000) end, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end, nullif(row_data->>'day_instance_date','')::date, nullif(row_data->>'day_instance_kind',''), nullif(row_data->>'day_instance_source_task_id','')::uuid)
    on conflict(id) do update set subject_id = excluded.subject_id, parent_id = excluded.parent_id, title = excluded.title, status = excluded.status, planned_date = excluded.planned_date, planned_time = excluded.planned_time, estimate_minutes = excluded.estimate_minutes, note = excluded.note, project_name = excluded.project_name, solution_name = excluded.solution_name, source_ref = excluded.source_ref, sort_order = excluded.sort_order, completed_at = excluded.completed_at, updated_at = excluded.updated_at, version = excluded.version, updated_by_device_id = p_device_id, deleted_at = excluded.deleted_at, day_instance_date = excluded.day_instance_date, day_instance_kind = excluded.day_instance_kind, day_instance_source_task_id = excluded.day_instance_source_task_id;
    insert into timegenie.task_status_events(id, workspace_id, task_id, status, occurred_at, source_type, created_at)
    select (item->>'id')::uuid, p_workspace_id, p_entity_id::uuid, item->>'status', to_timestamp((item->>'occurred_at')::double precision / 1000), item->>'source_type', to_timestamp((item->>'created_at')::double precision / 1000)
    from jsonb_array_elements(coalesce(row_data->'status_events','[]'::jsonb)) item
    on conflict(id) do nothing;
    result_value := jsonb_build_object('entityType','task','entityId',p_entity_id,'version',(select version from timegenie.tasks where id = p_entity_id::uuid));
  elsif p_entity_type = 'report_template' then
    insert into timegenie.report_templates(id, workspace_id, report_type, subject_id, name, description, content, is_default, is_builtin, sort_order, created_at, updated_at, version, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'report_type', null, coalesce(nullif(btrim(row_data->>'name'),''), '迁移模板 - ' || left(row_data->>'id',8)), nullif(row_data->>'description',''), row_data->>'content', coalesce((row_data->>'is_default')::boolean,false), coalesce((row_data->>'is_builtin')::boolean,false), coalesce((row_data->>'sort_order')::integer,0), to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1), case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set report_type=excluded.report_type, subject_id=null, name=excluded.name, description=excluded.description, content=excluded.content, is_default=excluded.is_default, is_builtin=excluded.is_builtin, sort_order=excluded.sort_order, updated_at=excluded.updated_at, version=excluded.version, deleted_at=excluded.deleted_at;
    result_value := jsonb_build_object('entityType','report_template','entityId',p_entity_id,'version',(select version from timegenie.report_templates where id = p_entity_id::uuid));
  elsif p_entity_type = 'time_entry' then
    insert into timegenie.time_entries(id, workspace_id, work_date, kind, source_type, state, default_task_id, label_snapshot, started_at, ended_at, duration_seconds, note, origin_unassigned_session_id, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'work_date')::date, row_data->>'kind', row_data->>'source_type', row_data->>'state', nullif(row_data->>'default_task_id','')::uuid, row_data->>'label_snapshot', to_timestamp((row_data->>'started_at')::double precision / 1000), case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision / 1000) end, coalesce((row_data->>'duration_seconds')::bigint,0), row_data->>'note', nullif(row_data->>'origin_unassigned_session_id','')::uuid, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set work_date = excluded.work_date, kind = excluded.kind, source_type = excluded.source_type, state = excluded.state, default_task_id = excluded.default_task_id, label_snapshot = excluded.label_snapshot, started_at = excluded.started_at, ended_at = excluded.ended_at, duration_seconds = excluded.duration_seconds, note = excluded.note, origin_unassigned_session_id = excluded.origin_unassigned_session_id, updated_at = excluded.updated_at, version = excluded.version, updated_by_device_id = p_device_id, deleted_at = excluded.deleted_at;
    delete from timegenie.time_segments where entry_id = p_entity_id::uuid;
    insert into timegenie.time_segments(id, workspace_id, entry_id, sequence_no, started_at, ended_at, duration_seconds)
    select (item->>'id')::uuid, p_workspace_id, p_entity_id::uuid, (item->>'sequence_no')::integer, to_timestamp((item->>'started_at')::double precision / 1000), case when item->>'ended_at' is null then null else to_timestamp((item->>'ended_at')::double precision / 1000) end, coalesce((item->>'duration_seconds')::bigint,0)
    from jsonb_array_elements(coalesce(row_data->'segments','[]'::jsonb)) item;
    delete from timegenie.time_allocations where entry_id = p_entity_id::uuid;
    insert into timegenie.time_allocations(id, workspace_id, entry_id, task_id, minutes, note, created_at, updated_at, version)
    select (item->>'id')::uuid, p_workspace_id, p_entity_id::uuid, (item->>'task_id')::uuid, (item->>'minutes')::integer, item->>'note', to_timestamp((item->>'created_at')::double precision / 1000), to_timestamp((item->>'updated_at')::double precision / 1000), coalesce((item->>'version')::bigint,1)
    from jsonb_array_elements(coalesce(row_data->'allocations','[]'::jsonb)) item;
    if row_data->'work_day' is not null and row_data->'work_day' <> 'null'::jsonb then
      insert into timegenie.work_days(workspace_id, work_date, timezone, work_period_text, note, settled_at, created_at, updated_at, version)
      values(p_workspace_id, (row_data->'work_day'->>'work_date')::date, row_data->'work_day'->>'timezone', row_data->'work_day'->>'work_period_text', row_data->'work_day'->>'note', case when row_data->'work_day'->>'settled_at' is null then null else to_timestamp((row_data->'work_day'->>'settled_at')::double precision / 1000) end, to_timestamp((row_data->'work_day'->>'created_at')::double precision / 1000), to_timestamp((row_data->'work_day'->>'updated_at')::double precision / 1000), coalesce((row_data->'work_day'->>'version')::bigint,1))
      on conflict(workspace_id, work_date) do update set timezone = excluded.timezone, work_period_text = excluded.work_period_text, note = excluded.note, settled_at = excluded.settled_at, updated_at = excluded.updated_at, version = excluded.version
      where timegenie.work_days.version <= excluded.version;
    end if;
    if nullif(row_data->>'origin_unassigned_session_id','') is not null then
      update timegenie.unassigned_sessions
      set generated_entry_id=(row_data->>'id')::uuid, updated_at=greatest(updated_at,now())
      where workspace_id=p_workspace_id
        and id=nullif(row_data->>'origin_unassigned_session_id','')::uuid
        and state in ('resolved','discarded');
    end if;
    result_value := jsonb_build_object('entityType','time_entry','entityId',p_entity_id,'version',(select version from timegenie.time_entries where id = p_entity_id::uuid));
  elsif p_entity_type = 'actual_time_adjustment' then
    if coalesce((row_data->>'deleted_at') is null, true) and not exists(
      select 1 from timegenie.tasks task
      where task.id=(row_data->>'task_id')::uuid
        and task.workspace_id=p_workspace_id
        and task.subject_id=(row_data->>'subject_id')::uuid
        and task.deleted_at is null
        and not exists(select 1 from timegenie.tasks child where child.parent_id=task.id and child.deleted_at is null)
    ) then
      raise exception 'VALIDATION_ERROR: actual adjustment task must be an active leaf in the same workspace and subject';
    end if;
    if coalesce((row_data->>'deleted_at') is null, true) and (
       (row_data->>'delta_minutes')::integer = 0
       or (row_data->>'baseline_minutes')::integer < 0
       or (row_data->>'target_minutes')::integer not between 0 and 1440
       or (row_data->>'target_minutes')::integer - (row_data->>'baseline_minutes')::integer <> (row_data->>'delta_minutes')::integer) then
      raise exception 'VALIDATION_ERROR: actual adjustment minutes are inconsistent';
    end if;
    if coalesce((row_data->>'deleted_at') is null, true) and (
      coalesce((select sum(a.minutes) from timegenie.time_allocations a join timegenie.time_entries e on e.id=a.entry_id
                where a.workspace_id=p_workspace_id and a.task_id=(row_data->>'task_id')::uuid and e.work_date=(row_data->>'work_date')::date and e.deleted_at is null),0)
      + coalesce((select sum(existing.delta_minutes) from timegenie.actual_time_adjustments existing
                  where existing.workspace_id=p_workspace_id and existing.task_id=(row_data->>'task_id')::uuid and existing.work_date=(row_data->>'work_date')::date and existing.deleted_at is null and existing.id <> (row_data->>'id')::uuid),0)
      + (row_data->>'delta_minutes')::integer
    ) < 0 then
      raise exception 'VALIDATION_ERROR: final actual minutes cannot be negative';
    end if;
    insert into timegenie.actual_time_adjustments(id,workspace_id,subject_id,task_id,work_date,delta_minutes,baseline_minutes,target_minutes,note,source_type,batch_id,created_at,updated_at,version,created_by_device_id,updated_by_device_id,deleted_at)
    values((row_data->>'id')::uuid,p_workspace_id,(row_data->>'subject_id')::uuid,(row_data->>'task_id')::uuid,(row_data->>'work_date')::date,(row_data->>'delta_minutes')::integer,(row_data->>'baseline_minutes')::integer,(row_data->>'target_minutes')::integer,nullif(row_data->>'note',''),coalesce(nullif(row_data->>'source_type',''),'quick_actual_adjustment'),(row_data->>'batch_id')::uuid,to_timestamp((row_data->>'created_at')::double precision/1000),to_timestamp((row_data->>'updated_at')::double precision/1000),coalesce((row_data->>'version')::bigint,1),p_device_id,p_device_id,case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision/1000) end)
    on conflict(id) do update set subject_id=excluded.subject_id,task_id=excluded.task_id,work_date=excluded.work_date,delta_minutes=excluded.delta_minutes,baseline_minutes=excluded.baseline_minutes,target_minutes=excluded.target_minutes,note=excluded.note,source_type=excluded.source_type,batch_id=excluded.batch_id,updated_at=excluded.updated_at,version=excluded.version,updated_by_device_id=p_device_id,deleted_at=excluded.deleted_at;
    result_value := jsonb_build_object('entityType','actual_time_adjustment','entityId',p_entity_id,'version',(select version from timegenie.actual_time_adjustments where id=p_entity_id::uuid));
  elsif p_entity_type = 'unassigned_session' then
    insert into timegenie.unassigned_sessions(id, workspace_id, work_date, state, threshold_seconds, duration_seconds, first_started_at, last_ended_at, prompted_at, resolution_type, generated_entry_id, resolved_at, created_at, updated_at, version)
    values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'work_date')::date, row_data->>'state', coalesce((row_data->>'threshold_seconds')::integer,300), coalesce((row_data->>'duration_seconds')::bigint,0), to_timestamp((row_data->>'first_started_at')::double precision / 1000), case when row_data->>'last_ended_at' is null then null else to_timestamp((row_data->>'last_ended_at')::double precision / 1000) end, case when row_data->>'prompted_at' is null then null else to_timestamp((row_data->>'prompted_at')::double precision / 1000) end, row_data->>'resolution_type', nullif(row_data->>'generated_entry_id','')::uuid, case when row_data->>'resolved_at' is null then null else to_timestamp((row_data->>'resolved_at')::double precision / 1000) end, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(id) do update set work_date = excluded.work_date, state = excluded.state, threshold_seconds = excluded.threshold_seconds, duration_seconds = excluded.duration_seconds, first_started_at = excluded.first_started_at, last_ended_at = excluded.last_ended_at, prompted_at = excluded.prompted_at, resolution_type = excluded.resolution_type, generated_entry_id = excluded.generated_entry_id, resolved_at = excluded.resolved_at, updated_at = excluded.updated_at, version = excluded.version;
    delete from timegenie.unassigned_segments where session_id = p_entity_id::uuid;
    insert into timegenie.unassigned_segments(id, workspace_id, session_id, sequence_no, started_at, ended_at, duration_seconds, lease_token)
    select (item->>'id')::uuid, p_workspace_id, p_entity_id::uuid, (item->>'sequence_no')::integer, to_timestamp((item->>'started_at')::double precision / 1000), case when item->>'ended_at' is null then null else to_timestamp((item->>'ended_at')::double precision / 1000) end, coalesce((item->>'duration_seconds')::bigint,0), nullif(item->>'lease_token','')::uuid
    from jsonb_array_elements(coalesce(row_data->'segments','[]'::jsonb)) item;
    result_value := jsonb_build_object('entityType','unassigned_session','entityId',p_entity_id,'version',(select version from timegenie.unassigned_sessions where id = p_entity_id::uuid));
  elsif p_entity_type = 'report' then
    insert into timegenie.reports(id, workspace_id, report_type, subject_id, period_start, period_end, reference_date, template_id, markdown_content, content_source, generation_count, input_revision_hash, generated_at, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'report_type', (row_data->>'subject_id')::uuid, (row_data->>'period_start')::date, (row_data->>'period_end')::date, (row_data->>'reference_date')::date, nullif(row_data->>'template_id','')::uuid, row_data->>'markdown_content', row_data->>'content_source', coalesce((row_data->>'generation_count')::integer,1), row_data->>'input_revision_hash', case when row_data->>'generated_at' is null then null else to_timestamp((row_data->>'generated_at')::double precision / 1000) end, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1), p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
    on conflict(id) do update set report_type = excluded.report_type, subject_id = excluded.subject_id, period_start = excluded.period_start, period_end = excluded.period_end, reference_date = excluded.reference_date, template_id = excluded.template_id, markdown_content = excluded.markdown_content, content_source = excluded.content_source, generation_count = excluded.generation_count, input_revision_hash = excluded.input_revision_hash, generated_at = excluded.generated_at, updated_at = excluded.updated_at, version = excluded.version, updated_by_device_id = p_device_id, deleted_at = excluded.deleted_at;
    delete from timegenie.report_tasks where report_id = p_entity_id::uuid;
    insert into timegenie.report_tasks(report_id, task_id, workspace_id, sort_order, title_snapshot, path_snapshot)
    select p_entity_id::uuid, (item->>'task_id')::uuid, p_workspace_id, coalesce((item->>'sort_order')::integer,0), item->>'title_snapshot', item->>'path_snapshot'
    from jsonb_array_elements(coalesce(row_data->'report_tasks','[]'::jsonb)) item;
    result_value := jsonb_build_object('entityType','report','entityId',p_entity_id,'version',(select version from timegenie.reports where id = p_entity_id::uuid));
  elsif p_entity_type = 'app_setting' then
    insert into timegenie.app_settings(workspace_id, key, value_json, updated_at, version)
    values(p_workspace_id, row_data->>'key', coalesce(row_data->'value_json','null'::jsonb), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(workspace_id,key) do update set value_json = excluded.value_json, updated_at = excluded.updated_at, version = excluded.version;
    insert into timegenie.workspace_changes(workspace_id, entity_type, entity_id, operation, entity_version, changed_by_device_id)
    values(p_workspace_id, 'app_settings', row_data->>'key', 'update', (select version from timegenie.app_settings where workspace_id = p_workspace_id and key = row_data->>'key'), p_device_id);
    result_value := jsonb_build_object('entityType','app_setting','entityId',row_data->>'key','version',(select version from timegenie.app_settings where workspace_id = p_workspace_id and key = row_data->>'key'));
  elsif p_entity_type = 'integration_config' then
    insert into timegenie.integration_configs(workspace_id, provider, enabled, config_json, updated_at, version)
    values(p_workspace_id, row_data->>'provider', coalesce((row_data->>'enabled')::boolean,false), coalesce(row_data->'config_json','{}'::jsonb), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(workspace_id,provider) do update set enabled = excluded.enabled, config_json = excluded.config_json, updated_at = excluded.updated_at, version = excluded.version;
    insert into timegenie.workspace_changes(workspace_id, entity_type, entity_id, operation, entity_version, changed_by_device_id)
    values(p_workspace_id, 'integration_configs', row_data->>'provider', 'update', (select version from timegenie.integration_configs where workspace_id = p_workspace_id and provider = row_data->>'provider'), p_device_id);
    result_value := jsonb_build_object('entityType','integration_config','entityId',row_data->>'provider','version',(select version from timegenie.integration_configs where workspace_id = p_workspace_id and provider = row_data->>'provider'));
  elsif p_entity_type = 'task_occurrence' then
    insert into timegenie.task_occurrences(workspace_id, task_id, occurrence_date, origin, status, completed_at, created_at, updated_at, version)
    values(p_workspace_id, (row_data->>'task_id')::uuid, (row_data->>'occurrence_date')::date, row_data->>'origin', row_data->>'status', case when row_data->>'completed_at' is null then null else to_timestamp((row_data->>'completed_at')::double precision / 1000) end, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(task_id, occurrence_date) do update set origin = excluded.origin, status = excluded.status, completed_at = excluded.completed_at, updated_at = excluded.updated_at, version = excluded.version;
    result_value := jsonb_build_object('entityType','task_occurrence','entityId',p_entity_id,'version',(select version from timegenie.task_occurrences where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and occurrence_date = (row_data->>'occurrence_date')::date));
  elsif p_entity_type = 'task_day_plan' then
    insert into timegenie.task_day_plans(workspace_id, task_id, work_date, state, instance_task_id, created_at, updated_at, version)
    values(p_workspace_id, (row_data->>'task_id')::uuid, (row_data->>'work_date')::date, row_data->>'state', nullif(row_data->>'instance_task_id','')::uuid, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1))
    on conflict(task_id, work_date) do update set state = excluded.state, instance_task_id = excluded.instance_task_id, updated_at = excluded.updated_at, version = excluded.version;
    result_value := jsonb_build_object('entityType','task_day_plan','entityId',p_entity_id,'version',(select version from timegenie.task_day_plans where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and work_date = (row_data->>'work_date')::date));
  elsif p_entity_type = 'task_daily_estimate' then
    if coalesce((row_data->>'deleted')::boolean, false) then
      delete from timegenie.task_daily_estimates
      where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and work_date = (row_data->>'work_date')::date;
      result_value := jsonb_build_object('entityType','task_daily_estimate','entityId',p_entity_id,'version',coalesce((row_data->>'version')::bigint, coalesce(p_base_version,0) + 1),'deleted',true);
    else
      insert into timegenie.task_daily_estimates(workspace_id, task_id, work_date, estimate_minutes, created_at, updated_at, version)
      values(p_workspace_id, (row_data->>'task_id')::uuid, (row_data->>'work_date')::date, (row_data->>'estimate_minutes')::integer, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), coalesce((row_data->>'version')::bigint,1))
      on conflict(task_id, work_date) do update set estimate_minutes = excluded.estimate_minutes, updated_at = excluded.updated_at, version = excluded.version;
      result_value := jsonb_build_object('entityType','task_daily_estimate','entityId',p_entity_id,'version',(select version from timegenie.task_daily_estimates where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid and work_date = (row_data->>'work_date')::date));
    end if;
  elsif p_entity_type = 'task_recurrence_rule' then
    if exists(
      select 1 from jsonb_array_elements(row_data->'rules') value
      where value->>'task_id' is distinct from row_data->>'task_id'
    ) then
      raise exception 'VALIDATION_ERROR: recurrence rule task id mismatch';
    end if;
    if row_data->>'action' = 'save' then
      if current_rule_id is null then
        insert into timegenie.task_recurrence_rules(id, workspace_id, task_id, frequency, weekdays_mask, effective_start, effective_end, created_at, updated_at, version)
        values((target_rule->>'id')::uuid, p_workspace_id, (target_rule->>'task_id')::uuid, target_rule->>'frequency', nullif(target_rule->>'weekdays_mask','')::integer, (target_rule->>'effective_start')::date, null, to_timestamp(coalesce((target_rule->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((target_rule->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), (target_rule->>'version')::bigint);
      elsif current_rule_id::text = row_data->>'rule_id' then
        update timegenie.task_recurrence_rules
        set frequency = target_rule->>'frequency', weekdays_mask = nullif(target_rule->>'weekdays_mask','')::integer,
            effective_start = (target_rule->>'effective_start')::date, updated_at = to_timestamp((target_rule->>'updated_at')::double precision / 1000),
            version = (target_rule->>'version')::bigint
        where workspace_id = p_workspace_id and id = current_rule_id and version = current_rule_version and effective_end is null;
        if not found then raise exception 'SYNC_CONFLICT: active recurrence rule changed while applying save'; end if;
      else
        update timegenie.task_recurrence_rules
        set effective_end = (
              select (value->>'effective_end')::date from jsonb_array_elements(row_data->'rules') value
              where value->>'id' = current_rule_id::text
            ),
            updated_at = to_timestamp((
              select (value->>'updated_at')::double precision from jsonb_array_elements(row_data->'rules') value
              where value->>'id' = current_rule_id::text
            ) / 1000),
            version = current_rule_version + 1
        where workspace_id = p_workspace_id and id = current_rule_id and version = current_rule_version and effective_end is null;
        if not found then raise exception 'SYNC_CONFLICT: active recurrence rule changed while applying replacement'; end if;
        if not exists(
          select 1 from jsonb_array_elements(row_data->'rules') value
          where value->>'id' = current_rule_id::text
            and (value->>'version')::bigint = current_rule_version + 1
            and (value->>'effective_end')::date = (target_rule->>'effective_start')::date - 1
        ) then
          raise exception 'VALIDATION_ERROR: replacement recurrence history does not close the active rule';
        end if;
        insert into timegenie.task_recurrence_rules(id, workspace_id, task_id, frequency, weekdays_mask, effective_start, effective_end, created_at, updated_at, version)
        values((target_rule->>'id')::uuid, p_workspace_id, (target_rule->>'task_id')::uuid, target_rule->>'frequency', nullif(target_rule->>'weekdays_mask','')::integer, (target_rule->>'effective_start')::date, null, to_timestamp(coalesce((target_rule->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((target_rule->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), (target_rule->>'version')::bigint);
      end if;
    elsif (row_data->>'effective_end')::date < current_rule_start then
      delete from timegenie.task_recurrence_rules
      where workspace_id = p_workspace_id and id = current_rule_id and version = current_rule_version and effective_end is null;
      if not found then raise exception 'SYNC_CONFLICT: active recurrence rule changed while applying close'; end if;
      if exists(select 1 from jsonb_array_elements(row_data->'rules') value where value->>'id' = current_rule_id::text) then
        raise exception 'VALIDATION_ERROR: future recurrence close must remove the rule';
      end if;
    else
      update timegenie.task_recurrence_rules
      set effective_end = (row_data->>'effective_end')::date, updated_at = now(), version = (row_data->>'version')::bigint
      where workspace_id = p_workspace_id and id = current_rule_id and version = current_rule_version and effective_end is null;
      if not found then raise exception 'SYNC_CONFLICT: active recurrence rule changed while applying close'; end if;
    end if;
    update timegenie.tasks set status = 'open', completed_at = null, updated_at = now(), version = (row_data->>'task_version')::bigint, updated_by_device_id = p_device_id
    where workspace_id = p_workspace_id and id = (row_data->>'task_id')::uuid and version = current_task_version;
    if not found then raise exception 'SYNC_CONFLICT: task changed while applying recurrence rule'; end if;
    select count(*) into expected_rule_count from jsonb_array_elements(row_data->'rules');
    select count(*) into actual_rule_count from timegenie.task_recurrence_rules
    where workspace_id = p_workspace_id and task_id = (row_data->>'task_id')::uuid;
    if expected_rule_count <> actual_rule_count or exists(
      select 1 from jsonb_array_elements(row_data->'rules') expected
      left join timegenie.task_recurrence_rules actual
        on actual.workspace_id = p_workspace_id and actual.id = (expected->>'id')::uuid
      where actual.id is null
         or actual.task_id::text is distinct from expected->>'task_id'
         or actual.frequency is distinct from expected->>'frequency'
         or coalesce(actual.weekdays_mask::text,'') is distinct from coalesce(expected->>'weekdays_mask','')
         or actual.effective_start::text is distinct from expected->>'effective_start'
         or coalesce(actual.effective_end::text,'') is distinct from coalesce(expected->>'effective_end','')
         or actual.version <> (expected->>'version')::bigint
    ) then
      raise exception 'VALIDATION_ERROR: recurrence rule snapshot does not match applied result';
    end if;
    result_value := jsonb_build_object('entityType','task_recurrence_rule','entityId',p_entity_id,'version',coalesce((row_data->>'version')::bigint,0),'taskVersion',(row_data->>'task_version')::bigint,'rules',row_data->'rules');
  elsif p_entity_type = 'external_binding' then
    insert into timegenie.external_bindings(id, workspace_id, provider, entity_type, entity_id, external_id, external_revision, last_synced_hash, last_synced_at)
    values((row_data->>'id')::uuid, p_workspace_id, row_data->>'provider', row_data->>'entity_type', (row_data->>'entity_id')::uuid, row_data->>'external_id', row_data->>'external_revision', row_data->>'last_synced_hash', case when row_data->>'last_synced_at' is null then null else to_timestamp((row_data->>'last_synced_at')::double precision / 1000) end)
    on conflict(workspace_id, provider, entity_type, entity_id) do update set external_id = excluded.external_id, external_revision = excluded.external_revision, last_synced_hash = excluded.last_synced_hash, last_synced_at = excluded.last_synced_at;
    insert into timegenie.workspace_changes(workspace_id, entity_type, entity_id, operation, entity_version, changed_by_device_id)
    values(p_workspace_id, 'external_bindings', p_entity_id, 'update', 1, p_device_id);
    result_value := jsonb_build_object('entityType','external_binding','entityId',p_entity_id,'version',1);
  else
    raise exception 'UNSUPPORTED_OPERATION: %', p_entity_type;
  end if;

  perform timegenie.record_processed_operation(
    p_workspace_id,
    p_operation_id,
    p_device_id,
    p_operation_type,
    jsonb_build_object('deviceId', p_device_id, 'entityType', p_entity_type, 'entityId', p_entity_id, 'baseVersion', p_base_version, 'payload', coalesce(p_payload, '{}'::jsonb)),
    result_value
  );
  return result_value;
end $$;

-- Accept one final timer image only when its declared local operation count
-- exactly explains the version span. The original eight-argument overload
-- remains the strict compatibility entry point for older clients.
create or replace function timegenie.cloud_apply_patch(
  p_workspace_id uuid,
  p_device_id uuid,
  p_operation_id uuid,
  p_operation_type text,
  p_entity_type text,
  p_entity_id text,
  p_base_version bigint,
  p_payload_version bigint,
  p_coalesced_count bigint,
  p_payload jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare current_version bigint; final_version bigint; cached jsonb; result_value jsonb; row_data jsonb; request_value jsonb;
begin
  if p_entity_type <> 'time_entry' then
    return timegenie.cloud_apply_patch(
      p_workspace_id, p_device_id, p_operation_id, p_operation_type, p_entity_type,
      p_entity_id, p_base_version, p_payload
    );
  end if;

  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not exists(select 1 from timegenie.devices where id = p_device_id and workspace_id = p_workspace_id and revoked_at is null) then
    raise exception 'DEVICE_NOT_REGISTERED';
  end if;

  row_data := coalesce(p_payload, '{}'::jsonb);
  request_value := jsonb_build_object(
    'deviceId', p_device_id,
    'entityType', p_entity_type,
    'entityId', p_entity_id,
    'baseVersion', p_base_version,
    'payloadVersion', p_payload_version,
    'coalescedCount', p_coalesced_count,
    'payload', row_data
  );
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':time_entry:' || p_entity_id, 0));
  cached := timegenie.processed_operation_result(
    p_workspace_id, p_operation_id, p_operation_type, request_value
  );
  if cached is not null then return cached; end if;

  if p_entity_id is null or row_data->>'id' is distinct from p_entity_id then
    raise exception 'VALIDATION_ERROR: entity id does not match payload id';
  end if;
  final_version := (row_data->>'version')::bigint;
  if p_payload_version is null or final_version is distinct from p_payload_version then
    raise exception 'VERSION_CONFLICT: declared payload version % does not match payload version %', p_payload_version, row_data->>'version';
  end if;
  if p_coalesced_count is null or p_coalesced_count < 1 then
    raise exception 'VERSION_CONFLICT: coalesced timer operation count must be positive';
  end if;
  if p_base_version is null and final_version <> p_coalesced_count then
    raise exception 'VERSION_CONFLICT: new timer payload version % does not match local operation count %', final_version, p_coalesced_count;
  elsif p_base_version is not null and final_version <> p_base_version + p_coalesced_count then
    raise exception 'VERSION_CONFLICT: timer payload version % does not match base version % plus local operation count %', final_version, p_base_version, p_coalesced_count;
  end if;

  select version into current_version
  from timegenie.time_entries
  where workspace_id = p_workspace_id and id = p_entity_id::uuid;
  if p_base_version is null and current_version is not null then
    raise exception 'SYNC_CONFLICT: expected new entity, current version %', current_version;
  elsif p_base_version is not null and current_version is distinct from p_base_version then
    raise exception 'SYNC_CONFLICT: expected version %, current version %', p_base_version, current_version;
  end if;

  insert into timegenie.time_entries(id, workspace_id, work_date, kind, source_type, state, default_task_id, label_snapshot, started_at, ended_at, duration_seconds, note, origin_unassigned_session_id, created_at, updated_at, version, created_by_device_id, updated_by_device_id, deleted_at)
  values((row_data->>'id')::uuid, p_workspace_id, (row_data->>'work_date')::date, row_data->>'kind', row_data->>'source_type', row_data->>'state', nullif(row_data->>'default_task_id','')::uuid, row_data->>'label_snapshot', to_timestamp((row_data->>'started_at')::double precision / 1000), case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision / 1000) end, coalesce((row_data->>'duration_seconds')::bigint,0), row_data->>'note', nullif(row_data->>'origin_unassigned_session_id','')::uuid, to_timestamp(coalesce((row_data->>'created_at')::double precision, extract(epoch from now()) * 1000) / 1000), to_timestamp(coalesce((row_data->>'updated_at')::double precision, extract(epoch from now()) * 1000) / 1000), final_version, p_device_id, p_device_id, case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision / 1000) end)
  on conflict(id) do update set work_date = excluded.work_date, kind = excluded.kind, source_type = excluded.source_type, state = excluded.state, default_task_id = excluded.default_task_id, label_snapshot = excluded.label_snapshot, started_at = excluded.started_at, ended_at = excluded.ended_at, duration_seconds = excluded.duration_seconds, note = excluded.note, origin_unassigned_session_id = excluded.origin_unassigned_session_id, updated_at = excluded.updated_at, version = excluded.version, updated_by_device_id = p_device_id, deleted_at = excluded.deleted_at;
  delete from timegenie.time_segments where entry_id = p_entity_id::uuid;
  insert into timegenie.time_segments(id, workspace_id, entry_id, sequence_no, started_at, ended_at, duration_seconds)
  select (item->>'id')::uuid, p_workspace_id, p_entity_id::uuid, (item->>'sequence_no')::integer, to_timestamp((item->>'started_at')::double precision / 1000), case when item->>'ended_at' is null then null else to_timestamp((item->>'ended_at')::double precision / 1000) end, coalesce((item->>'duration_seconds')::bigint,0)
  from jsonb_array_elements(coalesce(row_data->'segments','[]'::jsonb)) item;
  delete from timegenie.time_allocations where entry_id = p_entity_id::uuid;
  insert into timegenie.time_allocations(id, workspace_id, entry_id, task_id, minutes, note, created_at, updated_at, version)
  select (item->>'id')::uuid, p_workspace_id, p_entity_id::uuid, (item->>'task_id')::uuid, (item->>'minutes')::integer, item->>'note', to_timestamp((item->>'created_at')::double precision / 1000), to_timestamp((item->>'updated_at')::double precision / 1000), coalesce((item->>'version')::bigint,1)
  from jsonb_array_elements(coalesce(row_data->'allocations','[]'::jsonb)) item;
  if row_data->'work_day' is not null and row_data->'work_day' <> 'null'::jsonb then
    insert into timegenie.work_days(workspace_id, work_date, timezone, work_period_text, note, settled_at, created_at, updated_at, version)
    values(p_workspace_id, (row_data->'work_day'->>'work_date')::date, row_data->'work_day'->>'timezone', row_data->'work_day'->>'work_period_text', row_data->'work_day'->>'note', case when row_data->'work_day'->>'settled_at' is null then null else to_timestamp((row_data->'work_day'->>'settled_at')::double precision / 1000) end, to_timestamp((row_data->'work_day'->>'created_at')::double precision / 1000), to_timestamp((row_data->'work_day'->>'updated_at')::double precision / 1000), coalesce((row_data->'work_day'->>'version')::bigint,1))
    on conflict(workspace_id, work_date) do update set timezone = excluded.timezone, work_period_text = excluded.work_period_text, note = excluded.note, settled_at = excluded.settled_at, updated_at = excluded.updated_at, version = excluded.version
    where timegenie.work_days.version <= excluded.version;
  end if;
  if nullif(row_data->>'origin_unassigned_session_id','') is not null then
    update timegenie.unassigned_sessions
    set generated_entry_id=(row_data->>'id')::uuid, updated_at=greatest(updated_at,now())
    where workspace_id=p_workspace_id
      and id=nullif(row_data->>'origin_unassigned_session_id','')::uuid
      and state in ('resolved','discarded');
  end if;

  result_value := jsonb_build_object('entityType','time_entry','entityId',p_entity_id,'version',final_version);
  perform timegenie.record_processed_operation(
    p_workspace_id, p_operation_id, p_device_id, p_operation_type, request_value, result_value
  );
  return result_value;
end $$;

create or replace function timegenie.actual_adjustment_fingerprint(
  p_workspace_id uuid, p_task_id uuid, p_work_date date
) returns text language sql stable security definer set search_path = timegenie, extensions, pg_catalog
as $$
  select encode(extensions.digest(coalesce(string_agg(id::text || ':' || version::text || ':' || coalesce((extract(epoch from deleted_at) * 1000)::bigint, 0)::text, '|' order by id), ''), 'sha256'), 'hex')
  from timegenie.actual_time_adjustments
  where workspace_id = p_workspace_id and task_id = p_task_id and work_date = p_work_date;
$$;

create or replace function timegenie.actual_adjustment_batch_apply(
  p_workspace_id uuid, p_device_id uuid, p_operation_id uuid, p_payload jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare
  cached jsonb; request_value jsonb; item jsonb; draft jsonb; created_wrapper jsonb;
  task_image jsonb; adjustment_image jsonb; current_task timegenie.tasks;
  current_actual bigint; effective_delta integer; result_value jsonb;
  applied_adjustments jsonb := '[]'::jsonb; discarded_adjustment_ids jsonb := '[]'::jsonb;
  expected_adjustment_count integer := 0; matching_count integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id, p_device_id) then raise exception 'DEVICE_REVOKED'; end if;
  request_value := jsonb_build_object('deviceId', p_device_id, 'payload', coalesce(p_payload, '{}'::jsonb));
  perform pg_advisory_xact_lock(hashtextextended(
    p_workspace_id::text || ':actual_adjustment_batch_apply:' || p_operation_id::text, 0
  ));
  cached := timegenie.processed_operation_result(p_workspace_id, p_operation_id, 'actual_adjustment_batch_apply', request_value);
  if cached is not null then return cached; end if;
  if jsonb_typeof(p_payload) is distinct from 'object'
     or jsonb_typeof(coalesce(p_payload->'items','[]'::jsonb)) is distinct from 'array'
     or jsonb_typeof(coalesce(p_payload->'newTasks','[]'::jsonb)) is distinct from 'array'
     or jsonb_typeof(coalesce(p_payload->'createdTasks','[]'::jsonb)) is distinct from 'array'
     or jsonb_typeof(coalesce(p_payload->'adjustments','[]'::jsonb)) is distinct from 'array'
     or p_payload->>'clientRequestId' is distinct from p_operation_id::text
     or nullif(p_payload->>'subjectId','') is null
     or nullif(p_payload->>'workDate','') is null
     or nullif(p_payload->>'batchId','') is null then
    raise exception 'VALIDATION_ERROR: invalid actual adjustment batch identity';
  end if;
  if jsonb_array_length(coalesce(p_payload->'items','[]'::jsonb)) = 0
     and jsonb_array_length(coalesce(p_payload->'newTasks','[]'::jsonb)) = 0 then
    raise exception 'VALIDATION_ERROR: actual adjustment batch cannot be empty';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    p_workspace_id::text || ':' || (p_payload->>'subjectId') || ':' || (p_payload->>'workDate'), 0
  ));
  if not exists(select 1 from timegenie.subjects where workspace_id=p_workspace_id and id=(p_payload->>'subjectId')::uuid and deleted_at is null) then
    raise exception 'NOT_FOUND: subject does not exist';
  end if;
  if exists(
    select 1 from jsonb_array_elements(coalesce(p_payload->'items','[]'::jsonb)) value
    group by value->>'taskId' having count(*) > 1
  ) or exists(
    select 1 from jsonb_array_elements(coalesce(p_payload->'newTasks','[]'::jsonb)) value
    group by value->>'clientTaskId' having nullif(value->>'clientTaskId','') is null or count(*) > 1
  ) then
    raise exception 'VALIDATION_ERROR: duplicate actual adjustment item identity';
  end if;

  for item in select value from jsonb_array_elements(coalesce(p_payload->'items','[]'::jsonb)) loop
    select * into current_task from timegenie.tasks where workspace_id=p_workspace_id and id=(item->>'taskId')::uuid for update;
    if not found or current_task.deleted_at is not null or current_task.subject_id<>(p_payload->>'subjectId')::uuid
       or exists(select 1 from timegenie.tasks child where child.parent_id=current_task.id and child.deleted_at is null) then
      raise exception 'VERSION_CONFLICT: actual adjustment task structure changed';
    end if;
    if current_task.version is distinct from (item->>'expectedTaskVersion')::bigint then
      raise exception 'VERSION_CONFLICT: actual adjustment task version changed';
    end if;
    if (item->>'targetMinutes')::integer not between 0 and 1440
       or (item->>'baselineMinutes')::integer < 0
       or (item->>'targetMinutes')::integer - (item->>'baselineMinutes')::integer <> (item->>'deltaMinutes')::integer then
      raise exception 'VALIDATION_ERROR: actual adjustment minutes are inconsistent';
    end if;
    if (item->>'deltaMinutes')::integer <> 0 then
      expected_adjustment_count := expected_adjustment_count + 1;
      select count(*) into matching_count
      from jsonb_array_elements(coalesce(p_payload->'adjustments','[]'::jsonb)) image
      where image->>'task_id' = item->>'taskId'
        and (image->>'delta_minutes')::integer = (item->>'deltaMinutes')::integer
        and (image->>'baseline_minutes')::integer = (item->>'baselineMinutes')::integer
        and (image->>'target_minutes')::integer = (item->>'targetMinutes')::integer;
      if matching_count <> 1 then raise exception 'VALIDATION_ERROR: existing task adjustment image does not match request'; end if;
    end if;
  end loop;

  for draft in select value from jsonb_array_elements(coalesce(p_payload->'newTasks','[]'::jsonb)) loop
    if nullif(draft->>'clientTaskId','') is null or nullif(btrim(draft->>'title'),'') is null
       or (draft->>'targetMinutes')::integer not between 0 and 1440 then
      raise exception 'VALIDATION_ERROR: invalid new task draft';
    end if;
    if nullif(draft->>'parentId','') is not null then
      select * into current_task from timegenie.tasks where workspace_id=p_workspace_id and id=(draft->>'parentId')::uuid for update;
      if not found or current_task.deleted_at is not null or current_task.subject_id<>(p_payload->>'subjectId')::uuid or current_task.parent_id is not null or current_task.status<>'open'
         or exists(select 1 from timegenie.task_recurrence_rules rule where rule.task_id=current_task.id and rule.effective_end is null)
         or exists(select 1 from timegenie.time_allocations allocation join timegenie.time_entries entry on entry.id=allocation.entry_id where allocation.task_id=current_task.id and entry.deleted_at is null)
         or exists(select 1 from timegenie.actual_time_adjustments existing where existing.task_id=current_task.id and existing.deleted_at is null) then
        raise exception 'VERSION_CONFLICT: new task parent is no longer eligible';
      end if;
      if current_task.version is distinct from (draft->>'expectedParentVersion')::bigint then raise exception 'VERSION_CONFLICT: new task parent version changed'; end if;
    elsif draft->'expectedParentVersion' is not null and draft->'expectedParentVersion'<>'null'::jsonb then
      raise exception 'VALIDATION_ERROR: root task draft must not contain parent version';
    end if;
    if (draft->>'targetMinutes')::integer > 0 then expected_adjustment_count := expected_adjustment_count + 1; end if;
  end loop;

  if jsonb_array_length(coalesce(p_payload->'createdTasks','[]'::jsonb))
       <> jsonb_array_length(coalesce(p_payload->'newTasks','[]'::jsonb))
     or jsonb_array_length(coalesce(p_payload->'adjustments','[]'::jsonb)) <> expected_adjustment_count
     or exists(
       select 1 from jsonb_array_elements(coalesce(p_payload->'createdTasks','[]'::jsonb)) value
       group by value->>'clientTaskId' having nullif(value->>'clientTaskId','') is null or count(*) > 1
     )
     or exists(
       select 1 from jsonb_array_elements(coalesce(p_payload->'createdTasks','[]'::jsonb)) value
       group by value->'task'->>'id' having nullif(value->'task'->>'id','') is null or count(*) > 1
     )
     or exists(
       select 1 from jsonb_array_elements(coalesce(p_payload->'adjustments','[]'::jsonb)) value
       group by value->>'id' having nullif(value->>'id','') is null or count(*) > 1
     ) then
    raise exception 'VALIDATION_ERROR: actual adjustment batch images do not match request';
  end if;

  for draft in select value from jsonb_array_elements(coalesce(p_payload->'newTasks','[]'::jsonb)) loop
    select value into created_wrapper
    from jsonb_array_elements(coalesce(p_payload->'createdTasks','[]'::jsonb)) value
    where value->>'clientTaskId' = draft->>'clientTaskId';
    if created_wrapper is null then raise exception 'VALIDATION_ERROR: new task image is missing'; end if;
    task_image := created_wrapper->'task';
    if jsonb_typeof(task_image) is distinct from 'object'
       or (task_image->>'subject_id')::uuid <> (p_payload->>'subjectId')::uuid
       or nullif(task_image->>'parent_id','')::uuid is distinct from nullif(draft->>'parentId','')::uuid
       or task_image->>'title' is distinct from btrim(draft->>'title')
       or task_image->>'status' is distinct from 'open'
       or nullif(task_image->>'planned_date','')::date is distinct from (p_payload->>'workDate')::date
       or nullif(task_image->>'planned_time','') is not null
       or nullif(task_image->>'estimate_minutes','') is not null
       or task_image->>'source_type' is distinct from 'manual'
       or task_image->>'source_ref' is distinct from 'actual_adjustment_quick_create'
       or coalesce((task_image->>'version')::bigint,0) <> 1
       or task_image->>'deleted_at' is not null then
      raise exception 'VALIDATION_ERROR: new task image does not match draft';
    end if;
    if (draft->>'targetMinutes')::integer > 0 then
      select count(*) into matching_count
      from jsonb_array_elements(coalesce(p_payload->'adjustments','[]'::jsonb)) image
      where image->>'task_id' = task_image->>'id'
        and (image->>'delta_minutes')::integer = (draft->>'targetMinutes')::integer
        and (image->>'baseline_minutes')::integer = 0
        and (image->>'target_minutes')::integer = (draft->>'targetMinutes')::integer;
      if matching_count <> 1 then raise exception 'VALIDATION_ERROR: new task adjustment image does not match draft'; end if;
    end if;
    insert into timegenie.tasks(id,workspace_id,subject_id,parent_id,title,status,planned_date,planned_time,estimate_minutes,note,project_name,solution_name,source_type,source_ref,sort_order,completed_at,created_at,updated_at,version,created_by_device_id,updated_by_device_id,deleted_at,day_instance_date,day_instance_kind,day_instance_source_task_id)
    values((task_image->>'id')::uuid,p_workspace_id,(task_image->>'subject_id')::uuid,nullif(task_image->>'parent_id','')::uuid,task_image->>'title',task_image->>'status',nullif(task_image->>'planned_date','')::date,nullif(task_image->>'planned_time','')::time,nullif(task_image->>'estimate_minutes','')::integer,task_image->>'note',task_image->>'project_name',task_image->>'solution_name','manual',task_image->>'source_ref',coalesce((task_image->>'sort_order')::integer,0),null,to_timestamp((task_image->>'created_at')::double precision/1000),to_timestamp((task_image->>'updated_at')::double precision/1000),1,p_device_id,p_device_id,null,nullif(task_image->>'day_instance_date','')::date,nullif(task_image->>'day_instance_kind',''),nullif(task_image->>'day_instance_source_task_id','')::uuid);
  end loop;

  for adjustment_image in select value from jsonb_array_elements(coalesce(p_payload->'adjustments','[]'::jsonb)) loop
    if (adjustment_image->>'subject_id')::uuid <> (p_payload->>'subjectId')::uuid
       or (adjustment_image->>'work_date')::date <> (p_payload->>'workDate')::date
       or (adjustment_image->>'batch_id')::uuid <> (p_payload->>'batchId')::uuid
       or adjustment_image->>'source_type' is distinct from 'quick_actual_adjustment'
       or coalesce((adjustment_image->>'version')::bigint,0) <> 1
       or adjustment_image->>'deleted_at' is not null
       or coalesce(nullif(adjustment_image->>'note',''),'')
          is distinct from coalesce(nullif(btrim(p_payload->>'note'),''),'') then
      raise exception 'VALIDATION_ERROR: actual adjustment image has invalid batch metadata';
    end if;
    select count(*) into matching_count
    from jsonb_array_elements(coalesce(p_payload->'items','[]'::jsonb)) expected
    where (expected->>'deltaMinutes')::integer <> 0
      and expected->>'taskId' = adjustment_image->>'task_id'
      and (expected->>'deltaMinutes')::integer = (adjustment_image->>'delta_minutes')::integer
      and (expected->>'baselineMinutes')::integer = (adjustment_image->>'baseline_minutes')::integer
      and (expected->>'targetMinutes')::integer = (adjustment_image->>'target_minutes')::integer;
    select matching_count + count(*) into matching_count
    from jsonb_array_elements(coalesce(p_payload->'newTasks','[]'::jsonb)) expected
    join lateral (
      select value->'task' task from jsonb_array_elements(coalesce(p_payload->'createdTasks','[]'::jsonb)) value
      where value->>'clientTaskId' = expected->>'clientTaskId'
    ) created on true
    where (expected->>'targetMinutes')::integer > 0
      and created.task->>'id' = adjustment_image->>'task_id'
      and (adjustment_image->>'delta_minutes')::integer = (expected->>'targetMinutes')::integer
      and (adjustment_image->>'baseline_minutes')::integer = 0
      and (adjustment_image->>'target_minutes')::integer = (expected->>'targetMinutes')::integer;
    if matching_count <> 1 then raise exception 'VALIDATION_ERROR: actual adjustment image does not match request'; end if;
    item := null;
    select value into item
    from jsonb_array_elements(coalesce(p_payload->'items','[]'::jsonb)) value
    where value->>'taskId'=adjustment_image->>'task_id';
    if item is not null then
      select coalesce(sum(a.minutes),0) + coalesce((select sum(existing.delta_minutes) from timegenie.actual_time_adjustments existing where existing.workspace_id=p_workspace_id and existing.task_id=(adjustment_image->>'task_id')::uuid and existing.work_date=(p_payload->>'workDate')::date and existing.deleted_at is null),0)
      into current_actual from timegenie.time_allocations a join timegenie.time_entries e on e.id=a.entry_id
      where a.workspace_id=p_workspace_id and a.task_id=(adjustment_image->>'task_id')::uuid and e.work_date=(p_payload->>'workDate')::date and e.deleted_at is null;
      effective_delta := (item->>'targetMinutes')::integer - current_actual;
      if effective_delta = 0 then
        discarded_adjustment_ids := discarded_adjustment_ids || jsonb_build_array(adjustment_image->>'id');
        continue;
      end if;
      adjustment_image := adjustment_image || jsonb_build_object(
        'delta_minutes',effective_delta,
        'baseline_minutes',current_actual,
        'target_minutes',(item->>'targetMinutes')::integer
      );
    end if;
    insert into timegenie.actual_time_adjustments(id,workspace_id,subject_id,task_id,work_date,delta_minutes,baseline_minutes,target_minutes,note,source_type,batch_id,created_at,updated_at,version,created_by_device_id,updated_by_device_id,deleted_at)
    values((adjustment_image->>'id')::uuid,p_workspace_id,(adjustment_image->>'subject_id')::uuid,(adjustment_image->>'task_id')::uuid,(adjustment_image->>'work_date')::date,(adjustment_image->>'delta_minutes')::integer,(adjustment_image->>'baseline_minutes')::integer,(adjustment_image->>'target_minutes')::integer,nullif(adjustment_image->>'note',''),'quick_actual_adjustment',(adjustment_image->>'batch_id')::uuid,to_timestamp((adjustment_image->>'created_at')::double precision/1000),to_timestamp((adjustment_image->>'updated_at')::double precision/1000),1,p_device_id,p_device_id,null);
    applied_adjustments := applied_adjustments || jsonb_build_array(adjustment_image);
  end loop;
  result_value := jsonb_build_object(
    'batchId',p_payload->>'batchId',
    'createdTaskCount',jsonb_array_length(coalesce(p_payload->'createdTasks','[]'::jsonb)),
    'createdAdjustmentCount',jsonb_array_length(applied_adjustments),
    'adjustments',applied_adjustments,
    'discardedAdjustmentIds',discarded_adjustment_ids
  );
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'actual_adjustment_batch_apply',request_value,result_value);
  return result_value;
end $$;

do $$ begin
  alter publication supabase_realtime add table timegenie.workspace_changes;
exception when duplicate_object then null;
end $$;

-- Supabase projects normally expose new timegenie-schema objects to Data API
-- roles. Keep this schema self-contained so an anonymous client cannot read
-- business data or invoke security-definer RPCs even when project defaults
-- change. RLS remains the per-account boundary for authenticated clients.
revoke all on all tables in schema timegenie from public;
revoke all on all sequences in schema timegenie from public;
revoke execute on all functions in schema timegenie from public;

do $$
begin
  if exists(select 1 from pg_roles where rolname = 'anon') then
    grant usage on schema timegenie to anon;
    revoke all on all tables in schema timegenie from anon;
    revoke all on all sequences in schema timegenie from anon;
    revoke execute on all functions in schema timegenie from anon;
    revoke execute on function timegenie.operation_request_hash(text, jsonb) from anon;
    revoke execute on function timegenie.processed_operation_result(uuid, uuid, text, jsonb) from anon;
    revoke execute on function timegenie.record_processed_operation(uuid, uuid, uuid, text, jsonb, jsonb) from anon;
  end if;

  if exists(select 1 from pg_roles where rolname = 'authenticated') then
    grant usage on schema timegenie to authenticated;
    revoke all on all tables in schema timegenie from authenticated;
    grant select, insert, delete on timegenie.workspaces to authenticated;
    revoke all on timegenie.devices from authenticated;
    grant select on timegenie.workspace_changes to authenticated;
    grant select on timegenie.tracking_leases to authenticated;
    grant select on timegenie.time_entries to authenticated;
    grant usage, select on all sequences in schema timegenie to authenticated;
    revoke execute on all functions in schema timegenie from authenticated;
    grant execute on function timegenie.workspace_initialize_defaults(uuid) to authenticated;
    grant execute on function timegenie.device_authorize(uuid, uuid, text, text, text) to authenticated;
    grant execute on function timegenie.device_authorization_get(uuid, uuid) to authenticated;
    grant execute on function timegenie.device_list(uuid) to authenticated;
    grant execute on function timegenie.device_revoke(uuid, uuid) to authenticated;
    grant execute on function timegenie.device_revoke_all(uuid) to authenticated;
    grant execute on function timegenie.tracking_lease_acquire(uuid, uuid, uuid) to authenticated;
    grant execute on function timegenie.tracking_lease_renew(uuid, uuid, uuid) to authenticated;
    grant execute on function timegenie.tracking_lease_release(uuid, uuid, uuid) to authenticated;
    grant execute on function timegenie.unassigned_tick(uuid, uuid, uuid) to authenticated;
    grant execute on function timegenie.timer_start(uuid, uuid, uuid, uuid, text) to authenticated;
    grant execute on function timegenie.timer_pause(uuid, uuid, uuid, bigint, uuid) to authenticated;
    grant execute on function timegenie.timer_resume(uuid, uuid, uuid, bigint, uuid) to authenticated;
    grant execute on function timegenie.timer_stop(uuid, uuid, uuid, bigint, uuid) to authenticated;
    grant execute on function timegenie.unassigned_get_state(uuid) to authenticated;
    grant execute on function timegenie.unassigned_get_or_create_shared(uuid, uuid, jsonb, uuid, timestamptz) to authenticated;
    grant execute on function timegenie.unassigned_resolve_shared(uuid, uuid, uuid, uuid, bigint, text, jsonb) to authenticated;
    grant execute on function timegenie.unassigned_resolve_work(uuid, uuid, uuid, bigint, jsonb, uuid) to authenticated;
    grant execute on function timegenie.unassigned_resolve_break(uuid, uuid, uuid, bigint, jsonb, uuid) to authenticated;
    grant execute on function timegenie.unassigned_discard(uuid, uuid, uuid, bigint, jsonb, uuid) to authenticated;
    grant execute on function timegenie.cloud_snapshot_get(uuid) to authenticated;
    grant execute on function timegenie.cloud_incremental_pull(uuid, uuid, bigint, integer) to authenticated;
    grant execute on function timegenie.migration_import_snapshot(uuid, uuid, uuid, jsonb) to authenticated;
    grant execute on function timegenie.cloud_apply_patch(uuid, uuid, uuid, text, text, text, bigint, jsonb) to authenticated;
    grant execute on function timegenie.cloud_apply_patch(uuid, uuid, uuid, text, text, text, bigint, bigint, bigint, jsonb) to authenticated;
    grant execute on function timegenie.actual_adjustment_batch_apply(uuid, uuid, uuid, jsonb) to authenticated;
    revoke execute on function timegenie.operation_request_hash(text, jsonb) from authenticated;
    revoke execute on function timegenie.is_workspace_owner(uuid) from authenticated;
    revoke execute on function timegenie.is_registered_device(uuid, uuid) from authenticated;
    revoke execute on function timegenie.current_auth_session_id() from authenticated;
    revoke execute on function timegenie.touch_workspace_change() from authenticated;
    revoke execute on function timegenie.cloud_incremental_entity_get(uuid, text, text) from authenticated;
    revoke execute on function timegenie.processed_operation_result(uuid, uuid, text, jsonb) from authenticated;
    revoke execute on function timegenie.record_processed_operation(uuid, uuid, uuid, text, jsonb, jsonb) from authenticated;
    revoke execute on function timegenie.actual_adjustment_fingerprint(uuid, uuid, date) from authenticated;
    revoke execute on function timegenie.unassigned_resolve_non_work(uuid, uuid, uuid, bigint, uuid, text) from authenticated;
  end if;

  if exists(select 1 from pg_roles where rolname = 'service_role') then
    grant usage on schema timegenie to service_role;
    grant all privileges on all tables in schema timegenie to service_role;
    grant all privileges on all sequences in schema timegenie to service_role;
    grant execute on all functions in schema timegenie to service_role;
  end if;
end $$;

-- Calendar-day accounting. Keep this section aligned with
-- 20261006b_timegenie_calendar_day_accounting_patch.sql for existing projects.
alter table timegenie.time_entries add column if not exists timer_chain_id uuid;
alter table timegenie.time_entries add column if not exists previous_entry_id uuid references timegenie.time_entries(id);
alter table timegenie.time_entries add column if not exists split_boundary_at timestamptz;
alter table timegenie.time_entries add column if not exists last_continuous_at timestamptz;
alter table timegenie.unassigned_sessions add column if not exists last_continuous_at timestamptz;
alter table timegenie.tracking_leases add column if not exists last_confirmed_at timestamptz;

update timegenie.time_entries
set timer_chain_id = id
where source_type = 'timer' and timer_chain_id is null;
update timegenie.time_entries
set last_continuous_at = coalesce(ended_at, updated_at, started_at)
where source_type = 'timer' and last_continuous_at is null;
update timegenie.unassigned_sessions
set last_continuous_at = coalesce(last_ended_at, updated_at, first_started_at)
where last_continuous_at is null;
update timegenie.tracking_leases
set last_confirmed_at = coalesce(last_confirmed_at, updated_at, expires_at - interval '45 seconds')
where last_confirmed_at is null;

create unique index if not exists uq_time_entries_timer_chain_date
  on timegenie.time_entries(workspace_id, timer_chain_id, work_date)
  where source_type = 'timer' and timer_chain_id is not null and deleted_at is null;
create index if not exists idx_time_entries_previous_entry
  on timegenie.time_entries(previous_entry_id);
drop index if exists timegenie.uq_unassigned_active;
create unique index if not exists uq_unassigned_sessions_active_date
  on timegenie.unassigned_sessions(workspace_id, work_date)
  where state in ('collecting', 'awaiting_resolution');

create or replace function timegenie.workspace_timezone_name(p_workspace_id uuid)
returns text language plpgsql stable security definer set search_path = timegenie, pg_catalog
as $$
declare timezone_name text;
begin
  select timezone into timezone_name from timegenie.workspaces
  where id = p_workspace_id and deleted_at is null;
  if timezone_name is null then raise exception 'NOT_FOUND: workspace'; end if;
  if not exists(select 1 from pg_timezone_names where name = timezone_name) then
    raise exception 'VALIDATION_ERROR: invalid workspace timezone %', timezone_name;
  end if;
  return timezone_name;
end $$;

create or replace function timegenie.workspace_work_date(
  p_workspace_id uuid, p_at timestamptz default clock_timestamp()
) returns date language sql stable security definer set search_path = timegenie, pg_catalog
as $$ select (p_at at time zone timegenie.workspace_timezone_name(p_workspace_id))::date $$;

create or replace function timegenie.workspace_day_start(p_workspace_id uuid, p_work_date date)
returns timestamptz language sql stable security definer set search_path = timegenie, pg_catalog
as $$ select p_work_date::timestamp at time zone timegenie.workspace_timezone_name(p_workspace_id) $$;

create or replace function timegenie.workspace_day_end(p_workspace_id uuid, p_work_date date)
returns timestamptz language sql stable security definer set search_path = timegenie, pg_catalog
as $$ select (p_work_date + 1)::timestamp at time zone timegenie.workspace_timezone_name(p_workspace_id) $$;

create or replace function timegenie.calendar_stable_uuid(p_name text)
returns uuid language sql immutable set search_path = pg_catalog
as $$
  select (substr(md5(p_name),1,8)||'-'||substr(md5(p_name),9,4)||'-5'||substr(md5(p_name),14,3)||'-a'||substr(md5(p_name),18,3)||'-'||substr(md5(p_name),21,12))::uuid
$$;

create or replace function timegenie.sync_workspace_timezone_setting()
returns trigger language plpgsql security definer set search_path = timegenie, pg_catalog
as $$
declare timezone_name text;
begin
  if new.key <> 'timezone' then return new; end if;
  timezone_name := new.value_json #>> '{}';
  if timezone_name is null or not exists(select 1 from pg_timezone_names where name = timezone_name) then
    raise exception 'VALIDATION_ERROR: invalid workspace timezone';
  end if;
  update timegenie.workspaces
  set timezone = timezone_name, updated_at = greatest(updated_at, new.updated_at), version = version + 1
  where id = new.workspace_id and timezone is distinct from timezone_name;
  return new;
end $$;
drop trigger if exists sync_workspace_timezone_setting on timegenie.app_settings;
create trigger sync_workspace_timezone_setting after insert or update of value_json
on timegenie.app_settings for each row execute function timegenie.sync_workspace_timezone_setting();

create or replace function timegenie.fill_calendar_time_entry_fields()
returns trigger language plpgsql set search_path = timegenie, pg_catalog
as $$ begin
  if new.source_type = 'timer' then
    new.timer_chain_id := coalesce(new.timer_chain_id, new.id);
    new.last_continuous_at := coalesce(new.last_continuous_at, new.ended_at, new.updated_at, new.started_at);
  end if;
  return new;
end $$;
drop trigger if exists fill_calendar_time_entry_fields on timegenie.time_entries;
create trigger fill_calendar_time_entry_fields before insert or update on timegenie.time_entries
for each row execute function timegenie.fill_calendar_time_entry_fields();

create or replace function timegenie.ensure_calendar_occurrence(
  p_workspace_id uuid, p_task_id uuid, p_work_date date, p_at timestamptz
) returns void language plpgsql security definer set search_path = timegenie, pg_catalog
as $$
declare rule_row timegenie.task_recurrence_rules; weekday_bit integer; matches_rule boolean := false;
begin
  if p_task_id is null then return; end if;
  select * into rule_row from timegenie.task_recurrence_rules
  where workspace_id = p_workspace_id and task_id = p_task_id
    and effective_start <= p_work_date and (effective_end is null or effective_end >= p_work_date)
  order by effective_start desc limit 1;
  if not found then return; end if;
  weekday_bit := 1 << (extract(isodow from p_work_date)::integer - 1);
  matches_rule := rule_row.frequency = 'daily'
    or (rule_row.frequency = 'weekdays' and extract(isodow from p_work_date)::integer between 1 and 5)
    or (rule_row.frequency = 'weekly' and (rule_row.weekdays_mask & weekday_bit) <> 0);
  if matches_rule then
    insert into timegenie.task_occurrences(
      workspace_id, task_id, occurrence_date, origin, status, created_at, updated_at, version
    ) values(p_workspace_id, p_task_id, p_work_date, 'scheduled', 'open', p_at, p_at, 1)
    on conflict(task_id, occurrence_date) do nothing;
  end if;
end $$;

create or replace function timegenie.coordinate_timer_calendar_day_at(
  p_workspace_id uuid, p_device_id uuid, p_observed_at timestamptz default clock_timestamp()
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare entry_row timegenie.time_entries; target_date date; cursor_date date; day_end timestamptz;
declare open_segment timegenie.time_segments; confirmed_end timestamptz; elapsed bigint;
declare next_id uuid; previous_id uuid; next_state text; next_started timestamptz; interrupted boolean;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':calendar-timer',0));
  select * into entry_row from timegenie.time_entries
  where workspace_id=p_workspace_id and state in ('running','paused') and deleted_at is null
  order by started_at desc limit 1 for update;
  if not found then return null; end if;
  update timegenie.time_entries set timer_chain_id=coalesce(timer_chain_id,id),
    last_continuous_at=coalesce(last_continuous_at,updated_at,started_at) where id=entry_row.id returning * into entry_row;
  target_date := timegenie.workspace_work_date(p_workspace_id,p_observed_at);
  interrupted := p_observed_at - entry_row.last_continuous_at > interval '90 seconds';

  if entry_row.work_date = target_date then
    if entry_row.state='running' and interrupted then
      select * into open_segment from timegenie.time_segments where entry_id=entry_row.id and ended_at is null limit 1 for update;
      if found then
        confirmed_end := greatest(open_segment.started_at, least(entry_row.last_continuous_at,p_observed_at));
        update timegenie.time_segments set ended_at=confirmed_end,
          duration_seconds=greatest(0,extract(epoch from (confirmed_end-started_at))::bigint) where id=open_segment.id;
        select coalesce(sum(duration_seconds),0) into elapsed from timegenie.time_segments where entry_id=entry_row.id;
        insert into timegenie.time_segments(id,workspace_id,entry_id,sequence_no,started_at,duration_seconds)
        values(timegenie.calendar_stable_uuid('timer-resume:'||entry_row.id||':'||extract(epoch from p_observed_at)::bigint),
          p_workspace_id,entry_row.id,(select coalesce(max(sequence_no),0)+1 from timegenie.time_segments where entry_id=entry_row.id),p_observed_at,0);
        update timegenie.time_entries set duration_seconds=elapsed,last_continuous_at=p_observed_at,updated_at=p_observed_at,version=version+1
        where id=entry_row.id returning * into entry_row;
      end if;
    else
      update timegenie.time_entries set last_continuous_at=p_observed_at where id=entry_row.id returning * into entry_row;
    end if;
    return timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',entry_row.id::text)->'data';
  end if;

  if entry_row.state='running' then
    select * into open_segment from timegenie.time_segments where entry_id=entry_row.id and ended_at is null limit 1 for update;
    if not found then raise exception 'VALIDATION_ERROR: running timer has no open segment'; end if;
    if interrupted then
      confirmed_end := greatest(open_segment.started_at,least(entry_row.last_continuous_at,p_observed_at));
      update timegenie.time_segments set ended_at=confirmed_end,
        duration_seconds=greatest(0,extract(epoch from (confirmed_end-started_at))::bigint) where id=open_segment.id;
      select coalesce(sum(duration_seconds),0) into elapsed from timegenie.time_segments where entry_id=entry_row.id;
      update timegenie.time_entries set state='ended',ended_at=confirmed_end,duration_seconds=elapsed,
        split_boundary_at=confirmed_end,last_continuous_at=confirmed_end,updated_at=p_observed_at,version=version+1
      where id=entry_row.id;
      cursor_date := target_date;
      next_started := p_observed_at;
    else
      day_end := timegenie.workspace_day_end(p_workspace_id,entry_row.work_date);
      update timegenie.time_segments set ended_at=day_end,
        duration_seconds=greatest(0,extract(epoch from (day_end-started_at))::bigint) where id=open_segment.id;
      select coalesce(sum(duration_seconds),0) into elapsed from timegenie.time_segments where entry_id=entry_row.id;
      update timegenie.time_entries set state='ended',ended_at=day_end,duration_seconds=elapsed,
        split_boundary_at=day_end,last_continuous_at=day_end,updated_at=p_observed_at,version=version+1
      where id=entry_row.id;
      cursor_date := entry_row.work_date + 1;
      next_started := day_end;
    end if;
  else
    day_end := timegenie.workspace_day_end(p_workspace_id,entry_row.work_date);
    update timegenie.time_entries set state='ended',ended_at=day_end,split_boundary_at=day_end,
      last_continuous_at=day_end,updated_at=p_observed_at,version=version+1 where id=entry_row.id;
    cursor_date := target_date;
    next_started := p_observed_at;
  end if;

  previous_id := entry_row.id;
  while cursor_date <= target_date loop
    next_id := timegenie.calendar_stable_uuid('timer-slice:'||entry_row.timer_chain_id||':'||cursor_date);
    next_state := case when cursor_date=target_date then entry_row.state else 'ended' end;
    day_end := timegenie.workspace_day_end(p_workspace_id,cursor_date);
    insert into timegenie.time_entries(
      id,workspace_id,work_date,kind,source_type,state,default_task_id,label_snapshot,started_at,ended_at,
      duration_seconds,note,created_at,updated_at,version,created_by_device_id,updated_by_device_id,
      timer_chain_id,previous_entry_id,split_boundary_at,last_continuous_at
    ) values(
      next_id,p_workspace_id,cursor_date,entry_row.kind,'timer',next_state,entry_row.default_task_id,entry_row.label_snapshot,
      next_started,case when next_state='ended' then day_end else null end,
      case when next_state='ended' then greatest(0,extract(epoch from (day_end-next_started))::bigint) else 0 end,
      entry_row.note,next_started,p_observed_at,1,p_device_id,p_device_id,entry_row.timer_chain_id,previous_id,next_started,
      case when next_state='ended' then day_end else p_observed_at end
    ) on conflict(workspace_id,timer_chain_id,work_date) where source_type='timer' and timer_chain_id is not null and deleted_at is null
      do update set updated_at=greatest(timegenie.time_entries.updated_at,excluded.updated_at) returning id into next_id;
    if next_state='running' then
      insert into timegenie.time_segments(id,workspace_id,entry_id,sequence_no,started_at,duration_seconds)
      values(timegenie.calendar_stable_uuid('timer-segment:'||next_id),p_workspace_id,next_id,1,next_started,0) on conflict do nothing;
    elsif next_state='ended' then
      insert into timegenie.time_segments(id,workspace_id,entry_id,sequence_no,started_at,ended_at,duration_seconds)
      values(timegenie.calendar_stable_uuid('timer-segment:'||next_id),p_workspace_id,next_id,1,next_started,day_end,
        greatest(0,extract(epoch from (day_end-next_started))::bigint)) on conflict do nothing;
    end if;
    perform timegenie.ensure_calendar_occurrence(p_workspace_id,entry_row.default_task_id,cursor_date,p_observed_at);
    previous_id := next_id;
    cursor_date := cursor_date + 1;
    next_started := day_end;
  end loop;
  return timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',previous_id::text)->'data';
end $$;

create or replace function timegenie.coordinate_timer_calendar_day(
  p_workspace_id uuid, p_device_id uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$ begin
  return timegenie.coordinate_timer_calendar_day_at(p_workspace_id,p_device_id,clock_timestamp());
end $$;

create or replace function timegenie.close_expired_unassigned_lease(
  p_workspace_id uuid, p_close_at timestamptz
) returns void language plpgsql security definer set search_path = timegenie, pg_catalog
as $$
declare segment_row timegenie.unassigned_segments; session_row timegenie.unassigned_sessions; elapsed bigint; close_at timestamptz;
begin
  select segment.* into segment_row from timegenie.unassigned_segments segment
  join timegenie.unassigned_sessions session on session.id=segment.session_id
  where session.workspace_id=p_workspace_id and session.state in ('collecting','awaiting_resolution') and segment.ended_at is null
  order by segment.started_at desc limit 1 for update of segment;
  if not found then return; end if;
  close_at := greatest(segment_row.started_at,p_close_at);
  update timegenie.unassigned_segments set ended_at=close_at,
    duration_seconds=greatest(0,extract(epoch from (close_at-started_at))::bigint) where id=segment_row.id;
  select * into session_row from timegenie.unassigned_sessions where id=segment_row.session_id for update;
  select coalesce(sum(duration_seconds),0) into elapsed from timegenie.unassigned_segments where session_id=session_row.id;
  update timegenie.unassigned_sessions set duration_seconds=elapsed,last_ended_at=close_at,
    last_continuous_at=close_at,updated_at=close_at,
    state=case when elapsed>threshold_seconds then 'awaiting_resolution' else state end,version=version+1 where id=session_row.id;
end $$;

create or replace function timegenie.coordinate_unassigned_calendar_day_at(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid, p_observed_at timestamptz default clock_timestamp()
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; target_date date; day_end timestamptz; close_at timestamptz; elapsed bigint; new_id uuid; active_timer boolean;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  if not exists(select 1 from timegenie.tracking_leases where workspace_id=p_workspace_id and holder_device_id=p_device_id and lease_token=p_lease_token and expires_at>p_observed_at) then raise exception 'LEASE_EXPIRED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':calendar-unassigned',0));
  target_date := timegenie.workspace_work_date(p_workspace_id,p_observed_at);
  for session_row in select * from timegenie.unassigned_sessions
    where workspace_id=p_workspace_id and state in ('collecting','awaiting_resolution') and work_date<>target_date
    order by work_date for update
  loop
    day_end := timegenie.workspace_day_end(p_workspace_id,session_row.work_date);
    update timegenie.unassigned_segments set ended_at=greatest(started_at,least(day_end,p_observed_at)),
      duration_seconds=greatest(0,extract(epoch from (greatest(started_at,least(day_end,p_observed_at))-started_at))::bigint)
    where session_id=session_row.id and ended_at is null;
    select coalesce(sum(duration_seconds),0),max(ended_at) into elapsed,close_at
    from timegenie.unassigned_segments where session_id=session_row.id;
    close_at := coalesce(close_at,greatest(session_row.first_started_at,least(day_end,p_observed_at)));
    update timegenie.unassigned_sessions set duration_seconds=elapsed,last_ended_at=close_at,
      last_continuous_at=close_at,updated_at=p_observed_at,
      state=case when elapsed>0 then 'awaiting_resolution' else 'discarded' end,
      resolution_type=case when elapsed>0 then resolution_type else 'discard' end,
      resolved_at=case when elapsed>0 then resolved_at else close_at end,
      prompted_at=case when elapsed>threshold_seconds then coalesce(prompted_at,p_observed_at) else prompted_at end,version=version+1
    where id=session_row.id;
  end loop;
  select exists(select 1 from timegenie.time_entries where workspace_id=p_workspace_id and state in ('running','paused') and deleted_at is null) into active_timer;
  select * into session_row from timegenie.unassigned_sessions
  where workspace_id=p_workspace_id and work_date=target_date and state in ('collecting','awaiting_resolution')
  order by created_at limit 1 for update;
  if active_timer then
    if found then perform timegenie.close_expired_unassigned_lease(p_workspace_id,p_observed_at); end if;
    return case when session_row.id is null then null else timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data' end;
  end if;
  if session_row.id is null then
    new_id := timegenie.calendar_stable_uuid('unassigned-session:'||p_workspace_id||':'||target_date);
    insert into timegenie.unassigned_sessions(
      id,workspace_id,work_date,state,threshold_seconds,duration_seconds,first_started_at,shared_source,migration_state,created_at,updated_at,version,last_continuous_at
    ) values(new_id,p_workspace_id,target_date,'collecting',300,0,p_observed_at,'cloud','adopted',p_observed_at,p_observed_at,1,p_observed_at)
    on conflict(workspace_id,work_date) where state in ('collecting','awaiting_resolution') do update set updated_at=excluded.updated_at
    returning * into session_row;
  end if;
  if not exists(select 1 from timegenie.unassigned_segments where session_id=session_row.id and ended_at is null) then
    insert into timegenie.unassigned_segments(id,workspace_id,session_id,sequence_no,started_at,duration_seconds,lease_token)
    values(timegenie.calendar_stable_uuid('unassigned-segment:'||session_row.id||':'||p_lease_token),p_workspace_id,session_row.id,
      (select coalesce(max(sequence_no),0)+1 from timegenie.unassigned_segments where session_id=session_row.id),p_observed_at,0,p_lease_token)
    on conflict do nothing;
  end if;
  return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data';
end $$;

create or replace function timegenie.coordinate_unassigned_calendar_day(
  p_workspace_id uuid, p_device_id uuid, p_lease_token uuid
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$ begin
  return timegenie.coordinate_unassigned_calendar_day_at(p_workspace_id,p_device_id,p_lease_token,clock_timestamp());
end $$;

create or replace function timegenie.unassigned_tick(p_workspace_id uuid,p_device_id uuid,p_lease_token uuid)
returns void language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare observed_at timestamptz:=clock_timestamp(); session_row timegenie.unassigned_sessions; elapsed bigint;
begin
  perform timegenie.coordinate_timer_calendar_day_at(p_workspace_id,p_device_id,observed_at);
  perform timegenie.coordinate_unassigned_calendar_day_at(p_workspace_id,p_device_id,p_lease_token,observed_at);
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id
    and work_date=timegenie.workspace_work_date(p_workspace_id,observed_at) and state in ('collecting','awaiting_resolution') limit 1 for update;
  if not found then return; end if;
  select coalesce(sum(duration_seconds+case when ended_at is null then greatest(0,extract(epoch from (observed_at-started_at))::bigint) else 0 end),0)
  into elapsed from timegenie.unassigned_segments where session_id=session_row.id;
  update timegenie.unassigned_sessions set duration_seconds=elapsed,last_continuous_at=observed_at,updated_at=observed_at,
    state=case when elapsed>threshold_seconds then 'awaiting_resolution' else state end,
    prompted_at=case when elapsed>threshold_seconds then coalesce(prompted_at,observed_at) else prompted_at end,version=version+1 where id=session_row.id;
end $$;

create or replace function timegenie.tracking_lease_acquire(p_workspace_id uuid,p_device_id uuid,p_lease_token uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare current_lease timegenie.tracking_leases; observed_at timestamptz:=clock_timestamp(); close_at timestamptz;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':tracking-lease',0));
  select * into current_lease from timegenie.tracking_leases where workspace_id=p_workspace_id for update;
  if found and current_lease.expires_at is not null and current_lease.expires_at<=observed_at then
    close_at:=least(
      coalesce(current_lease.last_confirmed_at,current_lease.updated_at,current_lease.expires_at),
      coalesce(current_lease.expires_at,observed_at),
      observed_at
    );
    perform timegenie.close_expired_unassigned_lease(p_workspace_id,close_at);
  elsif found and current_lease.expires_at>observed_at and current_lease.holder_device_id<>p_device_id then
    return jsonb_build_object('acquired',false,'holderDeviceId',current_lease.holder_device_id,'expiresAt',current_lease.expires_at);
  end if;
  insert into timegenie.tracking_leases(workspace_id,holder_device_id,lease_token,expires_at,last_confirmed_at,updated_at,version)
  values(p_workspace_id,p_device_id,p_lease_token,observed_at+interval '45 seconds',observed_at,observed_at,1)
  on conflict(workspace_id) do update set holder_device_id=excluded.holder_device_id,lease_token=excluded.lease_token,
    expires_at=excluded.expires_at,last_confirmed_at=excluded.last_confirmed_at,updated_at=excluded.updated_at,version=timegenie.tracking_leases.version+1
  returning * into current_lease;
  perform timegenie.unassigned_tick(p_workspace_id,p_device_id,p_lease_token);
  return jsonb_build_object('acquired',true,'leaseToken',p_lease_token,'expiresAt',current_lease.expires_at,'version',current_lease.version);
end $$;

create or replace function timegenie.tracking_lease_renew(p_workspace_id uuid,p_device_id uuid,p_lease_token uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare updated_row timegenie.tracking_leases; observed_at timestamptz:=clock_timestamp();
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  update timegenie.tracking_leases set expires_at=observed_at+interval '45 seconds',last_confirmed_at=observed_at,updated_at=observed_at,version=version+1
  where workspace_id=p_workspace_id and holder_device_id=p_device_id and lease_token=p_lease_token and expires_at>observed_at returning * into updated_row;
  if not found then raise exception 'LEASE_EXPIRED'; end if;
  perform timegenie.unassigned_tick(p_workspace_id,p_device_id,p_lease_token);
  return jsonb_build_object('renewed',true,'expiresAt',updated_row.expires_at,'version',updated_row.version);
end $$;

create or replace function timegenie.tracking_lease_release(p_workspace_id uuid,p_device_id uuid,p_lease_token uuid)
returns boolean language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$ declare observed_at timestamptz:=clock_timestamp(); begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  if exists(select 1 from timegenie.tracking_leases where workspace_id=p_workspace_id and holder_device_id=p_device_id and lease_token=p_lease_token) then
    perform timegenie.close_expired_unassigned_lease(p_workspace_id,observed_at);
    update timegenie.tracking_leases set holder_device_id=null,lease_token=null,expires_at=null,last_confirmed_at=observed_at,updated_at=observed_at,version=version+1
    where workspace_id=p_workspace_id and holder_device_id=p_device_id and lease_token=p_lease_token;
    return true;
  end if;
  return false;
end $$;

create or replace function timegenie.unassigned_get_state(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; segment_started timestamptz; elapsed bigint; target_date date;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  target_date:=timegenie.workspace_work_date(p_workspace_id,clock_timestamp());
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id and work_date=target_date
    and state in ('collecting','awaiting_resolution') order by created_at limit 1;
  if not found then return null; end if;
  select started_at into segment_started from timegenie.unassigned_segments where session_id=session_row.id and ended_at is null limit 1;
  select coalesce(sum(duration_seconds+case when ended_at is null then greatest(0,extract(epoch from (clock_timestamp()-started_at))::bigint) else 0 end),0)
    into elapsed from timegenie.unassigned_segments where session_id=session_row.id;
  return jsonb_build_object('session_id',session_row.id,'work_date',session_row.work_date,'state',case when elapsed>session_row.threshold_seconds then 'awaiting_resolution' else session_row.state end,
    'first_started_at',session_row.first_started_at,'last_ended_at',session_row.last_ended_at,'current_segment_started_at',segment_started,
    'elapsed_seconds',elapsed,'required_minutes',case when elapsed>0 then greatest(1,ceil(elapsed/60.0)::integer) else 0 end,
    'threshold_seconds',session_row.threshold_seconds,'must_resolve',elapsed>session_row.threshold_seconds,'version',session_row.version);
end $$;

create or replace function timegenie.unassigned_get_or_create_shared(
  p_workspace_id uuid,p_device_id uuid,p_candidate jsonb default null,p_predecessor_session_id uuid default null,p_started_at timestamptz default null
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; boundary timestamptz; threshold integer; candidate_id uuid; target_date date;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text || ':shared-unassigned',0));
  boundary:=coalesce(p_started_at,case when p_candidate is null then null else to_timestamp((p_candidate->>'first_started_at')::double precision/1000) end,clock_timestamp());
  target_date:=timegenie.workspace_work_date(p_workspace_id,boundary);
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id and work_date=target_date
    and state in ('collecting','awaiting_resolution') order by created_at limit 1 for update;
  if found then return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data'; end if;
  if exists(select 1 from timegenie.time_entries where workspace_id=p_workspace_id and state in ('running','paused') and deleted_at is null) then return null; end if;
  threshold:=coalesce((p_candidate->>'threshold_seconds')::integer,300);
  candidate_id:=coalesce(nullif(p_candidate->>'id','')::uuid,timegenie.calendar_stable_uuid('unassigned-session:'||p_workspace_id||':'||target_date));
  insert into timegenie.unassigned_sessions(id,workspace_id,work_date,state,threshold_seconds,duration_seconds,first_started_at,last_ended_at,prompted_at,
    resolution_type,generated_entry_id,resolved_at,shared_source,predecessor_session_id,migration_state,created_at,updated_at,version,last_continuous_at)
  values(candidate_id,p_workspace_id,target_date,case when p_candidate->>'state'='awaiting_resolution' then 'awaiting_resolution' else 'collecting' end,
    threshold,coalesce((p_candidate->>'duration_seconds')::bigint,0),boundary,null,null,null,null,null,'cloud',p_predecessor_session_id,'adopted',boundary,clock_timestamp(),1,boundary)
  returning * into session_row;
  insert into timegenie.unassigned_segments(id,workspace_id,session_id,sequence_no,started_at,ended_at,duration_seconds,lease_token)
  values(timegenie.calendar_stable_uuid('unassigned-segment:'||session_row.id),p_workspace_id,session_row.id,1,boundary,null,0,null);
  return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data';
end $$;

-- Preserve the existing broad apply/import implementations and wrap only the
-- calendar-day entities. Reapplying the patch is safe because the preserved
-- function names are created once.
do $$ begin
  if to_regprocedure('timegenie.cloud_apply_patch_pre_calendar(uuid,uuid,uuid,text,text,text,bigint,jsonb)') is null then
    alter function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,jsonb) rename to cloud_apply_patch_pre_calendar;
  end if;
  if to_regprocedure('timegenie.cloud_apply_patch_pre_calendar(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb)') is null then
    alter function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) rename to cloud_apply_patch_pre_calendar;
  end if;
  if to_regprocedure('timegenie.migration_import_snapshot_pre_calendar(uuid,uuid,uuid,jsonb)') is null then
    alter function timegenie.migration_import_snapshot(uuid,uuid,uuid,jsonb) rename to migration_import_snapshot_pre_calendar;
  end if;
end $$;

create or replace function timegenie.apply_calendar_time_entry(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_id text,p_base_version bigint,p_payload jsonb,p_request jsonb
) returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$
declare row_data jsonb:=coalesce(p_payload,'{}'::jsonb); existing timegenie.time_entries; authoritative timegenie.time_entries; result_value jsonb; cached jsonb;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,p_operation_type,p_request);
  if cached is not null then return cached; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':timer-chain:'||coalesce(row_data->>'timer_chain_id',p_entity_id),0));
  select * into authoritative from timegenie.time_entries where workspace_id=p_workspace_id and source_type='timer' and deleted_at is null
    and timer_chain_id=coalesce(nullif(row_data->>'timer_chain_id','')::uuid,p_entity_id::uuid) and work_date=(row_data->>'work_date')::date limit 1 for update;
  if found and authoritative.id::text<>p_entity_id then
    return jsonb_build_object('superseded',true,'candidateEntityId',p_entity_id,'authoritative',
      timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',authoritative.id::text)->'data');
  end if;
  select * into existing from timegenie.time_entries where workspace_id=p_workspace_id and id=p_entity_id::uuid for update;
  if p_base_version is null and found then raise exception 'SYNC_CONFLICT: expected new entity, current version %',existing.version; end if;
  if p_base_version is not null and (not found or existing.version<>p_base_version) then raise exception 'SYNC_CONFLICT: expected version %, current version %',p_base_version,existing.version; end if;
  insert into timegenie.time_entries(id,workspace_id,work_date,kind,source_type,state,default_task_id,label_snapshot,started_at,ended_at,duration_seconds,note,
    origin_unassigned_session_id,created_at,updated_at,version,created_by_device_id,updated_by_device_id,deleted_at,timer_chain_id,previous_entry_id,split_boundary_at,last_continuous_at)
  values((row_data->>'id')::uuid,p_workspace_id,(row_data->>'work_date')::date,row_data->>'kind',row_data->>'source_type',row_data->>'state',
    nullif(row_data->>'default_task_id','')::uuid,row_data->>'label_snapshot',to_timestamp((row_data->>'started_at')::double precision/1000),
    case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision/1000) end,coalesce((row_data->>'duration_seconds')::bigint,0),row_data->>'note',
    nullif(row_data->>'origin_unassigned_session_id','')::uuid,to_timestamp(coalesce((row_data->>'created_at')::double precision,extract(epoch from clock_timestamp())*1000)/1000),
    to_timestamp(coalesce((row_data->>'updated_at')::double precision,extract(epoch from clock_timestamp())*1000)/1000),coalesce((row_data->>'version')::bigint,1),p_device_id,p_device_id,
    case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision/1000) end,
    coalesce(nullif(row_data->>'timer_chain_id','')::uuid,(row_data->>'id')::uuid),nullif(row_data->>'previous_entry_id','')::uuid,
    case when row_data->>'split_boundary_at' is null then null else to_timestamp((row_data->>'split_boundary_at')::double precision/1000) end,
    case when row_data->>'last_continuous_at' is null then coalesce(case when row_data->>'ended_at' is null then null else to_timestamp((row_data->>'ended_at')::double precision/1000) end,to_timestamp((row_data->>'updated_at')::double precision/1000)) else to_timestamp((row_data->>'last_continuous_at')::double precision/1000) end)
  on conflict(id) do update set work_date=excluded.work_date,kind=excluded.kind,state=excluded.state,default_task_id=excluded.default_task_id,label_snapshot=excluded.label_snapshot,
    started_at=excluded.started_at,ended_at=excluded.ended_at,duration_seconds=excluded.duration_seconds,note=excluded.note,updated_at=excluded.updated_at,version=excluded.version,
    updated_by_device_id=p_device_id,deleted_at=excluded.deleted_at,timer_chain_id=excluded.timer_chain_id,previous_entry_id=excluded.previous_entry_id,
    split_boundary_at=excluded.split_boundary_at,last_continuous_at=excluded.last_continuous_at;
  delete from timegenie.time_segments where entry_id=p_entity_id::uuid;
  insert into timegenie.time_segments(id,workspace_id,entry_id,sequence_no,started_at,ended_at,duration_seconds)
    select (item->>'id')::uuid,p_workspace_id,p_entity_id::uuid,(item->>'sequence_no')::integer,to_timestamp((item->>'started_at')::double precision/1000),
      case when item->>'ended_at' is null then null else to_timestamp((item->>'ended_at')::double precision/1000) end,coalesce((item->>'duration_seconds')::bigint,0)
    from jsonb_array_elements(coalesce(row_data->'segments','[]'::jsonb)) item;
  delete from timegenie.time_allocations where entry_id=p_entity_id::uuid;
  insert into timegenie.time_allocations(id,workspace_id,entry_id,task_id,minutes,note,created_at,updated_at,version)
    select (item->>'id')::uuid,p_workspace_id,p_entity_id::uuid,(item->>'task_id')::uuid,(item->>'minutes')::integer,item->>'note',
      to_timestamp((item->>'created_at')::double precision/1000),to_timestamp((item->>'updated_at')::double precision/1000),coalesce((item->>'version')::bigint,1)
    from jsonb_array_elements(coalesce(row_data->'allocations','[]'::jsonb)) item;
  result_value:=jsonb_build_object('entityType','time_entry','entityId',p_entity_id,'version',(row_data->>'version')::bigint,
    'authoritative',timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',p_entity_id)->'data');
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,p_operation_type,p_request,result_value);
  return result_value;
end $$;

create or replace function timegenie.cloud_apply_patch(p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog as $$ begin
  if p_entity_type='time_entry' and coalesce(p_payload->>'source_type','')='timer' then
    return timegenie.apply_calendar_time_entry(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,
      jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payload',coalesce(p_payload,'{}'::jsonb)));
  end if;
  return timegenie.cloud_apply_patch_pre_calendar(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload);
end $$;

create or replace function timegenie.cloud_apply_patch(p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload_version bigint,p_coalesced_count bigint,p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog as $$ begin
  if p_entity_type='time_entry' and coalesce(p_payload->>'source_type','')='timer' then
    if p_payload_version is null or (p_payload->>'version')::bigint<>p_payload_version then raise exception 'VERSION_CONFLICT: declared payload version mismatch'; end if;
    if p_coalesced_count is null or p_coalesced_count<1 then raise exception 'VERSION_CONFLICT: coalesced timer operation count must be positive'; end if;
    if (p_base_version is null and p_payload_version<>p_coalesced_count) or (p_base_version is not null and p_payload_version<>p_base_version+p_coalesced_count) then
      raise exception 'VERSION_CONFLICT: timer payload version does not match operation span';
    end if;
    return timegenie.apply_calendar_time_entry(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,
      jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,
        'payloadVersion',p_payload_version,'coalescedCount',p_coalesced_count,'payload',coalesce(p_payload,'{}'::jsonb)));
  end if;
  return timegenie.cloud_apply_patch_pre_calendar(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload_version,p_coalesced_count,p_payload);
end $$;

create or replace function timegenie.migration_import_snapshot(p_workspace_id uuid,p_operation_id uuid,p_device_id uuid,p_snapshot jsonb)
returns jsonb language plpgsql security definer set search_path = timegenie, extensions, pg_catalog
as $$ declare result_value jsonb; row_data jsonb; begin
  result_value:=timegenie.migration_import_snapshot_pre_calendar(p_workspace_id,p_operation_id,p_device_id,p_snapshot);
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'actual_time_adjustments','[]'::jsonb)) loop
    insert into timegenie.actual_time_adjustments(id,workspace_id,subject_id,task_id,work_date,delta_minutes,baseline_minutes,target_minutes,note,source_type,batch_id,created_at,updated_at,version,created_by_device_id,updated_by_device_id,deleted_at)
    values((row_data->>'id')::uuid,p_workspace_id,(row_data->>'subject_id')::uuid,(row_data->>'task_id')::uuid,(row_data->>'work_date')::date,(row_data->>'delta_minutes')::integer,(row_data->>'baseline_minutes')::integer,(row_data->>'target_minutes')::integer,nullif(row_data->>'note',''),coalesce(nullif(row_data->>'source_type',''),'quick_actual_adjustment'),(row_data->>'batch_id')::uuid,to_timestamp((row_data->>'created_at')::double precision/1000),to_timestamp((row_data->>'updated_at')::double precision/1000),coalesce((row_data->>'version')::bigint,1),p_device_id,p_device_id,case when row_data->>'deleted_at' is null then null else to_timestamp((row_data->>'deleted_at')::double precision/1000) end)
    on conflict(id) do update set subject_id=excluded.subject_id,task_id=excluded.task_id,work_date=excluded.work_date,delta_minutes=excluded.delta_minutes,baseline_minutes=excluded.baseline_minutes,target_minutes=excluded.target_minutes,note=excluded.note,source_type=excluded.source_type,batch_id=excluded.batch_id,updated_at=excluded.updated_at,version=excluded.version,deleted_at=excluded.deleted_at;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'time_entries','[]'::jsonb)) loop
    if row_data->>'source_type'='timer' then
      update timegenie.time_entries set timer_chain_id=coalesce(nullif(row_data->>'timer_chain_id','')::uuid,(row_data->>'id')::uuid),
        previous_entry_id=nullif(row_data->>'previous_entry_id','')::uuid,
        split_boundary_at=case when row_data->>'split_boundary_at' is null then null else to_timestamp((row_data->>'split_boundary_at')::double precision/1000) end,
        last_continuous_at=case when row_data->>'last_continuous_at' is null then coalesce(ended_at,updated_at,started_at) else to_timestamp((row_data->>'last_continuous_at')::double precision/1000) end
      where workspace_id=p_workspace_id and id=(row_data->>'id')::uuid;
    end if;
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'unassigned_sessions','[]'::jsonb)) loop
    update timegenie.unassigned_sessions set last_continuous_at=case when row_data->>'last_continuous_at' is null then coalesce(last_ended_at,updated_at,first_started_at)
      else to_timestamp((row_data->>'last_continuous_at')::double precision/1000) end where workspace_id=p_workspace_id and id=(row_data->>'id')::uuid;
  end loop;
  return result_value;
end $$;

revoke execute on function timegenie.workspace_timezone_name(uuid) from public,anon,authenticated;
revoke execute on function timegenie.calendar_stable_uuid(text) from public,anon,authenticated;
revoke execute on function timegenie.sync_workspace_timezone_setting() from public,anon,authenticated;
revoke execute on function timegenie.fill_calendar_time_entry_fields() from public,anon,authenticated;
revoke execute on function timegenie.ensure_calendar_occurrence(uuid,uuid,date,timestamptz) from public,anon,authenticated;
revoke execute on function timegenie.close_expired_unassigned_lease(uuid,timestamptz) from public,anon,authenticated;
revoke execute on function timegenie.coordinate_timer_calendar_day_at(uuid,uuid,timestamptz) from public,anon,authenticated;
revoke execute on function timegenie.coordinate_unassigned_calendar_day_at(uuid,uuid,uuid,timestamptz) from public,anon,authenticated;
revoke execute on function timegenie.apply_calendar_time_entry(uuid,uuid,uuid,text,text,bigint,jsonb,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.cloud_apply_patch_pre_calendar(uuid,uuid,uuid,text,text,text,bigint,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.cloud_apply_patch_pre_calendar(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.migration_import_snapshot_pre_calendar(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.workspace_work_date(uuid,timestamptz) from public,anon;
revoke execute on function timegenie.workspace_day_start(uuid,date) from public,anon;
revoke execute on function timegenie.workspace_day_end(uuid,date) from public,anon;
drop function if exists timegenie.coordinate_timer_calendar_day(uuid,uuid,timestamptz);
drop function if exists timegenie.coordinate_unassigned_calendar_day(uuid,uuid,uuid,timestamptz);
revoke execute on function timegenie.coordinate_timer_calendar_day(uuid,uuid) from public,anon;
revoke execute on function timegenie.coordinate_unassigned_calendar_day(uuid,uuid,uuid) from public,anon;
grant execute on function timegenie.workspace_work_date(uuid,timestamptz) to authenticated;
grant execute on function timegenie.workspace_day_start(uuid,date) to authenticated;
grant execute on function timegenie.workspace_day_end(uuid,date) to authenticated;
grant execute on function timegenie.coordinate_timer_calendar_day(uuid,uuid) to authenticated;
grant execute on function timegenie.coordinate_unassigned_calendar_day(uuid,uuid,uuid) to authenticated;

-- TimeGenie simplified shared-unassigned anchor model.
-- Safe to reapply: all schema changes are IF EXISTS/IF NOT EXISTS and RPCs use
-- CREATE OR REPLACE. Natural clock growth never writes the shared aggregate.

create unique index if not exists uq_unassigned_sessions_active_date
  on timegenie.unassigned_sessions(workspace_id, work_date)
  where state in ('collecting','awaiting_resolution');

-- Active shared sessions contain exactly one open, zero-duration anchor. Keep
-- terminal and historical closed segments intact for compatibility.
delete from timegenie.unassigned_segments segment
where segment.session_id in (
  select session.id from timegenie.unassigned_sessions session
  where session.state in ('collecting','awaiting_resolution')
    and exists(select 1 from timegenie.unassigned_segments open_segment
               where open_segment.session_id=session.id and open_segment.ended_at is null)
)
and segment.ended_at is not null;

update timegenie.unassigned_segments segment
set sequence_no=1,duration_seconds=0,lease_token=null
where segment.ended_at is null
  and segment.session_id in (select id from timegenie.unassigned_sessions where state in ('collecting','awaiting_resolution'));

update timegenie.unassigned_sessions session
set state='collecting',duration_seconds=0,first_started_at=(
      select segment.started_at from timegenie.unassigned_segments segment
      where segment.session_id=session.id and segment.ended_at is null limit 1
    ),
    last_ended_at=null,prompted_at=null,
    updated_at=greatest(session.updated_at,(
      select segment.started_at from timegenie.unassigned_segments segment
      where segment.session_id=session.id and segment.ended_at is null limit 1
    )),
    last_continuous_at=(
      select segment.started_at from timegenie.unassigned_segments segment
      where segment.session_id=session.id and segment.ended_at is null limit 1
    )
where session.state in ('collecting','awaiting_resolution')
  and exists(select 1 from timegenie.unassigned_segments segment
             where segment.session_id=session.id and segment.ended_at is null);

update timegenie.unassigned_segments segment
set ended_at=coalesce(segment.ended_at,segment.started_at),duration_seconds=0,lease_token=null
where segment.session_id in (select older.id from timegenie.unassigned_sessions older
  where older.state in ('collecting','awaiting_resolution') and exists(select 1 from timegenie.unassigned_sessions newer
    where newer.workspace_id=older.workspace_id and newer.state in ('collecting','awaiting_resolution')
      and (newer.work_date>older.work_date or (newer.work_date=older.work_date and newer.first_started_at>older.first_started_at)
        or (newer.work_date=older.work_date and newer.first_started_at=older.first_started_at and newer.id>older.id))));
update timegenie.unassigned_sessions older set state='discarded',resolution_type='discard',generated_entry_id=null,duration_seconds=0,prompted_at=null,
  last_ended_at=greatest(older.first_started_at,coalesce(older.last_ended_at,older.updated_at,older.first_started_at)),
  resolved_at=greatest(older.first_started_at,coalesce(older.last_ended_at,older.updated_at,older.first_started_at)),migration_state='superseded',version=older.version+1
where older.state in ('collecting','awaiting_resolution') and exists(select 1 from timegenie.unassigned_sessions newer
  where newer.workspace_id=older.workspace_id and newer.state in ('collecting','awaiting_resolution')
    and (newer.work_date>older.work_date or (newer.work_date=older.work_date and newer.first_started_at>older.first_started_at)
      or (newer.work_date=older.work_date and newer.first_started_at=older.first_started_at and newer.id>older.id)));

create or replace function timegenie.timegenie_unassigned_active_anchor(
  p_workspace_id uuid,p_work_date date default null
) returns jsonb language sql stable security definer set search_path=timegenie,extensions,pg_catalog
as $$
  select timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session.id::text)->'data'
  from timegenie.unassigned_sessions session
  where session.workspace_id=p_workspace_id
    and session.work_date=coalesce(p_work_date,timegenie.workspace_work_date(p_workspace_id,clock_timestamp()))
    and session.state in ('collecting','awaiting_resolution')
    and exists(select 1 from timegenie.unassigned_segments segment
               where segment.session_id=session.id and segment.ended_at is null)
  order by session.created_at limit 1;
$$;

create or replace function timegenie.timegenie_unassigned_discard_superseded(
  p_workspace_id uuid,p_keep_session_id uuid,p_boundary timestamptz
) returns void language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
begin
  update timegenie.unassigned_segments segment set ended_at=coalesce(segment.ended_at,segment.started_at),duration_seconds=0,lease_token=null
  where segment.workspace_id=p_workspace_id and segment.session_id in (select session.id from timegenie.unassigned_sessions session
    where session.workspace_id=p_workspace_id and session.state in ('collecting','awaiting_resolution') and (p_keep_session_id is null or session.id<>p_keep_session_id));
  update timegenie.unassigned_sessions session set state='discarded',resolution_type='discard',generated_entry_id=null,duration_seconds=0,prompted_at=null,
    last_ended_at=greatest(session.first_started_at,p_boundary),resolved_at=greatest(session.first_started_at,p_boundary),updated_at=greatest(session.updated_at,p_boundary),
    last_continuous_at=greatest(session.first_started_at,p_boundary),migration_state='superseded',version=session.version+1
  where session.workspace_id=p_workspace_id and session.state in ('collecting','awaiting_resolution') and (p_keep_session_id is null or session.id<>p_keep_session_id);
end $$;

create or replace function timegenie.timegenie_unassigned_system_clear(
  p_workspace_id uuid,p_boundary timestamptz
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare session_row timegenie.unassigned_sessions;
begin
  select * into session_row from timegenie.unassigned_sessions
  where workspace_id=p_workspace_id and state in ('collecting','awaiting_resolution')
    and exists(select 1 from timegenie.unassigned_segments segment where segment.session_id=unassigned_sessions.id and segment.ended_at is null)
  order by work_date desc,created_at desc limit 1 for update;
  if not found then return null; end if;
  update timegenie.unassigned_segments set ended_at=greatest(started_at,p_boundary),duration_seconds=0,lease_token=null
  where session_id=session_row.id and ended_at is null;
  update timegenie.unassigned_sessions set state='discarded',resolution_type='discard',duration_seconds=0,
    last_ended_at=p_boundary,resolved_at=p_boundary,prompted_at=null,updated_at=p_boundary,
    last_continuous_at=p_boundary,migration_state='superseded',version=version+1
  where id=session_row.id;
  return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data';
end $$;

create or replace function timegenie.timegenie_unassigned_create_anchor(
  p_workspace_id uuid,p_device_id uuid,p_boundary timestamptz,p_candidate_id uuid default null,p_predecessor_session_id uuid default null
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; target_date date; threshold integer; session_id uuid;
begin
  if exists(select 1 from timegenie.time_entries where workspace_id=p_workspace_id and state in ('running','paused') and deleted_at is null) then
    return null;
  end if;
  target_date:=timegenie.workspace_work_date(p_workspace_id,p_boundary);
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id and work_date=target_date
    and state in ('collecting','awaiting_resolution') order by first_started_at desc,id desc limit 1 for update;
  if found then
    perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,session_row.id,p_boundary);
    return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_row.id::text)->'data';
  end if;
  perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,null,p_boundary);
  select coalesce((value_json#>>'{}')::integer,300) into threshold from timegenie.app_settings
  where workspace_id=p_workspace_id and key='unassigned_prompt_seconds';
  threshold:=coalesce(threshold,300);
  session_id:=case when p_candidate_id is not null and not exists(select 1 from timegenie.unassigned_sessions where id=p_candidate_id) then p_candidate_id else timegenie.calendar_stable_uuid(
    'unassigned-anchor:'||p_workspace_id||':'||target_date||':'||coalesce(p_predecessor_session_id::text,p_boundary::text)
  ) end;
  insert into timegenie.unassigned_sessions(id,workspace_id,work_date,state,threshold_seconds,duration_seconds,first_started_at,
    last_ended_at,prompted_at,resolution_type,generated_entry_id,resolved_at,shared_source,predecessor_session_id,migration_state,
    created_at,updated_at,version,last_continuous_at)
  values(session_id,p_workspace_id,target_date,'collecting',threshold,0,p_boundary,null,null,null,null,null,'cloud',
    p_predecessor_session_id,'adopted',p_boundary,p_boundary,1,p_boundary) returning * into session_row;
  insert into timegenie.unassigned_segments(id,workspace_id,session_id,sequence_no,started_at,ended_at,duration_seconds,lease_token)
  values(timegenie.calendar_stable_uuid('unassigned-anchor-segment:'||session_id),p_workspace_id,session_id,1,p_boundary,null,0,null);
  return timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',session_id::text)->'data';
end $$;

create or replace function timegenie.unassigned_get_state(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; anchor_started timestamptz; elapsed bigint;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id
    and work_date=timegenie.workspace_work_date(p_workspace_id,clock_timestamp())
    and state in ('collecting','awaiting_resolution') order by created_at limit 1;
  if not found then return null; end if;
  select started_at into anchor_started from timegenie.unassigned_segments where session_id=session_row.id and ended_at is null limit 1;
  if anchor_started is null then return null; end if;
  elapsed:=greatest(0,extract(epoch from (clock_timestamp()-anchor_started))::bigint);
  return jsonb_build_object('session_id',session_row.id,'work_date',session_row.work_date,'state','collecting',
    'first_started_at',anchor_started,'last_ended_at',null,'current_segment_started_at',anchor_started,
    'elapsed_seconds',elapsed,'required_minutes',case when elapsed>0 then greatest(1,ceil(elapsed/60.0)::integer) else 0 end,
    'threshold_seconds',session_row.threshold_seconds,'must_resolve',elapsed>session_row.threshold_seconds,'version',session_row.version);
end $$;

create or replace function timegenie.unassigned_get_or_create_shared(
  p_workspace_id uuid,p_device_id uuid,p_candidate jsonb default null,p_predecessor_session_id uuid default null,p_started_at timestamptz default null
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare boundary timestamptz; candidate_id uuid;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':shared-unassigned',0));
  boundary:=coalesce(p_started_at,case when p_candidate is null then null else
    case when jsonb_typeof(p_candidate->'first_started_at')='number' then to_timestamp((p_candidate->>'first_started_at')::double precision/1000)
         else (p_candidate->>'first_started_at')::timestamptz end end,clock_timestamp());
  candidate_id:=case when p_candidate is null then null else nullif(p_candidate->>'id','')::uuid end;
  return timegenie.timegenie_unassigned_create_anchor(p_workspace_id,p_device_id,boundary,candidate_id,p_predecessor_session_id);
end $$;

create or replace function timegenie.unassigned_anchor_reset(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_session_id uuid,p_expected_version bigint,p_resumed_at_millis bigint default null
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; boundary timestamptz:=coalesce(to_timestamp(p_resumed_at_millis::double precision/1000),clock_timestamp()); request_value jsonb; cached jsonb; result_value jsonb;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  request_value:=jsonb_build_object('deviceId',p_device_id,'sessionId',p_session_id,'expectedVersion',p_expected_version,'resumedAt',boundary);
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,'unassigned_anchor_reset',request_value);
  if cached is not null then return cached; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':shared-unassigned',0));
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id and id=p_session_id for update;
  if not found or session_row.state not in ('collecting','awaiting_resolution') or session_row.version<>p_expected_version then
    result_value:=jsonb_build_object('accepted',false,'session',timegenie.timegenie_unassigned_active_anchor(p_workspace_id,null));
  else
    if exists(select 1 from timegenie.unassigned_sessions other where other.workspace_id=p_workspace_id and other.id<>p_session_id
      and other.state in ('collecting','awaiting_resolution') and (other.work_date>session_row.work_date or (other.work_date=session_row.work_date and other.first_started_at>session_row.first_started_at))) then
      perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,(select other.id from timegenie.unassigned_sessions other
        where other.workspace_id=p_workspace_id and other.state in ('collecting','awaiting_resolution') order by other.work_date desc,other.first_started_at desc,other.id desc limit 1),boundary);
      result_value:=jsonb_build_object('accepted',false,'session',timegenie.timegenie_unassigned_active_anchor(p_workspace_id,null));
      perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'unassigned_anchor_reset',request_value,result_value);
      return result_value;
    end if;
    perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,p_session_id,boundary);
    delete from timegenie.unassigned_segments where session_id=p_session_id;
    insert into timegenie.unassigned_segments(id,workspace_id,session_id,sequence_no,started_at,duration_seconds)
    values(timegenie.calendar_stable_uuid('unassigned-anchor-reset:'||p_operation_id),p_workspace_id,p_session_id,1,boundary,0);
    update timegenie.unassigned_sessions set work_date=timegenie.workspace_work_date(p_workspace_id,boundary),state='collecting',duration_seconds=0,
      first_started_at=boundary,last_ended_at=null,prompted_at=null,resolution_type=null,generated_entry_id=null,resolved_at=null,
      updated_at=boundary,last_continuous_at=boundary,shared_source='cloud',migration_state='adopted',version=version+1 where id=p_session_id;
    result_value:=jsonb_build_object('accepted',true,'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_session_id::text)->'data');
  end if;
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'unassigned_anchor_reset',request_value,result_value);
  return result_value;
end $$;

create or replace function timegenie.unassigned_resolve_shared(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_session_id uuid,p_expected_version bigint,p_resolution_type text,p_payload jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare session_row timegenie.unassigned_sessions; cached jsonb; boundary timestamptz; anchor_started timestamptz; elapsed bigint; required_minutes bigint; supplied_minutes bigint; result_value jsonb; next_anchor jsonb; request_value jsonb; entry_value jsonb; generated_entry jsonb; allocation_value jsonb; resolved_entry_id uuid;
begin
  if p_resolution_type not in ('work','break','discard') then raise exception 'VALIDATION_ERROR: invalid unassigned resolution'; end if;
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  request_value:=jsonb_build_object('deviceId',p_device_id,'sessionId',p_session_id,'expectedVersion',p_expected_version,'resolutionType',p_resolution_type,'payload',coalesce(p_payload,'{}'::jsonb));
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,'unassigned_resolve_shared',request_value);
  if cached is not null then return cached; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':shared-unassigned',0));
  select * into session_row from timegenie.unassigned_sessions where workspace_id=p_workspace_id and id=p_session_id for update;
  if not found then raise exception 'NOT_FOUND: shared unassigned session'; end if;
  if session_row.state in ('resolved','discarded') or session_row.version<>p_expected_version then
    result_value:=jsonb_build_object('accepted',false,'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_session_id::text)->'data',
      'generatedEntry',case when session_row.generated_entry_id is null then null else timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',session_row.generated_entry_id::text)->'data' end,
      'nextSession',timegenie.timegenie_unassigned_active_anchor(p_workspace_id,null));
    perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'unassigned_resolve_shared',request_value,result_value);
    return result_value;
  end if;
  if exists(select 1 from timegenie.unassigned_sessions other where other.workspace_id=p_workspace_id and other.id<>p_session_id
    and other.state in ('collecting','awaiting_resolution') and (other.work_date>session_row.work_date or (other.work_date=session_row.work_date and other.first_started_at>session_row.first_started_at))) then
    perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,(select other.id from timegenie.unassigned_sessions other
      where other.workspace_id=p_workspace_id and other.state in ('collecting','awaiting_resolution') order by other.work_date desc,other.first_started_at desc,other.id desc limit 1),clock_timestamp());
    result_value:=jsonb_build_object('accepted',false,'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_session_id::text)->'data','generatedEntry',null,'nextSession',timegenie.timegenie_unassigned_active_anchor(p_workspace_id,null));
    perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'unassigned_resolve_shared',request_value,result_value);
    return result_value;
  end if;
  boundary:=clock_timestamp();
  select started_at into anchor_started from timegenie.unassigned_segments where session_id=p_session_id and ended_at is null limit 1 for update;
  anchor_started:=coalesce(anchor_started,session_row.first_started_at);
  elapsed:=greatest(0,extract(epoch from (boundary-anchor_started))::bigint);
  required_minutes:=case when elapsed>0 then greatest(1,ceil(elapsed/60.0)::bigint) else 0 end;
  generated_entry:=p_payload->'generated_entry';
  if p_resolution_type in ('work','break','discard') then
    if generated_entry is null or jsonb_typeof(generated_entry)<>'object' then raise exception 'VALIDATION_ERROR: missing generated unassigned entry'; end if;
    resolved_entry_id:=nullif(generated_entry->>'id','')::uuid;
    if resolved_entry_id is null then raise exception 'VALIDATION_ERROR: missing generated unassigned entry id'; end if;
    if coalesce(generated_entry->>'origin_unassigned_session_id','')<>p_session_id::text then raise exception 'VALIDATION_ERROR: generated entry session mismatch'; end if;
    if p_resolution_type='work' then
      if jsonb_typeof(generated_entry->'allocations')<>'array' or jsonb_array_length(generated_entry->'allocations')=0 then raise exception 'VALIDATION_ERROR: work resolution requires allocations'; end if;
      select coalesce(sum((value->>'minutes')::bigint),0) into supplied_minutes from jsonb_array_elements(generated_entry->'allocations');
      if supplied_minutes<=0 or supplied_minutes>required_minutes then raise exception 'ALLOCATION_EXCEEDS_DURATION: invalid unassigned allocation total'; end if;
      if exists(
        select 1 from jsonb_array_elements(generated_entry->'allocations') allocation
        left join timegenie.tasks task on task.workspace_id=p_workspace_id and task.id=nullif(allocation->>'task_id','')::uuid and task.deleted_at is null
        where task.id is null or exists(select 1 from timegenie.tasks child where child.parent_id=task.id and child.deleted_at is null)
      ) then raise exception 'TASK_NOT_SELECTABLE: invalid unassigned allocation task'; end if;
    elsif coalesce(jsonb_array_length(generated_entry->'allocations'),0)<>0 then
      raise exception 'VALIDATION_ERROR: non-work resolution cannot contain allocations';
    end if;
    insert into timegenie.time_entries(id,workspace_id,work_date,kind,source_type,state,default_task_id,label_snapshot,started_at,ended_at,duration_seconds,note,origin_unassigned_session_id,created_at,updated_at,version,created_by_device_id,updated_by_device_id)
    values(resolved_entry_id,p_workspace_id,session_row.work_date,case when p_resolution_type='work' then 'work' else 'break' end,'unassigned','ended',null,
      coalesce(nullif(generated_entry->>'label_snapshot',''),case when p_resolution_type='work' then '未归属时间分配' when p_resolution_type='break' then '未归属时间记为休息' else '未归属时间记为无效' end),
      anchor_started,boundary,elapsed,nullif(generated_entry->>'note',''),p_session_id,boundary,boundary,1,p_device_id,p_device_id);
    insert into timegenie.time_segments(id,workspace_id,entry_id,sequence_no,started_at,ended_at,duration_seconds)
    values(timegenie.calendar_stable_uuid('unassigned-entry-segment:'||p_operation_id),p_workspace_id,resolved_entry_id,1,anchor_started,boundary,elapsed);
    if p_resolution_type='work' then
      for allocation_value in select value from jsonb_array_elements(generated_entry->'allocations') loop
        insert into timegenie.time_allocations(id,workspace_id,entry_id,task_id,minutes,note,created_at,updated_at,version)
        values(coalesce(nullif(allocation_value->>'id','')::uuid,gen_random_uuid()),p_workspace_id,resolved_entry_id,
          (allocation_value->>'task_id')::uuid,(allocation_value->>'minutes')::integer,nullif(allocation_value->>'note',''),boundary,boundary,1);
      end loop;
    end if;
    entry_value:=timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',resolved_entry_id::text)->'data';
  else
    resolved_entry_id:=null;
    entry_value:=null;
  end if;
  update timegenie.unassigned_segments set ended_at=greatest(started_at,boundary),duration_seconds=greatest(0,extract(epoch from (boundary-started_at))::bigint),lease_token=null
  where session_id=p_session_id and ended_at is null;
  update timegenie.unassigned_sessions set state=case when p_resolution_type='discard' then 'discarded' else 'resolved' end,
    duration_seconds=elapsed,resolution_type=p_resolution_type,generated_entry_id=resolved_entry_id,resolved_at=boundary,last_ended_at=boundary,
    updated_at=boundary,last_continuous_at=boundary,resolution_operation_id=p_operation_id,shared_source='cloud',migration_state='adopted',version=version+1
  where id=p_session_id;
  next_anchor:=timegenie.timegenie_unassigned_create_anchor(p_workspace_id,p_device_id,boundary,null,p_session_id);
  result_value:=jsonb_build_object('accepted',true,'session',timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_session_id::text)->'data','generatedEntry',entry_value,'nextSession',next_anchor);
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'unassigned_resolve_shared',request_value,result_value);
  return result_value;
end $$;

-- Lease traffic only coordinates calendar boundaries. It must not advance the
-- anchor, duration, threshold state, updated_at, or version.
create or replace function timegenie.unassigned_tick(p_workspace_id uuid,p_device_id uuid,p_lease_token uuid)
returns void language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$ begin
  perform timegenie.coordinate_timer_calendar_day_at(p_workspace_id,p_device_id,clock_timestamp());
  perform timegenie.coordinate_unassigned_calendar_day_at(p_workspace_id,p_device_id,p_lease_token,clock_timestamp());
end $$;

-- Simplified day coordination creates one anchor only when absent. Natural
-- growth stays local and does not append segments or touch an existing row.
create or replace function timegenie.coordinate_unassigned_calendar_day_at(
  p_workspace_id uuid,p_device_id uuid,p_lease_token uuid,p_observed_at timestamptz default clock_timestamp()
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare current_anchor jsonb; target_date date; next_boundary timestamptz; rolled_over boolean:=false;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  if not exists(select 1 from timegenie.tracking_leases where workspace_id=p_workspace_id and holder_device_id=p_device_id and lease_token=p_lease_token and expires_at>p_observed_at) then raise exception 'LEASE_EXPIRED'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':shared-unassigned',0));
  target_date:=timegenie.workspace_work_date(p_workspace_id,p_observed_at);
  rolled_over:=exists(select 1 from timegenie.unassigned_sessions session where session.workspace_id=p_workspace_id
    and session.work_date<target_date and session.state in ('collecting','awaiting_resolution'));
  current_anchor:=timegenie.timegenie_unassigned_active_anchor(p_workspace_id,target_date);
  if current_anchor is not null then
    perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,(current_anchor->>'id')::uuid,p_observed_at);
    return current_anchor;
  end if;
  perform timegenie.timegenie_unassigned_discard_superseded(p_workspace_id,null,p_observed_at);
  -- Continuous rollover starts the new day's anchor exactly at the workspace
  -- day boundary. A delayed tick must not silently drop the time between
  -- midnight and the observation. When there is no prior day to continue,
  -- start at the current observation as usual.
  if rolled_over then
    next_boundary:=timegenie.workspace_day_start(p_workspace_id,target_date);
  else
    next_boundary:=p_observed_at;
  end if;
  return timegenie.timegenie_unassigned_create_anchor(p_workspace_id,p_device_id,next_boundary,null,null);
end $$;

-- Wrap the current calendar timer apply once. Timer start clears the active
-- anchor, while timer stop creates/returns the unique anchor at ended_at.
do $$ begin
  if to_regprocedure('timegenie.apply_calendar_time_entry_pre_simplified_anchor(uuid,uuid,uuid,text,text,bigint,jsonb,jsonb)') is null then
    alter function timegenie.apply_calendar_time_entry(uuid,uuid,uuid,text,text,bigint,jsonb,jsonb)
      rename to apply_calendar_time_entry_pre_simplified_anchor;
  end if;
end $$;

create or replace function timegenie.apply_calendar_time_entry(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_id text,p_base_version bigint,p_payload jsonb,p_request jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare result_value jsonb; boundary timestamptz; unassigned_value jsonb;
declare cached jsonb;
begin
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,p_operation_type,p_request);
  if cached is not null then return cached; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':shared-unassigned',0));
  if p_operation_type='timer_start' then
    boundary:=case when jsonb_typeof(p_payload->'started_at')='number' then to_timestamp((p_payload->>'started_at')::double precision/1000) else (p_payload->>'started_at')::timestamptz end;
    unassigned_value:=timegenie.timegenie_unassigned_system_clear(p_workspace_id,boundary);
  end if;
  result_value:=timegenie.apply_calendar_time_entry_pre_simplified_anchor(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,p_request);
  if p_operation_type='timer_stop' then
    boundary:=case when jsonb_typeof(p_payload->'ended_at')='number' then to_timestamp((p_payload->>'ended_at')::double precision/1000) else (p_payload->>'ended_at')::timestamptz end;
    unassigned_value:=timegenie.timegenie_unassigned_create_anchor(p_workspace_id,p_device_id,boundary,null,null);
  end if;
  if unassigned_value is not null then
    result_value:=result_value||jsonb_build_object('unassignedSession',unassigned_value);
  end if;
  -- The preserved timer implementation records its base result before this
  -- wrapper adds the authoritative unassigned boundary. Keep retries byte-for-
  -- byte idempotent by replacing the cached response with the final envelope.
  update timegenie.processed_operations
  set result_json=result_value
  where workspace_id=p_workspace_id and operation_id=p_operation_id;
  return result_value;
end $$;

create or replace function timegenie.close_expired_unassigned_lease(
  p_workspace_id uuid,p_close_at timestamptz
) returns void language plpgsql security definer set search_path=timegenie,pg_catalog
as $$ begin
  -- Compatibility no-op. Tracking leases prove continuity for ordinary item
  -- timers only; the shared unassigned anchor is continuous across app exit,
  -- sleep, lease expiry, release, and device takeover.
  perform p_workspace_id,p_close_at;
end $$;

-- New clients route resets to the dedicated RPC. Legacy lifecycle payloads are
-- acknowledged as superseded and can never restore accumulated/multi-segment state.
create or replace function timegenie.cloud_apply_simplified_unassigned(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_id text,p_base_version bigint,p_payload jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare authoritative jsonb;
begin
  if p_operation_type in ('unassigned_session_pause','unassigned_session_resume','unassigned_session_awaiting_resolution') then
    authoritative:=timegenie.cloud_incremental_entity_get(p_workspace_id,'unassigned_sessions',p_entity_id)->'data';
    if authoritative is null then authoritative:=timegenie.timegenie_unassigned_active_anchor(p_workspace_id,null); end if;
    return jsonb_build_object('superseded',true,'session',authoritative);
  end if;
  raise exception 'VALIDATION_ERROR: unsupported simplified unassigned operation %',p_operation_type;
end $$;

create or replace function timegenie.cloud_apply_patch(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$ begin
  if p_entity_type='unassigned_session' and p_operation_type in ('unassigned_session_pause','unassigned_session_resume','unassigned_session_awaiting_resolution') then
    return timegenie.cloud_apply_simplified_unassigned(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload);
  end if;
  if p_entity_type='time_entry' and coalesce(p_payload->>'source_type','')='timer' then
    return timegenie.apply_calendar_time_entry(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,
      jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payload',coalesce(p_payload,'{}'::jsonb)));
  end if;
  return timegenie.cloud_apply_patch_pre_calendar(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload);
end $$;

create or replace function timegenie.cloud_apply_patch(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload_version bigint,p_coalesced_count bigint,p_payload jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$ begin
  if p_entity_type='unassigned_session' and p_operation_type in ('unassigned_session_pause','unassigned_session_resume','unassigned_session_awaiting_resolution') then
    return timegenie.cloud_apply_simplified_unassigned(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload);
  end if;
  if p_entity_type='time_entry' and coalesce(p_payload->>'source_type','')='timer' then
    if p_payload_version is null or (p_payload->>'version')::bigint<>p_payload_version then raise exception 'VERSION_CONFLICT: declared payload version mismatch'; end if;
    if p_coalesced_count is null or p_coalesced_count<1 then raise exception 'VERSION_CONFLICT: coalesced timer operation count must be positive'; end if;
    if (p_base_version is null and p_payload_version<>p_coalesced_count) or (p_base_version is not null and p_payload_version<>p_base_version+p_coalesced_count) then
      raise exception 'VERSION_CONFLICT: timer payload version does not match operation span';
    end if;
    return timegenie.apply_calendar_time_entry(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,
      jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,
        'payloadVersion',p_payload_version,'coalescedCount',p_coalesced_count,'payload',coalesce(p_payload,'{}'::jsonb)));
  end if;
  return timegenie.cloud_apply_patch_pre_calendar(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload_version,p_coalesced_count,p_payload);
end $$;

revoke execute on function timegenie.timegenie_unassigned_active_anchor(uuid,date) from public,anon,authenticated;
revoke execute on function timegenie.timegenie_unassigned_system_clear(uuid,timestamptz) from public,anon,authenticated;
revoke execute on function timegenie.timegenie_unassigned_create_anchor(uuid,uuid,timestamptz,uuid,uuid) from public,anon,authenticated;
revoke execute on function timegenie.cloud_apply_simplified_unassigned(uuid,uuid,uuid,text,text,bigint,jsonb) from public,anon,authenticated;
grant execute on function timegenie.unassigned_get_state(uuid) to authenticated;
grant execute on function timegenie.unassigned_get_or_create_shared(uuid,uuid,jsonb,uuid,timestamptz) to authenticated;
grant execute on function timegenie.unassigned_resolve_shared(uuid,uuid,uuid,uuid,bigint,text,jsonb) to authenticated;
grant execute on function timegenie.unassigned_anchor_reset(uuid,uuid,uuid,uuid,bigint,bigint) to authenticated;
grant delete on timegenie.workspaces to authenticated;

grant execute on function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,jsonb) to authenticated;
grant execute on function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) to authenticated;
grant execute on function timegenie.migration_import_snapshot(uuid,uuid,uuid,jsonb) to authenticated;

-- Apply a local-first timer switch as one remote transaction. The payload
-- contains the ended timer image (optional), a newly-created task image
-- (optional), and the new active timer image.
create or replace function timegenie.timer_transition_apply(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_payload jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog
as $$
declare cached jsonb; request_value jsonb; previous_row jsonb; task_row jsonb; occurrence_row jsonb; day_plan_row jsonb; active_row jsonb; reopen_base_version bigint;
declare remote_active timegenie.time_entries; remote_occurrence timegenie.task_occurrences; transition_at timestamptz; result_value jsonb;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  request_value:=jsonb_build_object('deviceId',p_device_id,'payload',coalesce(p_payload,'{}'::jsonb));
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,'timer_transition_apply',request_value);
  if cached is not null then return cached; end if;
  previous_row:=p_payload->'previous_entry'; task_row:=p_payload->'task'; occurrence_row:=p_payload->'occurrence'; day_plan_row:=p_payload->'day_plan'; active_row:=p_payload->'active_entry';
  reopen_base_version:=nullif(p_payload->>'reopen_task_base_version','')::bigint;
  if active_row is null or jsonb_typeof(active_row)<>'object' then raise exception 'VALIDATION_ERROR: missing active timer'; end if;
  transition_at:=to_timestamp((active_row->>'started_at')::double precision/1000);
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':active-timer',0));
  select * into remote_active from timegenie.time_entries where workspace_id=p_workspace_id and state in ('running','paused') and deleted_at is null limit 1 for update;
  if previous_row is null or previous_row='null'::jsonb then
    if found then raise exception 'VERSION_CONFLICT: remote timer is active'; end if;
  else
    if not found or remote_active.id<>(previous_row->>'id')::uuid then raise exception 'VERSION_CONFLICT: remote timer changed'; end if;
    if remote_active.version<>coalesce((p_payload->>'previous_base_version')::bigint,-1) then raise exception 'VERSION_CONFLICT: remote timer version changed'; end if;
    if to_timestamp((previous_row->>'ended_at')::double precision/1000)<>transition_at then raise exception 'VALIDATION_ERROR: transition boundary mismatch'; end if;
    perform timegenie.apply_calendar_time_entry_pre_simplified_anchor(
      p_workspace_id,p_device_id,timegenie.calendar_stable_uuid('timer-transition-stop:'||p_operation_id),
      'timer_transition_stop',previous_row->>'id',(p_payload->>'previous_base_version')::bigint,previous_row,
      jsonb_build_object('deviceId',p_device_id,'transitionId',p_operation_id,'phase','stop','payload',previous_row));
  end if;
  if task_row is not null and task_row<>'null'::jsonb then
    if reopen_base_version is not null then
      if not exists(select 1 from timegenie.tasks target where target.workspace_id=p_workspace_id and target.id=(task_row->>'id')::uuid and target.status='done' and target.version=reopen_base_version and target.deleted_at is null) then
        raise exception 'VERSION_CONFLICT: completed task changed';
      end if;
    end if;
    if nullif(task_row->>'parent_id','') is not null and not exists(
      select 1 from timegenie.tasks parent where parent.workspace_id=p_workspace_id and parent.id=(task_row->>'parent_id')::uuid
        and parent.subject_id=(task_row->>'subject_id')::uuid and parent.deleted_at is null and parent.status='open' and parent.parent_id is null
        and parent.version=coalesce((p_payload->>'expected_parent_version')::bigint,-1)
        and not exists(select 1 from timegenie.task_recurrence_rules rule where rule.task_id=parent.id and rule.effective_end is null)
        and not exists(
          select 1 from timegenie.time_allocations allocation
          join timegenie.time_entries entry on entry.id=allocation.entry_id
          where allocation.task_id=parent.id and entry.workspace_id=p_workspace_id and entry.deleted_at is null
        )
        and not exists(select 1 from timegenie.actual_time_adjustments adjustment where adjustment.task_id=parent.id and adjustment.workspace_id=p_workspace_id and adjustment.deleted_at is null)
    ) then raise exception 'VERSION_CONFLICT: parent task changed'; end if;
    perform timegenie.cloud_apply_patch_pre_calendar(
      p_workspace_id,p_device_id,timegenie.calendar_stable_uuid('timer-transition-task:'||p_operation_id),
      case when reopen_base_version is null then 'task_create_from_timer_transition' else 'task_reopen_from_timer_transition' end,
      'task',task_row->>'id',reopen_base_version,task_row);
  end if;
  if not exists(select 1 from timegenie.tasks target where target.workspace_id=p_workspace_id and target.id=(active_row->>'default_task_id')::uuid
    and target.deleted_at is null and not exists(select 1 from timegenie.tasks child where child.parent_id=target.id and child.deleted_at is null)) then
    raise exception 'TASK_NOT_SELECTABLE';
  end if;
  if occurrence_row is not null and occurrence_row<>'null'::jsonb then
    if occurrence_row->>'task_id' is distinct from active_row->>'default_task_id'
       or occurrence_row->>'occurrence_date' is distinct from active_row->>'work_date' then
      raise exception 'VALIDATION_ERROR: timer occurrence identity mismatch';
    end if;
    if coalesce((occurrence_row->>'version')::bigint,0)<>1
       or occurrence_row->>'status' is distinct from 'open' then
      raise exception 'VALIDATION_ERROR: timer occurrence must be an open initial version';
    end if;
    select * into remote_occurrence from timegenie.task_occurrences
    where workspace_id=p_workspace_id
      and task_id=(occurrence_row->>'task_id')::uuid
      and occurrence_date=(occurrence_row->>'occurrence_date')::date
    for update;
    if not found then
      insert into timegenie.task_occurrences(
        workspace_id,task_id,occurrence_date,origin,status,completed_at,created_at,updated_at,version
      ) values(
        p_workspace_id,(occurrence_row->>'task_id')::uuid,(occurrence_row->>'occurrence_date')::date,
        occurrence_row->>'origin','open',null,
        to_timestamp(coalesce((occurrence_row->>'created_at')::double precision,extract(epoch from now())*1000)/1000),
        to_timestamp(coalesce((occurrence_row->>'updated_at')::double precision,extract(epoch from now())*1000)/1000),1
      );
    end if;
  end if;
  if day_plan_row is not null and day_plan_row<>'null'::jsonb then
    if day_plan_row->>'task_id' is distinct from active_row->>'default_task_id'
       or day_plan_row->>'work_date' is distinct from active_row->>'work_date'
       or day_plan_row->>'state' is distinct from 'included'
       or coalesce((day_plan_row->>'version')::bigint,0)<>1 then
      raise exception 'VALIDATION_ERROR: timer day plan must be an included initial version';
    end if;
    insert into timegenie.task_day_plans(workspace_id,task_id,work_date,state,instance_task_id,created_at,updated_at,version)
    values(
      p_workspace_id,(day_plan_row->>'task_id')::uuid,(day_plan_row->>'work_date')::date,'included',nullif(day_plan_row->>'instance_task_id','')::uuid,
      to_timestamp(coalesce((day_plan_row->>'created_at')::double precision,extract(epoch from now())*1000)/1000),
      to_timestamp(coalesce((day_plan_row->>'updated_at')::double precision,extract(epoch from now())*1000)/1000),1
    )
    on conflict(task_id,work_date) do update set state='included',instance_task_id=excluded.instance_task_id,updated_at=excluded.updated_at,version=timegenie.task_day_plans.version+1;
  end if;
  perform timegenie.apply_calendar_time_entry_pre_simplified_anchor(
    p_workspace_id,p_device_id,timegenie.calendar_stable_uuid('timer-transition-start:'||p_operation_id),
    'timer_transition_start',active_row->>'id',null,active_row,
    jsonb_build_object('deviceId',p_device_id,'transitionId',p_operation_id,'phase','start','payload',active_row));
  perform timegenie.timegenie_unassigned_system_clear(p_workspace_id,transition_at);
  result_value:=jsonb_build_object('accepted',true,'activeEntry',timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',active_row->>'id')->'data',
    'previousEntry',case when previous_row is null or previous_row='null'::jsonb then null else timegenie.cloud_incremental_entity_get(p_workspace_id,'time_entries',previous_row->>'id')->'data' end,
    'task',case when task_row is null or task_row='null'::jsonb then null else timegenie.cloud_incremental_entity_get(p_workspace_id,'tasks',task_row->>'id')->'data' end,
    'occurrence',case when occurrence_row is null or occurrence_row='null'::jsonb then null else timegenie.cloud_incremental_entity_get(p_workspace_id,'task_occurrences',(occurrence_row->>'task_id')||'|'||(occurrence_row->>'occurrence_date'))->'data' end,
    'dayPlan',case when day_plan_row is null or day_plan_row='null'::jsonb then null else timegenie.cloud_incremental_entity_get(p_workspace_id,'task_day_plans',(day_plan_row->>'task_id')||'|'||(day_plan_row->>'work_date'))->'data' end);
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,'timer_transition_apply',request_value,result_value);
  return result_value;
end $$;

grant execute on function timegenie.timer_transition_apply(uuid,uuid,uuid,jsonb) to authenticated;

-- Named report template library. Templates are global to a workspace; reports
-- bind a concrete template id and archived templates remain readable.
create or replace function timegenie.set_report_template_default(
  p_workspace_id uuid,p_template_id uuid,p_expected_version bigint default null
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$
declare target timegenie.report_templates%rowtype;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  select * into target from timegenie.report_templates where id=p_template_id and workspace_id=p_workspace_id and deleted_at is null for update;
  if not found then raise exception 'NOT_FOUND: report template'; end if;
  if p_expected_version is not null and target.version<>p_expected_version then raise exception 'VERSION_CONFLICT'; end if;
  update timegenie.report_templates set is_default=false,updated_at=clock_timestamp(),version=version+1 where workspace_id=p_workspace_id and report_type=target.report_type and is_default and id<>p_template_id and deleted_at is null;
  update timegenie.report_templates set is_default=true,updated_at=clock_timestamp(),version=version+1 where id=p_template_id;
  return (select to_jsonb(row_value) from timegenie.report_templates row_value where id=p_template_id);
end $$;

create or replace function timegenie.apply_named_report_template(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_id text,p_base_version bigint,p_payload jsonb,p_request jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$
declare existing timegenie.report_templates%rowtype; payload_version bigint; cached jsonb; result_value jsonb; target_type text; target_name text; deleting boolean; replacement_id uuid;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,p_operation_type,p_request); if cached is not null then return cached; end if;
  if p_entity_id is null or p_payload->>'id' is distinct from p_entity_id then raise exception 'VALIDATION_ERROR: entity id does not match payload id'; end if;
  target_type:=p_payload->>'report_type'; target_name:=btrim(p_payload->>'name');
  if target_type not in ('daily','weekly','monthly') or target_name is null or target_name='' or coalesce(btrim(p_payload->>'content'),'')='' then raise exception 'VALIDATION_ERROR: invalid report template'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':report-template:'||target_type,0));
  select * into existing from timegenie.report_templates where workspace_id=p_workspace_id and id=p_entity_id::uuid for update; payload_version:=coalesce((p_payload->>'version')::bigint,1);
  if p_base_version is null and found then raise exception 'SYNC_CONFLICT: expected new entity'; end if;
  if p_base_version is not null and (not found or existing.version<>p_base_version) then raise exception 'SYNC_CONFLICT: template version changed'; end if;
  if p_base_version is null and payload_version<>1 then raise exception 'VERSION_CONFLICT: new template version must be 1'; end if;
  if p_base_version is not null and payload_version<=p_base_version then raise exception 'VERSION_CONFLICT: template version must advance'; end if;
  deleting:=p_payload->>'deleted_at' is not null;
  if deleting and (select count(*) from timegenie.report_templates where workspace_id=p_workspace_id and report_type=target_type and deleted_at is null and id<>p_entity_id::uuid)=0 then raise exception 'VALIDATION_ERROR: each report type requires one template'; end if;
  if deleting and existing.is_default then
    replacement_id:=nullif(p_payload->>'replacement_template_id','')::uuid;
    if replacement_id is null or not exists(select 1 from timegenie.report_templates where id=replacement_id and workspace_id=p_workspace_id and report_type=target_type and id<>p_entity_id::uuid and deleted_at is null) then raise exception 'VALIDATION_ERROR: deleting the default template requires a compatible replacement'; end if;
  end if;
  if coalesce((p_payload->>'is_default')::boolean,false) and not deleting then update timegenie.report_templates set is_default=false,updated_at=clock_timestamp(),version=version+1 where workspace_id=p_workspace_id and report_type=target_type and id<>p_entity_id::uuid and is_default and deleted_at is null; end if;
  insert into timegenie.report_templates(id,workspace_id,report_type,subject_id,name,description,content,is_default,is_builtin,sort_order,created_at,updated_at,version,deleted_at) values(p_entity_id::uuid,p_workspace_id,target_type,null,target_name,nullif(p_payload->>'description',''),p_payload->>'content',coalesce((p_payload->>'is_default')::boolean,false) and not deleting,coalesce((p_payload->>'is_builtin')::boolean,false),coalesce((p_payload->>'sort_order')::integer,0),to_timestamp(coalesce((p_payload->>'created_at')::double precision,extract(epoch from clock_timestamp())*1000)/1000),to_timestamp(coalesce((p_payload->>'updated_at')::double precision,extract(epoch from clock_timestamp())*1000)/1000),payload_version,case when deleting then to_timestamp((p_payload->>'deleted_at')::double precision/1000) else null end) on conflict(id) do update set report_type=excluded.report_type,subject_id=null,name=excluded.name,description=excluded.description,content=excluded.content,is_default=excluded.is_default,is_builtin=excluded.is_builtin,sort_order=excluded.sort_order,updated_at=excluded.updated_at,version=excluded.version,deleted_at=excluded.deleted_at;
  if replacement_id is not null then
    update timegenie.report_templates set is_default=false,updated_at=clock_timestamp(),version=version+1 where workspace_id=p_workspace_id and report_type=target_type and id<>replacement_id and is_default and deleted_at is null;
    update timegenie.report_templates set is_default=true,updated_at=clock_timestamp(),version=version+1 where id=replacement_id;
  end if;
  if not exists(select 1 from timegenie.report_templates where workspace_id=p_workspace_id and report_type=target_type and is_default and deleted_at is null) then update timegenie.report_templates set is_default=true,updated_at=clock_timestamp(),version=version+1 where id=(select id from timegenie.report_templates where workspace_id=p_workspace_id and report_type=target_type and deleted_at is null order by sort_order,created_at,id limit 1); end if;
  result_value:=jsonb_build_object('entityType','report_template','entityId',p_entity_id,'version',(select version from timegenie.report_templates where id=p_entity_id::uuid),'authoritative',timegenie.cloud_incremental_entity_get(p_workspace_id,'report_templates',p_entity_id)->'data');
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,p_operation_type,p_request,result_value); return result_value;
end $$;

create or replace function timegenie.cloud_apply_patch(p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload jsonb) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$ begin
  if p_entity_type='report_template' then return timegenie.apply_named_report_template(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payload',coalesce(p_payload,'{}'::jsonb))); end if;
  if p_entity_type='unassigned_session' and p_operation_type in ('unassigned_session_pause','unassigned_session_resume','unassigned_session_awaiting_resolution') then return timegenie.cloud_apply_simplified_unassigned(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload); end if;
  if p_entity_type='time_entry' and coalesce(p_payload->>'source_type','')='timer' then return timegenie.apply_calendar_time_entry(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payload',coalesce(p_payload,'{}'::jsonb))); end if;
  return timegenie.cloud_apply_patch_pre_calendar(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload);
end $$;

create or replace function timegenie.cloud_apply_patch(p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload_version bigint,p_coalesced_count bigint,p_payload jsonb) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$ begin
  if p_payload_version is null or (p_payload->>'version')::bigint<>p_payload_version or p_coalesced_count is null or p_coalesced_count<1 then raise exception 'VERSION_CONFLICT: invalid coalesced payload'; end if;
  if p_entity_type='report_template' then return timegenie.apply_named_report_template(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payloadVersion',p_payload_version,'coalescedCount',p_coalesced_count,'payload',coalesce(p_payload,'{}'::jsonb))); end if;
  if p_entity_type='unassigned_session' and p_operation_type in ('unassigned_session_pause','unassigned_session_resume','unassigned_session_awaiting_resolution') then return timegenie.cloud_apply_simplified_unassigned(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload); end if;
  if p_entity_type='time_entry' and coalesce(p_payload->>'source_type','')='timer' then return timegenie.apply_calendar_time_entry(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payloadVersion',p_payload_version,'coalescedCount',p_coalesced_count,'payload',coalesce(p_payload,'{}'::jsonb))); end if;
  return timegenie.cloud_apply_patch_pre_calendar(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload_version,p_coalesced_count,p_payload);
end $$;

revoke execute on function timegenie.apply_named_report_template(uuid,uuid,uuid,text,text,bigint,jsonb,jsonb) from public,anon,authenticated;
grant execute on function timegenie.set_report_template_default(uuid,uuid,bigint) to authenticated;

-- Subject weekly work schedules. A schedule row is the conflict and change-log
-- unit; its child segments are always replaced as one complete image.
create table if not exists timegenie.subject_work_schedules (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  subject_id uuid not null references timegenie.subjects(id) on delete cascade,
  weekday smallint not null check (weekday between 0 and 6),
  is_workday boolean not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1,
  unique(workspace_id,subject_id,weekday)
);
create index if not exists idx_subject_work_schedules_subject
  on timegenie.subject_work_schedules(workspace_id,subject_id,weekday);

create table if not exists timegenie.subject_work_schedule_segments (
  id uuid primary key,
  workspace_id uuid not null references timegenie.workspaces(id) on delete cascade,
  schedule_id uuid not null references timegenie.subject_work_schedules(id) on delete cascade,
  sequence_no integer not null check (sequence_no > 0),
  start_minute smallint not null check (start_minute between 0 and 1439),
  end_minute smallint not null check (end_minute between 1 and 1440),
  check (start_minute < end_minute),
  unique(schedule_id,sequence_no)
);
create index if not exists idx_subject_work_schedule_segments_schedule
  on timegenie.subject_work_schedule_segments(workspace_id,schedule_id,sequence_no);

alter table timegenie.subject_work_schedules enable row level security;
alter table timegenie.subject_work_schedule_segments enable row level security;
drop policy if exists workspace_owner on timegenie.subject_work_schedules;
create policy workspace_owner on timegenie.subject_work_schedules for all
using(timegenie.is_workspace_owner(workspace_id)) with check(timegenie.is_workspace_owner(workspace_id));
drop policy if exists workspace_owner on timegenie.subject_work_schedule_segments;
create policy workspace_owner on timegenie.subject_work_schedule_segments for all
using(timegenie.is_workspace_owner(workspace_id)) with check(timegenie.is_workspace_owner(workspace_id));

insert into timegenie.subject_work_schedules(workspace_id,subject_id,weekday,is_workday,created_at,updated_at,version)
select subject.workspace_id,subject.id,weekday.value,weekday.value<5,subject.created_at,subject.updated_at,1
from timegenie.subjects subject cross join generate_series(0,6) weekday(value)
where subject.deleted_at is null
on conflict(workspace_id,subject_id,weekday) do nothing;
insert into timegenie.subject_work_schedule_segments(id,workspace_id,schedule_id,sequence_no,start_minute,end_minute)
select gen_random_uuid(),schedule.workspace_id,schedule.id,segment.sequence_no,segment.start_minute,segment.end_minute
from timegenie.subject_work_schedules schedule
cross join (values (1,600,720),(2,810,1050)) segment(sequence_no,start_minute,end_minute)
where schedule.weekday<5 and schedule.is_workday
  and not exists(select 1 from timegenie.subject_work_schedule_segments existing where existing.schedule_id=schedule.id)
on conflict(schedule_id,sequence_no) do nothing;

drop trigger if exists workspace_change_trigger on timegenie.subject_work_schedules;
create trigger workspace_change_trigger after insert or update or delete on timegenie.subject_work_schedules
for each row execute function timegenie.touch_workspace_change();

do $$ begin
  if to_regprocedure('timegenie.workspace_initialize_defaults_pre_subject_work_schedules(uuid)') is null then
    alter function timegenie.workspace_initialize_defaults(uuid) rename to workspace_initialize_defaults_pre_subject_work_schedules;
  end if;
  if to_regprocedure('timegenie.cloud_snapshot_get_pre_subject_work_schedules(uuid)') is null then
    alter function timegenie.cloud_snapshot_get(uuid) rename to cloud_snapshot_get_pre_subject_work_schedules;
  end if;
  if to_regprocedure('timegenie.cloud_incremental_entity_get_pre_subject_work_schedules(uuid,text,text)') is null then
    alter function timegenie.cloud_incremental_entity_get(uuid,text,text) rename to cloud_incremental_entity_get_pre_subject_work_schedules;
  end if;
  if to_regprocedure('timegenie.migration_import_snapshot_pre_subject_work_schedules(uuid,uuid,uuid,jsonb)') is null then
    alter function timegenie.migration_import_snapshot(uuid,uuid,uuid,jsonb) rename to migration_import_snapshot_pre_subject_work_schedules;
  end if;
  if to_regprocedure('timegenie.cloud_apply_patch_pre_subject_work_schedules(uuid,uuid,uuid,text,text,text,bigint,jsonb)') is null then
    alter function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,jsonb) rename to cloud_apply_patch_pre_subject_work_schedules;
  end if;
  if to_regprocedure('timegenie.cloud_apply_patch_pre_subject_work_schedules(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb)') is null then
    alter function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) rename to cloud_apply_patch_pre_subject_work_schedules;
  end if;
end $$;

create or replace function timegenie.workspace_initialize_defaults(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$
declare result_value jsonb; default_subject_id uuid;
begin
  result_value:=timegenie.workspace_initialize_defaults_pre_subject_work_schedules(p_workspace_id);
  default_subject_id:=(result_value->>'defaultSubjectId')::uuid;
  insert into timegenie.subject_work_schedules(workspace_id,subject_id,weekday,is_workday)
  select p_workspace_id,default_subject_id,weekday.value,weekday.value<5 from generate_series(0,6) weekday(value)
  on conflict(workspace_id,subject_id,weekday) do nothing;
  insert into timegenie.subject_work_schedule_segments(id,workspace_id,schedule_id,sequence_no,start_minute,end_minute)
  select gen_random_uuid(),schedule.workspace_id,schedule.id,segment.sequence_no,segment.start_minute,segment.end_minute
  from timegenie.subject_work_schedules schedule
  cross join (values (1,600,720),(2,810,1050)) segment(sequence_no,start_minute,end_minute)
  where schedule.workspace_id=p_workspace_id and schedule.subject_id=default_subject_id
    and schedule.weekday<5 and schedule.is_workday
    and not exists(select 1 from timegenie.subject_work_schedule_segments existing where existing.schedule_id=schedule.id)
  on conflict(schedule_id,sequence_no) do nothing;
  return result_value;
end $$;

create or replace function timegenie.cloud_snapshot_get(p_workspace_id uuid)
returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$
declare result_value jsonb;
begin
  result_value:=timegenie.cloud_snapshot_get_pre_subject_work_schedules(p_workspace_id);
  return result_value || jsonb_build_object(
    'subject_work_schedules',coalesce((select jsonb_agg(to_jsonb(schedule) || jsonb_build_object(
      'segments',coalesce((select jsonb_agg(to_jsonb(segment) order by sequence_no,id) from timegenie.subject_work_schedule_segments segment where segment.workspace_id=p_workspace_id and segment.schedule_id=schedule.id),'[]'::jsonb)
    ) order by subject_id,weekday) from timegenie.subject_work_schedules schedule where workspace_id=p_workspace_id),'[]'::jsonb),
    'subject_work_schedule_segments',coalesce((select jsonb_agg(to_jsonb(row_value) order by schedule_id,sequence_no) from timegenie.subject_work_schedule_segments row_value where workspace_id=p_workspace_id),'[]'::jsonb)
  );
end $$;

create or replace function timegenie.cloud_incremental_entity_get(p_workspace_id uuid,p_entity_type text,p_entity_id text)
returns jsonb language plpgsql stable security definer set search_path=timegenie,extensions,pg_catalog as $$
declare entity_value jsonb;
begin
  if p_entity_type<>'subject_work_schedules' then
    return timegenie.cloud_incremental_entity_get_pre_subject_work_schedules(p_workspace_id,p_entity_type,p_entity_id);
  end if;
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  select to_jsonb(schedule) || jsonb_build_object(
    'segments',coalesce((select jsonb_agg(to_jsonb(segment) order by sequence_no,id) from timegenie.subject_work_schedule_segments segment where segment.workspace_id=p_workspace_id and segment.schedule_id=schedule.id),'[]'::jsonb)
  ) into entity_value from timegenie.subject_work_schedules schedule
  where schedule.workspace_id=p_workspace_id and schedule.id::text=p_entity_id;
  return jsonb_build_object('entity_type','subject_work_schedules','source_entity_type','subject_work_schedules','entity_id',p_entity_id,'deleted',entity_value is null,'data',entity_value);
end $$;

create or replace function timegenie.apply_subject_work_schedule(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_id text,p_base_version bigint,p_payload jsonb,p_request jsonb
) returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$
declare existing timegenie.subject_work_schedules%rowtype; cached jsonb; result_value jsonb; payload_version bigint; workday boolean; segment_count integer;
begin
  if not timegenie.is_workspace_owner(p_workspace_id) then raise exception 'AUTH_REQUIRED'; end if;
  if not timegenie.is_registered_device(p_workspace_id,p_device_id) then raise exception 'DEVICE_NOT_REGISTERED'; end if;
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,p_operation_type,p_request); if cached is not null then return cached; end if;
  if p_entity_id is null or p_payload->>'id' is distinct from p_entity_id then raise exception 'VALIDATION_ERROR: entity id does not match payload id'; end if;
  if not exists(select 1 from timegenie.subjects where workspace_id=p_workspace_id and id=nullif(p_payload->>'subject_id','')::uuid and deleted_at is null) then raise exception 'VALIDATION_ERROR: subject does not belong to workspace'; end if;
  if nullif(p_payload->>'weekday','')::integer not between 0 and 6 then raise exception 'VALIDATION_ERROR: invalid weekday'; end if;
  if jsonb_typeof(p_payload->'is_workday')='boolean' then workday:=(p_payload->>'is_workday')::boolean; else workday:=coalesce((p_payload->>'is_workday')::integer,0)<>0; end if;
  if jsonb_typeof(coalesce(p_payload->'segments','null'::jsonb))<>'array' then raise exception 'VALIDATION_ERROR: schedule segments must be an array'; end if;
  segment_count:=jsonb_array_length(p_payload->'segments');
  if (workday and segment_count=0) or (not workday and segment_count<>0) then raise exception 'VALIDATION_ERROR: workday and segments do not match'; end if;
  if exists(select 1 from jsonb_array_elements(p_payload->'segments') with ordinality item(value,ordinality)
    where nullif(value->>'id','')::uuid is null or (value->>'start_minute')::integer not between 0 and 1439
      or (value->>'end_minute')::integer not between 1 and 1440 or (value->>'start_minute')::integer >= (value->>'end_minute')::integer
      or coalesce(nullif(value->>'sequence_no','')::integer,ordinality::integer)<>ordinality::integer
  ) then raise exception 'VALIDATION_ERROR: invalid schedule segment'; end if;
  if exists(select 1 from (select (value->>'start_minute')::integer start_minute,lag((value->>'end_minute')::integer) over(order by ordinality) previous_end from jsonb_array_elements(p_payload->'segments') with ordinality item(value,ordinality)) ordered where previous_end>start_minute) then raise exception 'VALIDATION_ERROR: overlapping schedule segments'; end if;
  select * into existing from timegenie.subject_work_schedules where workspace_id=p_workspace_id and id=p_entity_id::uuid for update;
  payload_version:=coalesce((p_payload->>'version')::bigint,1);
  if p_base_version is null and found then raise exception 'SYNC_CONFLICT: expected new entity'; end if;
  if p_base_version is not null and (not found or existing.version<>p_base_version) then raise exception 'SYNC_CONFLICT: schedule version changed'; end if;
  if p_base_version is null and payload_version<>1 then raise exception 'VERSION_CONFLICT: new schedule version must be 1'; end if;
  if p_base_version is not null and payload_version<>p_base_version+1 then raise exception 'VERSION_CONFLICT: schedule version must advance once'; end if;
  insert into timegenie.subject_work_schedules(id,workspace_id,subject_id,weekday,is_workday,created_at,updated_at,version)
  values(p_entity_id::uuid,p_workspace_id,(p_payload->>'subject_id')::uuid,(p_payload->>'weekday')::smallint,workday,to_timestamp(coalesce((p_payload->>'created_at')::double precision,extract(epoch from clock_timestamp())*1000)/1000),to_timestamp(coalesce((p_payload->>'updated_at')::double precision,extract(epoch from clock_timestamp())*1000)/1000),payload_version)
  on conflict(id) do update set subject_id=excluded.subject_id,weekday=excluded.weekday,is_workday=excluded.is_workday,updated_at=excluded.updated_at,version=excluded.version;
  delete from timegenie.subject_work_schedule_segments where schedule_id=p_entity_id::uuid;
  insert into timegenie.subject_work_schedule_segments(id,workspace_id,schedule_id,sequence_no,start_minute,end_minute)
  select (value->>'id')::uuid,p_workspace_id,p_entity_id::uuid,ordinality::integer,(value->>'start_minute')::smallint,(value->>'end_minute')::smallint
  from jsonb_array_elements(p_payload->'segments') with ordinality item(value,ordinality);
  result_value:=jsonb_build_object('entityType','subject_work_schedule','entityId',p_entity_id,'version',payload_version,'authoritative',timegenie.cloud_incremental_entity_get(p_workspace_id,'subject_work_schedules',p_entity_id)->'data');
  perform timegenie.record_processed_operation(p_workspace_id,p_operation_id,p_device_id,p_operation_type,p_request,result_value); return result_value;
end $$;

create or replace function timegenie.cloud_apply_patch(p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload jsonb)
returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$ begin
  if p_entity_type='subject_work_schedule' then return timegenie.apply_subject_work_schedule(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payload',coalesce(p_payload,'{}'::jsonb))); end if;
  return timegenie.cloud_apply_patch_pre_subject_work_schedules(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload);
end $$;

create or replace function timegenie.cloud_apply_patch(p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_operation_type text,p_entity_type text,p_entity_id text,p_base_version bigint,p_payload_version bigint,p_coalesced_count bigint,p_payload jsonb)
returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$ begin
  if p_payload_version is null or (p_payload->>'version')::bigint<>p_payload_version or p_coalesced_count is null or p_coalesced_count<1 then raise exception 'VERSION_CONFLICT: invalid coalesced payload'; end if;
  if p_entity_type='subject_work_schedule' then
    if p_coalesced_count<>1 or (p_base_version is null and p_payload_version<>1) or (p_base_version is not null and p_payload_version<>p_base_version+1) then raise exception 'VERSION_CONFLICT: invalid schedule operation span'; end if;
    return timegenie.apply_subject_work_schedule(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_id,p_base_version,p_payload,jsonb_build_object('deviceId',p_device_id,'entityType',p_entity_type,'entityId',p_entity_id,'baseVersion',p_base_version,'payloadVersion',p_payload_version,'coalescedCount',p_coalesced_count,'payload',coalesce(p_payload,'{}'::jsonb)));
  end if;
  return timegenie.cloud_apply_patch_pre_subject_work_schedules(p_workspace_id,p_device_id,p_operation_id,p_operation_type,p_entity_type,p_entity_id,p_base_version,p_payload_version,p_coalesced_count,p_payload);
end $$;

create or replace function timegenie.migration_import_snapshot(p_workspace_id uuid,p_operation_id uuid,p_device_id uuid,p_snapshot jsonb)
returns jsonb language plpgsql security definer set search_path=timegenie,extensions,pg_catalog as $$
declare result_value jsonb; row_data jsonb; sanitized jsonb; cached jsonb;
begin
  sanitized:=jsonb_set(jsonb_set(coalesce(p_snapshot,'{}'::jsonb),'{subject_work_schedules}','[]'::jsonb,true),'{subject_work_schedule_segments}','[]'::jsonb,true);
  cached:=timegenie.processed_operation_result(p_workspace_id,p_operation_id,'migration_import_snapshot',jsonb_build_object('deviceId',p_device_id,'snapshot',coalesce(p_snapshot,'{}'::jsonb)));
  if cached is not null then return cached; end if;
  result_value:=timegenie.migration_import_snapshot_pre_subject_work_schedules(p_workspace_id,p_operation_id,p_device_id,sanitized);
  delete from timegenie.subject_work_schedules where workspace_id=p_workspace_id;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'subject_work_schedules','[]'::jsonb)) loop
    insert into timegenie.subject_work_schedules(id,workspace_id,subject_id,weekday,is_workday,created_at,updated_at,version)
    values((row_data->>'id')::uuid,p_workspace_id,(row_data->>'subject_id')::uuid,(row_data->>'weekday')::smallint,case when jsonb_typeof(row_data->'is_workday')='boolean' then (row_data->>'is_workday')::boolean else coalesce((row_data->>'is_workday')::integer,0)<>0 end,to_timestamp((row_data->>'created_at')::double precision/1000),to_timestamp((row_data->>'updated_at')::double precision/1000),coalesce((row_data->>'version')::bigint,1));
  end loop;
  for row_data in select value from jsonb_array_elements(coalesce(p_snapshot->'subject_work_schedule_segments','[]'::jsonb)) loop
    insert into timegenie.subject_work_schedule_segments(id,workspace_id,schedule_id,sequence_no,start_minute,end_minute)
    values((row_data->>'id')::uuid,p_workspace_id,(row_data->>'schedule_id')::uuid,(row_data->>'sequence_no')::integer,(row_data->>'start_minute')::smallint,(row_data->>'end_minute')::smallint);
  end loop;
  insert into timegenie.subject_work_schedules(workspace_id,subject_id,weekday,is_workday)
  select p_workspace_id,subject.id,weekday.value,weekday.value<5
  from timegenie.subjects subject cross join generate_series(0,6) weekday(value)
  where subject.workspace_id=p_workspace_id and subject.deleted_at is null
  on conflict(workspace_id,subject_id,weekday) do nothing;
  insert into timegenie.subject_work_schedule_segments(id,workspace_id,schedule_id,sequence_no,start_minute,end_minute)
  select gen_random_uuid(),schedule.workspace_id,schedule.id,segment.sequence_no,segment.start_minute,segment.end_minute
  from timegenie.subject_work_schedules schedule
  cross join (values (1,600,720),(2,810,1050)) segment(sequence_no,start_minute,end_minute)
  where schedule.workspace_id=p_workspace_id and schedule.weekday<5 and schedule.is_workday
    and not exists(select 1 from timegenie.subject_work_schedule_segments existing where existing.schedule_id=schedule.id)
  on conflict(schedule_id,sequence_no) do nothing;
  update timegenie.processed_operations
  set request_hash=timegenie.operation_request_hash('migration_import_snapshot',jsonb_build_object('deviceId',p_device_id,'snapshot',coalesce(p_snapshot,'{}'::jsonb)))
  where workspace_id=p_workspace_id and operation_id=p_operation_id;
  return result_value;
end $$;

revoke all on timegenie.subject_work_schedules,timegenie.subject_work_schedule_segments from public,anon,authenticated;
revoke execute on function timegenie.workspace_initialize_defaults_pre_subject_work_schedules(uuid) from public,anon,authenticated;
revoke execute on function timegenie.cloud_snapshot_get_pre_subject_work_schedules(uuid) from public,anon,authenticated;
revoke execute on function timegenie.cloud_incremental_entity_get_pre_subject_work_schedules(uuid,text,text) from public,anon,authenticated;
revoke execute on function timegenie.migration_import_snapshot_pre_subject_work_schedules(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.cloud_apply_patch_pre_subject_work_schedules(uuid,uuid,uuid,text,text,text,bigint,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.cloud_apply_patch_pre_subject_work_schedules(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.apply_subject_work_schedule(uuid,uuid,uuid,text,text,bigint,jsonb,jsonb) from public,anon,authenticated;
revoke execute on function timegenie.workspace_initialize_defaults(uuid) from public,anon;
revoke execute on function timegenie.cloud_snapshot_get(uuid) from public,anon;
revoke execute on function timegenie.cloud_incremental_entity_get(uuid,text,text) from public,anon,authenticated;
revoke execute on function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,jsonb) from public,anon;
revoke execute on function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) from public,anon;
revoke execute on function timegenie.migration_import_snapshot(uuid,uuid,uuid,jsonb) from public,anon;
grant execute on function timegenie.workspace_initialize_defaults(uuid) to authenticated;
grant execute on function timegenie.cloud_snapshot_get(uuid) to authenticated;
grant execute on function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,jsonb) to authenticated;
grant execute on function timegenie.cloud_apply_patch(uuid,uuid,uuid,text,text,text,bigint,bigint,bigint,jsonb) to authenticated;
grant execute on function timegenie.migration_import_snapshot(uuid,uuid,uuid,jsonb) to authenticated;

notify pgrst, 'reload schema';

-- Ordinary timer sync authority. Keep this final override after every wrapper
-- above so lease traffic cannot re-enable server-side timer coordination.
\ir 20261014_timegenie_timer_sync_authority.sql

-- User timer writes may preempt an idle/background tracking lease.
\ir 20261018_timegenie_timer_write_lease_takeover.sql

-- Timer facts converge by server acceptance order without a write lease.
\ir 20261018f_timegenie_timer_fact_convergence.sql

-- Keep workspace bootstrap independent from pre-named-template wrappers.
\ir 20261016_timegenie_named_template_bootstrap_fix.sql

-- Semantic cloud operation history and retention.
\ir 20261018b_timegenie_operation_history.sql
\ir 20261018c_timegenie_workspace_snapshots.sql
\ir 20261018d_timegenie_workspace_epoch.sql
\ir 20261018e_timegenie_workspace_restore.sql
\ir 20261018g_timegenie_automatic_snapshot_schedule.sql
\ir 20261018h_timegenie_operation_history_page_size.sql
\ir 20261018i_timegenie_history_detail_and_snapshot_timeout.sql
\ir 20261018j_timegenie_snapshot_retention.sql

-- Automatic snapshots run on a fixed workspace-local schedule in the database,
-- never on the desktop sync path.
\ir 20261018k_timegenie_fixed_daily_snapshot.sql

-- Snapshot details use creation-time metadata; expensive reconstruction is
-- reserved for the explicit restore flow.
\ir 20261018l_timegenie_snapshot_metadata_detail.sql

-- Current unassigned-time collection does not block a full workspace restore.
\ir 20261018m_timegenie_restore_ignore_unassigned.sql

-- Full restore phases must not inherit the short authenticated-role timeout.
\ir 20261018n_timegenie_restore_timeout.sql

-- A pre-restore snapshot is an explicit confirmation-time opt-in.
\ir 20261018o_timegenie_optional_pre_restore_snapshot.sql

-- Restored unassigned collection uses a valid stopped state.
\ir 20261018p_timegenie_restore_unassigned_state.sql

-- Timer transitions atomically materialize recurring occurrences. Keep this
-- after the legacy timer-transition patch so upgrades finish on this version.
\ir 20261019_timegenie_timer_recurring_occurrence.sql

-- Actual-time edits are target-based and rebase against the latest cloud value.
\ir 20261020_timegenie_actual_adjustment_target_rebase.sql

-- Expose actual-time adjustments in full snapshots for upgrade deployments.
\ir 20261020b_timegenie_actual_adjustment_snapshot.sql

-- Independent today-task instances and their source/date mapping.
\ir 20261021_timegenie_today_task_instances.sql

-- Once instance semantics are present, reject writes from clients that do not
-- advertise the matching data-protocol generation.
\ir 20261021b_timegenie_client_write_generation.sql

-- Weekly and monthly built-in templates aggregate finalized daily reports.
\ir 20261021c_timegenie_daily_report_collection_templates.sql

-- Preserve today-instance identity in ordinary sync, day-plan sync, imports,
-- timer-created tasks, and future full-cache rebuilds.
\ir 20261022b_timegenie_today_instance_protocol.sql

-- Full snapshots list task sources and parents before their dependents so
-- cache rebuilds remain compatible with older desktop clients.
\ir 20261022d_timegenie_snapshot_task_order.sql

-- Old clients may enqueue a today-plan mapping for hierarchy-only context
-- parents. Acknowledge that harmless legacy operation without storing it.
\ir 20261022e_timegenie_ignore_context_day_plans.sql

-- Workspace-level protocol barrier between legacy SQLite sync and direct
-- Supabase storage. Existing workspaces stay on sync_v1 until explicitly
-- upgraded after their old local queues are handled.
\ir 20261022f_timegenie_direct_cloud_storage_protocol.sql

-- Direct-v2 subject and task mutations with expected-version concurrency,
-- hierarchy validation, subtree soft deletion and operation history.
\ir 20261104_timegenie_task_priority.sql
\ir 20261022g_timegenie_direct_cloud_subject_task_mutations.sql

-- Direct-v2 daily estimates and today plans, including atomic batch writes and
-- explicit today-instance lifecycle management.
\ir 20261022h_timegenie_direct_cloud_task_planning_mutations.sql

-- Direct-v2 recurrence rule history, daily occurrence materialization and
-- occurrence completion transitions.
\ir 20261022i_timegenie_direct_cloud_recurrence_mutations.sql
\ir 20261022j_timegenie_direct_cloud_task_domain_routing.sql

-- Direct-v2 timer transitions and allocation replacement. These wrappers
-- reject legacy sync workspaces and keep each timer transition atomic.
\ir 20261022k_timegenie_direct_cloud_timer_mutations.sql

-- Direct-v2 timer continuity, calendar rollover and device takeover. Reads and
-- lease heartbeats never change the ordinary timer version; recovery is an
-- explicit versioned mutation.
\ir 20261022l_timegenie_direct_cloud_timer_recovery.sql

-- Direct-v2 unassigned anchors, calendar-day boundaries and work/break/discard
-- resolution. Each work date has at most one shared collecting anchor.
\ir 20261022m_timegenie_direct_cloud_unassigned_mutations.sql

-- Direct-v2 manual time and actual-time adjustment snapshots/mutations. Task
-- mapping, allocations and quick-created tasks commit in one cloud transaction.
\ir 20261022n_timegenie_direct_cloud_manual_actual_mutations.sql

-- Direct-v2 corrections and work/break/discard disposition for ended time
-- entries, with expected-version checks and idempotent operation results.
\ir 20261022o_timegenie_direct_cloud_time_entry_mutations.sql

-- Direct-v2 report lifecycle. Scope snapshots, generated content, expected
-- versions and processed-operation results commit atomically in Supabase.
\ir 20261023a_timegenie_direct_cloud_report_mutations.sql

-- Direct-v2 report-template lifecycle. Template defaults, ordering, soft
-- deletion and processed-operation results commit atomically in Supabase.
\ir 20261023b_timegenie_direct_cloud_report_template_mutations.sql

-- Direct-v2 shared settings, work calendar and subject schedules. Device-only
-- preferences remain in the local database and are not accepted by these RPCs.
\ir 20261023c_timegenie_direct_cloud_shared_settings_mutations.sql

-- Direct-v2 integration metadata. Credentials stay in the device credential
-- store and device-local paths stay in device settings.
\ir 20261023d_timegenie_direct_cloud_integration_mutations.sql

-- Direct-v2 Obsidian plan import. Confirmation creates every imported task in
-- one cloud transaction and remains idempotent per preview batch.
\ir 20261023e_timegenie_direct_cloud_plan_import.sql

-- Explicit local-to-cloud copy staging. Uploaded data packages are validated
-- before the later atomic replace step may touch authoritative business data.
\ir 20261023f_timegenie_data_copy_staging.sql
\ir 20261023g_timegenie_data_copy_replace.sql

-- Consistent cloud-to-local export packages. Shared business rows are frozen,
-- recursively sanitized and downloaded in hash-verified chunks.
\ir 20261023h_timegenie_data_copy_export.sql

-- Direct-v2 today overview aggregation. The dashboard reads one authoritative
-- cloud projection instead of joining local SQLite business tables.
\ir 20261023i_timegenie_direct_cloud_today_overview.sql

-- Direct-v2 device-local daily-report import and authoritative cloud export.
\ir 20261023j_timegenie_direct_cloud_import_export.sql

-- Emergency server-side write barrier for direct-v2 rollout. Queries stay
-- readable while all authoritative business and legacy sync writes stop.
\ir 20261023k_timegenie_direct_cloud_release_guard.sql
\ir 20261023l_timegenie_direct_cloud_workspace_restore.sql

-- Remove the numeric client-generation gate. Direct cloud authorization now
-- depends on identity, device, storage protocol and workspace epoch only.
\ir 20261023m_timegenie_remove_client_generation_gate.sql

-- Direct-cloud interaction performance metadata. Workspace changes retain the
-- originating device where available without exposing business content.
\ir 20261023n_timegenie_direct_cloud_interaction_performance.sql

-- Keep direct-cloud unassigned successor creation idempotent when a resolved
-- current-day anchor already follows an older awaiting-resolution session.
\ir 20261024_timegenie_unassigned_next_session_idempotency.sql

-- Keep legacy-client successor creation idempotent when direct-v2 has already
-- materialized or resolved the requested predecessor's successor.
\ir 20261024b_timegenie_legacy_unassigned_successor_idempotency.sql

-- Restart same-day unassigned successors at the resolution/discard boundary.
\ir 20261024c_timegenie_unassigned_successor_boundary.sql

-- Retire the legacy SQLite synchronization protocol and make direct-v2 the
-- only cloud storage behavior.
\ir 20261024d_timegenie_retire_legacy_sync.sql

-- Keep direct-cloud authorization compatible with PostgREST read-only query
-- transactions by avoiding unnecessary row locks.
\ir 20261024e_timegenie_direct_cloud_readonly_queries.sql

-- Keep report previews aligned with authoritative report generation and show
-- stable-task aggregated actual minutes in generated daily report items.
\ir 20261029_timegenie_report_preview_task_aggregation.sql

-- Batch plan edits use the editor baseline, preserving later additions and
-- supporting completed today instances while retaining version protection.
\ir 20261029b_timegenie_plan_batch_baseline_scope.sql

-- Starting or switching to an active source task also materializes it in the
-- current work day's Today plan.
\ir 20261031_timegenie_timer_adds_today_plan.sql

-- Daily reports only include work completed or timed in the report period,
-- with period-specific completion and activity status.
\ir 20261031b_timegenie_daily_report_execution_scope.sql

-- Daily sections mirror Today instances and in-progress source tasks.
\ir 20261103_timegenie_daily_report_todo_lists.sql

\ir 20261126_timegenie_completed_task_search.sql
\ir 20261127_timegenie_table_task_date.sql
