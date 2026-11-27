begin;
insert into timegenie.subjects(id,workspace_id,name,sort_order) values('fa000000-0000-0000-0000-000000000001','fd000000-0000-0000-0000-000000000001','日期测试',10);
insert into timegenie.tasks(id,workspace_id,subject_id,title,source_type,sort_order) values('fb000000-0000-0000-0000-000000000001','fd000000-0000-0000-0000-000000000001','fa000000-0000-0000-0000-000000000001','表格日期测试','manual',10);
select set_config('request.jwt.claim.sub','fc000000-0000-0000-0000-000000000001',true);
set local role authenticated;
do $$
declare assigned jsonb; cleared jsonb; retried jsonb; moved jsonb; snapshot jsonb; instance_id uuid; standalone jsonb;
begin
  assigned:=timegenie.direct_cloud_task_table_date_set('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000001',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000001','expectedVersion',1,'date','2026-11-27','todayDate','2026-11-27'));
  snapshot:=timegenie.direct_cloud_today_plan('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','fa000000-0000-0000-0000-000000000001','2026-11-27',1);
  if jsonb_array_length(snapshot->'data'->'instances')<>1 then raise exception 'table date must join today: %',snapshot; end if;
  cleared:=timegenie.direct_cloud_task_table_date_set('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000002',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000001','expectedVersion',(assigned->'data'->'task'->>'version')::bigint,'date',null,'todayDate','2026-11-27'));
  snapshot:=timegenie.direct_cloud_today_plan('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','fa000000-0000-0000-0000-000000000001','2026-11-27',1);
  if jsonb_array_length(snapshot->'data'->'instances')<>0 then raise exception 'empty date must remove today: %',snapshot; end if;
  retried:=timegenie.direct_cloud_task_table_date_set('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000002',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000001','expectedVersion',(assigned->'data'->'task'->>'version')::bigint,'date',null,'todayDate','2026-11-27'));
  if retried is distinct from cleared then raise exception 'date retry must be idempotent'; end if;
  moved:=timegenie.direct_cloud_task_table_date_set('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000003',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000001','expectedVersion',(cleared->'data'->'task'->>'version')::bigint,'date','2026-11-28','todayDate','2026-11-27'));
  if moved->'data'->'task'->>'plannedDate' is distinct from '2026-11-28' then raise exception 'future date must persist'; end if;
  standalone:=timegenie.direct_cloud_task_create('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000004',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000002','subjectId','fa000000-0000-0000-0000-000000000001','title','仅今日','dayInstanceDate','2026-11-27'));
  cleared:=timegenie.direct_cloud_task_table_date_set('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000005',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000002','expectedVersion',(standalone->'data'->'task'->>'version')::bigint,'date',null,'todayDate','2026-11-27'));
  if cleared->'data'->'task'->>'dayInstanceDate' is not null or cleared->'data'->'task'->>'id' is distinct from 'fb000000-0000-0000-0000-000000000002' then raise exception 'clearing standalone must retain identity: %',cleared; end if;
end $$;
do $$
declare root_task jsonb; child_task jsonb; moved jsonb; snapshot jsonb;
begin
  root_task:=timegenie.direct_cloud_task_create('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000006',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000003','subjectId','fa000000-0000-0000-0000-000000000001','title','改期父项','dayInstanceDate','2026-11-27'));
  child_task:=timegenie.direct_cloud_task_create('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000007',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000004','subjectId','fa000000-0000-0000-0000-000000000001','parentId','fb000000-0000-0000-0000-000000000003','title','改期子项','dayInstanceDate','2026-11-27'));
  moved:=timegenie.direct_cloud_task_table_date_set('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','f9000000-0000-0000-0000-000000000008',1,jsonb_build_object('id','fb000000-0000-0000-0000-000000000003','expectedVersion',(root_task->'data'->'task'->>'version')::bigint,'date','2026-11-28','todayDate','2026-11-27'));
  snapshot:=timegenie.direct_cloud_today_plan('fd000000-0000-0000-0000-000000000001','fe000000-0000-0000-0000-000000000001','fa000000-0000-0000-0000-000000000001','2026-11-28',1);
  if not exists(select 1 from jsonb_array_elements(snapshot->'data'->'instances') item where item->>'dayInstanceSourceTaskId'='fb000000-0000-0000-0000-000000000004' and item->>'dayInstanceKind'='member') then raise exception 'rescheduled subtree must retain child membership: %',snapshot; end if;
end $$;
rollback;
