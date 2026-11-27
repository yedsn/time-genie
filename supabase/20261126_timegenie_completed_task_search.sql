create or replace function timegenie.direct_cloud_completed_tasks_search(
  p_workspace_id uuid,p_device_id uuid,p_expected_epoch bigint default null,
  p_subject_id uuid default null,p_cursor_completed_at timestamptz default null,
  p_cursor_id uuid default null,p_limit integer default 20,p_query text default null
) returns jsonb language plpgsql security definer
set search_path=timegenie,extensions,pg_catalog as $$
declare data_value jsonb; limit_value integer; query_value text;
begin
  perform timegenie.assert_direct_v2_workspace(p_workspace_id,p_device_id,p_expected_epoch);
  if p_limit<1 or p_limit>100 then raise exception 'VALIDATION_ERROR: 每页条数必须在 1 到 100 之间'; end if;
  if p_subject_id is not null and not exists(
    select 1 from timegenie.subjects subject where subject.workspace_id=p_workspace_id and subject.id=p_subject_id and subject.deleted_at is null
  ) then raise exception 'NOT_FOUND: 主体不存在'; end if;
  limit_value:=p_limit+1;
  query_value:=lower(trim(coalesce(p_query,'')));
  with selected as (
    select task.id,task.completed_at from timegenie.tasks task
    where task.workspace_id=p_workspace_id and task.deleted_at is null and task.day_instance_date is null and task.status='done'
      and (p_subject_id is null or task.subject_id=p_subject_id)
      and strpos(lower(task.title),query_value)>0
      and (p_cursor_completed_at is null or (task.completed_at,task.id)<(p_cursor_completed_at,p_cursor_id))
    order by task.completed_at desc,task.id desc limit limit_value
  ), projected as (
    select selected.*,timegenie.direct_cloud_task_project(p_workspace_id,selected.id) as item,
      row_number() over(order by selected.completed_at desc,selected.id desc) as row_number
    from selected
  ) select jsonb_build_object(
    'tasks',coalesce(jsonb_agg(item order by completed_at desc,id desc) filter(where row_number<=p_limit),'[]'::jsonb),
    'total',(select count(*) from timegenie.tasks task
      where task.workspace_id=p_workspace_id and task.deleted_at is null
        and task.day_instance_date is null and task.status='done'
        and (p_subject_id is null or task.subject_id=p_subject_id)
        and strpos(lower(task.title),query_value)>0),
    'hasMore',count(*)>p_limit,
    'nextCursor',case when count(*)>p_limit then (
      select jsonb_build_object('completedAt',completed_at,'id',id) from projected where row_number=p_limit
    ) else null end
  ) into data_value from projected;
  return timegenie.direct_cloud_query_response(p_workspace_id,p_device_id,data_value,array['tasks'],p_expected_epoch);
end $$;

revoke all on function timegenie.direct_cloud_completed_tasks_search(uuid,uuid,bigint,uuid,timestamptz,uuid,integer,text) from public,anon,authenticated;
grant execute on function timegenie.direct_cloud_completed_tasks_search(uuid,uuid,bigint,uuid,timestamptz,uuid,integer,text) to authenticated;

notify pgrst, 'reload schema';
