create or replace function timegenie.direct_cloud_task_table_date_set(
  p_workspace_id uuid,p_device_id uuid,p_operation_id uuid,p_expected_epoch bigint,p_payload jsonb
) returns jsonb language plpgsql security definer
set search_path=timegenie,extensions,pg_catalog as $$
#variable_conflict use_variable
declare request_value jsonb; cached jsonb; result_value jsonb; task_row timegenie.tasks%rowtype;
declare target_date date; today_date date; old_date date; plan_version bigint; item record; dated_ids uuid[]; dated_id uuid;
begin
  perform timegenie.assert_direct_v2_workspace(p_workspace_id,p_device_id,p_expected_epoch);
  request_value:=jsonb_build_object('expectedEpoch',p_expected_epoch,'payload',coalesce(p_payload,'{}'::jsonb));
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':planning',0));
  perform pg_advisory_xact_lock(hashtextextended(p_workspace_id::text||':'||p_operation_id::text,0));
  cached:=timegenie.direct_cloud_operation_result(p_workspace_id,p_operation_id,'direct_task_table_date',request_value);
  if cached is not null then return cached; end if;
  target_date:=nullif(p_payload->>'date','')::date;
  today_date:=nullif(p_payload->>'todayDate','')::date;
  if today_date is null then raise exception 'VALIDATION_ERROR: 缺少工作区日期'; end if;
  select task.* into task_row from timegenie.tasks task where task.workspace_id=p_workspace_id and task.id=(p_payload->>'id')::uuid and task.deleted_at is null for update;
  if not found then raise exception 'NOT_FOUND: 事项不存在'; end if;
  if task_row.version is distinct from (p_payload->>'expectedVersion')::bigint then raise exception 'VERSION_CONFLICT: 事项已更新'; end if;
  dated_ids:=array[task_row.id];
  if task_row.day_instance_date is not null and target_date is distinct from task_row.day_instance_date then
    dated_ids:='{}'::uuid[];
    for item in with recursive subtree as (
      select task.id,task.day_instance_source_task_id,task.day_instance_kind from timegenie.tasks task where task.workspace_id=p_workspace_id and task.id=task_row.id and task.deleted_at is null
      union all select child.id,child.day_instance_source_task_id,child.day_instance_kind from timegenie.tasks child join subtree parent on child.parent_id=parent.id where child.workspace_id=p_workspace_id and child.deleted_at is null
    ) select * from subtree loop
      if item.day_instance_kind='member' then dated_ids:=array_append(dated_ids,item.id); end if;
        insert into timegenie.task_day_plans(workspace_id,task_id,work_date,state,instance_task_id)
        values(p_workspace_id,coalesce(item.day_instance_source_task_id,item.id),task_row.day_instance_date,'excluded',null)
        on conflict(task_id,work_date) do update set state='excluded',instance_task_id=null,updated_at=now(),version=timegenie.task_day_plans.version+1;
      update timegenie.tasks set day_instance_date=null,day_instance_kind=null,day_instance_source_task_id=null,
        parent_id=case when id=task_row.id then null else parent_id end,planned_date=target_date,updated_at=now(),version=version+1,updated_by_device_id=p_device_id
      where workspace_id=p_workspace_id and id=item.id;
    end loop;
    if task_row.parent_id is not null and exists(select 1 from timegenie.tasks parent where parent.workspace_id=p_workspace_id and parent.id=task_row.parent_id and parent.day_instance_kind='context' and parent.deleted_at is null and not exists(select 1 from timegenie.tasks child where child.workspace_id=p_workspace_id and child.parent_id=parent.id and child.deleted_at is null)) then
      perform timegenie.direct_cloud_today_instance_archive(p_workspace_id,p_device_id,task_row.parent_id,task_row.day_instance_date);
    end if;
  elsif task_row.day_instance_date is null then
    for old_date in select distinct value from unnest(array[today_date,task_row.planned_date]) value where value is not null loop
      if old_date is not distinct from target_date then continue; end if;
      select version into plan_version from timegenie.task_day_plans where workspace_id=p_workspace_id and task_id=task_row.id and work_date=old_date;
      perform timegenie.direct_cloud_day_plan_apply(p_workspace_id,p_device_id,task_row.id,old_date,'excluded',plan_version);
    end loop;
    update timegenie.tasks set planned_date=target_date,updated_at=now(),version=version+1,updated_by_device_id=p_device_id where workspace_id=p_workspace_id and id=task_row.id;
  end if;
  if target_date is not null and (task_row.day_instance_date is null or target_date is distinct from task_row.day_instance_date) then
    foreach dated_id in array dated_ids loop
      select version into plan_version from timegenie.task_day_plans where workspace_id=p_workspace_id and task_id=dated_id and work_date=target_date;
      perform timegenie.direct_cloud_day_plan_apply(p_workspace_id,p_device_id,dated_id,target_date,'included',plan_version);
    end loop;
  end if;
  result_value:=timegenie.direct_cloud_mutation_response(p_workspace_id,p_device_id,p_operation_id,jsonb_build_object('task',timegenie.direct_cloud_task_project(p_workspace_id,task_row.id)),array['tasks','planning'],p_expected_epoch);
  perform timegenie.record_direct_cloud_operation(p_workspace_id,p_operation_id,p_device_id,'direct_task_table_date',request_value,result_value);
  return result_value;
end $$;

revoke all on function timegenie.direct_cloud_task_table_date_set(uuid,uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function timegenie.direct_cloud_task_table_date_set(uuid,uuid,uuid,bigint,jsonb) to authenticated;
notify pgrst, 'reload schema';
