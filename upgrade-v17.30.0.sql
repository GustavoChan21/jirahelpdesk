-- Jira Interno TROBBU v17.30.0
-- Image Compressor: private optimized-image collection, role-controlled access and Storage RLS.
begin;

create or replace function private.role_default_permission(p_role public.app_role,p_permission text)
returns boolean
language sql
immutable
security invoker
set search_path=public,pg_temp
as $$
  select case
    when p_role='superadmin' then true
    when p_role='admin' then p_permission in (
      'view_dashboard','view_tickets','create_tickets','edit_tickets','delete_tickets',
      'manage_sprints','qa_review','manage_helpdesk','manage_staff','manage_products','manage_settings',
      'use_image_compressor'
    )
    when p_role='pm' then p_permission in (
      'view_dashboard','view_tickets','create_tickets','edit_tickets','delete_tickets',
      'manage_sprints','qa_review','manage_helpdesk'
    )
    when p_role='dev' then p_permission in (
      'view_dashboard','view_tickets','create_tickets','edit_tickets'
    )
    when p_role='qa' then p_permission in (
      'view_dashboard','view_tickets','create_tickets','edit_tickets','qa_review'
    )
    when p_role='consulta' then p_permission in ('view_dashboard','view_tickets')
    else false
  end;
$$;

create table if not exists public.image_compression_assets (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  batch_id uuid not null,
  created_by uuid not null references public.profiles(id) on delete restrict,
  original_name text not null,
  original_size_bytes bigint not null check (original_size_bytes >= 0),
  original_width integer check (original_width is null or original_width > 0),
  original_height integer check (original_height is null or original_height > 0),
  output_name text not null,
  output_size_bytes bigint not null check (output_size_bytes >= 0),
  output_width integer check (output_width is null or output_width > 0),
  output_height integer check (output_height is null or output_height > 0),
  output_mime_type text not null default 'image/webp',
  storage_path text not null unique,
  compression_mode text not null default 'compress' check (compression_mode in ('compress','resize')),
  resize_max_side integer check (resize_max_side is null or resize_max_side between 320 and 8192),
  quality numeric(5,4) check (quality is null or (quality > 0 and quality <= 1)),
  target_min_bytes integer not null default 307200 check (target_min_bytes >= 0),
  target_max_bytes integer not null default 512000 check (target_max_bytes >= target_min_bytes),
  target_hit boolean not null default false,
  savings_percent numeric(7,2),
  created_at timestamptz not null default now()
);

create index if not exists ix_image_compression_assets_workspace_created
  on public.image_compression_assets(workspace_id,created_at desc);
create index if not exists ix_image_compression_assets_workspace_creator
  on public.image_compression_assets(workspace_id,created_by,created_at desc);
create index if not exists ix_image_compression_assets_batch
  on public.image_compression_assets(workspace_id,batch_id);
create index if not exists ix_image_compression_assets_created_by
  on public.image_compression_assets(created_by);

alter table public.image_compression_assets enable row level security;
grant select,insert,delete on public.image_compression_assets to authenticated;
revoke update on public.image_compression_assets from authenticated;

drop policy if exists image_compression_assets_select on public.image_compression_assets;
create policy image_compression_assets_select on public.image_compression_assets
for select to authenticated
using (private.has_workspace_permission(workspace_id,'use_image_compressor'));

drop policy if exists image_compression_assets_insert on public.image_compression_assets;
create policy image_compression_assets_insert on public.image_compression_assets
for insert to authenticated
with check (
  created_by=(select auth.uid())
  and private.has_workspace_permission(workspace_id,'use_image_compressor')
);

drop policy if exists image_compression_assets_delete on public.image_compression_assets;
create policy image_compression_assets_delete on public.image_compression_assets
for delete to authenticated
using (
  private.has_workspace_permission(workspace_id,'use_image_compressor')
  and (
    created_by=(select auth.uid())
    or private.has_workspace_permission(workspace_id,'manage_staff')
    or private.has_workspace_permission(workspace_id,'manage_settings')
  )
);

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values(
  'jira-image-compressions',
  'jira-image-compressions',
  false,
  15728640,
  array['image/webp','image/jpeg','image/png']
)
on conflict(id) do update set
  public=false,
  file_size_limit=excluded.file_size_limit,
  allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists jira_image_compressions_select on storage.objects;
create policy jira_image_compressions_select on storage.objects
for select to authenticated
using (
  bucket_id='jira-image-compressions'
  and exists (
    select 1
    from public.workspace_members wm
    where wm.workspace_id::text=(storage.foldername(name))[1]
      and wm.user_id=(select auth.uid())
      and wm.active=true
      and private.member_has_permission(wm.workspace_id,wm.user_id,'use_image_compressor')
  )
);

drop policy if exists jira_image_compressions_insert on storage.objects;
create policy jira_image_compressions_insert on storage.objects
for insert to authenticated
with check (
  bucket_id='jira-image-compressions'
  and (storage.foldername(name))[2]=(select auth.uid())::text
  and exists (
    select 1
    from public.workspace_members wm
    where wm.workspace_id::text=(storage.foldername(name))[1]
      and wm.user_id=(select auth.uid())
      and wm.active=true
      and private.member_has_permission(wm.workspace_id,wm.user_id,'use_image_compressor')
  )
);

drop policy if exists jira_image_compressions_delete on storage.objects;
create policy jira_image_compressions_delete on storage.objects
for delete to authenticated
using (
  bucket_id='jira-image-compressions'
  and exists (
    select 1
    from public.workspace_members wm
    where wm.workspace_id::text=(storage.foldername(name))[1]
      and wm.user_id=(select auth.uid())
      and wm.active=true
      and private.member_has_permission(wm.workspace_id,wm.user_id,'use_image_compressor')
      and (
        (storage.foldername(name))[2]=(select auth.uid())::text
        or private.member_has_permission(wm.workspace_id,wm.user_id,'manage_staff')
        or private.member_has_permission(wm.workspace_id,wm.user_id,'manage_settings')
      )
  )
);

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname='supabase_realtime' and schemaname='public' and tablename='image_compression_assets'
  ) then
    alter publication supabase_realtime add table public.image_compression_assets;
  end if;
end $$;

alter table public.image_compression_assets replica identity full;
analyze public.image_compression_assets;
notify pgrst,'reload schema';
commit;


begin;
-- Jira TROBBU 17.30.7: threaded comments, same entity, no reparenting.
create or replace function private.guard_comment_thread() returns trigger language plpgsql security invoker set search_path='' as $$
declare scope_id uuid; found_parent boolean;
begin
  scope_id := (to_jsonb(new)->>tg_argv[0])::uuid;
  if tg_op='UPDATE' then
    if new.id is distinct from old.id or new.parent_comment_id is distinct from old.parent_comment_id or scope_id is distinct from (to_jsonb(old)->>tg_argv[0])::uuid then
      raise exception 'No se puede mover un comentario a otro hilo.' using errcode='23514';
    end if;
    return new;
  end if;
  if new.parent_comment_id is null then return new; end if;
  if new.parent_comment_id=new.id then raise exception 'Un comentario no puede responderse a sí mismo.' using errcode='23514'; end if;
  execute format('select exists(select 1 from %I.%I where id=$1 and %I=$2)',tg_table_schema,tg_table_name,tg_argv[0]) into found_parent using new.parent_comment_id,scope_id;
  if not found_parent then raise exception 'El comentario original no está disponible en este ticket.' using errcode='23503'; end if;
  return new;
end $$;
revoke all on function private.guard_comment_thread() from public,anon;
alter table public.ticket_comments add column if not exists parent_comment_id uuid;
create unique index if not exists ticket_comments_thread_scope_uidx on public.ticket_comments(id,ticket_id);
create index if not exists ticket_comments_thread_parent_idx on public.ticket_comments(parent_comment_id,ticket_id) where parent_comment_id is not null;
do $$ begin if not exists(select 1 from pg_constraint where conrelid='public.ticket_comments'::regclass and conname='ticket_comments_thread_parent_fk') then alter table public.ticket_comments add constraint ticket_comments_thread_parent_fk foreign key(parent_comment_id,ticket_id) references public.ticket_comments(id,ticket_id) on delete no action; end if; end $$;
drop trigger if exists trg_guard_comment_thread on public.ticket_comments;
create trigger trg_guard_comment_thread before insert or update of id,parent_comment_id,ticket_id on public.ticket_comments for each row execute function private.guard_comment_thread('ticket_id');
alter table public.sprint_comments add column if not exists parent_comment_id uuid;
create unique index if not exists sprint_comments_thread_scope_uidx on public.sprint_comments(id,sprint_id);
create index if not exists sprint_comments_thread_parent_idx on public.sprint_comments(parent_comment_id,sprint_id) where parent_comment_id is not null;
do $$ begin if not exists(select 1 from pg_constraint where conrelid='public.sprint_comments'::regclass and conname='sprint_comments_thread_parent_fk') then alter table public.sprint_comments add constraint sprint_comments_thread_parent_fk foreign key(parent_comment_id,sprint_id) references public.sprint_comments(id,sprint_id) on delete no action; end if; end $$;
drop trigger if exists trg_guard_comment_thread on public.sprint_comments;
create trigger trg_guard_comment_thread before insert or update of id,parent_comment_id,sprint_id on public.sprint_comments for each row execute function private.guard_comment_thread('sprint_id');
alter table public.helpdesk_comments add column if not exists parent_comment_id uuid;
create unique index if not exists helpdesk_comments_thread_scope_uidx on public.helpdesk_comments(id,helpdesk_ticket_id);
create index if not exists helpdesk_comments_thread_parent_idx on public.helpdesk_comments(parent_comment_id,helpdesk_ticket_id) where parent_comment_id is not null;
do $$ begin if not exists(select 1 from pg_constraint where conrelid='public.helpdesk_comments'::regclass and conname='helpdesk_comments_thread_parent_fk') then alter table public.helpdesk_comments add constraint helpdesk_comments_thread_parent_fk foreign key(parent_comment_id,helpdesk_ticket_id) references public.helpdesk_comments(id,helpdesk_ticket_id) on delete no action; end if; end $$;
drop trigger if exists trg_guard_comment_thread on public.helpdesk_comments;
create trigger trg_guard_comment_thread before insert or update of id,parent_comment_id,helpdesk_ticket_id on public.helpdesk_comments for each row execute function private.guard_comment_thread('helpdesk_ticket_id');

notify pgrst,'reload schema';
commit;


-- 17.30.9: sprint delivery counts closed tickets only.
begin;
create or replace function public.get_workspace_progress_report(p_workspace uuid,p_as_of date default current_date)
returns jsonb
language plpgsql
stable
security invoker
set search_path=public,pg_temp
as $$
declare result jsonb;
declare week_end date:=p_as_of + (7-extract(isodow from p_as_of)::int);
begin
  if not private.has_workspace_permission(p_workspace,'view_dashboard') then
    raise exception 'No tienes permiso para consultar reportes de este workspace';
  end if;

  with visible_tickets as (
    select t.*,
      coalesce(t.story_points,1)::numeric as weight,
      case t.status
        when 'backlog' then 0 when 'todo' then 10 when 'in_progress' then 45 when 'dev_done' then 65
        when 'qa_review' then 78 when 'qa_rejected' then 58 when 'qa_passed' then 92 when 'closed' then 100 else 0 end::numeric as progress
    from public.tickets t
    where t.workspace_id=p_workspace and private.has_product_access(t.workspace_id,t.product_id)
  ), product_rows as (
    select p.id,p.key,p.name,
      count(v.id)::int total_tickets,
      coalesce(sum(v.weight),0)::numeric total_sp,
      coalesce(round(sum(v.weight*v.progress)/nullif(sum(v.weight),0),1),0) progress_percent,
      count(v.id) filter(where v.status='backlog')::int backlog,
      count(v.id) filter(where v.status in ('todo','in_progress','dev_done'))::int development,
      count(v.id) filter(where v.status in ('qa_review','qa_rejected','qa_passed'))::int qa,
      count(v.id) filter(where v.status='closed')::int closed,
      count(v.id) filter(where v.due_date<p_as_of and v.status not in ('qa_passed','closed'))::int overdue,
      count(v.id) filter(where v.due_date between p_as_of and week_end and v.status not in ('closed'))::int due_this_week,
      coalesce(sum(v.weight) filter(where v.due_date between p_as_of and week_end and v.status not in ('closed')),0)::numeric sp_due_this_week,
      count(v.id) filter(where private.ticket_has_open_blockers(v.id))::int blocked
    from public.products p
    left join visible_tickets v on v.product_id=p.id
    where p.workspace_id=p_workspace and private.has_product_access(p.workspace_id,p.id)
    group by p.id,p.key,p.name,p.board_order
    order by p.board_order
  ), sprint_rows as (
    select s.id,s.name,s.status,s.start_date,s.end_date,
      count(v.id)::int total_tickets,
      count(v.id) filter(where v.status='closed')::int completed,
      count(v.id) filter(where v.status<>'closed')::int remaining,
      coalesce(sum(v.weight),0)::numeric total_sp,
      coalesce(sum(v.weight) filter(where v.status='closed'),0)::numeric completed_sp,
      count(v.id) filter(where private.ticket_has_open_blockers(v.id))::int blocked,
      count(v.id) filter(where v.due_date is not null and v.due_date<=coalesce(s.end_date,p_as_of) and v.status not in ('closed'))::int planned_by_sprint_end,
      coalesce(round(100.0*count(v.id) filter(where v.status='closed')/nullif(count(v.id),0),1),0) progress_percent
    from public.sprints s
    left join visible_tickets v on v.sprint_id=s.id
    where s.workspace_id=p_workspace
      and (s.status='active' or (p_as_of between coalesce(s.start_date,p_as_of) and coalesce(s.end_date,p_as_of)))
    group by s.id,s.name,s.status,s.start_date,s.end_date
    order by s.start_date desc nulls last
    limit 3
  ), module_rows as (
    select m.id,m.module_key,m.name,m.color,
      count(v.id)::int total_tickets,
      coalesce(sum(v.weight),0)::numeric total_sp,
      coalesce(round(sum(v.weight*v.progress)/nullif(sum(v.weight),0),1),0) progress_percent,
      count(v.id) filter(where v.status='closed')::int closed
    from public.ticket_modules m
    left join visible_tickets v on v.module_id=m.id
    where m.workspace_id=p_workspace and m.active
    group by m.id,m.module_key,m.name,m.color
    having count(v.id)>0
    order by count(v.id) desc,m.name
  ), totals as (
    select count(*)::int total_tickets,
      coalesce(sum(weight),0)::numeric total_sp,
      coalesce(round(sum(weight*progress)/nullif(sum(weight),0),1),0) progress_percent,
      count(*) filter(where status='closed')::int closed,
      count(*) filter(where status='backlog')::int backlog,
      count(*) filter(where due_date<p_as_of and status not in ('qa_passed','closed'))::int overdue,
      count(*) filter(where due_date between p_as_of and week_end and status not in ('closed'))::int due_this_week,
      count(*) filter(where private.ticket_has_open_blockers(id))::int blocked
    from visible_tickets
  )
  select jsonb_build_object(
    'as_of',p_as_of,
    'week_end',week_end,
    'workspace_id',p_workspace,
    'workspace',(select jsonb_build_object('name',w.name,'slug',w.slug) from public.workspaces w where w.id=p_workspace),
    'totals',(select to_jsonb(totals) from totals),
    'products',coalesce((select jsonb_agg(to_jsonb(product_rows)) from product_rows),'[]'::jsonb),
    'active_sprints',coalesce((select jsonb_agg(to_jsonb(sprint_rows)) from sprint_rows),'[]'::jsonb),
    'modules',coalesce((select jsonb_agg(to_jsonb(module_rows)) from module_rows),'[]'::jsonb)
  ) into result;
  return result;
end
$$;
notify pgrst,'reload schema';
commit;

-- v17.30.10: historical sprint delivery and carryover tracking.
alter table public.sprints add column if not exists delivery_frozen_at timestamptz;
alter table public.sprints add column if not exists delivery_source text;
create table if not exists public.sprint_delivery_history (
  sprint_id uuid not null references public.sprints(id) on delete cascade,
  ticket_id uuid not null,
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  product_id uuid not null,
  ticket_key text,
  title text not null,
  status_at_close text not null,
  story_points numeric,
  dev_owner_id uuid,
  qa_owner_id uuid,
  created_by uuid,
  closed_by uuid,
  due_date date,
  captured_at timestamptz not null,
  transfers jsonb not null default '[]'::jsonb,
  first_closed_at timestamptz,
  first_closed_sprint_id uuid,
  first_closed_sprint_name text,
  later_sprint_count integer,
  primary key(sprint_id,ticket_id)
);
create index if not exists sprint_delivery_history_workspace_idx on public.sprint_delivery_history(workspace_id,sprint_id);
create index if not exists sprint_delivery_history_ticket_idx on public.sprint_delivery_history(ticket_id);
alter table public.sprint_delivery_history enable row level security;
revoke all on public.sprint_delivery_history from public,anon,authenticated;
grant select on public.sprint_delivery_history to authenticated;
drop policy if exists sprint_delivery_history_select on public.sprint_delivery_history;
create policy sprint_delivery_history_select on public.sprint_delivery_history for select to authenticated using(private.has_workspace_permission(workspace_id,'view_dashboard') and private.has_workspace_permission(workspace_id,'view_tickets') and private.has_product_access(workspace_id,product_id));
-- Only triggers write history; no client INSERT/UPDATE/DELETE grants.
create or replace function private.freeze_sprint_delivery() returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='INSERT' then
    new.delivery_frozen_at:=null; new.delivery_source:=null;
    if new.status='completed' then raise exception 'Crea el sprint y ciérralo desde su detalle.'; end if;
    return new;
  end if;
  if auth.uid() is null and old.delivery_frozen_at is null and new.delivery_source='reconstructed' then return new; end if;
  new.delivery_frozen_at:=old.delivery_frozen_at; new.delivery_source:=old.delivery_source;
  if old.status='completed' and new.status<>'completed' then raise exception 'El sprint cerrado conserva su historial; crea un nuevo sprint.'; end if;
  if old.status<>'completed' and new.status='completed' then
    if not private.has_workspace_permission(old.workspace_id,'manage_sprints') then raise exception 'Sin permiso para cerrar sprint' using errcode='42501'; end if;
    if exists(select 1 from public.tickets t where t.sprint_id=old.id and not private.has_product_access(t.workspace_id,t.product_id)) then raise exception 'El cierre requiere acceso a todos los productos del sprint.' using errcode='42501'; end if;
    perform 1 from public.tickets t where t.sprint_id=old.id order by t.id for update;
    new.delivery_frozen_at:=statement_timestamp(); new.delivery_source:='snapshot';
    insert into public.sprint_delivery_history(sprint_id,ticket_id,workspace_id,product_id,ticket_key,title,status_at_close,story_points,dev_owner_id,qa_owner_id,created_by,closed_by,due_date,captured_at)
    select old.id,t.id,t.workspace_id,t.product_id,t.ticket_key,t.title,t.status::text,t.story_points,t.dev_owner_id,t.qa_owner_id,coalesce(t.created_by,t.reporter_id),t.closed_by,t.due_date,new.delivery_frozen_at from public.tickets t where t.sprint_id=old.id;
  end if;
  return new;
end $$;
revoke all on function private.freeze_sprint_delivery() from public,anon,authenticated;
drop trigger if exists trg_freeze_sprint_delivery on public.sprints;
create trigger trg_freeze_sprint_delivery before insert or update on public.sprints for each row execute function private.freeze_sprint_delivery();
create or replace function private.track_sprint_delivery() returns trigger language plpgsql security definer set search_path='' as $$
declare dest_name text; dest_start date;
begin
  if new.sprint_id is not distinct from old.sprint_id and new.status is not distinct from old.status then return new; end if;
  select s.name,s.start_date into dest_name,dest_start from public.sprints s where s.id=new.sprint_id and s.workspace_id=new.workspace_id;
  if new.sprint_id is distinct from old.sprint_id then
    update public.sprint_delivery_history h set transfers=h.transfers||jsonb_build_array(jsonb_build_object('sprint_id',new.sprint_id,'name',coalesce(dest_name,'Backlog'),'at',statement_timestamp()))
    where h.ticket_id=new.id and h.workspace_id=new.workspace_id and h.status_at_close<>'closed' and h.first_closed_at is null;
  end if;
  if new.status='closed' and old.status<>'closed' then
    update public.sprint_delivery_history h set first_closed_at=coalesce(new.closed_at,statement_timestamp()),first_closed_sprint_id=new.sprint_id,first_closed_sprint_name=coalesce(dest_name,'Fuera de sprint'),later_sprint_count=case when dest_start is null or origin.start_date is null then null else (select count(*)::int from public.sprints x where x.workspace_id=h.workspace_id and x.start_date>origin.start_date and x.start_date<=dest_start) end
    from public.sprints origin where origin.id=h.sprint_id and h.ticket_id=new.id and h.workspace_id=new.workspace_id and h.status_at_close<>'closed' and h.first_closed_at is null;
  end if;
  return new;
end $$;
revoke all on function private.track_sprint_delivery() from public,anon,authenticated;
drop trigger if exists trg_track_sprint_delivery on public.tickets;
create trigger trg_track_sprint_delivery after update of sprint_id,status on public.tickets for each row execute function private.track_sprint_delivery();
create or replace function public.close_sprint_and_rollover(p_sprint_id uuid,p_next_sprint_id uuid default null) returns jsonb language plpgsql security invoker set search_path=public,pg_temp as $$
declare v_workspace uuid; v_status public.sprint_status; v_moved integer:=0;
begin
  select workspace_id,status into v_workspace,v_status from public.sprints where id=p_sprint_id for update;
  if v_workspace is null then raise exception 'Sprint not found'; end if;
  if not private.has_workspace_permission(v_workspace,'manage_sprints') or not private.has_workspace_permission(v_workspace,'edit_tickets') then raise exception 'No tienes permiso para cerrar y trasladar el sprint' using errcode='42501'; end if;
  if v_status='completed' then raise exception 'El sprint ya está cerrado.'; end if;
  if p_next_sprint_id is not null then
    if p_next_sprint_id=p_sprint_id or not exists(select 1 from public.sprints where id=p_next_sprint_id and workspace_id=v_workspace and status<>'completed') then raise exception 'El destino debe ser otro sprint abierto del mismo espacio.'; end if;
  end if;
  -- The BEFORE trigger freezes membership and status before any tickets move.
  update public.sprints set status='completed' where id=p_sprint_id;
  if p_next_sprint_id is not null then
    update public.tickets set sprint_id=p_next_sprint_id where sprint_id=p_sprint_id and status<>'closed';
    get diagnostics v_moved=row_count;
    update public.sprints set status='active' where id=p_next_sprint_id and status='planned';
  else
    update public.tickets set sprint_id=null,status='backlog' where sprint_id=p_sprint_id and status<>'closed';
    get diagnostics v_moved=row_count;
  end if;
  return jsonb_build_object('ok',true,'moved',v_moved,'source_sprint_id',p_sprint_id,'next_sprint_id',p_next_sprint_id);
end $$;
revoke all on function public.close_sprint_and_rollover(uuid,uuid) from public,anon;
grant execute on function public.close_sprint_and_rollover(uuid,uuid) to authenticated;
notify pgrst,'reload schema';
-- Use the same frozen membership in period reports, never current membership for completed sprints.
do $$
declare f text; a integer; b integer; seg text;
begin
select pg_get_functiondef('public.get_workspace_progress_report(uuid,date)'::regprocedure) into f;
a:=strpos(f,'), sprint_rows as ('); b:=strpos(f,'), module_rows as (');
if a=0 or b<=a then raise exception 'Unexpected report definition'; end if;
seg:=substring(f from a for b-a);
if strpos(seg,'sprint_delivery_history')>0 then return; end if;
seg:=replace(seg,'left join visible_tickets v on v.sprint_id=s.id', 'left join (select v.id,v.sprint_id,v.weight,v.status::text status,v.due_date from visible_tickets v join public.sprints live on live.id=v.sprint_id and live.status<>''completed'' union all select h.ticket_id,h.sprint_id,coalesce(h.story_points,1)::numeric,h.status_at_close,h.due_date from public.sprint_delivery_history h where h.workspace_id=p_workspace) v on v.sprint_id=s.id');
seg:=replace(seg,'where s.workspace_id=p_workspace','where s.workspace_id=p_workspace and (s.status<>''completed'' or s.delivery_frozen_at is not null)');
seg:=replace(seg,'count(v.id) filter(where private.ticket_has_open_blockers(v.id))','count(v.id) filter(where s.status<>''completed'' and private.ticket_has_open_blockers(v.id))');
execute substring(f from 1 for a-1)||seg||substring(f from b);
end $$;
-- v17.30.47: private, live vacation queries; server-only RPC.
begin;
alter table public.ai_chat_slack_jobs add column if not exists verified_dm boolean not null default false;
alter table public.ai_chat_turns add column if not exists quarantined boolean not null default false;
create or replace function public.ai_chat_vacation_query(p_workspace uuid,p_user uuid,p_question text,p_self boolean,p_general boolean,p_status text,p_start date,p_end date,p_today date,p_balance boolean) returns jsonb
language plpgsql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
declare target uuid; person text; matches uuid[]; names text[]; kind text; rows jsonb; counts jsonb; yr int; allowed numeric; adjustment numeric; used numeric;
begin
 if not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=p_user and active) then raise exception 'Miembro activo requerido' using errcode='42501';end if;
 if p_question is null or length(p_question)>3000 or p_today is null or (p_start is null)<>(p_end is null) or p_end<p_start or p_end-p_start>31 or (p_status is not null and p_status not in ('approved','pending','rejected','cancelled')) then raise exception 'Consulta inválida';end if;
 if p_self then target:=p_user;kind:='self';
 else
  with people as (select m.user_id,p.full_name,regexp_replace(lower(translate(p.full_name,'áéíóúüñÁÉÍÓÚÜÑ','aeiouunAEIOUUN')),'[^a-z0-9]+',' ','g') norm from public.workspace_members m join public.profiles p on p.id=m.user_id where m.workspace_id=p_workspace and m.active and nullif(btrim(p.full_name),'') is not null), exact as (select * from people where position(' '||btrim(norm)||' ' in ' '||regexp_replace(p_question,'[^a-z0-9]+',' ','g')||' ')>0), partial as (select * from people where exists(select 1 from regexp_split_to_table(norm,' ') t where length(t)>=3 and t not in ('del','las','los','san','dia','sol','libre','vacaciones','aprobadas','aprobado','equipo','personal','hoy','manana','semana') and position(' '||t||' ' in ' '||regexp_replace(p_question,'[^a-z0-9]+',' ','g')||' ')>0)), chosen as (select * from exact union all select * from partial where not exists(select 1 from exact)) select array_agg(user_id order by full_name),array_agg(full_name order by full_name) into matches,names from chosen;
  if cardinality(matches)>1 then return jsonb_build_object('kind','ambiguous','names',names); end if;
  if cardinality(matches)=1 then target:=matches[1];person:=names[1];kind:=case when target=p_user then 'self' else 'person' end;
  elsif p_general then kind:='team'; else return jsonb_build_object('kind','unknown');end if;
 end if;
 if p_balance and kind='self' then
  yr:=extract(year from p_today)::int;
  select coalesce(vb.allowed_days,ws.vacation_default_annual_days,12),coalesce(vb.adjustment_used_days,0) into allowed,adjustment from public.workspace_settings ws left join public.vacation_balances vb on vb.workspace_id=ws.workspace_id and vb.user_id=p_user and vb.year=yr where ws.workspace_id=p_workspace;
  allowed:=coalesce(allowed,12);adjustment:=coalesce(adjustment,0);
  select coalesce(sum(private.vacation_units_for_year(v.date_blocks,t.day_fraction,yr)),0)+adjustment into used from public.vacation_requests v join public.vacation_types t on t.id=v.vacation_type_id and t.workspace_id=v.workspace_id where v.workspace_id=p_workspace and v.user_id=p_user and v.status in ('approved','pending') and t.deducts_from_balance;
  return jsonb_build_object('kind','balance','year',yr,'allowed',allowed,'used',used,'available',greatest(0,allowed-used));
 end if;
 if kind='self' then select coalesce(jsonb_object_agg(status,n),'{}'::jsonb) into counts from (select status,count(*) n from public.vacation_requests where workspace_id=p_workspace and user_id=target group by status) q; end if;
 select coalesce(jsonb_agg(to_jsonb(x) order by x.start_date,x.name,x.end_date),'[]'::jsonb) into rows from (
 select coalesce(p.full_name,'Colaborador') name,v.status,(b->>'start_date')::date start_date,(b->>'end_date')::date end_date,nullif(b->>'return_date','')::date return_date,v.half_day_period
 from public.vacation_requests v join public.workspace_members m on m.workspace_id=v.workspace_id and m.user_id=v.user_id and m.active join public.profiles p on p.id=v.user_id
 cross join lateral jsonb_array_elements(case when jsonb_typeof(v.date_blocks)='array' and jsonb_array_length(v.date_blocks)>0 then v.date_blocks else jsonb_build_array(jsonb_build_object('start_date',v.start_date,'end_date',v.end_date,'return_date',v.return_date)) end) b
 where v.workspace_id=p_workspace and (target is null or v.user_id=target) and (kind='self' or v.status='approved') and (p_status is null or v.status=p_status) and (p_start is null or ((b->>'start_date')::date<=p_end and (b->>'end_date')::date>=p_start)) and (kind='self' or p_start is not null or (b->>'end_date')::date>=p_today)
 order by (b->>'start_date')::date limit 100) x;
 return jsonb_build_object('kind',kind,'name',person,'rows',rows,'counts',counts);
end $$;
revoke all on function public.ai_chat_vacation_query(uuid,uuid,text,boolean,boolean,text,date,date,date,boolean) from public,anon,authenticated;
grant execute on function public.ai_chat_vacation_query(uuid,uuid,text,boolean,boolean,text,date,date,date,boolean) to service_role;
notify pgrst,'reload schema';
commit;
-- Jira Interno TROBBU v17.29.8
-- UI/UX release: guided per-device notification permission assistant.
-- No database schema changes are required beyond v17.29.5.
select 1;
-- v17.30.48: channel provenance and workspace visual identity (incremental only).
begin;
alter table public.ai_chat_slack_jobs add column if not exists verified_dm boolean not null default false;
alter table public.ai_chat_slack_jobs add column if not exists channel_verified boolean not null default false;
alter table public.ai_chat_turns add column if not exists message_channel text not null default 'unknown' check(message_channel in ('jira','slack','unknown'));
alter table public.ai_chat_turns add column if not exists slack_delivery text check(slack_delivery in ('pending','processing','delivered','failed'));
create index if not exists ai_chat_slack_jobs_request_idx on public.ai_chat_slack_jobs(request_id);
-- Never infer Slack from a question or conversation title. Old unverified events stay unknown.
update public.ai_chat_turns t set message_channel='slack',slack_delivery=j.status from public.ai_chat_slack_jobs j where j.request_id=t.id and j.verified_dm and j.channel_verified;
-- Existing rows with no retained Slack evidence stay unknown; new web requests are Jira.
create or replace function private.ai_chat_set_channel_v48() returns trigger language plpgsql security invoker set search_path=pg_catalog,public,pg_temp as $$
declare j record;
begin
 select status,verified_dm,channel_verified into j from public.ai_chat_slack_jobs where request_id=new.id limit 1;
 if found then
   if j.verified_dm and j.channel_verified then new.message_channel:='slack';new.slack_delivery:=j.status;
   else new.message_channel:='unknown';new.slack_delivery:=null; end if;
 else new.message_channel:='jira';new.slack_delivery:=null; end if;
 return new;
end $$;
revoke all on function private.ai_chat_set_channel_v48() from public,anon,authenticated;
drop trigger if exists trg_ai_chat_set_channel_v48 on public.ai_chat_turns;
create trigger trg_ai_chat_set_channel_v48 before insert on public.ai_chat_turns for each row execute function private.ai_chat_set_channel_v48();
create or replace function private.ai_chat_sync_delivery_v48() returns trigger language plpgsql security invoker set search_path=pg_catalog,public,pg_temp as $$
begin
 if new.verified_dm and new.channel_verified then
  update public.ai_chat_turns set message_channel='slack',slack_delivery=new.status where id=new.request_id and (message_channel is distinct from 'slack' or slack_delivery is distinct from new.status);
 end if;
 return new;
end $$;
revoke all on function private.ai_chat_sync_delivery_v48() from public,anon,authenticated;
drop trigger if exists trg_ai_chat_sync_delivery_v48 on public.ai_chat_slack_jobs;
create trigger trg_ai_chat_sync_delivery_v48 after update of status,verified_dm,channel_verified on public.ai_chat_slack_jobs for each row execute function private.ai_chat_sync_delivery_v48();
create table if not exists public.workspace_assistant_identity (
 workspace_id uuid primary key references public.workspaces(id) on delete cascade,
 ai_name text not null default 'TROBBU AI' check(char_length(btrim(ai_name)) between 1 and 60),
 knowledge_name text not null default 'Knowledge' check(char_length(btrim(knowledge_name)) between 1 and 60),
 ai_avatar text check(ai_avatar is null or (length(ai_avatar)<=180000 and ai_avatar ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$')),
 knowledge_avatar text check(knowledge_avatar is null or (length(knowledge_avatar)<=180000 and knowledge_avatar ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$'))
);
alter table public.workspace_assistant_identity enable row level security;
revoke all on public.workspace_assistant_identity from public,anon,authenticated;
grant select,insert,update on public.workspace_assistant_identity to authenticated;
grant all on public.workspace_assistant_identity to service_role;
drop policy if exists assistant_identity_read on public.workspace_assistant_identity;
create policy assistant_identity_read on public.workspace_assistant_identity for select to authenticated using(private.is_workspace_member(workspace_id));
drop policy if exists assistant_identity_insert on public.workspace_assistant_identity;
create policy assistant_identity_insert on public.workspace_assistant_identity for insert to authenticated with check(private.is_workspace_superadmin(workspace_id,(select auth.uid())));
drop policy if exists assistant_identity_update on public.workspace_assistant_identity;
create policy assistant_identity_update on public.workspace_assistant_identity for update to authenticated using(private.is_workspace_superadmin(workspace_id,(select auth.uid()))) with check(private.is_workspace_superadmin(workspace_id,(select auth.uid())));
notify pgrst,'reload schema';
commit;

-- Jira TROBBU v17.30.51
begin;
-- Knowledge category compatibility, applied to production after v17.30.50.
alter table public.knowledge_categories add column if not exists code text;
update public.knowledge_categories set code=slug where code is null;
alter table public.knowledge_categories alter column code set not null;
create unique index if not exists knowledge_categories_workspace_code_uidx on public.knowledge_categories(workspace_id,code);
create or replace function private.sync_knowledge_category_code_slug() returns trigger language plpgsql security invoker set search_path=pg_catalog,public,pg_temp as $$
begin
 if TG_OP='INSERT' then new.code:=coalesce(nullif(btrim(new.code),''),nullif(btrim(new.slug),''));new.slug:=coalesce(nullif(btrim(new.slug),''),new.code);
 else if new.code is distinct from old.code and new.slug is not distinct from old.slug then new.slug:=new.code;elsif new.slug is distinct from old.slug and new.code is not distinct from old.code then new.code:=new.slug;end if;end if;
 if new.code is null or new.slug is null or btrim(new.code)='' or btrim(new.slug)='' then raise exception 'El código de la categoría es obligatorio' using errcode='23514';end if;
 if new.code is distinct from new.slug then raise exception 'El código y el slug de la categoría deben coincidir' using errcode='23514';end if;
 return new;
end $$;
revoke all on function private.sync_knowledge_category_code_slug() from public,anon,authenticated;
drop trigger if exists trg_sync_knowledge_category_code_slug on public.knowledge_categories;
create trigger trg_sync_knowledge_category_code_slug before insert or update of code,slug on public.knowledge_categories for each row execute function private.sync_knowledge_category_code_slug();
notify pgrst,'reload schema';
-- v17.30.51: private document library and authorized retrieval.
create table if not exists public.knowledge_documents (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 title text not null check(length(btrim(title)) between 1 and 180), file_name text not null check(length(file_name) between 1 and 255),
 extension text not null check(extension ~ '^[a-z0-9]{1,16}$'), size_bytes bigint not null check(size_bytes between 1 and 26214400),
 version_id uuid not null default gen_random_uuid(), version_number int not null default 1 check(version_number>0),
 storage_path text generated always as (workspace_id::text||'/'||id::text||'/'||version_id::text||'.'||extension) stored,
 extracted_text text not null default '' check(length(extracted_text)<=150000),
 status text not null default 'draft' check(status in ('draft','published','archived')),
 processing_state text not null default 'needs_text' check(processing_state in ('ready','needs_text')),
 access_rules jsonb not null default '{"mode":"workspace","users":[],"roles":[],"positions":[]}'::jsonb check(access_rules->>'mode' in ('workspace','restricted')),
 uploaded_by uuid not null references auth.users(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 check(processing_state<>'ready' or length(btrim(extracted_text))>0), check(status<>'published' or processing_state='ready'), unique(storage_path)
);
create index if not exists knowledge_documents_workspace_idx on public.knowledge_documents(workspace_id,status,updated_at desc);
alter table public.knowledge_documents enable row level security;
revoke all on public.knowledge_documents from public,anon,authenticated;
grant select,insert,update,delete on public.knowledge_documents to authenticated;
grant all on public.knowledge_documents to service_role;
-- The configured allowlist is authoritative, including custom text/file extensions.
create or replace function private.knowledge_doc_extension(w uuid,e text,n bigint) returns boolean language sql stable security invoker set search_path=pg_catalog,public,pg_temp as $$
 select e ~ '^[a-z0-9]{1,16}$' and e not in ('html','htm','svgz','exe','msi','dll','bat','cmd','com','scr','ps1','vbs','hta','apk','jar','sh') and n between 1 and (case when e in ('jpg','jpeg','png','webp','gif') then 15728640 else 26214400 end) and exists(select 1 from public.workspace_settings s where s.workspace_id=w and s.attachment_extensions ? e);
$$;
revoke all on function private.knowledge_doc_extension(uuid,text,bigint) from public,anon;
grant execute on function private.knowledge_doc_extension(uuid,text,bigint) to authenticated,service_role;
create or replace function private.knowledge_doc_guard() returns trigger language plpgsql security invoker set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if tg_op='UPDATE' then
  if new.workspace_id<>old.workspace_id or new.id<>old.id or new.uploaded_by<>old.uploaded_by or new.created_at<>old.created_at then raise exception 'Identidad del documento inmutable'; end if;
  if new.version_id<>old.version_id then
   if new.version_number<>old.version_number+1 or new.status<>'draft' then raise exception 'La sustitución requiere una nueva versión en borrador'; end if;
  elsif new.version_number<>old.version_number or new.extension<>old.extension or new.file_name<>old.file_name or new.size_bytes<>old.size_bytes then raise exception 'El archivo solo puede cambiar en una nueva versión';end if;
  if new.extracted_text is distinct from old.extracted_text and new.status='published' then raise exception 'Revisa el texto en borrador antes de publicar'; end if;
 end if;
 if tg_op='INSERT' or new.version_id is distinct from old.version_id then
  if not private.knowledge_doc_extension(new.workspace_id,new.extension,new.size_bytes) then raise exception 'Extensión o tamaño no permitido' using errcode='23514'; end if;
 end if;
 new.updated_at:=now(); return new;
end $$;
drop trigger if exists knowledge_doc_guard_v51 on public.knowledge_documents;
create trigger knowledge_doc_guard_v51 before insert or update on public.knowledge_documents for each row execute function private.knowledge_doc_guard();
revoke all on function private.knowledge_doc_guard() from public,anon,authenticated;
drop policy if exists knowledge_doc_read on public.knowledge_documents;
create policy knowledge_doc_read on public.knowledge_documents for select to authenticated using(private.has_workspace_permission(workspace_id,'edit_knowledge') or (status='published' and private.knowledge_audience_v27(workspace_id,access_rules)));
drop policy if exists knowledge_doc_insert on public.knowledge_documents;
create policy knowledge_doc_insert on public.knowledge_documents for insert to authenticated with check(uploaded_by=(select auth.uid()) and private.has_workspace_permission(workspace_id,'edit_knowledge') and status='draft');
drop policy if exists knowledge_doc_update on public.knowledge_documents;
create policy knowledge_doc_update on public.knowledge_documents for update to authenticated using(private.has_workspace_permission(workspace_id,'edit_knowledge')) with check(private.has_workspace_permission(workspace_id,'edit_knowledge'));
drop policy if exists knowledge_doc_delete on public.knowledge_documents;
create policy knowledge_doc_delete on public.knowledge_documents for delete to authenticated using(private.has_workspace_permission(workspace_id,'delete_knowledge') and private.has_workspace_permission(workspace_id,'edit_knowledge'));
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('knowledge-documents','knowledge-documents',false,26214400,array['application/octet-stream']) on conflict(id) do nothing;
create or replace function private.knowledge_doc_path_edit(p text) returns boolean language plpgsql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if p !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}/[0-9a-f-]{36}\.[a-z0-9]{1,16}$' then return false;end if;
 return private.has_workspace_permission(split_part(p,'/',1)::uuid,'edit_knowledge');
exception when invalid_text_representation then return false;
end $$;
revoke all on function private.knowledge_doc_path_edit(text) from public,anon;
grant execute on function private.knowledge_doc_path_edit(text) to authenticated;
drop policy if exists knowledge_doc_storage_read on storage.objects;
create policy knowledge_doc_storage_read on storage.objects for select to authenticated using(bucket_id='knowledge-documents' and (private.knowledge_doc_path_edit(name) or exists(select 1 from public.knowledge_documents d where d.storage_path=name and d.status='published' and private.knowledge_audience_v27(d.workspace_id,d.access_rules))));
drop policy if exists knowledge_doc_storage_upload on storage.objects;
create policy knowledge_doc_storage_upload on storage.objects for insert to authenticated with check(bucket_id='knowledge-documents' and private.knowledge_doc_path_edit(name) and private.knowledge_doc_extension(split_part(name,'/',1)::uuid,split_part(name,'.',2),coalesce((metadata->>'size')::bigint,1)));
drop policy if exists knowledge_doc_storage_delete on storage.objects;
create policy knowledge_doc_storage_delete on storage.objects for delete to authenticated using(bucket_id='knowledge-documents' and private.knowledge_doc_path_edit(name) and not exists(select 1 from public.knowledge_documents d where d.storage_path=name));
-- Only published current versions, with the same audience rules as Knowledge.
create or replace function public.ai_chat_document_context(p_workspace uuid,p_user uuid,p_question text default '') returns jsonb language plpgsql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
declare h text; n int; v jsonb;
begin
 if not exists(select 1 from public.workspace_members m where m.workspace_id=p_workspace and m.user_id=p_user and m.active) then raise exception 'Miembro activo requerido' using errcode='42501';end if;
 with allowed as materialized (
 select d.* from public.knowledge_documents d join public.workspace_members m on m.workspace_id=d.workspace_id and m.user_id=p_user and m.active
 where d.workspace_id=p_workspace and d.status='published' and d.processing_state='ready' and private.member_has_permission(p_workspace,p_user,'view_knowledge') and (d.access_rules->>'mode'='workspace' or (d.access_rules->>'mode'='restricted' and ((d.access_rules->'users') ? m.user_id::text or (d.access_rules->'positions') ? m.job_title_id::text or (d.access_rules->'roles') ? m.role_id::text)))
 ), terms as (select distinct t from regexp_split_to_table(lower(translate(left(coalesce(p_question,''),3000),'áéíóúüñÁÉÍÓÚÜÑ','aeiouunAEIOUUN')),'[^a-z0-9]+') t where length(t)>=3 and t not in ('como','para','que','con','del','las','los','una','por','the','and','what','how','with','this','that','can','are','trobbu')),
 chunks as (select a.id,a.version_id,a.version_number,a.title,a.file_name,a.updated_at,(g-1)/1200+1 part,substring(a.extracted_text from g for 1450) content from allowed a cross join lateral generate_series(1,length(a.extracted_text),1200) g where exists(select 1 from terms)),
 ranked as (select c.*,(select count(*) from terms t where position(t.t in lower(translate(c.content||' '||c.title||' '||c.file_name,'áéíóúüñÁÉÍÓÚÜÑ','aeiouunAEIOUUN')))>0) score from chunks c),
 diversified as (select ranked.*,row_number() over(partition by id order by score desc,updated_at desc,part) source_rank from ranked where score>0), top as (select * from diversified order by (source_rank=1) desc,score desc,updated_at desc,id,part limit 12)
 select (select md5(coalesce(string_agg(id::text||version_id::text||updated_at::text||access_rules::text,'|' order by id),'')) from allowed),(select count(*) from allowed),coalesce((select jsonb_agg(jsonb_build_object('document_id',id,'version_id',version_id,'version',version_number,'title',title,'summary',file_name,'content',content,'part',part,'published_at',updated_at) order by score desc,updated_at desc,id,part) from top),'[]'::jsonb) into h,n,v;
 return jsonb_build_object('hash',h,'count',n,'sources',v);
end $$;
revoke all on function public.ai_chat_document_context(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.ai_chat_document_context(uuid,uuid,text) to service_role;
-- All chat histories are owner-only; source permissions are checked again on reads.
drop policy if exists ai_chat_exclude_quarantined on public.ai_chat_turns;
drop policy if exists ai_chat_own_read on public.ai_chat_turns;
create policy ai_chat_own_read on public.ai_chat_turns for select to authenticated using(not slack_quarantined and not quarantined and user_id=(select auth.uid()) and private.is_workspace_member(workspace_id) and not exists(select 1 from jsonb_array_elements(sources) x where not (case when x ? 'document_id' and x->>'document_id' is not null then exists(select 1 from public.knowledge_documents d where d.id::text=x->>'document_id' and d.version_id::text=x->>'version_id' and d.workspace_id=ai_chat_turns.workspace_id and d.status='published' and d.processing_state='ready' and private.knowledge_audience_v27(d.workspace_id,d.access_rules)) else exists(select 1 from public.knowledge_articles a where a.id::text=x->>'article_id' and a.workspace_id=ai_chat_turns.workspace_id and a.status='published' and private.knowledge_audience_v27(a.workspace_id,a.access_rules)) end)));
notify pgrst,'reload schema';
-- v51 guard: validate the actual original object for authenticated operations.
create or replace function private.knowledge_doc_guard() returns trigger language plpgsql security invoker set search_path=pg_catalog,public,private,pg_temp as $$
declare path text;
begin
 if tg_op='UPDATE' then
  if new.workspace_id<>old.workspace_id or new.id<>old.id or new.uploaded_by<>old.uploaded_by or new.created_at<>old.created_at then raise exception 'Identidad del documento inmutable'; end if;
  if new.version_id<>old.version_id then
   if new.version_number<>old.version_number+1 or new.status<>'draft' then raise exception 'La sustitución requiere una nueva versión en borrador'; end if;
  elsif new.version_number<>old.version_number or new.extension<>old.extension or new.file_name<>old.file_name or new.size_bytes<>old.size_bytes then raise exception 'El archivo solo puede cambiar en una nueva versión';end if;
  if new.extracted_text is distinct from old.extracted_text and new.status='published' then raise exception 'Revisa el texto en borrador antes de publicar'; end if;
  if new.access_rules is distinct from old.access_rules and current_user='authenticated' and not private.is_workspace_superadmin(new.workspace_id,(select auth.uid())) then raise exception 'Solo Superadmin puede cambiar la audiencia' using errcode='42501';end if;
 end if;
 if tg_op='INSERT' or new.version_id is distinct from old.version_id then
  if not private.knowledge_doc_extension(new.workspace_id,new.extension,new.size_bytes) then raise exception 'Extensión o tamaño no permitido' using errcode='23514'; end if;
 end if;
 if current_user='authenticated' then
  path:=new.workspace_id::text||'/'||new.id::text||'/'||new.version_id::text||'.'||new.extension;
  if not exists(select 1 from storage.objects o where o.bucket_id='knowledge-documents' and o.name=path and (o.metadata->>'size')::bigint=new.size_bytes) then raise exception 'Archivo original no disponible o tamaño no coincide';end if;
 end if;
 new.updated_at:=now(); return new;
end $$;
revoke all on function private.knowledge_doc_guard() from public,anon,authenticated;
notify pgrst,'reload schema';

-- Production hotfixes from v17.30.51, retained for reproducible installs.
grant usage on schema private to service_role;
grant execute on function private.member_has_permission(uuid,uuid,text) to service_role;
update storage.buckets d set allowed_mime_types=(select array_agg(distinct mime order by mime) from unnest(coalesce(d.allowed_mime_types,array[]::text[])||coalesce((select allowed_mime_types from storage.buckets where id='jira-evidence'),array[]::text[])||array['application/octet-stream','application/json','application/xml','text/xml','text/markdown','text/x-markdown','application/javascript','text/javascript','text/css','application/typescript','text/typescript','text/tsx','text/jsx','application/sql','text/x-sql','application/yaml','application/x-yaml','text/yaml','text/x-yaml','text/x-python','application/x-python-code','application/rtf','application/pdf']) mime) where d.id='knowledge-documents';
create or replace function private.ai_chat_unique_sources_v51(p_sources jsonb) returns jsonb language sql immutable security invoker set search_path=pg_catalog,pg_temp as $$
 with entries as (
 select value v, ordinality ord, case when nullif(value->>'document_id','') is not null and nullif(value->>'version_id','') is not null then 'document:'||(value->>'document_id')||':'||(value->>'version_id') when nullif(value->>'article_id','') is not null and nullif(value->>'version_id','') is not null then 'article:'||(value->>'article_id')||':'||(value->>'version_id') else 'entry:'||ordinality::text end k from jsonb_array_elements(case when jsonb_typeof(p_sources)='array' then p_sources else '[]'::jsonb end) with ordinality
 ), grouped as (
 select min(ord) first_ord,(array_agg(v order by ord))[1] first_value,count(*) n,jsonb_agg(distinct v->'part') filter(where v->'part' is not null) parts,jsonb_agg(distinct v->'ref') filter(where v->'ref' is not null) refs from entries group by k
 ) select case when jsonb_typeof(p_sources) is distinct from 'array' then p_sources else coalesce(jsonb_agg(case when n>1 then first_value||jsonb_build_object('parts',coalesce(parts,'[]'::jsonb),'refs',coalesce(refs,'[]'::jsonb)) else first_value end order by first_ord),'[]'::jsonb) end from grouped;
$$;
revoke all on function private.ai_chat_unique_sources_v51(jsonb) from public,anon,authenticated;
grant execute on function private.ai_chat_unique_sources_v51(jsonb) to service_role;
create or replace function private.ai_chat_unique_sources_trigger_v51() returns trigger language plpgsql security invoker set search_path=pg_catalog,private,pg_temp as $$ begin new.sources:=private.ai_chat_unique_sources_v51(new.sources);return new;end $$;
revoke all on function private.ai_chat_unique_sources_trigger_v51() from public,anon,authenticated;
drop trigger if exists trg_ai_chat_unique_sources_v51 on public.ai_chat_turns;
create trigger trg_ai_chat_unique_sources_v51 before insert or update of sources on public.ai_chat_turns for each row execute function private.ai_chat_unique_sources_trigger_v51();
update public.ai_chat_turns set sources=private.ai_chat_unique_sources_v51(sources) where sources is distinct from private.ai_chat_unique_sources_v51(sources);
notify pgrst,'reload schema';

commit;


-- v17.30.56: stable Word SOP collection numbers (workspace + category).
begin;
-- Keep backfill and trigger installation atomic with respect to article/version writes.
lock table public.knowledge_articles, public.knowledge_article_versions in share row exclusive mode;
create table if not exists private.knowledge_sop_counters (
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  category_id uuid not null references public.knowledge_categories(id) on delete cascade,
  last_number bigint not null default 0 check(last_number >= 0),
  primary key(workspace_id, category_id)
);
alter table private.knowledge_sop_counters enable row level security;
revoke all on table private.knowledge_sop_counters from public,anon,authenticated,service_role;
create index if not exists knowledge_sop_counters_category_idx on private.knowledge_sop_counters(category_id);

create table if not exists public.knowledge_sop_numbers (
  article_id uuid not null references public.knowledge_articles(id) on delete cascade,
  category_id uuid not null references public.knowledge_categories(id) on delete cascade,
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  collection_number bigint not null check(collection_number > 0),
  primary key(article_id,category_id),
  unique(workspace_id,category_id,collection_number)
);
create index if not exists knowledge_sop_numbers_category_idx on public.knowledge_sop_numbers(category_id);
alter table public.knowledge_sop_numbers enable row level security;
revoke all on table public.knowledge_sop_numbers from public,anon,authenticated,service_role;
grant select on table public.knowledge_sop_numbers to authenticated,service_role;
drop policy if exists knowledge_sop_numbers_select on public.knowledge_sop_numbers;
-- Existing article and version RLS remain the source of authority.
create policy knowledge_sop_numbers_select on public.knowledge_sop_numbers for select to authenticated using (
  (select auth.uid()) is not null and (
    exists(select 1 from public.knowledge_articles a
           where a.id=knowledge_sop_numbers.article_id and a.workspace_id=knowledge_sop_numbers.workspace_id and a.category_id=knowledge_sop_numbers.category_id)
    or exists(select 1 from public.knowledge_article_versions v
              where v.article_id=knowledge_sop_numbers.article_id and v.workspace_id=knowledge_sop_numbers.workspace_id and v.category_id=knowledge_sop_numbers.category_id)
  )
);

-- Privileged internal allocator, not a client RPC. The counter row serializes
-- reservations within a collection; deleted articles never recycle their numbers.
create or replace function private.reserve_knowledge_sop_number(p_workspace uuid,p_category uuid,p_article uuid)
returns void language plpgsql security invoker set search_path=pg_catalog,pg_temp as $$
declare n bigint;
begin
  if p_workspace is null or p_category is null or p_article is null then return; end if;
  if not exists(select 1 from public.knowledge_articles a where a.id=p_article and a.workspace_id=p_workspace)
    or not exists(select 1 from public.knowledge_categories c where c.id=p_category and c.workspace_id=p_workspace) then return; end if;
  if exists(select 1 from public.knowledge_sop_numbers s where s.article_id=p_article and s.category_id=p_category) then return; end if;
  insert into private.knowledge_sop_counters(workspace_id,category_id,last_number)
    values(p_workspace,p_category,0) on conflict(workspace_id,category_id) do nothing;
  perform 1 from private.knowledge_sop_counters c where c.workspace_id=p_workspace and c.category_id=p_category for update;
  if exists(select 1 from public.knowledge_sop_numbers s where s.article_id=p_article and s.category_id=p_category) then return; end if;
  update private.knowledge_sop_counters c set last_number=c.last_number+1
    where c.workspace_id=p_workspace and c.category_id=p_category returning last_number into n;
  insert into public.knowledge_sop_numbers(article_id,category_id,workspace_id,collection_number)
    values(p_article,p_category,p_workspace,n);
end $$;
revoke all on function private.reserve_knowledge_sop_number(uuid,uuid,uuid) from public,anon,authenticated,service_role;

-- Trigger function is inaccessible to clients; it only reserves for valid rows
-- already accepted by the article/version authorization and constraints.
create or replace function private.knowledge_sop_number_from_row()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_table_schema='public' and tg_table_name='knowledge_articles' then
    perform private.reserve_knowledge_sop_number(new.workspace_id,new.category_id,new.id);
  elsif tg_table_schema='public' and tg_table_name='knowledge_article_versions' then
    perform private.reserve_knowledge_sop_number(new.workspace_id,new.category_id,new.article_id);
  end if;
  return new;
end $$;
revoke all on function private.knowledge_sop_number_from_row() from public,anon,authenticated,service_role;
drop trigger if exists trg_knowledge_sop_number_article on public.knowledge_articles;
create trigger trg_knowledge_sop_number_article after insert or update of category_id on public.knowledge_articles
  for each row execute function private.knowledge_sop_number_from_row();
drop trigger if exists trg_knowledge_sop_number_version on public.knowledge_article_versions;
create trigger trg_knowledge_sop_number_version after insert or update of category_id on public.knowledge_article_versions
  for each row execute function private.knowledge_sop_number_from_row();

-- Historical versions get their own category association, but all revisions of
-- an article within the same category use the same immutable reservation.
do $$
declare r record;
begin
  for r in
    select workspace_id,category_id,article_id,min(created_at) as first_seen
    from (
      select workspace_id,category_id,id as article_id,created_at from public.knowledge_articles
      union all
      select workspace_id,category_id,article_id,created_at from public.knowledge_article_versions
    ) x where category_id is not null
    group by workspace_id,category_id,article_id
    order by workspace_id,category_id,min(created_at),article_id
  loop
    perform private.reserve_knowledge_sop_number(r.workspace_id,r.category_id,r.article_id);
  end loop;
end $$;
notify pgrst,'reload schema';
commit;


-- v17.30.58 — emoji, sticker and GIF comment reactions. No changes to existing comment rows.

create unique index if not exists ticket_comments_thread_scope_uidx on public.ticket_comments(id,ticket_id);
create table if not exists public.ticket_comment_reactions (
    comment_id uuid not null,
    parent_id uuid not null,
    user_id uuid not null references auth.users(id) on delete cascade,
    kind text not null,
    reaction_key text not null,
    created_at timestamptz not null default now(),
    primary key(comment_id,user_id,kind,reaction_key),
    foreign key(comment_id,parent_id) references public.ticket_comments(id,ticket_id) on delete cascade,
    constraint ticket_comment_reactions_catalog_check check (
        (kind='emoji' and reaction_key in ('👍','❤️','😂','🎉','👀','✅','🙌','🔥','👏','🙏','💯','🚀','👎','🤝','💪','🤔','✋','🫶','👌','✌️','🤞','🤙','🙋','👋','😀','😃','😄','😁','😆','😅','🤣','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😋','😜','🤪','🤗','🤭','🤫','🫡','😎','🤓','🧐','😐','😑','🙄','😬','😮','😯','😲','😳','🥺','😢','😭','😤','😡','😴','🤯','😱','🥳','🤖','💙','💚','💛','💜','🧡','🩷','⭐','🌟','✨','💥','⚡','❌','⚠️','❗','❓','‼️','🔴','🟡','🟢','🔵','💡','📌','📍','🎯','🏆','📝','📋','📎','📂','🔍','🔧','🛠️','🐛','💻','📱','📊','📈','🧪','🔒','🔓','🔔','⏳','⏰','📅','🗓️','☕','🍕','🍰','🌴','🏖️','🌞','🌈','🎁','🎈','🎊','🐾','🐶','🐱','🇲🇽')) or
        (kind in ('sticker','gif') and reaction_key in ('done','thanks','great','go','review','clap','coffee','idea'))
    )
);
create index if not exists ticket_comment_reactions_parent_idx on public.ticket_comment_reactions(parent_id,comment_id);
create index if not exists ticket_comment_reactions_user_idx on public.ticket_comment_reactions(user_id);
alter table public.ticket_comment_reactions enable row level security;
revoke all on public.ticket_comment_reactions from public,anon,authenticated;
grant select,insert,delete on public.ticket_comment_reactions to authenticated;
drop policy if exists ticket_comment_reactions_select on public.ticket_comment_reactions;
create policy ticket_comment_reactions_select on public.ticket_comment_reactions for select to authenticated using (exists (select 1 from public.ticket_comments c where c.id=ticket_comment_reactions.comment_id and c.ticket_id=ticket_comment_reactions.parent_id));
drop policy if exists ticket_comment_reactions_insert on public.ticket_comment_reactions;
create policy ticket_comment_reactions_insert on public.ticket_comment_reactions for insert to authenticated with check (user_id=(select auth.uid()) and exists (select 1 from public.ticket_comments c join public.tickets p on p.id=c.ticket_id where c.id=ticket_comment_reactions.comment_id and c.ticket_id=ticket_comment_reactions.parent_id and ((private.has_workspace_permission(p.workspace_id,'edit_tickets') and private.has_product_access(p.workspace_id,p.product_id)) or private.is_ticket_mentioned(p.id))));
drop policy if exists ticket_comment_reactions_delete on public.ticket_comment_reactions;
create policy ticket_comment_reactions_delete on public.ticket_comment_reactions for delete to authenticated using (user_id=(select auth.uid()) and exists (select 1 from public.ticket_comments c where c.id=ticket_comment_reactions.comment_id and c.ticket_id=ticket_comment_reactions.parent_id));


create unique index if not exists sprint_comments_thread_scope_uidx on public.sprint_comments(id,sprint_id);
create table if not exists public.sprint_comment_reactions (
    comment_id uuid not null,
    parent_id uuid not null,
    user_id uuid not null references auth.users(id) on delete cascade,
    kind text not null,
    reaction_key text not null,
    created_at timestamptz not null default now(),
    primary key(comment_id,user_id,kind,reaction_key),
    foreign key(comment_id,parent_id) references public.sprint_comments(id,sprint_id) on delete cascade,
    constraint sprint_comment_reactions_catalog_check check (
        (kind='emoji' and reaction_key in ('👍','❤️','😂','🎉','👀','✅','🙌','🔥','👏','🙏','💯','🚀','👎','🤝','💪','🤔','✋','🫶','👌','✌️','🤞','🤙','🙋','👋','😀','😃','😄','😁','😆','😅','🤣','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😋','😜','🤪','🤗','🤭','🤫','🫡','😎','🤓','🧐','😐','😑','🙄','😬','😮','😯','😲','😳','🥺','😢','😭','😤','😡','😴','🤯','😱','🥳','🤖','💙','💚','💛','💜','🧡','🩷','⭐','🌟','✨','💥','⚡','❌','⚠️','❗','❓','‼️','🔴','🟡','🟢','🔵','💡','📌','📍','🎯','🏆','📝','📋','📎','📂','🔍','🔧','🛠️','🐛','💻','📱','📊','📈','🧪','🔒','🔓','🔔','⏳','⏰','📅','🗓️','☕','🍕','🍰','🌴','🏖️','🌞','🌈','🎁','🎈','🎊','🐾','🐶','🐱','🇲🇽')) or
        (kind in ('sticker','gif') and reaction_key in ('done','thanks','great','go','review','clap','coffee','idea'))
    )
);
create index if not exists sprint_comment_reactions_parent_idx on public.sprint_comment_reactions(parent_id,comment_id);
create index if not exists sprint_comment_reactions_user_idx on public.sprint_comment_reactions(user_id);
alter table public.sprint_comment_reactions enable row level security;
revoke all on public.sprint_comment_reactions from public,anon,authenticated;
grant select,insert,delete on public.sprint_comment_reactions to authenticated;
drop policy if exists sprint_comment_reactions_select on public.sprint_comment_reactions;
create policy sprint_comment_reactions_select on public.sprint_comment_reactions for select to authenticated using (exists (select 1 from public.sprint_comments c where c.id=sprint_comment_reactions.comment_id and c.sprint_id=sprint_comment_reactions.parent_id));
drop policy if exists sprint_comment_reactions_insert on public.sprint_comment_reactions;
create policy sprint_comment_reactions_insert on public.sprint_comment_reactions for insert to authenticated with check (user_id=(select auth.uid()) and exists (select 1 from public.sprint_comments c join public.sprints p on p.id=c.sprint_id where c.id=sprint_comment_reactions.comment_id and c.sprint_id=sprint_comment_reactions.parent_id and (private.has_workspace_permission(p.workspace_id,'edit_tickets'))));
drop policy if exists sprint_comment_reactions_delete on public.sprint_comment_reactions;
create policy sprint_comment_reactions_delete on public.sprint_comment_reactions for delete to authenticated using (user_id=(select auth.uid()) and exists (select 1 from public.sprint_comments c where c.id=sprint_comment_reactions.comment_id and c.sprint_id=sprint_comment_reactions.parent_id));


create unique index if not exists helpdesk_comments_thread_scope_uidx on public.helpdesk_comments(id,helpdesk_ticket_id);
create table if not exists public.helpdesk_comment_reactions (
    comment_id uuid not null,
    parent_id uuid not null,
    user_id uuid not null references auth.users(id) on delete cascade,
    kind text not null,
    reaction_key text not null,
    created_at timestamptz not null default now(),
    primary key(comment_id,user_id,kind,reaction_key),
    foreign key(comment_id,parent_id) references public.helpdesk_comments(id,helpdesk_ticket_id) on delete cascade,
    constraint helpdesk_comment_reactions_catalog_check check (
        (kind='emoji' and reaction_key in ('👍','❤️','😂','🎉','👀','✅','🙌','🔥','👏','🙏','💯','🚀','👎','🤝','💪','🤔','✋','🫶','👌','✌️','🤞','🤙','🙋','👋','😀','😃','😄','😁','😆','😅','🤣','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😋','😜','🤪','🤗','🤭','🤫','🫡','😎','🤓','🧐','😐','😑','🙄','😬','😮','😯','😲','😳','🥺','😢','😭','😤','😡','😴','🤯','😱','🥳','🤖','💙','💚','💛','💜','🧡','🩷','⭐','🌟','✨','💥','⚡','❌','⚠️','❗','❓','‼️','🔴','🟡','🟢','🔵','💡','📌','📍','🎯','🏆','📝','📋','📎','📂','🔍','🔧','🛠️','🐛','💻','📱','📊','📈','🧪','🔒','🔓','🔔','⏳','⏰','📅','🗓️','☕','🍕','🍰','🌴','🏖️','🌞','🌈','🎁','🎈','🎊','🐾','🐶','🐱','🇲🇽')) or
        (kind in ('sticker','gif') and reaction_key in ('done','thanks','great','go','review','clap','coffee','idea'))
    )
);
create index if not exists helpdesk_comment_reactions_parent_idx on public.helpdesk_comment_reactions(parent_id,comment_id);
create index if not exists helpdesk_comment_reactions_user_idx on public.helpdesk_comment_reactions(user_id);
alter table public.helpdesk_comment_reactions enable row level security;
revoke all on public.helpdesk_comment_reactions from public,anon,authenticated;
grant select,insert,delete on public.helpdesk_comment_reactions to authenticated;
drop policy if exists helpdesk_comment_reactions_select on public.helpdesk_comment_reactions;
create policy helpdesk_comment_reactions_select on public.helpdesk_comment_reactions for select to authenticated using (exists (select 1 from public.helpdesk_comments c where c.id=helpdesk_comment_reactions.comment_id and c.helpdesk_ticket_id=helpdesk_comment_reactions.parent_id));
drop policy if exists helpdesk_comment_reactions_insert on public.helpdesk_comment_reactions;
create policy helpdesk_comment_reactions_insert on public.helpdesk_comment_reactions for insert to authenticated with check (user_id=(select auth.uid()) and exists (select 1 from public.helpdesk_comments c join public.helpdesk_tickets p on p.id=c.helpdesk_ticket_id where c.id=helpdesk_comment_reactions.comment_id and c.helpdesk_ticket_id=helpdesk_comment_reactions.parent_id and (private.is_workspace_member(p.workspace_id) and (private.has_workspace_permission(p.workspace_id,'manage_helpdesk') or p.requester_user_id=(select auth.uid()) or p.assigned_to=(select auth.uid()) or private.is_helpdesk_mentioned(p.id)))));
drop policy if exists helpdesk_comment_reactions_delete on public.helpdesk_comment_reactions;
create policy helpdesk_comment_reactions_delete on public.helpdesk_comment_reactions for delete to authenticated using (user_id=(select auth.uid()) and exists (select 1 from public.helpdesk_comments c where c.id=helpdesk_comment_reactions.comment_id and c.helpdesk_ticket_id=helpdesk_comment_reactions.parent_id));

notify pgrst,'reload schema';
create index if not exists ticket_comment_reactions_fk_idx on public.ticket_comment_reactions(comment_id,parent_id);
create index if not exists sprint_comment_reactions_fk_idx on public.sprint_comment_reactions(comment_id,parent_id);
create index if not exists helpdesk_comment_reactions_fk_idx on public.helpdesk_comment_reactions(comment_id,parent_id);


-- v17.30.59 — external GIPHY IDs only; local catalog and existing RLS remain unchanged.
alter table public.ticket_comment_reactions drop constraint if exists ticket_comment_reactions_catalog_check;
alter table public.ticket_comment_reactions add constraint ticket_comment_reactions_catalog_check check (
    (kind='emoji' and reaction_key in ('👍','❤️','😂','🎉','👀','✅','🙌','🔥','👏','🙏','💯','🚀','👎','🤝','💪','🤔','✋','🫶','👌','✌️','🤞','🤙','🙋','👋','😀','😃','😄','😁','😆','😅','🤣','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😋','😜','🤪','🤗','🤭','🤫','🫡','😎','🤓','🧐','😐','😑','🙄','😬','😮','😯','😲','😳','🥺','😢','😭','😤','😡','😴','🤯','😱','🥳','🤖','💙','💚','💛','💜','🧡','🩷','⭐','🌟','✨','💥','⚡','❌','⚠️','❗','❓','‼️','🔴','🟡','🟢','🔵','💡','📌','📍','🎯','🏆','📝','📋','📎','📂','🔍','🔧','🛠️','🐛','💻','📱','📊','📈','🧪','🔒','🔓','🔔','⏳','⏰','📅','🗓️','☕','🍕','🍰','🌴','🏖️','🌞','🌈','🎁','🎈','🎊','🐾','🐶','🐱','🇲🇽')) or
        (kind in ('sticker','gif') and reaction_key in ('done','thanks','great','go','review','clap','coffee','idea')) or
    (kind in ('giphy-gif','giphy-sticker') and reaction_key ~ '^[A-Za-z0-9_-]{1,80}$')
);
alter table public.sprint_comment_reactions drop constraint if exists sprint_comment_reactions_catalog_check;
alter table public.sprint_comment_reactions add constraint sprint_comment_reactions_catalog_check check (
    (kind='emoji' and reaction_key in ('👍','❤️','😂','🎉','👀','✅','🙌','🔥','👏','🙏','💯','🚀','👎','🤝','💪','🤔','✋','🫶','👌','✌️','🤞','🤙','🙋','👋','😀','😃','😄','😁','😆','😅','🤣','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😋','😜','🤪','🤗','🤭','🤫','🫡','😎','🤓','🧐','😐','😑','🙄','😬','😮','😯','😲','😳','🥺','😢','😭','😤','😡','😴','🤯','😱','🥳','🤖','💙','💚','💛','💜','🧡','🩷','⭐','🌟','✨','💥','⚡','❌','⚠️','❗','❓','‼️','🔴','🟡','🟢','🔵','💡','📌','📍','🎯','🏆','📝','📋','📎','📂','🔍','🔧','🛠️','🐛','💻','📱','📊','📈','🧪','🔒','🔓','🔔','⏳','⏰','📅','🗓️','☕','🍕','🍰','🌴','🏖️','🌞','🌈','🎁','🎈','🎊','🐾','🐶','🐱','🇲🇽')) or
        (kind in ('sticker','gif') and reaction_key in ('done','thanks','great','go','review','clap','coffee','idea')) or
    (kind in ('giphy-gif','giphy-sticker') and reaction_key ~ '^[A-Za-z0-9_-]{1,80}$')
);
alter table public.helpdesk_comment_reactions drop constraint if exists helpdesk_comment_reactions_catalog_check;
alter table public.helpdesk_comment_reactions add constraint helpdesk_comment_reactions_catalog_check check (
    (kind='emoji' and reaction_key in ('👍','❤️','😂','🎉','👀','✅','🙌','🔥','👏','🙏','💯','🚀','👎','🤝','💪','🤔','✋','🫶','👌','✌️','🤞','🤙','🙋','👋','😀','😃','😄','😁','😆','😅','🤣','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😋','😜','🤪','🤗','🤭','🤫','🫡','😎','🤓','🧐','😐','😑','🙄','😬','😮','😯','😲','😳','🥺','😢','😭','😤','😡','😴','🤯','😱','🥳','🤖','💙','💚','💛','💜','🧡','🩷','⭐','🌟','✨','💥','⚡','❌','⚠️','❗','❓','‼️','🔴','🟡','🟢','🔵','💡','📌','📍','🎯','🏆','📝','📋','📎','📂','🔍','🔧','🛠️','🐛','💻','📱','📊','📈','🧪','🔒','🔓','🔔','⏳','⏰','📅','🗓️','☕','🍕','🍰','🌴','🏖️','🌞','🌈','🎁','🎈','🎊','🐾','🐶','🐱','🇲🇽')) or
        (kind in ('sticker','gif') and reaction_key in ('done','thanks','great','go','review','clap','coffee','idea')) or
    (kind in ('giphy-gif','giphy-sticker') and reaction_key ~ '^[A-Za-z0-9_-]{1,80}$')
);
notify pgrst,'reload schema';


-- v17.30.60 — compact reactions, Unicode 17 emoji and notification delivery.
alter table public.ticket_comment_reactions drop constraint if exists ticket_comment_reactions_catalog_check;
alter table public.ticket_comment_reactions add constraint ticket_comment_reactions_catalog_check CHECK ((((kind = 'emoji'::text) AND (reaction_key = ANY (ARRAY['👍'::text, '❤️'::text, '😂'::text, '🎉'::text, '👀'::text, '✅'::text, '🙌'::text, '🔥'::text, '👏'::text, '🙏'::text, '💯'::text, '🚀'::text, '👎'::text, '🤝'::text, '💪'::text, '🤔'::text, '✋'::text, '🫶'::text, '👌'::text, '✌️'::text, '🤞'::text, '🤙'::text, '🙋'::text, '👋'::text, '😀'::text, '😃'::text, '😄'::text, '😁'::text, '😆'::text, '😅'::text, '🤣'::text, '🙂'::text, '🙃'::text, '😉'::text, '😊'::text, '😇'::text, '🥰'::text, '😍'::text, '🤩'::text, '😘'::text, '😋'::text, '😜'::text, '🤪'::text, '🤗'::text, '🤭'::text, '🤫'::text, '🫡'::text, '😎'::text, '🤓'::text, '🧐'::text, '😐'::text, '😑'::text, '🙄'::text, '😬'::text, '😮'::text, '😯'::text, '😲'::text, '😳'::text, '🥺'::text, '😢'::text, '😭'::text, '😤'::text, '😡'::text, '😴'::text, '🤯'::text, '😱'::text, '🥳'::text, '🤖'::text, '💙'::text, '💚'::text, '💛'::text, '💜'::text, '🧡'::text, '🩷'::text, '⭐'::text, '🌟'::text, '✨'::text, '💥'::text, '⚡'::text, '❌'::text, '⚠️'::text, '❗'::text, '❓'::text, '‼️'::text, '🔴'::text, '🟡'::text, '🟢'::text, '🔵'::text, '💡'::text, '📌'::text, '📍'::text, '🎯'::text, '🏆'::text, '📝'::text, '📋'::text, '📎'::text, '📂'::text, '🔍'::text, '🔧'::text, '🛠️'::text, '🐛'::text, '💻'::text, '📱'::text, '📊'::text, '📈'::text, '🧪'::text, '🔒'::text, '🔓'::text, '🔔'::text, '⏳'::text, '⏰'::text, '📅'::text, '🗓️'::text, '☕'::text, '🍕'::text, '🍰'::text, '🌴'::text, '🏖️'::text, '🌞'::text, '🌈'::text, '🎁'::text, '🎈'::text, '🎊'::text, '🐾'::text, '🐶'::text, '🐱'::text, '🇲🇽'::text, '🫪'::text]))) OR ((kind = ANY (ARRAY['sticker'::text, 'gif'::text])) AND (reaction_key = ANY (ARRAY['done'::text, 'thanks'::text, 'great'::text, 'go'::text, 'review'::text, 'clap'::text, 'coffee'::text, 'idea'::text]))) OR ((kind = ANY (ARRAY['giphy-gif'::text, 'giphy-sticker'::text])) AND (reaction_key ~ '^[A-Za-z0-9_-]{1,80}$'::text))));
alter table public.sprint_comment_reactions drop constraint if exists sprint_comment_reactions_catalog_check;
alter table public.sprint_comment_reactions add constraint sprint_comment_reactions_catalog_check CHECK ((((kind = 'emoji'::text) AND (reaction_key = ANY (ARRAY['👍'::text, '❤️'::text, '😂'::text, '🎉'::text, '👀'::text, '✅'::text, '🙌'::text, '🔥'::text, '👏'::text, '🙏'::text, '💯'::text, '🚀'::text, '👎'::text, '🤝'::text, '💪'::text, '🤔'::text, '✋'::text, '🫶'::text, '👌'::text, '✌️'::text, '🤞'::text, '🤙'::text, '🙋'::text, '👋'::text, '😀'::text, '😃'::text, '😄'::text, '😁'::text, '😆'::text, '😅'::text, '🤣'::text, '🙂'::text, '🙃'::text, '😉'::text, '😊'::text, '😇'::text, '🥰'::text, '😍'::text, '🤩'::text, '😘'::text, '😋'::text, '😜'::text, '🤪'::text, '🤗'::text, '🤭'::text, '🤫'::text, '🫡'::text, '😎'::text, '🤓'::text, '🧐'::text, '😐'::text, '😑'::text, '🙄'::text, '😬'::text, '😮'::text, '😯'::text, '😲'::text, '😳'::text, '🥺'::text, '😢'::text, '😭'::text, '😤'::text, '😡'::text, '😴'::text, '🤯'::text, '😱'::text, '🥳'::text, '🤖'::text, '💙'::text, '💚'::text, '💛'::text, '💜'::text, '🧡'::text, '🩷'::text, '⭐'::text, '🌟'::text, '✨'::text, '💥'::text, '⚡'::text, '❌'::text, '⚠️'::text, '❗'::text, '❓'::text, '‼️'::text, '🔴'::text, '🟡'::text, '🟢'::text, '🔵'::text, '💡'::text, '📌'::text, '📍'::text, '🎯'::text, '🏆'::text, '📝'::text, '📋'::text, '📎'::text, '📂'::text, '🔍'::text, '🔧'::text, '🛠️'::text, '🐛'::text, '💻'::text, '📱'::text, '📊'::text, '📈'::text, '🧪'::text, '🔒'::text, '🔓'::text, '🔔'::text, '⏳'::text, '⏰'::text, '📅'::text, '🗓️'::text, '☕'::text, '🍕'::text, '🍰'::text, '🌴'::text, '🏖️'::text, '🌞'::text, '🌈'::text, '🎁'::text, '🎈'::text, '🎊'::text, '🐾'::text, '🐶'::text, '🐱'::text, '🇲🇽'::text, '🫪'::text]))) OR ((kind = ANY (ARRAY['sticker'::text, 'gif'::text])) AND (reaction_key = ANY (ARRAY['done'::text, 'thanks'::text, 'great'::text, 'go'::text, 'review'::text, 'clap'::text, 'coffee'::text, 'idea'::text]))) OR ((kind = ANY (ARRAY['giphy-gif'::text, 'giphy-sticker'::text])) AND (reaction_key ~ '^[A-Za-z0-9_-]{1,80}$'::text))));
alter table public.helpdesk_comment_reactions drop constraint if exists helpdesk_comment_reactions_catalog_check;
alter table public.helpdesk_comment_reactions add constraint helpdesk_comment_reactions_catalog_check CHECK ((((kind = 'emoji'::text) AND (reaction_key = ANY (ARRAY['👍'::text, '❤️'::text, '😂'::text, '🎉'::text, '👀'::text, '✅'::text, '🙌'::text, '🔥'::text, '👏'::text, '🙏'::text, '💯'::text, '🚀'::text, '👎'::text, '🤝'::text, '💪'::text, '🤔'::text, '✋'::text, '🫶'::text, '👌'::text, '✌️'::text, '🤞'::text, '🤙'::text, '🙋'::text, '👋'::text, '😀'::text, '😃'::text, '😄'::text, '😁'::text, '😆'::text, '😅'::text, '🤣'::text, '🙂'::text, '🙃'::text, '😉'::text, '😊'::text, '😇'::text, '🥰'::text, '😍'::text, '🤩'::text, '😘'::text, '😋'::text, '😜'::text, '🤪'::text, '🤗'::text, '🤭'::text, '🤫'::text, '🫡'::text, '😎'::text, '🤓'::text, '🧐'::text, '😐'::text, '😑'::text, '🙄'::text, '😬'::text, '😮'::text, '😯'::text, '😲'::text, '😳'::text, '🥺'::text, '😢'::text, '😭'::text, '😤'::text, '😡'::text, '😴'::text, '🤯'::text, '😱'::text, '🥳'::text, '🤖'::text, '💙'::text, '💚'::text, '💛'::text, '💜'::text, '🧡'::text, '🩷'::text, '⭐'::text, '🌟'::text, '✨'::text, '💥'::text, '⚡'::text, '❌'::text, '⚠️'::text, '❗'::text, '❓'::text, '‼️'::text, '🔴'::text, '🟡'::text, '🟢'::text, '🔵'::text, '💡'::text, '📌'::text, '📍'::text, '🎯'::text, '🏆'::text, '📝'::text, '📋'::text, '📎'::text, '📂'::text, '🔍'::text, '🔧'::text, '🛠️'::text, '🐛'::text, '💻'::text, '📱'::text, '📊'::text, '📈'::text, '🧪'::text, '🔒'::text, '🔓'::text, '🔔'::text, '⏳'::text, '⏰'::text, '📅'::text, '🗓️'::text, '☕'::text, '🍕'::text, '🍰'::text, '🌴'::text, '🏖️'::text, '🌞'::text, '🌈'::text, '🎁'::text, '🎈'::text, '🎊'::text, '🐾'::text, '🐶'::text, '🐱'::text, '🇲🇽'::text, '🫪'::text]))) OR ((kind = ANY (ARRAY['sticker'::text, 'gif'::text])) AND (reaction_key = ANY (ARRAY['done'::text, 'thanks'::text, 'great'::text, 'go'::text, 'review'::text, 'clap'::text, 'coffee'::text, 'idea'::text]))) OR ((kind = ANY (ARRAY['giphy-gif'::text, 'giphy-sticker'::text])) AND (reaction_key ~ '^[A-Za-z0-9_-]{1,80}$'::text))));
CREATE OR REPLACE FUNCTION private.notify_helpdesk_comment_created()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_req public.helpdesk_tickets%rowtype;
  v_user uuid;
  v_parent_author uuid;
  v_email_user uuid;
  v_direction text;
  v_author_name text;
  v_author_email text;
begin
  select * into v_req
  from public.helpdesk_tickets
  where id=new.helpdesk_ticket_id;

  if not found then return new; end if;

  select coalesce(nullif(new.author_name,''),p.full_name,'Usuario'),
         coalesce(nullif(new.author_email,''),p.email)
  into v_author_name,v_author_email
  from public.profiles p
  where p.id=new.author_id;

  v_author_name:=coalesce(v_author_name,nullif(new.author_name,''),'Usuario');
  v_author_email:=coalesce(v_author_email,nullif(new.author_email,''));

  if new.author_id is not distinct from v_req.requester_user_id then
    v_direction:='requester_to_team';
    v_email_user:=v_req.assigned_to;

    if v_email_user is null then
      select wm.user_id
      into v_email_user
      from public.workspace_members wm
      where wm.workspace_id=v_req.workspace_id
        and wm.active=true
        and private.member_has_permission(v_req.workspace_id,wm.user_id,'manage_helpdesk')
        and wm.user_id is distinct from new.author_id
      order by wm.joined_at nulls last,wm.user_id
      limit 1;
    end if;
  else
    v_direction:='team_to_requester';
    v_email_user:=v_req.requester_user_id;
  end if;

  select author_id into v_parent_author from public.helpdesk_comments where id=new.parent_comment_id and helpdesk_ticket_id=new.helpdesk_ticket_id;
  for v_user in
    select distinct x.user_id
    from (
      select v_req.requester_user_id user_id
      union
      select v_req.assigned_to
      union
      select v_parent_author
      union
      select wm.user_id
      from public.workspace_members wm
      where wm.workspace_id=v_req.workspace_id
        and wm.active=true
        and private.member_has_permission(v_req.workspace_id,wm.user_id,'manage_helpdesk')
    ) x
    where x.user_id is not null
      and x.user_id is distinct from new.author_id
  loop
    perform private.emit_notification(
      v_req.workspace_id,
      v_user,
      'helpdesk_comment',
      'helpdesk',
      v_req.ticket_key||(case when new.parent_comment_id is null then ' · nuevo comentario' when v_user=v_parent_author then ' · respondieron a tu comentario' else ' · nueva respuesta' end),
      left(coalesce(new.body,'Nuevo comentario'),180),
      jsonb_build_object(
        'entity_type','helpdesk',
        'entity_id',v_req.id,
        'helpdesk_key',v_req.ticket_key,
        'subject',v_req.subject,
        'action',case when new.parent_comment_id is null then 'comment' else 'reply' end,'parent_comment_id',new.parent_comment_id,'direct_reply',coalesce(v_user=v_parent_author,false),
        'comment_id',new.id,
        'comment_preview',left(coalesce(new.body,''),360),
        'comment_direction',v_direction,
        'comment_author_name',v_author_name,
        'comment_author_email',v_author_email,
        'requester_user_id',v_req.requester_user_id,
        'assigned_to',v_req.assigned_to
      ),
      new.author_id,
      null,
      v_req.id,
      'helpdesk:'||v_req.id||':comment:'||new.id||':'||v_user,
      v_user is not distinct from v_email_user
    );
  end loop;

  return new;
end
$function$;
CREATE OR REPLACE FUNCTION private.notify_sprint_comment_created()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_sprint public.sprints%rowtype;v_user uuid; v_parent_author uuid;
begin
  select * into v_sprint from public.sprints where id=new.sprint_id;if not found then return new;end if;
  select author_id into v_parent_author from public.sprint_comments where id=new.parent_comment_id and sprint_id=new.sprint_id;
  for v_user in
    select distinct x.uid from (
      select wm.user_id uid from public.workspace_members wm where wm.workspace_id=v_sprint.workspace_id and wm.active=true and private.member_has_permission(v_sprint.workspace_id,wm.user_id,'manage_sprints')
      union select t.reporter_id from public.tickets t where t.sprint_id=v_sprint.id
      union select t.dev_owner_id from public.tickets t where t.sprint_id=v_sprint.id
      union select t.qa_owner_id from public.tickets t where t.sprint_id=v_sprint.id
      union select v_parent_author
    ) x where x.uid is not null and x.uid is distinct from new.author_id
  loop
    perform private.emit_notification(v_sprint.workspace_id,v_user,'sprint_comment','sprints',v_sprint.name||(case when new.parent_comment_id is null then ' · nuevo comentario' when v_user=v_parent_author then ' · respondieron a tu comentario' else ' · nueva respuesta' end),left(coalesce(new.body,'Nuevo comentario'),180),
      jsonb_build_object('entity_type','sprint','entity_id',v_sprint.id,'sprint_name',v_sprint.name,'action',case when new.parent_comment_id is null then 'comment' else 'reply' end,'parent_comment_id',new.parent_comment_id,'direct_reply',coalesce(v_user=v_parent_author,false),'comment_id',new.id,'comment_preview',left(coalesce(new.body,''),180)),new.author_id,null,null,'sprint:'||v_sprint.id||':comment:'||new.id||':'||v_user,true);
  end loop;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION private.notify_ticket_comment_created()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_ticket public.tickets%rowtype; v_user uuid; v_parent_author uuid;
begin
  select * into v_ticket from public.tickets where id=new.ticket_id;if not found then return new;end if;
  select author_id into v_parent_author from public.ticket_comments where id=new.parent_comment_id and ticket_id=new.ticket_id;
  for v_user in select distinct x.uid from (values(v_ticket.reporter_id),(v_ticket.dev_owner_id),(v_ticket.qa_owner_id),(v_parent_author)) x(uid)
    where x.uid is not null and x.uid is distinct from new.author_id
  loop
    perform private.emit_notification(v_ticket.workspace_id,v_user,'ticket_comment','tickets',
      v_ticket.ticket_key||(case when new.parent_comment_id is null then ' · nuevo comentario' when v_user=v_parent_author then ' · respondieron a tu comentario' else ' · nueva respuesta' end),left(coalesce(new.body,'Nuevo comentario'),180),
      jsonb_build_object('entity_type','ticket','entity_id',v_ticket.id,'ticket_key',v_ticket.ticket_key,'ticket_title',v_ticket.title,'action',case when new.parent_comment_id is null then 'comment' else 'reply' end,'parent_comment_id',new.parent_comment_id,'direct_reply',coalesce(v_user=v_parent_author,false),'comment_id',new.id,'comment_preview',left(coalesce(new.body,''),180)),
      new.author_id,v_ticket.id,null,'ticket:'||v_ticket.id||':comment:'||new.id||':'||v_user,true);
  end loop;
  return new;
end $function$;
create or replace function private.notify_comment_reaction_created()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  v_workspace uuid; v_recipient uuid; v_key text; v_subject text; v_scope text; v_category text;
  v_actor_name text; v_label text; v_meta jsonb;
begin
  if auth.uid() is not null and auth.uid() is distinct from new.user_id then return new; end if;
  case tg_table_name
    when 'ticket_comment_reactions' then
      v_scope:='ticket'; v_category:='tickets';
      select t.workspace_id,c.author_id,t.ticket_key,t.title into v_workspace,v_recipient,v_key,v_subject
        from public.ticket_comments c join public.tickets t on t.id=c.ticket_id where c.id=new.comment_id and t.id=new.parent_id;
    when 'sprint_comment_reactions' then
      v_scope:='sprint'; v_category:='sprints';
      select t.workspace_id,c.author_id,t.name,t.name into v_workspace,v_recipient,v_key,v_subject
        from public.sprint_comments c join public.sprints t on t.id=c.sprint_id where c.id=new.comment_id and t.id=new.parent_id;
    when 'helpdesk_comment_reactions' then
      v_scope:='helpdesk'; v_category:='helpdesk';
      select t.workspace_id,c.author_id,t.ticket_key,t.subject into v_workspace,v_recipient,v_key,v_subject
        from public.helpdesk_comments c join public.helpdesk_tickets t on t.id=c.helpdesk_ticket_id where c.id=new.comment_id and t.id=new.parent_id;
    else return new;
  end case;
  if v_workspace is null or v_recipient is null or v_recipient=new.user_id then return new; end if;
  select coalesce(nullif(full_name,''),'Un usuario') into v_actor_name from public.profiles where id=new.user_id;
  v_actor_name:=coalesce(v_actor_name,'Un usuario');
  v_label:=case when new.kind='emoji' then new.reaction_key when new.kind in ('sticker','giphy-sticker') then 'un sticker' else 'un GIF' end;
  v_meta:=jsonb_build_object('entity_type',v_scope,'entity_id',new.parent_id,'action','reaction','comment_id',new.comment_id,'reaction_kind',new.kind,'reaction_key',new.reaction_key,'actor_name',v_actor_name)
     || case v_scope when 'ticket' then jsonb_build_object('ticket_key',v_key,'ticket_title',v_subject) when 'helpdesk' then jsonb_build_object('helpdesk_key',v_key,'subject',v_subject) else jsonb_build_object('sprint_name',v_key) end;
  perform private.emit_notification(v_workspace,v_recipient,v_scope||'_reaction',v_category,
    v_key||' · nueva reacción',v_actor_name||' reaccionó a tu comentario con '||v_label,v_meta,new.user_id,
    case when v_scope='ticket' then new.parent_id else null end,case when v_scope='helpdesk' then new.parent_id else null end,
    v_scope||':reaction:'||new.comment_id||':'||new.user_id||':'||new.kind||':'||md5(new.reaction_key),false);
  return new;
end $$;
revoke all on function private.notify_comment_reaction_created() from public,anon,authenticated;
drop trigger if exists trg_notify_comment_reaction_created on public.ticket_comment_reactions;
create trigger trg_notify_comment_reaction_created after insert on public.ticket_comment_reactions for each row execute function private.notify_comment_reaction_created();
drop trigger if exists trg_notify_comment_reaction_created on public.sprint_comment_reactions;
create trigger trg_notify_comment_reaction_created after insert on public.sprint_comment_reactions for each row execute function private.notify_comment_reaction_created();
drop trigger if exists trg_notify_comment_reaction_created on public.helpdesk_comment_reactions;
create trigger trg_notify_comment_reaction_created after insert on public.helpdesk_comment_reactions for each row execute function private.notify_comment_reaction_created();
notify pgrst,'reload schema';



-- Restrict delivery to recipients who can still read the parent entity under current permissions.
create or replace function private.can_receive_comment_event(p_scope text,p_parent uuid,p_user uuid)
returns boolean language sql stable security definer set search_path='' as $$
select case p_scope
 when 'ticket' then exists(select 1 from public.tickets t join public.workspace_members w on w.workspace_id=t.workspace_id and w.user_id=p_user and w.active where t.id=p_parent and ((private.member_has_permission(t.workspace_id,p_user,'view_tickets') and private.member_has_product_access(t.workspace_id,p_user,t.product_id)) or exists(select 1 from public.ticket_mentions m where m.ticket_id=t.id and m.user_id=p_user and m.workspace_id=t.workspace_id)))
 when 'sprint' then exists(select 1 from public.sprints t join public.workspace_members w on w.workspace_id=t.workspace_id and w.user_id=p_user and w.active where t.id=p_parent and private.member_has_permission(t.workspace_id,p_user,'view_dashboard'))
 when 'helpdesk' then exists(select 1 from public.helpdesk_tickets t join public.workspace_members w on w.workspace_id=t.workspace_id and w.user_id=p_user and w.active where t.id=p_parent and (private.member_has_permission(t.workspace_id,p_user,'manage_helpdesk') or t.requester_user_id=p_user or t.assigned_to=p_user or exists(select 1 from public.helpdesk_mentions m where m.helpdesk_ticket_id=t.id and m.user_id=p_user and m.workspace_id=t.workspace_id)))
 else false end;
$$;
revoke all on function private.can_receive_comment_event(text,uuid,uuid) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION private.notify_helpdesk_comment_created()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_req public.helpdesk_tickets%rowtype;
  v_user uuid;
  v_parent_author uuid;
  v_email_user uuid;
  v_direction text;
  v_author_name text;
  v_author_email text;
begin
  select * into v_req
  from public.helpdesk_tickets
  where id=new.helpdesk_ticket_id;

  if not found then return new; end if;

  select coalesce(nullif(new.author_name,''),p.full_name,'Usuario'),
         coalesce(nullif(new.author_email,''),p.email)
  into v_author_name,v_author_email
  from public.profiles p
  where p.id=new.author_id;

  v_author_name:=coalesce(v_author_name,nullif(new.author_name,''),'Usuario');
  v_author_email:=coalesce(v_author_email,nullif(new.author_email,''));

  if new.author_id is not distinct from v_req.requester_user_id then
    v_direction:='requester_to_team';
    v_email_user:=v_req.assigned_to;

    if v_email_user is null then
      select wm.user_id
      into v_email_user
      from public.workspace_members wm
      where wm.workspace_id=v_req.workspace_id
        and wm.active=true
        and private.member_has_permission(v_req.workspace_id,wm.user_id,'manage_helpdesk')
        and wm.user_id is distinct from new.author_id
      order by wm.joined_at nulls last,wm.user_id
      limit 1;
    end if;
  else
    v_direction:='team_to_requester';
    v_email_user:=v_req.requester_user_id;
  end if;

  select author_id into v_parent_author from public.helpdesk_comments where id=new.parent_comment_id and helpdesk_ticket_id=new.helpdesk_ticket_id;
  for v_user in
    select distinct x.user_id
    from (
      select v_req.requester_user_id user_id
      union
      select v_req.assigned_to
      union
      select v_parent_author
      union
      select wm.user_id
      from public.workspace_members wm
      where wm.workspace_id=v_req.workspace_id
        and wm.active=true
        and private.member_has_permission(v_req.workspace_id,wm.user_id,'manage_helpdesk')
    ) x
    where x.user_id is not null
      and x.user_id is distinct from new.author_id
  loop
    if not private.can_receive_comment_event('helpdesk',v_req.id,v_user) then continue; end if;
    perform private.emit_notification(
      v_req.workspace_id,
      v_user,
      'helpdesk_comment',
      'helpdesk',
      v_req.ticket_key||(case when new.parent_comment_id is null then ' · nuevo comentario' when v_user=v_parent_author then ' · respondieron a tu comentario' else ' · nueva respuesta' end),
      left(coalesce(new.body,'Nuevo comentario'),180),
      jsonb_build_object(
        'entity_type','helpdesk',
        'entity_id',v_req.id,
        'helpdesk_key',v_req.ticket_key,
        'subject',v_req.subject,
        'action',case when new.parent_comment_id is null then 'comment' else 'reply' end,'parent_comment_id',new.parent_comment_id,'direct_reply',coalesce(v_user=v_parent_author,false),
        'comment_id',new.id,
        'comment_preview',left(coalesce(new.body,''),360),
        'comment_direction',v_direction,
        'comment_author_name',v_author_name,
        'comment_author_email',v_author_email,
        'requester_user_id',v_req.requester_user_id,
        'assigned_to',v_req.assigned_to
      ),
      new.author_id,
      null,
      v_req.id,
      'helpdesk:'||v_req.id||':comment:'||new.id||':'||v_user,
      v_user is not distinct from v_email_user
    );
  end loop;

  return new;
end
$function$;
CREATE OR REPLACE FUNCTION private.notify_sprint_comment_created()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_sprint public.sprints%rowtype;v_user uuid; v_parent_author uuid;
begin
  select * into v_sprint from public.sprints where id=new.sprint_id;if not found then return new;end if;
  select author_id into v_parent_author from public.sprint_comments where id=new.parent_comment_id and sprint_id=new.sprint_id;
  for v_user in
    select distinct x.uid from (
      select wm.user_id uid from public.workspace_members wm where wm.workspace_id=v_sprint.workspace_id and wm.active=true and private.member_has_permission(v_sprint.workspace_id,wm.user_id,'manage_sprints')
      union select t.reporter_id from public.tickets t where t.sprint_id=v_sprint.id
      union select t.dev_owner_id from public.tickets t where t.sprint_id=v_sprint.id
      union select t.qa_owner_id from public.tickets t where t.sprint_id=v_sprint.id
      union select v_parent_author
    ) x where x.uid is not null and x.uid is distinct from new.author_id
  loop
    if not private.can_receive_comment_event('sprint',v_sprint.id,v_user) then continue; end if;
    perform private.emit_notification(v_sprint.workspace_id,v_user,'sprint_comment','sprints',v_sprint.name||(case when new.parent_comment_id is null then ' · nuevo comentario' when v_user=v_parent_author then ' · respondieron a tu comentario' else ' · nueva respuesta' end),left(coalesce(new.body,'Nuevo comentario'),180),
      jsonb_build_object('entity_type','sprint','entity_id',v_sprint.id,'sprint_name',v_sprint.name,'action',case when new.parent_comment_id is null then 'comment' else 'reply' end,'parent_comment_id',new.parent_comment_id,'direct_reply',coalesce(v_user=v_parent_author,false),'comment_id',new.id,'comment_preview',left(coalesce(new.body,''),180)),new.author_id,null,null,'sprint:'||v_sprint.id||':comment:'||new.id||':'||v_user,true);
  end loop;
  return new;
end $function$;
CREATE OR REPLACE FUNCTION private.notify_ticket_comment_created()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_ticket public.tickets%rowtype; v_user uuid; v_parent_author uuid;
begin
  select * into v_ticket from public.tickets where id=new.ticket_id;if not found then return new;end if;
  select author_id into v_parent_author from public.ticket_comments where id=new.parent_comment_id and ticket_id=new.ticket_id;
  for v_user in select distinct x.uid from (values(v_ticket.reporter_id),(v_ticket.dev_owner_id),(v_ticket.qa_owner_id),(v_parent_author)) x(uid)
    where x.uid is not null and x.uid is distinct from new.author_id
  loop
    if not private.can_receive_comment_event('ticket',v_ticket.id,v_user) then continue; end if;
    perform private.emit_notification(v_ticket.workspace_id,v_user,'ticket_comment','tickets',
      v_ticket.ticket_key||(case when new.parent_comment_id is null then ' · nuevo comentario' when v_user=v_parent_author then ' · respondieron a tu comentario' else ' · nueva respuesta' end),left(coalesce(new.body,'Nuevo comentario'),180),
      jsonb_build_object('entity_type','ticket','entity_id',v_ticket.id,'ticket_key',v_ticket.ticket_key,'ticket_title',v_ticket.title,'action',case when new.parent_comment_id is null then 'comment' else 'reply' end,'parent_comment_id',new.parent_comment_id,'direct_reply',coalesce(v_user=v_parent_author,false),'comment_id',new.id,'comment_preview',left(coalesce(new.body,''),180)),
      new.author_id,v_ticket.id,null,'ticket:'||v_ticket.id||':comment:'||new.id||':'||v_user,true);
  end loop;
  return new;
end $function$;
create or replace function private.notify_comment_reaction_created()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  v_workspace uuid; v_recipient uuid; v_key text; v_subject text; v_scope text; v_category text;
  v_actor_name text; v_label text; v_meta jsonb;
begin
  if auth.uid() is not null and auth.uid() is distinct from new.user_id then return new; end if;
  case tg_table_name
    when 'ticket_comment_reactions' then
      v_scope:='ticket'; v_category:='tickets';
      select t.workspace_id,c.author_id,t.ticket_key,t.title into v_workspace,v_recipient,v_key,v_subject
        from public.ticket_comments c join public.tickets t on t.id=c.ticket_id where c.id=new.comment_id and t.id=new.parent_id;
    when 'sprint_comment_reactions' then
      v_scope:='sprint'; v_category:='sprints';
      select t.workspace_id,c.author_id,t.name,t.name into v_workspace,v_recipient,v_key,v_subject
        from public.sprint_comments c join public.sprints t on t.id=c.sprint_id where c.id=new.comment_id and t.id=new.parent_id;
    when 'helpdesk_comment_reactions' then
      v_scope:='helpdesk'; v_category:='helpdesk';
      select t.workspace_id,c.author_id,t.ticket_key,t.subject into v_workspace,v_recipient,v_key,v_subject
        from public.helpdesk_comments c join public.helpdesk_tickets t on t.id=c.helpdesk_ticket_id where c.id=new.comment_id and t.id=new.parent_id;
    else return new;
  end case;
  if v_workspace is null or v_recipient is null or v_recipient=new.user_id then return new; end if;
  if not private.can_receive_comment_event(v_scope,new.parent_id,v_recipient) then return new; end if;
  select coalesce(nullif(full_name,''),'Un usuario') into v_actor_name from public.profiles where id=new.user_id;
  v_actor_name:=coalesce(v_actor_name,'Un usuario');
  v_label:=case when new.kind='emoji' then new.reaction_key when new.kind in ('sticker','giphy-sticker') then 'un sticker' else 'un GIF' end;
  v_meta:=jsonb_build_object('entity_type',v_scope,'entity_id',new.parent_id,'action','reaction','comment_id',new.comment_id,'reaction_kind',new.kind,'reaction_key',new.reaction_key,'actor_name',v_actor_name)
     || case v_scope when 'ticket' then jsonb_build_object('ticket_key',v_key,'ticket_title',v_subject) when 'helpdesk' then jsonb_build_object('helpdesk_key',v_key,'subject',v_subject) else jsonb_build_object('sprint_name',v_key) end;
  perform private.emit_notification(v_workspace,v_recipient,v_scope||'_reaction',v_category,
    v_key||' · nueva reacción',v_actor_name||' reaccionó a tu comentario con '||v_label,v_meta,new.user_id,
    case when v_scope='ticket' then new.parent_id else null end,case when v_scope='helpdesk' then new.parent_id else null end,
    v_scope||':reaction:'||new.comment_id||':'||new.user_id||':'||new.kind||':'||md5(new.reaction_key),false);
  return new;
end $$;
revoke all on function private.notify_comment_reaction_created() from public,anon,authenticated;



begin;
-- v17.30.62 — capacitación versionada + asistente con alcance explícito.
create table if not exists public.training_resources (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 source_kind text not null check(source_kind in ('article','document')), source_id uuid not null,
 active boolean not null default true, pages integer check(pages between 1 and 10000), minutes_override integer check(minutes_override between 1 and 240),
 unique(workspace_id,source_kind,source_id)
);
create table if not exists public.training_templates (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 title text not null check(length(trim(title)) between 2 and 150), role_id uuid references public.workspace_roles(id) on delete cascade,
 position_id uuid references public.staff_job_titles(id) on delete cascade, resource_ids uuid[] not null default '{}',
 active boolean not null default true, check(num_nonnulls(role_id,position_id)=1)
);
create table if not exists public.training_progress (
 workspace_id uuid not null references public.workspaces(id) on delete cascade, user_id uuid not null references auth.users(id) on delete cascade,
 resource_id uuid not null references public.training_resources(id) on delete cascade, version_id uuid not null,
 seconds integer not null default 0 check(seconds>=0), completed_at timestamptz, reader_token uuid, last_ping timestamptz,
 primary key(workspace_id,user_id,resource_id,version_id)
);
alter table public.training_resources enable row level security;
alter table public.training_templates enable row level security;
alter table public.training_progress enable row level security;
revoke all on public.training_resources,public.training_templates,public.training_progress from public,anon,authenticated;
create index if not exists training_templates_target_idx on public.training_templates(workspace_id,role_id,position_id) where active;
create index if not exists training_progress_resource_idx on public.training_progress(resource_id,version_id);
create or replace function private.training_catalog(w uuid,u uuid)
returns table(source_kind text,source_id uuid,version_id uuid,version_number integer,title text,resource_id uuid,active boolean,pages integer,minutes_override integer,target_seconds integer)
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 with sources as (
 select 'article'::text kind,a.id sid,v.id vid,v.version_number vn,v.title title,concat(v.content,' ',v.content_blocks::text) body,0::bigint size_bytes,a.access_rules rules
 from public.knowledge_articles a join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=w
 where a.workspace_id=w and a.status='published' and v.status='published'
 union all select 'document',d.id,d.version_id,d.version_number,d.title,d.extracted_text,d.size_bytes,d.access_rules from public.knowledge_documents d where d.workspace_id=w and d.status='published' and d.processing_state='ready'
 )
 select s.kind,s.sid,s.vid,s.vn,s.title,r.id,coalesce(r.active,false),r.pages,r.minutes_override,
 60*coalesce(r.minutes_override,least(240,greatest(1,coalesce(r.pages,0),ceil(cardinality(regexp_split_to_array(trim(regexp_replace(s.body,'<[^>]+>',' ','g')),'\s+'))/180.0)::int,case when length(trim(s.body))<100 then ceil(s.size_bytes/250000.0)::int else 0 end)))
 from sources s join public.workspace_members m on m.workspace_id=w and m.user_id=u and m.active
 left join public.training_resources r on r.workspace_id=w and r.source_kind=s.kind and r.source_id=s.sid
 where private.member_has_permission(w,u,'view_knowledge') and (s.rules->>'mode'='workspace' or (s.rules->>'mode'='restricted' and (s.rules->'users' ? u::text or s.rules->'roles' ? m.role_id::text or s.rules->'positions' ? m.job_title_id::text)))
$$;
create or replace function private.training_assigned(w uuid,u uuid,r uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(select 1 from public.training_templates t join public.workspace_members m on m.workspace_id=t.workspace_id and m.active and m.user_id=u
 where t.workspace_id=w and t.active and (t.role_id=m.role_id or t.position_id=m.job_title_id) and r=any(t.resource_ids))
$$;
create or replace function public.training_snapshot(p_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); admin boolean; result jsonb; begin
 if u is null or not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=u and active) then raise exception 'Acceso denegado' using errcode='42501'; end if;
 admin:=private.is_workspace_superadmin(p_workspace,u);
 with c as materialized (select * from private.training_catalog(p_workspace,u)), assigned as (
 select c.*,coalesce(p.seconds,0) seconds,p.completed_at from c left join public.training_progress p on p.workspace_id=p_workspace and p.user_id=u and p.resource_id=c.resource_id and p.version_id=c.version_id
 where c.active and private.training_assigned(p_workspace,u,c.resource_id))
 select jsonb_build_object('admin',admin,'assignments',coalesce((select jsonb_agg(to_jsonb(a) order by a.title) from assigned a),'[]'::jsonb),
 'unavailable',(select count(distinct r.id) from public.training_resources r where r.workspace_id=p_workspace and r.active and private.training_assigned(p_workspace,u,r.id) and not exists(select 1 from c where c.resource_id=r.id)),
 'catalog',case when admin then coalesce((select jsonb_agg(to_jsonb(c) order by c.title) from c),'[]'::jsonb) else '[]'::jsonb end) into result;
 if admin then
 result:=result||jsonb_build_object(
 'roles',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.workspace_roles where workspace_id=p_workspace and active),'[]'::jsonb),
 'positions',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.staff_job_titles where workspace_id=p_workspace and active),'[]'::jsonb),
 'templates',coalesce((select jsonb_agg(to_jsonb(t) order by t.title) from public.training_templates t where t.workspace_id=p_workspace),'[]'::jsonb),
 'report',coalesce((select jsonb_agg(to_jsonb(x) order by x.name) from (
 select m.user_id,coalesce(pr.full_name,pr.email,'Colaborador') name,
 count(distinct r.id) total,count(distinct r.id) filter(where pg.completed_at is not null) completed
 from public.workspace_members m join public.training_templates t on t.workspace_id=m.workspace_id and t.active and (t.role_id=m.role_id or t.position_id=m.job_title_id)
 join public.training_resources r on r.workspace_id=m.workspace_id and r.id=any(t.resource_ids) and r.active
 left join public.knowledge_articles a on r.source_kind='article' and a.id=r.source_id and a.workspace_id=m.workspace_id and a.status='published'
 left join public.knowledge_documents d on r.source_kind='document' and d.id=r.source_id and d.workspace_id=m.workspace_id and d.status='published'
 left join public.training_progress pg on pg.workspace_id=m.workspace_id and pg.user_id=m.user_id and pg.resource_id=r.id and pg.version_id=coalesce(a.active_version_id,d.version_id)
 left join public.profiles pr on pr.id=m.user_id where m.workspace_id=p_workspace and m.active group by m.user_id,pr.full_name,pr.email
 )x),'[]'::jsonb));
 end if; return result;
end $$;
create or replace function public.training_config(p_workspace uuid,p_action text,p_payload jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); rid uuid; kind text; sid uuid; roleid uuid; posid uuid; ids uuid[]; begin
 if u is null or not private.is_workspace_superadmin(p_workspace,u) then raise exception 'Solo Superadmin' using errcode='42501'; end if;
 if p_action='resource' then
 kind:=p_payload->>'source_kind'; sid:=(p_payload->>'source_id')::uuid;
 if not exists(select 1 from private.training_catalog(p_workspace,u) c where c.source_kind=kind and c.source_id=sid) then raise exception 'Recurso no disponible'; end if;
 insert into public.training_resources(workspace_id,source_kind,source_id,active,pages,minutes_override)
 values(p_workspace,kind,sid,coalesce((p_payload->>'active')::boolean,true),(p_payload->>'pages')::integer,(p_payload->>'minutes_override')::integer)
 on conflict(workspace_id,source_kind,source_id) do update set active=excluded.active,pages=excluded.pages,minutes_override=excluded.minutes_override returning id into rid;
 elsif p_action='template' then
 rid:=coalesce((p_payload->>'id')::uuid,gen_random_uuid()); roleid:=(p_payload->>'role_id')::uuid; posid:=(p_payload->>'position_id')::uuid;
 if num_nonnulls(roleid,posid)<>1 or (roleid is not null and not exists(select 1 from public.workspace_roles where id=roleid and workspace_id=p_workspace and active)) or (posid is not null and not exists(select 1 from public.staff_job_titles where id=posid and workspace_id=p_workspace and active)) then raise exception 'Selecciona un rol o puesto activo'; end if;
 select coalesce(array_agg(distinct x::uuid),'{}'::uuid[]) into ids from jsonb_array_elements_text(coalesce(p_payload->'resource_ids','[]'::jsonb)) x;
 if cardinality(ids)=0 or cardinality(ids)>500 or exists(select 1 from unnest(ids) x where not exists(select 1 from private.training_catalog(p_workspace,u) c where c.resource_id=x and c.active)) then raise exception 'Selecciona recursos activos y autorizados'; end if;
 insert into public.training_templates(id,workspace_id,title,role_id,position_id,resource_ids,active) values(rid,p_workspace,trim(p_payload->>'title'),roleid,posid,ids,true)
 on conflict(id) do update set title=excluded.title,role_id=excluded.role_id,position_id=excluded.position_id,resource_ids=excluded.resource_ids,active=true where training_templates.workspace_id=p_workspace;
 elsif p_action='deactivate' then
 update public.training_templates set active=false where workspace_id=p_workspace and id=(p_payload->>'id')::uuid;
 else raise exception 'Acción desconocida'; end if;
 return jsonb_build_object('ok',true);
end $$;
create or replace function public.training_track(p_workspace uuid,p_resource uuid,p_version uuid,p_action text,p_token uuid default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); goal integer; r public.training_progress%rowtype; ts timestamptz:=clock_timestamp(); elapsed integer; begin
 if u is null or not private.training_assigned(p_workspace,u,p_resource) then raise exception 'Capacitación no asignada' using errcode='42501'; end if;
 select c.target_seconds into goal from private.training_catalog(p_workspace,u) c where c.resource_id=p_resource and c.version_id=p_version and c.active;
 if goal is null then raise exception 'Recurso no disponible o versión sustituida' using errcode='42501'; end if;
 perform pg_advisory_xact_lock(hashtextextended(p_workspace::text||u::text,0));
 if p_action='start' then
 update public.training_progress set reader_token=null,last_ping=null where workspace_id=p_workspace and user_id=u and reader_token is not null;
 insert into public.training_progress(workspace_id,user_id,resource_id,version_id,reader_token,last_ping) values(p_workspace,u,p_resource,p_version,gen_random_uuid(),ts)
 on conflict(workspace_id,user_id,resource_id,version_id) do update set reader_token=gen_random_uuid(),last_ping=ts returning * into r;
 else
 select * into r from public.training_progress where workspace_id=p_workspace and user_id=u and resource_id=p_resource and version_id=p_version for update;
 if not found or p_token is null or r.reader_token is distinct from p_token then raise exception 'Sesión de lectura no activa'; end if;
 if p_action='tick' then
 elapsed:=floor(extract(epoch from ts-r.last_ping));
 if elapsed>=8 then
 update public.training_progress set seconds=least(greatest(goal,seconds),seconds+case when elapsed<=25 and completed_at is null then least(elapsed,16) else 0 end),last_ping=ts where workspace_id=p_workspace and user_id=u and resource_id=p_resource and version_id=p_version returning * into r;
 end if;
 elsif p_action='pause' then update public.training_progress set reader_token=null,last_ping=null where workspace_id=p_workspace and user_id=u and resource_id=p_resource and version_id=p_version returning * into r;
 elsif p_action='finish' then
 if r.seconds<goal then raise exception 'Todavía no alcanzas el tiempo mínimo'; end if;
 update public.training_progress set completed_at=coalesce(completed_at,ts),reader_token=null,last_ping=null where workspace_id=p_workspace and user_id=u and resource_id=p_resource and version_id=p_version returning * into r;
 else raise exception 'Acción desconocida'; end if;
 end if;
 return jsonb_build_object('seconds',r.seconds,'target_seconds',goal,'completed_at',r.completed_at,'token',r.reader_token);
end $$;
revoke all on function private.training_catalog(uuid,uuid),private.training_assigned(uuid,uuid,uuid) from public,anon,authenticated;
revoke all on function public.training_snapshot(uuid),public.training_config(uuid,text,jsonb),public.training_track(uuid,uuid,uuid,text,uuid) from public,anon;
grant execute on function public.training_snapshot(uuid),public.training_config(uuid,text,jsonb),public.training_track(uuid,uuid,uuid,text,uuid) to authenticated;
alter table public.ai_chat_turns add column if not exists assistant_scope text not null default 'legacy' check(assistant_scope in ('legacy','knowledge','jira'));
create or replace function private.jira_assistant_module_allowed(w uuid,u uuid,k text) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select coalesce((select case k
 when 'knowledge' then private.member_has_permission(w,u,'view_knowledge')
 when 'training' then private.member_has_permission(w,u,'view_knowledge')
 when 'documents' then private.member_has_permission(w,u,'view_knowledge')
 when 'assistant' then true
 when 'mentioned' then true
 when 'helpdesk' then coalesce(s.helpdesk_enabled,true)
 when 'image-compressor' then private.member_has_permission(w,u,'use_image_compressor')
 when 'partners' then private.member_has_permission(w,u,'view_partners')
 when 'mytasks' then not portal and m.role<>'consulta' and private.member_has_permission(w,u,'view_tickets')
 when 'vacations' then not portal and (private.member_has_permission(w,u,'view_vacations') or private.member_has_permission(w,u,'manage_vacations'))
 when 'settings' then not portal and private.member_has_permission(w,u,'manage_settings')
 when 'team' then dashboard and private.member_has_permission(w,u,'manage_staff')
 when 'catalogs' then dashboard and private.member_has_permission(w,u,'manage_ticket_fields')
 when 'audit' then dashboard and m.role='superadmin'
 when 'create' then dashboard and private.member_has_permission(w,u,'view_tickets') and private.member_has_permission(w,u,'create_tickets')
 when 'board' then dashboard and private.member_has_permission(w,u,'view_tickets')
 when 'backlog' then dashboard and private.member_has_permission(w,u,'view_tickets')
 when 'timeline' then dashboard and private.member_has_permission(w,u,'view_tickets')
 when 'overview' then dashboard
 when 'reports' then dashboard
 else false end
 from public.workspace_members m left join public.workspace_roles r on r.id=m.role_id and r.workspace_id=w
 left join public.workspace_settings s on s.workspace_id=w
 cross join lateral (select coalesce(r.code='helpdesk_requester',false) and coalesce(s.helpdesk_enabled,true) portal) p
 cross join lateral (select not p.portal and private.member_has_permission(w,u,'view_dashboard') dashboard) d
 where m.workspace_id=w and m.user_id=u and m.active and (auth.uid() is null or auth.uid()=u)),false)
$$;
revoke all on function private.jira_assistant_module_allowed(uuid,uuid,text) from public,anon;
grant execute on function private.jira_assistant_module_allowed(uuid,uuid,text) to authenticated,service_role;
create or replace function public.jira_assistant_context(p_workspace uuid,p_user uuid,p_question text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare q text:=translate(lower(p_question),'áéíóúüñ','aeiouun'); sources jsonb; guides jsonb; begin
 if not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=p_user and active) then raise exception 'Miembro activo requerido' using errcode='42501'; end if;
 with g(k,title,terms,body) as (values
 ('board','Tablero','tickets creados|ver tickets|lista de tickets|tablero|buscar tickets|consultar tickets|tickets cerrados','Abre Tablero en el menú. Selecciona un producto autorizado o Todos los autorizados; usa los filtros y abre un ticket para revisar sus detalles y comentarios.'),
 ('create','Crear ticket','crear ticket|nuevo ticket|agregar ticket|registrar ticket|levantar ticket','En Tablero utiliza Nuevo ticket o Crear, selecciona el producto autorizado y completa el formulario.'),
 ('backlog','Backlog / Sprints','backlog|sprint|planificar|pendientes de planificacion','Abre Backlog / Sprints en el menú; selecciona el sprint para consultar su planificación y actividades o el backlog para revisar pendientes.'),
 ('timeline','Cronograma','cronograma|calendario de tickets|fechas de entrega','Abre Cronograma para consultar las fechas de los tickets autorizados.'),
 ('overview','Resumen','resumen|dashboard|indicadores','Abre Resumen para consultar indicadores de trabajo de los productos autorizados.'),
 ('reports','Reportes / AI','reportes|estadisticas|informes','Abre Reportes / AI para consultar los reportes disponibles.'),
 ('knowledge','Knowledge','knowledge|articulos|procedimientos|manuales','Abre Knowledge y selecciona Artículos para consultar publicaciones autorizadas.'),
 ('documents','Documentos','documentos|archivos publicados|pdf','Abre Knowledge y selecciona Documentos; puedes buscar y previsualizar los archivos publicados autorizados.'),
 ('training','Capacitación','capacitacion|formacion|curso|lecturas obligatorias','Abre Knowledge y selecciona Capacitación para consultar tus lecturas asignadas y registrar el progreso.'),
 ('image-compressor','Compresor de imágenes','comprimir|compresor|compresion|optimizar imagenes','Abre Compresor de imágenes; escribe un nombre de grupo opcional y añade las imágenes.'),
 ('helpdesk','Helpdesk / Mis solicitudes','helpdesk|soporte|solicitud de soporte|mis solicitudes','Abre Helpdesk o Mis solicitudes en el menú para consultar o crear solicitudes de soporte.'),
 ('mytasks','Mis tareas','mis tareas|tickets asignados|mis tickets','Abre Mis tareas para consultar tus actividades.'),
 ('mentioned','Mencionados','menciones|mencionados','Abre Mencionados para revisar los tickets o solicitudes en que se te ha mencionado.'),
 ('vacations','Vacaciones','vacaciones|solicitar vacaciones|dias libres','Abre Vacaciones para consultar tus solicitudes y las opciones disponibles.'),
 ('team','Staff y Roles','staff|roles|puestos|colaboradores|usuarios','Abre Staff y Roles para gestionar los usuarios, puestos y roles según tus permisos.'),
 ('catalogs','Campos y módulos','campos|catalogos|modulos de tickets','Abre Campos y módulos para administrar los catálogos autorizados.'),
 ('audit','Bitácora y sesiones','bitacora|sesiones|auditoria','Abre Bitácora y sesiones para revisar la actividad disponible.'),
 ('partners','Socios','socios|expedientes','Abre Socios para consultar los expedientes disponibles.'),
 ('settings','Configuración','configuracion|ajustes','Abre Configuración desde el menú lateral para revisar los ajustes autorizados.'),
 ('assistant','Asistente','asistente|trobbu ai','Abre Asistente para seleccionar Knowledge o Knowledge + Jira.')
 ) select coalesce(jsonb_agg(jsonb_build_object('module_key',k,'title',title,'content',body,'terms',terms,'version','Guía') order by k),'[]'::jsonb) into guides from g where private.jira_assistant_module_allowed(p_workspace,p_user,k);
 with terms as (select distinct x from regexp_split_to_table(q,'[^a-z0-9-]+') x where length(x)>=3 and x not in ('que','para','con','los','las','del','una','por','como','donde','hay','tiene','tener','quiero','necesito','ticket','tickets','actividad','actividades','trabajo','trabajado','existe','duplicado','duplicados','sobre','este','esta','esto','informacion','puedes','puede','saber','cual','cuales','ver','buscar','creados','jira','trobbu','actual','activo','activos','sprint','backlog','vencidos','vencido','cerrados','cerrado','pendientes','pendiente','planificados','planificado')),
 allowed as (
 select t.*,s.name sprint_name,s.status::text sprint_state,s.end_date sprint_end, p.name product_name,
 translate(lower(concat_ws(' ',t.ticket_key,t.title,t.description,array_to_string(t.labels,' '))),'áéíóúüñ','aeiouun') haystack
 from public.tickets t join public.products p on p.id=t.product_id and p.workspace_id=t.workspace_id left join public.sprints s on s.id=t.sprint_id and s.workspace_id=t.workspace_id
 where t.workspace_id=p_workspace and private.member_has_permission(p_workspace,p_user,'view_tickets') and private.member_has_product_access(p_workspace,p_user,t.product_id)
 ), ranked as (
 select a.*,case when a.ticket_key is not null and strpos(q,lower(a.ticket_key))>0 then 100 else 0 end
 + (select coalesce(sum(case when strpos(translate(lower(a.title),'áéíóúüñ','aeiouun'),x)>0 then 5 when strpos(a.haystack,x)>0 then 2 else 1 end),0) from terms where strpos(a.haystack,x)>0 or exists(select 1 from public.ticket_comments c where c.ticket_id=a.id and strpos(translate(lower(c.body),'áéíóúüñ','aeiouun'),x)>0)) score
 from allowed a
 ), picked as (
 select * from ranked where score>0 or (not exists(select 1 from terms) and ((q~'vencid' and status<>'closed' and due_date<(now() at time zone 'America/Merida')::date) or (q~'sprint' and sprint_state='active') or (q~'backlog' and sprint_id is null and status<>'closed') or (q~'cerrad' and status='closed')))
 order by score desc,updated_at desc,id limit 16
 )
 select coalesce(jsonb_agg(jsonb_build_object('ticket_id',a.id,'title',coalesce(a.ticket_key,'Ticket')||' · '||a.title,'version',a.status::text,'published_at',a.updated_at,'content',
 concat_ws(E'\n','Clave: '||a.ticket_key,'Producto: '||a.product_name,'Estado: '||a.status::text,'Sprint: '||coalesce(a.sprint_name,'Sin sprint'),'Estado del sprint: '||coalesce(a.sprint_state,'No planificado'),'Entrega: '||coalesce(a.due_date::text,'Sin fecha'),'Vencido: '||case when a.status<>'closed' and a.due_date<(now() at time zone 'America/Merida')::date then 'Sí' else 'No' end,'Descripción: '||left(coalesce(a.description,''),4500),'Comentarios recientes: '||coalesce((select string_agg(left(c.body,1000),E'\n' order by c.created_at) from (select body,created_at from public.ticket_comments where ticket_id=a.id order by created_at desc limit 5)c),'Sin comentarios'))) order by a.score desc,a.updated_at desc),'[]'::jsonb) into sources from picked a;
 return jsonb_build_object('sources',sources,'guides',guides,'hash',md5(sources::text||guides::text));
end $$;
revoke all on function public.jira_assistant_context(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.jira_assistant_context(uuid,uuid,text) to service_role;
drop policy if exists ai_chat_own_read on public.ai_chat_turns;
create policy ai_chat_own_read on public.ai_chat_turns for select to authenticated using(not slack_quarantined and not quarantined and user_id=(select auth.uid()) and private.is_workspace_member(workspace_id) and not exists(select 1 from jsonb_array_elements(sources) x where not (case
 when x ? 'ticket_id' then exists(select 1 from public.tickets t where t.id::text=x->>'ticket_id' and t.workspace_id=ai_chat_turns.workspace_id and private.has_workspace_permission(t.workspace_id,'view_tickets') and private.has_product_access(t.workspace_id,t.product_id))
 when x ? 'module_key' then private.jira_assistant_module_allowed(ai_chat_turns.workspace_id,(select auth.uid()),x->>'module_key')
 when x ? 'document_id' and x->>'document_id' is not null then exists(select 1 from public.knowledge_documents d where d.id::text=x->>'document_id' and d.version_id::text=x->>'version_id' and d.workspace_id=ai_chat_turns.workspace_id and d.status='published' and d.processing_state='ready' and private.knowledge_audience_v27(d.workspace_id,d.access_rules))
 else exists(select 1 from public.knowledge_articles a where a.id::text=x->>'article_id' and a.workspace_id=ai_chat_turns.workspace_id and a.status='published' and private.knowledge_audience_v27(a.workspace_id,a.access_rules)) end)));
notify pgrst,'reload schema';

-- v17.30.62 hardening: automatic page/size estimate and historical ticket status.
create or replace function private.training_catalog(w uuid,u uuid)
returns table(source_kind text,source_id uuid,version_id uuid,version_number integer,title text,resource_id uuid,active boolean,pages integer,minutes_override integer,target_seconds integer)
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 with sources as (
 select 'article'::text kind,a.id sid,v.id vid,v.version_number vn,v.title title,coalesce(nullif(v.content,''),v.content_blocks::text) body,0::bigint size_bytes,a.access_rules rules,1+(select count(*)::int from jsonb_array_elements(v.content_blocks) b where b->>'type'='pagebreak') inferred_pages
 from public.knowledge_articles a join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=w
 where a.workspace_id=w and a.status='published' and v.status='published'
 union all select 'document',d.id,d.version_id,d.version_number,d.title,d.extracted_text,d.size_bytes,d.access_rules,0 from public.knowledge_documents d where d.workspace_id=w and d.status='published' and d.processing_state='ready'
 )
 select s.kind,s.sid,s.vid,s.vn,s.title,r.id,coalesce(r.active,false),r.pages,r.minutes_override,
 60*coalesce(r.minutes_override,least(240,greatest(1,coalesce(r.pages,s.inferred_pages),ceil(cardinality(regexp_split_to_array(trim(regexp_replace(s.body,'<[^>]+>',' ','g')),'\s+'))/180.0)::int,case when length(trim(s.body))<100 then ceil(s.size_bytes/250000.0)::int else least(30,ceil(s.size_bytes/1000000.0)::int) end)))
 from sources s join public.workspace_members m on m.workspace_id=w and m.user_id=u and m.active
 left join public.training_resources r on r.workspace_id=w and r.source_kind=s.kind and r.source_id=s.sid
 where private.member_has_permission(w,u,'view_knowledge') and (s.rules->>'mode'='workspace' or (s.rules->>'mode'='restricted' and (s.rules->'users' ? u::text or s.rules->'roles' ? m.role_id::text or s.rules->'positions' ? m.job_title_id::text)))
$$;
create or replace function public.jira_assistant_context(p_workspace uuid,p_user uuid,p_question text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare q text:=translate(lower(p_question),'áéíóúüñ','aeiouun'); sources jsonb; guides jsonb; begin
 if not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=p_user and active) then raise exception 'Miembro activo requerido' using errcode='42501'; end if;
 with g(k,title,terms,body) as (values
 ('board','Tablero','tickets creados|ver tickets|lista de tickets|tablero|buscar tickets|consultar tickets|tickets cerrados','Abre Tablero en el menú. Selecciona un producto autorizado o Todos los autorizados; usa los filtros y abre un ticket para revisar sus detalles y comentarios.'),
 ('create','Crear ticket','crear ticket|nuevo ticket|agregar ticket|registrar ticket|levantar ticket','En Tablero utiliza Nuevo ticket o Crear, selecciona el producto autorizado y completa el formulario.'),
 ('backlog','Backlog / Sprints','backlog|sprint|planificar|pendientes de planificacion','Abre Backlog / Sprints en el menú; selecciona el sprint para consultar su planificación y actividades o el backlog para revisar pendientes.'),
 ('timeline','Cronograma','cronograma|calendario de tickets|fechas de entrega','Abre Cronograma para consultar las fechas de los tickets autorizados.'),
 ('overview','Resumen','resumen|dashboard|indicadores','Abre Resumen para consultar indicadores de trabajo de los productos autorizados.'),
 ('reports','Reportes / AI','reportes|estadisticas|informes','Abre Reportes / AI para consultar los reportes disponibles.'),
 ('knowledge','Knowledge','knowledge|articulos|procedimientos|manuales','Abre Knowledge y selecciona Artículos para consultar publicaciones autorizadas.'),
 ('documents','Documentos','documentos|archivos publicados|pdf','Abre Knowledge y selecciona Documentos; puedes buscar y previsualizar los archivos publicados autorizados.'),
 ('training','Capacitación','capacitacion|formacion|curso|lecturas obligatorias','Abre Knowledge y selecciona Capacitación para consultar tus lecturas asignadas y registrar el progreso.'),
 ('image-compressor','Compresor de imágenes','comprimir|compresor|compresion|optimizar imagenes','Abre Compresor de imágenes; escribe un nombre de grupo opcional y añade las imágenes.'),
 ('helpdesk','Helpdesk / Mis solicitudes','helpdesk|soporte|solicitud de soporte|mis solicitudes','Abre Helpdesk o Mis solicitudes en el menú para consultar o crear solicitudes de soporte.'),
 ('mytasks','Mis tareas','mis tareas|tickets asignados|mis tickets','Abre Mis tareas para consultar tus actividades.'),
 ('mentioned','Mencionados','menciones|mencionados','Abre Mencionados para revisar los tickets o solicitudes en que se te ha mencionado.'),
 ('vacations','Vacaciones','vacaciones|solicitar vacaciones|dias libres','Abre Vacaciones para consultar tus solicitudes y las opciones disponibles.'),
 ('team','Staff y Roles','staff|roles|puestos|colaboradores|usuarios','Abre Staff y Roles para gestionar los usuarios, puestos y roles según tus permisos.'),
 ('catalogs','Campos y módulos','campos|catalogos|modulos de tickets','Abre Campos y módulos para administrar los catálogos autorizados.'),
 ('audit','Bitácora y sesiones','bitacora|sesiones|auditoria','Abre Bitácora y sesiones para revisar la actividad disponible.'),
 ('partners','Socios','socios|expedientes','Abre Socios para consultar los expedientes disponibles.'),
 ('settings','Configuración','configuracion|ajustes','Abre Configuración desde el menú lateral para revisar los ajustes autorizados.'),
 ('assistant','Asistente','asistente|trobbu ai','Abre Asistente para seleccionar Knowledge o Knowledge + Jira.')
 ) select coalesce(jsonb_agg(jsonb_build_object('module_key',k,'title',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then title end,'content',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then body end,'terms',terms,'version','Guía','allowed',private.jira_assistant_module_allowed(p_workspace,p_user,k)) order by k),'[]'::jsonb) into guides from g;
 with terms as (select distinct x from regexp_split_to_table(q,'[^a-z0-9-]+') x where length(x)>=3 and x not in ('que','para','con','los','las','del','una','por','como','donde','hay','tiene','tener','quiero','necesito','ticket','tickets','actividad','actividades','trabajo','trabajado','existe','duplicado','duplicados','sobre','este','esta','esto','informacion','puedes','puede','saber','cual','cuales','ver','buscar','creados','jira','trobbu','son','estan','esta','todos','todas','dame','lista','listar','muestra','mostrar','cuantos','cuantas','actual','activo','activos','sprint','backlog','vencidos','vencido','cerrados','cerrado','pendientes','pendiente','planificados','planificado')),
 allowed as (
 select t.*,s.name sprint_name,s.status::text sprint_state,s.end_date sprint_end, p.name product_name,
 translate(lower(concat_ws(' ',t.ticket_key,t.title,t.description,array_to_string(t.labels,' '))),'áéíóúüñ','aeiouun') haystack
 from public.tickets t join public.products p on p.id=t.product_id and p.workspace_id=t.workspace_id left join public.sprints s on s.id=t.sprint_id and s.workspace_id=t.workspace_id
 where t.workspace_id=p_workspace and private.member_has_permission(p_workspace,p_user,'view_tickets') and private.member_has_product_access(p_workspace,p_user,t.product_id)
 ), ranked as (
 select a.*,case when a.ticket_key is not null and strpos(q,lower(a.ticket_key))>0 then 100 else 0 end
 + (select coalesce(sum(case when strpos(translate(lower(a.title),'áéíóúüñ','aeiouun'),x)>0 then 5 when strpos(a.haystack,x)>0 then 2 else 1 end),0) from terms where strpos(a.haystack,x)>0 or exists(select 1 from public.ticket_comments c where c.ticket_id=a.id and strpos(translate(lower(c.body),'áéíóúüñ','aeiouun'),x)>0)) score
 from allowed a
 ), picked as (
 select * from ranked where score>0 or (not exists(select 1 from terms) and ((q~'vencid' and status<>'closed' and due_date<(now() at time zone 'America/Merida')::date) or (q~'sprint' and sprint_state='active') or (q~'backlog' and sprint_id is null and status<>'closed') or (q~'cerrad' and status='closed')))
 order by score desc,updated_at desc,id limit 16
 )
 select coalesce(jsonb_agg(jsonb_build_object('ticket_id',a.id,'title',coalesce(a.ticket_key,'Ticket')||' · '||a.title,'version',a.status::text,'published_at',a.updated_at,'content',
 concat_ws(E'\n','Clave: '||a.ticket_key,'Producto: '||a.product_name,'Estado: '||a.status::text,'Sprint: '||coalesce(a.sprint_name,'Sin sprint'),'Estado del sprint: '||coalesce(a.sprint_state,'No planificado'),'Entrega: '||coalesce(a.due_date::text,'Sin fecha'),'Vencido: '||case when a.status<>'closed' and a.due_date<(now() at time zone 'America/Merida')::date then 'Sí' else 'No' end,'Descripción: '||left(coalesce(a.description,''),4500),'Historial de estados: '||coalesce((select string_agg(concat_ws(' ',x.from_value,'→',x.to_value,x.created_at::date),'; ' order by x.created_at) from (select from_value,to_value,created_at from public.ticket_activity where ticket_id=a.id and action='status_changed' order by created_at desc limit 10)x),'Sin transiciones registradas'),'Comentarios recientes: '||coalesce((select string_agg(left(c.body,1000),E'\n' order by c.created_at) from (select body,created_at from public.ticket_comments where ticket_id=a.id order by created_at desc limit 5)c),'Sin comentarios'))) order by a.score desc,a.updated_at desc),'[]'::jsonb) into sources from picked a;
 return jsonb_build_object('sources',sources,'guides',guides,'hash',md5(sources::text||guides::text));
end $$;

notify pgrst,'reload schema';

-- v17.30.62: restrict ticket search to visible board or assigned tasks.
create or replace function public.jira_assistant_context(p_workspace uuid,p_user uuid,p_question text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare q text:=translate(lower(p_question),'áéíóúüñ','aeiouun'); sources jsonb; guides jsonb; begin
 if not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=p_user and active) then raise exception 'Miembro activo requerido' using errcode='42501'; end if;
 with g(k,title,terms,body) as (values
 ('board','Tablero','tickets creados|ver tickets|lista de tickets|tablero|buscar tickets|consultar tickets|tickets cerrados','Abre Tablero en el menú. Selecciona un producto autorizado o Todos los autorizados; usa los filtros y abre un ticket para revisar sus detalles y comentarios.'),
 ('create','Crear ticket','crear ticket|nuevo ticket|agregar ticket|registrar ticket|levantar ticket','En Tablero utiliza Nuevo ticket o Crear, selecciona el producto autorizado y completa el formulario.'),
 ('backlog','Backlog / Sprints','backlog|sprint|planificar|pendientes de planificacion','Abre Backlog / Sprints en el menú; selecciona el sprint para consultar su planificación y actividades o el backlog para revisar pendientes.'),
 ('timeline','Cronograma','cronograma|calendario de tickets|fechas de entrega','Abre Cronograma para consultar las fechas de los tickets autorizados.'),
 ('overview','Resumen','resumen|dashboard|indicadores','Abre Resumen para consultar indicadores de trabajo de los productos autorizados.'),
 ('reports','Reportes / AI','reportes|estadisticas|informes','Abre Reportes / AI para consultar los reportes disponibles.'),
 ('knowledge','Knowledge','knowledge|articulos|procedimientos|manuales','Abre Knowledge y selecciona Artículos para consultar publicaciones autorizadas.'),
 ('documents','Documentos','documentos|archivos publicados|pdf','Abre Knowledge y selecciona Documentos; puedes buscar y previsualizar los archivos publicados autorizados.'),
 ('training','Capacitación','capacitacion|formacion|curso|lecturas obligatorias','Abre Knowledge y selecciona Capacitación para consultar tus lecturas asignadas y registrar el progreso.'),
 ('image-compressor','Compresor de imágenes','comprimir|compresor|compresion|optimizar imagenes','Abre Compresor de imágenes; escribe un nombre de grupo opcional y añade las imágenes.'),
 ('helpdesk','Helpdesk / Mis solicitudes','helpdesk|soporte|solicitud de soporte|mis solicitudes','Abre Helpdesk o Mis solicitudes en el menú para consultar o crear solicitudes de soporte.'),
 ('mytasks','Mis tareas','mis tareas|tickets asignados|mis tickets','Abre Mis tareas para consultar tus actividades.'),
 ('mentioned','Mencionados','menciones|mencionados','Abre Mencionados para revisar los tickets o solicitudes en que se te ha mencionado.'),
 ('vacations','Vacaciones','vacaciones|solicitar vacaciones|dias libres','Abre Vacaciones para consultar tus solicitudes y las opciones disponibles.'),
 ('team','Staff y Roles','staff|roles|puestos|colaboradores|usuarios','Abre Staff y Roles para gestionar los usuarios, puestos y roles según tus permisos.'),
 ('catalogs','Campos y módulos','campos|catalogos|modulos de tickets','Abre Campos y módulos para administrar los catálogos autorizados.'),
 ('audit','Bitácora y sesiones','bitacora|sesiones|auditoria','Abre Bitácora y sesiones para revisar la actividad disponible.'),
 ('partners','Socios','socios|expedientes','Abre Socios para consultar los expedientes disponibles.'),
 ('settings','Configuración','configuracion|ajustes','Abre Configuración desde el menú lateral para revisar los ajustes autorizados.'),
 ('assistant','Asistente','asistente|trobbu ai','Abre Asistente para seleccionar Knowledge o Knowledge + Jira.')
 ) select coalesce(jsonb_agg(jsonb_build_object('module_key',k,'title',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then title end,'content',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then body end,'terms',terms,'version','Guía','allowed',private.jira_assistant_module_allowed(p_workspace,p_user,k)) order by k),'[]'::jsonb) into guides from g;
 with terms as (select distinct x from regexp_split_to_table(q,'[^a-z0-9-]+') x where length(x)>=3 and x not in ('que','para','con','los','las','del','una','por','como','donde','hay','tiene','tener','quiero','necesito','ticket','tickets','actividad','actividades','trabajo','trabajado','existe','duplicado','duplicados','sobre','este','esta','esto','informacion','puedes','puede','saber','cual','cuales','ver','buscar','creados','jira','trobbu','son','estan','esta','todos','todas','dame','lista','listar','muestra','mostrar','cuantos','cuantas','actual','activo','activos','sprint','backlog','vencidos','vencido','cerrados','cerrado','pendientes','pendiente','planificados','planificado')),
 allowed as (
 select t.*,s.name sprint_name,s.status::text sprint_state,s.end_date sprint_end, p.name product_name,
 translate(lower(concat_ws(' ',t.ticket_key,t.title,t.description,array_to_string(t.labels,' '))),'áéíóúüñ','aeiouun') haystack
 from public.tickets t join public.products p on p.id=t.product_id and p.workspace_id=t.workspace_id left join public.sprints s on s.id=t.sprint_id and s.workspace_id=t.workspace_id
 where t.workspace_id=p_workspace and private.member_has_permission(p_workspace,p_user,'view_tickets') and private.member_has_product_access(p_workspace,p_user,t.product_id) and (private.jira_assistant_module_allowed(p_workspace,p_user,'board') or (private.jira_assistant_module_allowed(p_workspace,p_user,'mytasks') and p_user in (t.reporter_id,t.dev_owner_id,t.qa_owner_id)))
 ), ranked as (
 select a.*,case when a.ticket_key is not null and strpos(q,lower(a.ticket_key))>0 then 100 else 0 end
 + (select coalesce(sum(case when strpos(translate(lower(a.title),'áéíóúüñ','aeiouun'),x)>0 then 5 when strpos(a.haystack,x)>0 then 2 else 1 end),0) from terms where strpos(a.haystack,x)>0 or exists(select 1 from public.ticket_comments c where c.ticket_id=a.id and strpos(translate(lower(c.body),'áéíóúüñ','aeiouun'),x)>0)) score
 from allowed a
 ), picked as (
 select * from ranked where score>0 or (not exists(select 1 from terms) and ((q~'vencid' and status<>'closed' and due_date<(now() at time zone 'America/Merida')::date) or (q~'sprint' and sprint_state='active') or (q~'backlog' and sprint_id is null and status<>'closed') or (q~'cerrad' and status='closed')))
 order by score desc,updated_at desc,id limit 16
 )
 select coalesce(jsonb_agg(jsonb_build_object('ticket_id',a.id,'title',coalesce(a.ticket_key,'Ticket')||' · '||a.title,'version',a.status::text,'published_at',a.updated_at,'content',
 concat_ws(E'\n','Clave: '||a.ticket_key,'Producto: '||a.product_name,'Estado: '||a.status::text,'Sprint: '||coalesce(a.sprint_name,'Sin sprint'),'Estado del sprint: '||coalesce(a.sprint_state,'No planificado'),'Entrega: '||coalesce(a.due_date::text,'Sin fecha'),'Vencido: '||case when a.status<>'closed' and a.due_date<(now() at time zone 'America/Merida')::date then 'Sí' else 'No' end,'Descripción: '||left(coalesce(a.description,''),4500),'Historial de estados: '||coalesce((select string_agg(concat_ws(' ',x.from_value,'→',x.to_value,x.created_at::date),'; ' order by x.created_at) from (select from_value,to_value,created_at from public.ticket_activity where ticket_id=a.id and action='status_changed' order by created_at desc limit 10)x),'Sin transiciones registradas'),'Comentarios recientes: '||coalesce((select string_agg(left(c.body,1000),E'\n' order by c.created_at) from (select body,created_at from public.ticket_comments where ticket_id=a.id order by created_at desc limit 5)c),'Sin comentarios'))) order by a.score desc,a.updated_at desc),'[]'::jsonb) into sources from picked a;
 return jsonb_build_object('sources',sources,'guides',guides,'hash',md5(sources::text||guides::text));
end $$;

drop policy if exists ai_chat_own_read on public.ai_chat_turns;
create policy ai_chat_own_read on public.ai_chat_turns for select to authenticated using(not slack_quarantined and not quarantined and user_id=(select auth.uid()) and private.is_workspace_member(workspace_id) and not exists(select 1 from jsonb_array_elements(sources) x where not (case
 when x ? 'ticket_id' then exists(select 1 from public.tickets t where t.id::text=x->>'ticket_id' and t.workspace_id=ai_chat_turns.workspace_id and private.has_workspace_permission(t.workspace_id,'view_tickets') and private.has_product_access(t.workspace_id,t.product_id) and (private.jira_assistant_module_allowed(t.workspace_id,(select auth.uid()),'board') or (private.jira_assistant_module_allowed(t.workspace_id,(select auth.uid()),'mytasks') and (select auth.uid()) in (t.reporter_id,t.dev_owner_id,t.qa_owner_id))))
 when x ? 'module_key' then private.jira_assistant_module_allowed(ai_chat_turns.workspace_id,(select auth.uid()),x->>'module_key')
 when x ? 'document_id' and x->>'document_id' is not null then exists(select 1 from public.knowledge_documents d where d.id::text=x->>'document_id' and d.version_id::text=x->>'version_id' and d.workspace_id=ai_chat_turns.workspace_id and d.status='published' and d.processing_state='ready' and private.knowledge_audience_v27(d.workspace_id,d.access_rules))
 else exists(select 1 from public.knowledge_articles a where a.id::text=x->>'article_id' and a.workspace_id=ai_chat_turns.workspace_id and a.status='published' and private.knowledge_audience_v27(a.workspace_id,a.access_rules)) end)));
notify pgrst,'reload schema';

commit;


begin;
-- v17.30.63: Capacitación como módulo independiente de Knowledge.
create or replace function private.role_default_permission(p_role public.app_role,p_permission text)
returns boolean language sql immutable security invoker set search_path=public,pg_temp as $$
select case
when p_role='superadmin' then true
when p_permission='view_training' then true
when p_permission='view_vacations' then p_role in ('admin','pm','dev','qa','consulta')
when p_permission='request_vacations' then p_role in ('admin','pm','dev','qa')
when p_role='admin' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets','delete_tickets','manage_sprints','qa_review','manage_helpdesk','manage_staff','manage_products','manage_settings','use_image_compressor')
when p_role='pm' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets','delete_tickets','manage_sprints','qa_review','manage_helpdesk')
when p_role='dev' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets')
when p_role='qa' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets','qa_review')
when p_role='consulta' then p_permission in ('view_dashboard','view_tickets')
else false end;
$$;

create or replace function private.training_assigned(w uuid,u uuid,r uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select private.member_has_permission(w,u,'view_training') and exists(select 1 from public.training_templates t join public.workspace_members m on m.workspace_id=t.workspace_id and m.active and m.user_id=u
 where t.workspace_id=w and t.active and (t.role_id=m.role_id or t.position_id=m.job_title_id) and r=any(t.resource_ids))
$$;

create or replace function private.training_catalog(w uuid,u uuid)
returns table(source_kind text,source_id uuid,version_id uuid,version_number integer,title text,resource_id uuid,active boolean,pages integer,minutes_override integer,target_seconds integer)
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 with sources as (
 select 'article'::text kind,a.id sid,v.id vid,v.version_number vn,v.title title,coalesce(nullif(v.content,''),v.content_blocks::text) body,0::bigint size_bytes,a.access_rules rules,1+(select count(*)::int from jsonb_array_elements(v.content_blocks) b where b->>'type'='pagebreak') inferred_pages
 from public.knowledge_articles a join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=w
 where a.workspace_id=w and a.status='published' and v.status='published'
 union all select 'document',d.id,d.version_id,d.version_number,d.title,d.extracted_text,d.size_bytes,d.access_rules,0 from public.knowledge_documents d where d.workspace_id=w and d.status='published' and d.processing_state='ready'
 )
 select s.kind,s.sid,s.vid,s.vn,s.title,r.id,coalesce(r.active,false),r.pages,r.minutes_override,
 60*coalesce(r.minutes_override,least(240,greatest(1,coalesce(r.pages,s.inferred_pages),ceil(cardinality(regexp_split_to_array(trim(regexp_replace(s.body,'<[^>]+>',' ','g')),'\s+'))/180.0)::int,case when length(trim(s.body))<100 then ceil(s.size_bytes/250000.0)::int else least(30,ceil(s.size_bytes/1000000.0)::int) end)))
 from sources s join public.workspace_members m on m.workspace_id=w and m.user_id=u and m.active
 left join public.training_resources r on r.workspace_id=w and r.source_kind=s.kind and r.source_id=s.sid
 where ((private.is_workspace_superadmin(w,u) and private.member_has_permission(w,u,'view_knowledge')) or (coalesce(r.active,false) and private.training_assigned(w,u,r.id))) and (s.rules->>'mode'='workspace' or (s.rules->>'mode'='restricted' and (s.rules->'users' ? u::text or s.rules->'roles' ? m.role_id::text or s.rules->'positions' ? m.job_title_id::text)))
$$;

create or replace function public.training_snapshot(p_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); admin boolean; result jsonb; begin
 if u is null or not private.member_has_permission(p_workspace,u,'view_training') then raise exception 'Acceso denegado' using errcode='42501'; end if;
 admin:=private.is_workspace_superadmin(p_workspace,u);
 with c as materialized (select * from private.training_catalog(p_workspace,u)), assigned as (
 select c.*,coalesce(p.seconds,0) seconds,p.completed_at from c left join public.training_progress p on p.workspace_id=p_workspace and p.user_id=u and p.resource_id=c.resource_id and p.version_id=c.version_id
 where c.active and private.training_assigned(p_workspace,u,c.resource_id))
 select jsonb_build_object('admin',admin,'assignments',coalesce((select jsonb_agg(to_jsonb(a) order by a.title) from assigned a),'[]'::jsonb),
 'unavailable',(select count(distinct r.id) from public.training_resources r where r.workspace_id=p_workspace and r.active and private.training_assigned(p_workspace,u,r.id) and not exists(select 1 from c where c.resource_id=r.id)),
 'catalog',case when admin then coalesce((select jsonb_agg(to_jsonb(c) order by c.title) from c),'[]'::jsonb) else '[]'::jsonb end) into result;
 if admin then
 result:=result||jsonb_build_object(
 'roles',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.workspace_roles where workspace_id=p_workspace and active),'[]'::jsonb),
 'positions',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.staff_job_titles where workspace_id=p_workspace and active),'[]'::jsonb),
 'templates',coalesce((select jsonb_agg(to_jsonb(t) order by t.title) from public.training_templates t where t.workspace_id=p_workspace),'[]'::jsonb),
 'report',coalesce((select jsonb_agg(to_jsonb(x) order by x.name) from (
 select m.user_id,coalesce(pr.full_name,pr.email,'Colaborador') name,
 count(distinct r.id) total,count(distinct r.id) filter(where pg.completed_at is not null) completed
 from public.workspace_members m join public.training_templates t on t.workspace_id=m.workspace_id and t.active and (t.role_id=m.role_id or t.position_id=m.job_title_id)
 join public.training_resources r on r.workspace_id=m.workspace_id and r.id=any(t.resource_ids) and r.active
 left join public.knowledge_articles a on r.source_kind='article' and a.id=r.source_id and a.workspace_id=m.workspace_id and a.status='published'
 left join public.knowledge_documents d on r.source_kind='document' and d.id=r.source_id and d.workspace_id=m.workspace_id and d.status='published'
 left join public.training_progress pg on pg.workspace_id=m.workspace_id and pg.user_id=m.user_id and pg.resource_id=r.id and pg.version_id=coalesce(a.active_version_id,d.version_id)
 left join public.profiles pr on pr.id=m.user_id where m.workspace_id=p_workspace and m.active group by m.user_id,pr.full_name,pr.email
 )x),'[]'::jsonb));
 end if; return result;
end $$;

create or replace function private.jira_assistant_module_allowed(w uuid,u uuid,k text) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select coalesce((select case k
 when 'knowledge' then private.member_has_permission(w,u,'view_knowledge')
 when 'training' then private.member_has_permission(w,u,'view_training')
 when 'documents' then private.member_has_permission(w,u,'view_knowledge')
 when 'assistant' then true
 when 'mentioned' then true
 when 'helpdesk' then coalesce(s.helpdesk_enabled,true)
 when 'image-compressor' then private.member_has_permission(w,u,'use_image_compressor')
 when 'partners' then private.member_has_permission(w,u,'view_partners')
 when 'mytasks' then not portal and m.role<>'consulta' and private.member_has_permission(w,u,'view_tickets')
 when 'vacations' then not portal and (private.member_has_permission(w,u,'view_vacations') or private.member_has_permission(w,u,'manage_vacations'))
 when 'settings' then not portal and private.member_has_permission(w,u,'manage_settings')
 when 'team' then dashboard and private.member_has_permission(w,u,'manage_staff')
 when 'catalogs' then dashboard and private.member_has_permission(w,u,'manage_ticket_fields')
 when 'audit' then dashboard and m.role='superadmin'
 when 'create' then dashboard and private.member_has_permission(w,u,'view_tickets') and private.member_has_permission(w,u,'create_tickets')
 when 'board' then dashboard and private.member_has_permission(w,u,'view_tickets')
 when 'backlog' then dashboard and private.member_has_permission(w,u,'view_tickets')
 when 'timeline' then dashboard and private.member_has_permission(w,u,'view_tickets')
 when 'overview' then dashboard
 when 'reports' then dashboard
 else false end
 from public.workspace_members m left join public.workspace_roles r on r.id=m.role_id and r.workspace_id=w
 left join public.workspace_settings s on s.workspace_id=w
 cross join lateral (select coalesce(r.code='helpdesk_requester',false) and coalesce(s.helpdesk_enabled,true) portal) p
 cross join lateral (select not p.portal and private.member_has_permission(w,u,'view_dashboard') dashboard) d
 where m.workspace_id=w and m.user_id=u and m.active and (auth.uid() is null or auth.uid()=u)),false)
$$;

create or replace function public.jira_assistant_context(p_workspace uuid,p_user uuid,p_question text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare q text:=translate(lower(p_question),'áéíóúüñ','aeiouun'); sources jsonb; guides jsonb; begin
 if not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=p_user and active) then raise exception 'Miembro activo requerido' using errcode='42501'; end if;
 with g(k,title,terms,body) as (values
 ('board','Tablero','tickets creados|ver tickets|lista de tickets|tablero|buscar tickets|consultar tickets|tickets cerrados','Abre Tablero en el menú. Selecciona un producto autorizado o Todos los autorizados; usa los filtros y abre un ticket para revisar sus detalles y comentarios.'),
 ('create','Crear ticket','crear ticket|nuevo ticket|agregar ticket|registrar ticket|levantar ticket','En Tablero utiliza Nuevo ticket o Crear, selecciona el producto autorizado y completa el formulario.'),
 ('backlog','Backlog / Sprints','backlog|sprint|planificar|pendientes de planificacion','Abre Backlog / Sprints en el menú; selecciona el sprint para consultar su planificación y actividades o el backlog para revisar pendientes.'),
 ('timeline','Cronograma','cronograma|calendario de tickets|fechas de entrega','Abre Cronograma para consultar las fechas de los tickets autorizados.'),
 ('overview','Resumen','resumen|dashboard|indicadores','Abre Resumen para consultar indicadores de trabajo de los productos autorizados.'),
 ('reports','Reportes / AI','reportes|estadisticas|informes','Abre Reportes / AI para consultar los reportes disponibles.'),
 ('knowledge','Knowledge','knowledge|articulos|procedimientos|manuales','Abre Knowledge y selecciona Artículos para consultar publicaciones autorizadas.'),
 ('documents','Documentos','documentos|archivos publicados|pdf','Abre Knowledge y selecciona Documentos; puedes buscar y previsualizar los archivos publicados autorizados.'),
 ('training','Capacitación','capacitacion|formacion|curso|lecturas obligatorias','Abre Capacitación en el menú lateral para consultar tus lecturas asignadas y registrar el progreso.'),
 ('image-compressor','Compresor de imágenes','comprimir|compresor|compresion|optimizar imagenes','Abre Compresor de imágenes; escribe un nombre de grupo opcional y añade las imágenes.'),
 ('helpdesk','Helpdesk / Mis solicitudes','helpdesk|soporte|solicitud de soporte|mis solicitudes','Abre Helpdesk o Mis solicitudes en el menú para consultar o crear solicitudes de soporte.'),
 ('mytasks','Mis tareas','mis tareas|tickets asignados|mis tickets','Abre Mis tareas para consultar tus actividades.'),
 ('mentioned','Mencionados','menciones|mencionados','Abre Mencionados para revisar los tickets o solicitudes en que se te ha mencionado.'),
 ('vacations','Vacaciones','vacaciones|solicitar vacaciones|dias libres','Abre Vacaciones para consultar tus solicitudes y las opciones disponibles.'),
 ('team','Staff y Roles','staff|roles|puestos|colaboradores|usuarios','Abre Staff y Roles para gestionar los usuarios, puestos y roles según tus permisos.'),
 ('catalogs','Campos y módulos','campos|catalogos|modulos de tickets','Abre Campos y módulos para administrar los catálogos autorizados.'),
 ('audit','Bitácora y sesiones','bitacora|sesiones|auditoria','Abre Bitácora y sesiones para revisar la actividad disponible.'),
 ('partners','Socios','socios|expedientes','Abre Socios para consultar los expedientes disponibles.'),
 ('settings','Configuración','configuracion|ajustes','Abre Configuración desde el menú lateral para revisar los ajustes autorizados.'),
 ('assistant','Asistente','asistente|trobbu ai','Abre Asistente para seleccionar Knowledge o Knowledge + Jira.')
 ) select coalesce(jsonb_agg(jsonb_build_object('module_key',k,'title',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then title end,'content',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then body end,'terms',terms,'version','Guía','allowed',private.jira_assistant_module_allowed(p_workspace,p_user,k)) order by k),'[]'::jsonb) into guides from g;
 with terms as (select distinct x from regexp_split_to_table(q,'[^a-z0-9-]+') x where length(x)>=3 and x not in ('que','para','con','los','las','del','una','por','como','donde','hay','tiene','tener','quiero','necesito','ticket','tickets','actividad','actividades','trabajo','trabajado','existe','duplicado','duplicados','sobre','este','esta','esto','informacion','puedes','puede','saber','cual','cuales','ver','buscar','creados','jira','trobbu','son','estan','esta','todos','todas','dame','lista','listar','muestra','mostrar','cuantos','cuantas','actual','activo','activos','sprint','backlog','vencidos','vencido','cerrados','cerrado','pendientes','pendiente','planificados','planificado')),
 allowed as (
 select t.*,s.name sprint_name,s.status::text sprint_state,s.end_date sprint_end, p.name product_name,
 translate(lower(concat_ws(' ',t.ticket_key,t.title,t.description,array_to_string(t.labels,' '))),'áéíóúüñ','aeiouun') haystack
 from public.tickets t join public.products p on p.id=t.product_id and p.workspace_id=t.workspace_id left join public.sprints s on s.id=t.sprint_id and s.workspace_id=t.workspace_id
 where t.workspace_id=p_workspace and private.member_has_permission(p_workspace,p_user,'view_tickets') and private.member_has_product_access(p_workspace,p_user,t.product_id) and (private.jira_assistant_module_allowed(p_workspace,p_user,'board') or (private.jira_assistant_module_allowed(p_workspace,p_user,'mytasks') and p_user in (t.reporter_id,t.dev_owner_id,t.qa_owner_id)))
 ), ranked as (
 select a.*,case when a.ticket_key is not null and strpos(q,lower(a.ticket_key))>0 then 100 else 0 end
 + (select coalesce(sum(case when strpos(translate(lower(a.title),'áéíóúüñ','aeiouun'),x)>0 then 5 when strpos(a.haystack,x)>0 then 2 else 1 end),0) from terms where strpos(a.haystack,x)>0 or exists(select 1 from public.ticket_comments c where c.ticket_id=a.id and strpos(translate(lower(c.body),'áéíóúüñ','aeiouun'),x)>0)) score
 from allowed a
 ), picked as (
 select * from ranked where score>0 or (not exists(select 1 from terms) and ((q~'vencid' and status<>'closed' and due_date<(now() at time zone 'America/Merida')::date) or (q~'sprint' and sprint_state='active') or (q~'backlog' and sprint_id is null and status<>'closed') or (q~'cerrad' and status='closed')))
 order by score desc,updated_at desc,id limit 16
 )
 select coalesce(jsonb_agg(jsonb_build_object('ticket_id',a.id,'title',coalesce(a.ticket_key,'Ticket')||' · '||a.title,'version',a.status::text,'published_at',a.updated_at,'content',
 concat_ws(E'\n','Clave: '||a.ticket_key,'Producto: '||a.product_name,'Estado: '||a.status::text,'Sprint: '||coalesce(a.sprint_name,'Sin sprint'),'Estado del sprint: '||coalesce(a.sprint_state,'No planificado'),'Entrega: '||coalesce(a.due_date::text,'Sin fecha'),'Vencido: '||case when a.status<>'closed' and a.due_date<(now() at time zone 'America/Merida')::date then 'Sí' else 'No' end,'Descripción: '||left(coalesce(a.description,''),4500),'Historial de estados: '||coalesce((select string_agg(concat_ws(' ',x.from_value,'→',x.to_value,x.created_at::date),'; ' order by x.created_at) from (select from_value,to_value,created_at from public.ticket_activity where ticket_id=a.id and action='status_changed' order by created_at desc limit 10)x),'Sin transiciones registradas'),'Comentarios recientes: '||coalesce((select string_agg(left(c.body,1000),E'\n' order by c.created_at) from (select body,created_at from public.ticket_comments where ticket_id=a.id order by created_at desc limit 5)c),'Sin comentarios'))) order by a.score desc,a.updated_at desc),'[]'::jsonb) into sources from picked a;
 return jsonb_build_object('sources',sources,'guides',guides,'hash',md5(sources::text||guides::text));
end $$;
-- The original Knowledge RLS is deliberately unchanged. Training readers use a narrow, versioned endpoint.
create or replace function private.training_source_allowed(w uuid,u uuid,k text,sid uuid,rules jsonb)
returns boolean language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(
 select 1 from public.training_resources r
 join public.workspace_members m on m.workspace_id=r.workspace_id and m.user_id=u and m.active
 where r.workspace_id=w and r.source_kind=k and r.source_id=sid and r.active
 and private.training_assigned(w,u,r.id)
 and (rules->>'mode'='workspace' or (rules->>'mode'='restricted' and (rules->'users' ? u::text or rules->'roles' ? m.role_id::text or rules->'positions' ? m.job_title_id::text)))
 )
$$;
revoke all on function private.training_source_allowed(uuid,uuid,text,uuid,jsonb) from public,anon,authenticated;
create or replace function public.training_read_resource(p_workspace uuid,p_resource uuid,p_version uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); r public.training_resources%rowtype; result jsonb; begin
 if u is null or not private.training_assigned(p_workspace,u,p_resource) then raise exception 'Capacitación no asignada' using errcode='42501'; end if;
 select * into r from public.training_resources where id=p_resource and workspace_id=p_workspace and active;
 if not found then raise exception 'Recurso no disponible' using errcode='42501'; end if;
 if r.source_kind='document' then
 select jsonb_build_object('kind','document','document',jsonb_build_object('id',d.id,'workspace_id',d.workspace_id,'title',d.title,'file_name',d.file_name,'extension',d.extension,'size_bytes',d.size_bytes,'version_id',d.version_id,'version_number',d.version_number,'storage_path',d.storage_path))
 into result from public.knowledge_documents d
 where d.id=r.source_id and d.workspace_id=p_workspace and d.version_id=p_version and d.status='published' and d.processing_state='ready'
 and private.training_source_allowed(p_workspace,u,'document',d.id,d.access_rules);
 elsif r.source_kind='article' then
 select jsonb_build_object('kind','article','article',jsonb_build_object('id',a.id,'title',v.title,'workspace_id',a.workspace_id),
 'version',jsonb_build_object('id',v.id,'article_id',v.article_id,'title',v.title,'summary',v.summary,'content',v.content,'content_blocks',v.content_blocks,'version_number',v.version_number,'published_at',v.published_at,'status',v.status),
 'media',coalesce((select jsonb_agg(jsonb_build_object('id',km.id,'storage_path',km.storage_path,'file_name',km.file_name,'mime_type',km.mime_type,'size_bytes',km.size_bytes,'width',km.width,'height',km.height) order by km.created_at) from public.knowledge_media km where km.article_id=a.id and km.workspace_id=p_workspace and v.content_blocks @> jsonb_build_array(jsonb_build_object('type','image','media_id',km.id::text))),'[]'::jsonb))
 into result from public.knowledge_articles a join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=p_workspace
 where a.id=r.source_id and a.workspace_id=p_workspace and v.id=p_version and a.status='published' and v.status='published'
 and private.training_source_allowed(p_workspace,u,'article',a.id,a.access_rules);
 end if;
 if result is null then raise exception 'Recurso no disponible, sin permiso o versión sustituida' using errcode='42501';end if;
 return result;
end $$;
revoke all on function public.training_read_resource(uuid,uuid,uuid) from public,anon;
grant execute on function public.training_read_resource(uuid,uuid,uuid) to authenticated;
-- Only exact file paths in currently published, assigned resources can be read.
create or replace function private.training_storage_read(p_bucket text,p_path text) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select coalesce(case
 when auth.uid() is null then false
 when p_bucket='knowledge-documents' then exists(select 1 from public.knowledge_documents d where d.storage_path=p_path and d.status='published' and d.processing_state='ready' and private.training_source_allowed(d.workspace_id,auth.uid(),'document',d.id,d.access_rules))
 when p_bucket='jira-evidence' then exists(select 1 from public.knowledge_media km join public.knowledge_articles a on a.id=km.article_id and a.workspace_id=km.workspace_id join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=a.workspace_id where km.storage_path=p_path and a.status='published' and v.status='published' and v.content_blocks @> jsonb_build_array(jsonb_build_object('type','image','media_id',km.id::text)) and private.training_source_allowed(a.workspace_id,auth.uid(),'article',a.id,a.access_rules))
 else false end,false)
$$;
revoke all on function private.training_storage_read(text,text) from public,anon;
grant execute on function private.training_storage_read(text,text) to authenticated;
drop policy if exists training_assigned_storage_read on storage.objects;
create policy training_assigned_storage_read on storage.objects for select to authenticated using(bucket_id in ('knowledge-documents','jira-evidence') and private.training_storage_read(bucket_id,name));
notify pgrst,'reload schema';

commit;


begin;
-- v17.30.64: position-based reading progress and actual active duration.
alter table public.training_progress add column if not exists reading_progress numeric(5,2) not null default 0 check(reading_progress between 0 and 100);
alter table public.training_progress add column if not exists reading_position jsonb not null default '{}'::jsonb;
alter table public.training_progress add column if not exists active_ms bigint not null default 0 check(active_ms>=0);
alter table public.training_progress add column if not exists completion_seconds integer check(completion_seconds>=0);
alter table public.training_progress add column if not exists completion_target_seconds integer check(completion_target_seconds>0);
alter table public.training_progress add column if not exists completion_timing text check(completion_timing in ('early','met','legacy'));
update public.training_progress set active_ms=greatest(active_ms,seconds::bigint*1000) where active_ms<seconds::bigint*1000;
update public.training_progress set reading_progress=100,completion_timing='legacy',completion_seconds=seconds where completed_at is not null and completion_timing is null;
-- Fetch only the requested published resource on each heartbeat; do not scan the entire catalog.
create or replace function private.training_goal_v64(w uuid,u uuid,rid uuid,vid uuid) returns integer
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 with src as (
 select r.pages,r.minutes_override,coalesce(nullif(v.content,''),v.content_blocks::text) body,0::bigint size_bytes,1+(select count(*)::int from jsonb_array_elements(v.content_blocks) b where b->>'type'='pagebreak') inferred_pages
 from public.training_resources r join public.knowledge_articles a on a.id=r.source_id and a.workspace_id=w join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=w
 where r.workspace_id=w and r.id=rid and r.active and r.source_kind='article' and a.status='published' and v.status='published' and v.id=vid and private.training_source_allowed(w,u,'article',a.id,a.access_rules)
 union all
 select r.pages,r.minutes_override,d.extracted_text,d.size_bytes,0 from public.training_resources r join public.knowledge_documents d on d.id=r.source_id and d.workspace_id=w
 where r.workspace_id=w and r.id=rid and r.active and r.source_kind='document' and d.status='published' and d.processing_state='ready' and d.version_id=vid and private.training_source_allowed(w,u,'document',d.id,d.access_rules)
 )
 select 60*coalesce(minutes_override,least(240,greatest(1,coalesce(pages,inferred_pages),ceil(cardinality(regexp_split_to_array(trim(regexp_replace(body,'<[^>]+>',' ','g')),'\s+'))/180.0)::int,case when length(trim(body))<100 then ceil(size_bytes/250000.0)::int else least(30,ceil(size_bytes/1000000.0)::int) end))) from src
$$;
revoke all on function private.training_goal_v64(uuid,uuid,uuid,uuid) from public,anon,authenticated;
create or replace function public.training_track_v64(p_workspace uuid,p_resource uuid,p_version uuid,p_action text,p_token uuid default null,p_position jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); goal int; r public.training_progress%rowtype; ts timestamptz; delta bigint:=0; total_ms bigint; pos jsonb; pct numeric; peak numeric; kind text; unit_id int; subunit_id int; offs numeric; begin
 if u is null or not private.training_assigned(p_workspace,u,p_resource) then raise exception 'Capacitación no asignada' using errcode='42501';end if;
 goal:=private.training_goal_v64(p_workspace,u,p_resource,p_version);
 if goal is null then raise exception 'Recurso no disponible o versión sustituida' using errcode='42501';end if;
 if p_action not in ('start','tick','pause','finish','position') then raise exception 'Acción desconocida';end if;
 if p_position is not null then
  if jsonb_typeof(p_position)<>'object' or octet_length(p_position::text)>2048 then raise exception 'Posición inválida';end if;
  kind:=p_position->>'kind'; unit_id:=coalesce((p_position->>'unit')::int,0);subunit_id:=coalesce((p_position->>'subunit')::int,0);offs:=(p_position->>'offset')::numeric;pct:=(p_position->>'percent')::numeric;peak:=coalesce((p_position->>'furthest')::numeric,pct);
  if kind is null or kind not in ('scroll','pdf','slides','sheet','media') or unit_id not between 0 and 100000 or subunit_id not between 0 and 100000 or offs is null or offs not between 0 and 1 or pct is null or pct not between 0 and 100 or peak is null or peak not between pct and 100 then raise exception 'Posición inválida';end if;
  pos:=jsonb_build_object('kind',kind,'unit',unit_id,'subunit',subunit_id,'offset',round(offs,6),'percent',round(pct,2));
 end if;
 perform pg_advisory_xact_lock(hashtextextended(p_workspace::text||u::text,0));ts:=clock_timestamp();
 select * into r from public.training_progress where workspace_id=p_workspace and user_id=u and resource_id=p_resource and version_id=p_version for update;
 if p_action in ('start','position') and not found then
  insert into public.training_progress(workspace_id,user_id,resource_id,version_id) values(p_workspace,u,p_resource,p_version) returning * into r;
 elsif not found then raise exception 'Sesión de lectura no activa';end if;
 if r.completed_at is not null then
  return jsonb_build_object('seconds',r.seconds,'target_seconds',coalesce(r.completion_target_seconds,goal),'completed_at',r.completed_at,'token',null,'reading_progress',100,'reading_position',r.reading_position,'completion_timing',coalesce(r.completion_timing,'legacy'),'completion_seconds',coalesce(r.completion_seconds,r.seconds),'completion_target_seconds',r.completion_target_seconds);
 end if;
 if p_action='start' then
  update public.training_progress set reader_token=null,last_ping=null where workspace_id=p_workspace and user_id=u and reader_token is not null;
  r.reader_token:=gen_random_uuid();r.last_ping:=ts;
 elsif p_action='position' then
  if r.reader_token is not null and r.reader_token is distinct from p_token then
   if r.last_ping is not null and ts-r.last_ping>interval '30 seconds' then r.reader_token:=null;r.last_ping:=null;else raise exception 'Hay una sesión de lectura activa';end if;
  end if;
 else
  if p_token is null or r.reader_token is distinct from p_token then raise exception 'Sesión de lectura no activa';end if;
  if r.last_ping is not null and ts-r.last_ping between interval '0 seconds' and interval '25 seconds' then
   delta:=greatest(0,floor(extract(epoch from ts-r.last_ping)*1000)::bigint);
  end if;
  r.last_ping:=ts;
 end if;
 total_ms:=least(2147483647000::bigint,greatest(r.active_ms,r.seconds::bigint*1000)+delta);
 r.active_ms:=total_ms;r.seconds:=floor(total_ms/1000.0)::int;
 if pos is not null then r.reading_position:=pos;r.reading_progress:=greatest(r.reading_progress,round(peak,2));end if;
 if p_action='finish' then
  if r.reading_progress<100 then raise exception 'Recorre el contenido hasta el 100%% antes de confirmar la lectura';end if;
  r.completed_at:=ts;r.completion_seconds:=r.seconds;r.completion_target_seconds:=goal;r.completion_timing:=case when total_ms<goal::bigint*1000 then 'early' else 'met' end;
 end if;
 if p_action in ('pause','finish') then r.reader_token:=null;r.last_ping:=null;end if;
 update public.training_progress set seconds=r.seconds,active_ms=r.active_ms,reading_progress=r.reading_progress,reading_position=r.reading_position,reader_token=r.reader_token,last_ping=r.last_ping,completed_at=r.completed_at,completion_seconds=r.completion_seconds,completion_target_seconds=r.completion_target_seconds,completion_timing=r.completion_timing where workspace_id=p_workspace and user_id=u and resource_id=p_resource and version_id=p_version;
 return jsonb_build_object('seconds',r.seconds,'target_seconds',goal,'completed_at',r.completed_at,'token',r.reader_token,'reading_progress',r.reading_progress,'reading_position',r.reading_position,'completion_timing',r.completion_timing,'completion_seconds',r.completion_seconds,'completion_target_seconds',r.completion_target_seconds);
end $$;
revoke all on function public.training_track_v64(uuid,uuid,uuid,text,uuid,jsonb) from public,anon;
grant execute on function public.training_track_v64(uuid,uuid,uuid,text,uuid,jsonb) to authenticated;
-- Preserve old API signature for older clients, with the new completion rule.
create or replace function public.training_track(p_workspace uuid,p_resource uuid,p_version uuid,p_action text,p_token uuid default null) returns jsonb
language sql security invoker set search_path=pg_catalog,public,pg_temp as $$
 select public.training_track_v64(p_workspace,p_resource,p_version,p_action,p_token,null)
$$;
revoke all on function public.training_track(uuid,uuid,uuid,text,uuid) from public,anon;
grant execute on function public.training_track(uuid,uuid,uuid,text,uuid) to authenticated;
-- One position-centric plan, preserving historical template/progress records.
create or replace function public.training_position_plan(p_workspace uuid,p_position uuid,p_resources uuid[]) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); ids uuid[]; old_ids uuid[]; pid uuid; label text; begin
 if u is null or not private.is_workspace_superadmin(p_workspace,u) then raise exception 'Solo Superadmin' using errcode='42501';end if;
 select name into label from public.staff_job_titles where id=p_position and workspace_id=p_workspace and active;
 if label is null then raise exception 'Selecciona un puesto activo';end if;
 perform pg_advisory_xact_lock(hashtextextended(p_workspace::text||p_position::text||'training_plan',0));
 select coalesce(array_agg(distinct x),'{}'::uuid[]) into ids from unnest(coalesce(p_resources,'{}'::uuid[])) x;
 select coalesce(array_agg(distinct x),'{}'::uuid[]) into old_ids from public.training_templates t cross join lateral unnest(t.resource_ids) x where t.workspace_id=p_workspace and t.position_id=p_position and t.active;
 if cardinality(ids)>500 or array_position(ids,null) is not null or exists(select 1 from unnest(ids)x where not x=any(old_ids) and not exists(select 1 from private.training_catalog(p_workspace,u)c where c.resource_id=x and c.active)) then raise exception 'Selecciona recursos activos y autorizados';end if;
 select id into pid from public.training_templates where workspace_id=p_workspace and position_id=p_position and active order by id limit 1;
 if cardinality(ids)=0 then
 update public.training_templates set active=false where workspace_id=p_workspace and position_id=p_position and active;
 elsif pid is null then
 insert into public.training_templates(workspace_id,title,position_id,resource_ids,active) values(p_workspace,left('Capacitación · '||label,150),p_position,ids,true);
 else
 update public.training_templates set resource_ids=ids where id=pid and workspace_id=p_workspace;
 update public.training_templates set active=false where workspace_id=p_workspace and position_id=p_position and active and id<>pid;
 end if;
 return jsonb_build_object('ok',true,'resources',cardinality(ids));
end $$;
revoke all on function public.training_position_plan(uuid,uuid,uuid[]) from public,anon;
grant execute on function public.training_position_plan(uuid,uuid,uuid[]) to authenticated;

create or replace function public.training_snapshot(p_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); admin boolean; result jsonb; begin
 if u is null or not private.member_has_permission(p_workspace,u,'view_training') then raise exception 'Acceso denegado' using errcode='42501'; end if;
 admin:=private.is_workspace_superadmin(p_workspace,u);
 with c as materialized (select * from private.training_catalog(p_workspace,u)), assigned as (
 select c.*,coalesce(p.seconds,0) seconds,p.completed_at,case when p.completed_at is not null then 100 else coalesce(p.reading_progress,0) end reading_progress,coalesce(p.reading_position,'{}'::jsonb) reading_position,p.completion_seconds,p.completion_target_seconds,case when p.completed_at is not null then coalesce(p.completion_timing,'legacy') end completion_timing from c left join public.training_progress p on p.workspace_id=p_workspace and p.user_id=u and p.resource_id=c.resource_id and p.version_id=c.version_id
 where c.active and private.training_assigned(p_workspace,u,c.resource_id))
 select jsonb_build_object('admin',admin,'assignments',coalesce((select jsonb_agg(to_jsonb(a) order by a.title) from assigned a),'[]'::jsonb),
 'unavailable',(select count(distinct r.id) from public.training_resources r where r.workspace_id=p_workspace and r.active and private.training_assigned(p_workspace,u,r.id) and not exists(select 1 from c where c.resource_id=r.id)),
 'catalog',case when admin then coalesce((select jsonb_agg(to_jsonb(c) order by c.title) from c),'[]'::jsonb) else '[]'::jsonb end) into result;
 if admin then
 result:=result||jsonb_build_object(
 'roles',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.workspace_roles where workspace_id=p_workspace and active),'[]'::jsonb),
 'positions',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.staff_job_titles where workspace_id=p_workspace and active),'[]'::jsonb),
 'templates',coalesce((select jsonb_agg(to_jsonb(t) order by t.title) from public.training_templates t where t.workspace_id=p_workspace),'[]'::jsonb),
 'report',coalesce((select jsonb_agg(to_jsonb(x) order by x.name) from (
 select m.user_id,coalesce(pr.full_name,pr.email,'Colaborador') name,
 count(distinct r.id) total,count(distinct r.id) filter(where pg.completed_at is not null) completed,
 count(distinct r.id) filter(where pg.completed_at is not null and pg.completion_timing='early') early,
 count(distinct r.id) filter(where pg.completed_at is not null and pg.completion_timing='met') met,
 count(distinct r.id) filter(where pg.completed_at is not null and coalesce(pg.completion_timing,'legacy')='legacy') legacy,
 jsonb_agg(distinct jsonb_build_object('resource_id',r.id,'title',case when a.id is not null and private.knowledge_audience_v27(a.workspace_id,a.access_rules) then a.title when d.id is not null and private.knowledge_audience_v27(d.workspace_id,d.access_rules) then d.title else 'Recurso no disponible o restringido' end,'reading_progress',case when pg.completed_at is not null then 100 else coalesce(pg.reading_progress,0) end,'seconds',coalesce(pg.seconds,0),'completion_seconds',pg.completion_seconds,'completion_target_seconds',pg.completion_target_seconds,'completion_timing',case when pg.completed_at is not null then coalesce(pg.completion_timing,'legacy') end,'completed_at',pg.completed_at)) resources
 from public.workspace_members m join public.training_templates t on t.workspace_id=m.workspace_id and t.active and (t.role_id=m.role_id or t.position_id=m.job_title_id)
 join public.training_resources r on r.workspace_id=m.workspace_id and r.id=any(t.resource_ids) and r.active
 left join public.knowledge_articles a on r.source_kind='article' and a.id=r.source_id and a.workspace_id=m.workspace_id and a.status='published'
 left join public.knowledge_documents d on r.source_kind='document' and d.id=r.source_id and d.workspace_id=m.workspace_id and d.status='published'
 left join public.training_progress pg on pg.workspace_id=m.workspace_id and pg.user_id=m.user_id and pg.resource_id=r.id and pg.version_id=coalesce(a.active_version_id,d.version_id)
 left join public.profiles pr on pr.id=m.user_id where m.workspace_id=p_workspace and m.active group by m.user_id,pr.full_name,pr.email
 )x),'[]'::jsonb));
 end if; return result;
end $$;
notify pgrst,'reload schema';

create or replace function private.training_source_allowed(w uuid,u uuid,k text,sid uuid,rules jsonb)
returns boolean language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(
 select 1 from public.training_resources r
 join public.workspace_members m on m.workspace_id=r.workspace_id and m.user_id=u and m.active
 where r.workspace_id=w and r.source_kind=k and r.source_id=sid and r.active
 and private.member_has_permission(w,u,'view_training')
 and private.training_assigned(w,u,r.id)
 and (rules->>'mode'='workspace' or (rules->>'mode'='restricted' and (rules->'users' ? u::text or rules->'roles' ? m.role_id::text or rules->'positions' ? m.job_title_id::text)))
 )
$$;
revoke all on function private.training_source_allowed(uuid,uuid,text,uuid,jsonb) from public,anon,authenticated;

notify pgrst,'reload schema';

commit;


begin;
-- v17.30.65: granular training permissions, enforced on every RPC.
create or replace function private.training_metadata_audience_v65(w uuid,u uuid,r jsonb) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=u and m.active and (r->>'mode'='workspace' or (r->>'mode'='restricted' and (r->'users' ? u::text or r->'roles' ? m.role_id::text or r->'positions' ? m.job_title_id::text))))
$$;
revoke all on function private.training_metadata_audience_v65(uuid,uuid,jsonb) from public,anon,authenticated;

create or replace function private.training_catalog(w uuid,u uuid)
returns table(source_kind text,source_id uuid,version_id uuid,version_number integer,title text,resource_id uuid,active boolean,pages integer,minutes_override integer,target_seconds integer)
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 with sources as (
 select 'article'::text kind,a.id sid,v.id vid,v.version_number vn,v.title title,coalesce(nullif(v.content,''),v.content_blocks::text) body,0::bigint size_bytes,a.access_rules rules,1+(select count(*)::int from jsonb_array_elements(v.content_blocks) b where b->>'type'='pagebreak') inferred_pages
 from public.knowledge_articles a join public.knowledge_article_versions v on v.id=a.active_version_id and v.article_id=a.id and v.workspace_id=w
 where a.workspace_id=w and a.status='published' and v.status='published'
 union all select 'document',d.id,d.version_id,d.version_number,d.title,d.extracted_text,d.size_bytes,d.access_rules,0 from public.knowledge_documents d where d.workspace_id=w and d.status='published' and d.processing_state='ready'
 )
 select s.kind,s.sid,s.vid,s.vn,s.title,r.id,coalesce(r.active,false),r.pages,r.minutes_override,
 60*coalesce(r.minutes_override,least(240,greatest(1,coalesce(r.pages,s.inferred_pages),ceil(cardinality(regexp_split_to_array(trim(regexp_replace(s.body,'<[^>]+>',' ','g')),'\s+'))/180.0)::int,case when length(trim(s.body))<100 then ceil(s.size_bytes/250000.0)::int else least(30,ceil(s.size_bytes/1000000.0)::int) end)))
 from sources s join public.workspace_members m on m.workspace_id=w and m.user_id=u and m.active
 left join public.training_resources r on r.workspace_id=w and r.source_kind=s.kind and r.source_id=s.sid
 where ((private.member_has_permission(w,u,'view_training') and (private.member_has_permission(w,u,'manage_training_resources') or (coalesce(r.active,false) and private.member_has_permission(w,u,'manage_training_templates')))) or (coalesce(r.active,false) and private.training_assigned(w,u,r.id))) and (s.rules->>'mode'='workspace' or (s.rules->>'mode'='restricted' and (s.rules->'users' ? u::text or s.rules->'roles' ? m.role_id::text or s.rules->'positions' ? m.job_title_id::text)))
$$;
create or replace function public.training_config(p_workspace uuid,p_action text,p_payload jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); rid uuid; kind text; sid uuid; roleid uuid; posid uuid; ids uuid[]; begin
 if u is null or not private.member_has_permission(p_workspace,u,'view_training') then raise exception 'Acceso denegado' using errcode='42501';end if;
 if p_action='resource' and not private.member_has_permission(p_workspace,u,'manage_training_resources') then raise exception 'Sin permiso para administrar recursos' using errcode='42501';end if;
 if p_action in ('template','deactivate') and not private.member_has_permission(p_workspace,u,'manage_training_templates') then raise exception 'Sin permiso para administrar plantillas' using errcode='42501';end if;
 if p_action='resource' then
 kind:=p_payload->>'source_kind'; sid:=(p_payload->>'source_id')::uuid;
 if not exists(select 1 from private.training_catalog(p_workspace,u) c where c.source_kind=kind and c.source_id=sid) then raise exception 'Recurso no disponible'; end if;
 insert into public.training_resources(workspace_id,source_kind,source_id,active,pages,minutes_override)
 values(p_workspace,kind,sid,coalesce((p_payload->>'active')::boolean,true),(p_payload->>'pages')::integer,(p_payload->>'minutes_override')::integer)
 on conflict(workspace_id,source_kind,source_id) do update set active=excluded.active,pages=excluded.pages,minutes_override=excluded.minutes_override returning id into rid;
 elsif p_action='template' then
 rid:=coalesce((p_payload->>'id')::uuid,gen_random_uuid()); if exists(select 1 from public.training_templates where id=rid and workspace_id<>p_workspace) then raise exception 'Plantilla no disponible' using errcode='42501';end if; roleid:=(p_payload->>'role_id')::uuid; posid:=(p_payload->>'position_id')::uuid;
 if num_nonnulls(roleid,posid)<>1 or (roleid is not null and not exists(select 1 from public.workspace_roles where id=roleid and workspace_id=p_workspace and active)) or (posid is not null and not exists(select 1 from public.staff_job_titles where id=posid and workspace_id=p_workspace and active)) then raise exception 'Selecciona un rol o puesto activo'; end if;
 select coalesce(array_agg(distinct x::uuid),'{}'::uuid[]) into ids from jsonb_array_elements_text(coalesce(p_payload->'resource_ids','[]'::jsonb)) x;
 if cardinality(ids)=0 or cardinality(ids)>500 or exists(select 1 from unnest(ids) x where not exists(select 1 from private.training_catalog(p_workspace,u) c where c.resource_id=x and c.active)) then raise exception 'Selecciona recursos activos y autorizados'; end if;
 insert into public.training_templates(id,workspace_id,title,role_id,position_id,resource_ids,active) values(rid,p_workspace,trim(p_payload->>'title'),roleid,posid,ids,true)
 on conflict(id) do update set title=excluded.title,role_id=excluded.role_id,position_id=excluded.position_id,resource_ids=excluded.resource_ids,active=true where training_templates.workspace_id=p_workspace;
 elsif p_action='deactivate' then
 update public.training_templates set active=false where workspace_id=p_workspace and id=(p_payload->>'id')::uuid;
 else raise exception 'Acción desconocida'; end if;
 return jsonb_build_object('ok',true);
end $$;
create or replace function public.training_position_plan(p_workspace uuid,p_position uuid,p_resources uuid[]) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); ids uuid[]; old_ids uuid[]; pid uuid; label text; begin
 if u is null or not private.member_has_permission(p_workspace,u,'view_training') or not private.member_has_permission(p_workspace,u,'manage_training_templates') then raise exception 'Sin permiso para administrar plantillas' using errcode='42501';end if;
 select name into label from public.staff_job_titles where id=p_position and workspace_id=p_workspace and active;
 if label is null then raise exception 'Selecciona un puesto activo';end if;
 perform pg_advisory_xact_lock(hashtextextended(p_workspace::text||p_position::text||'training_plan',0));
 select coalesce(array_agg(distinct x),'{}'::uuid[]) into ids from unnest(coalesce(p_resources,'{}'::uuid[])) x;
 select coalesce(array_agg(distinct x),'{}'::uuid[]) into old_ids from public.training_templates t cross join lateral unnest(t.resource_ids) x where t.workspace_id=p_workspace and t.position_id=p_position and t.active;
 if cardinality(ids)>500 or array_position(ids,null) is not null or exists(select 1 from unnest(ids)x where not x=any(old_ids) and not exists(select 1 from private.training_catalog(p_workspace,u)c where c.resource_id=x and c.active)) then raise exception 'Selecciona recursos activos y autorizados';end if;
 select id into pid from public.training_templates where workspace_id=p_workspace and position_id=p_position and active order by id limit 1;
 if cardinality(ids)=0 then
 update public.training_templates set active=false where workspace_id=p_workspace and position_id=p_position and active;
 elsif pid is null then
 insert into public.training_templates(workspace_id,title,position_id,resource_ids,active) values(p_workspace,left('Capacitación · '||label,150),p_position,ids,true);
 else
 update public.training_templates set resource_ids=ids where id=pid and workspace_id=p_workspace;
 update public.training_templates set active=false where workspace_id=p_workspace and position_id=p_position and active and id<>pid;
 end if;
 return jsonb_build_object('ok',true,'resources',cardinality(ids));
end $$;
create or replace function public.training_snapshot(p_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); admin boolean; can_resources boolean; can_templates boolean; can_report boolean; result jsonb; begin
 if u is null or not private.member_has_permission(p_workspace,u,'view_training') then raise exception 'Acceso denegado' using errcode='42501'; end if;
 admin:=private.is_workspace_superadmin(p_workspace,u);
 can_resources:=private.member_has_permission(p_workspace,u,'manage_training_resources');
 can_templates:=private.member_has_permission(p_workspace,u,'manage_training_templates');
 can_report:=private.member_has_permission(p_workspace,u,'view_training_report');
 with c as materialized (select * from private.training_catalog(p_workspace,u)), assigned as (
 select c.*,coalesce(p.seconds,0) seconds,p.completed_at,case when p.completed_at is not null then 100 else coalesce(p.reading_progress,0) end reading_progress,coalesce(p.reading_position,'{}'::jsonb) reading_position,p.completion_seconds,p.completion_target_seconds,case when p.completed_at is not null then coalesce(p.completion_timing,'legacy') end completion_timing from c left join public.training_progress p on p.workspace_id=p_workspace and p.user_id=u and p.resource_id=c.resource_id and p.version_id=c.version_id
 where c.active and private.training_assigned(p_workspace,u,c.resource_id))
 select jsonb_build_object('admin',admin,'permissions',jsonb_build_object('resources',can_resources,'templates',can_templates,'report',can_report),'assignments',coalesce((select jsonb_agg(to_jsonb(a) order by a.title) from assigned a),'[]'::jsonb),
 'unavailable',(select count(distinct r.id) from public.training_resources r where r.workspace_id=p_workspace and r.active and private.training_assigned(p_workspace,u,r.id) and not exists(select 1 from c where c.resource_id=r.id)),
 'catalog',case when can_resources or can_templates then coalesce((select jsonb_agg(to_jsonb(c) order by c.title) from c where can_resources or c.active),'[]'::jsonb) else '[]'::jsonb end) into result;
 if can_templates then
 result:=result||jsonb_build_object(
 'roles',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.workspace_roles where workspace_id=p_workspace and active),'[]'::jsonb),
 'positions',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.staff_job_titles where workspace_id=p_workspace and active),'[]'::jsonb),
 'templates',coalesce((select jsonb_agg(to_jsonb(t) order by t.title) from public.training_templates t where t.workspace_id=p_workspace),'[]'::jsonb));
 end if;
 if can_report then
 result:=result||jsonb_build_object('report',coalesce((select jsonb_agg(to_jsonb(x) order by x.name) from (
 select m.user_id,coalesce(pr.full_name,pr.email,'Colaborador') name,
 count(distinct r.id) total,count(distinct r.id) filter(where pg.completed_at is not null) completed,
 count(distinct r.id) filter(where pg.completed_at is not null and pg.completion_timing='early') early,
 count(distinct r.id) filter(where pg.completed_at is not null and pg.completion_timing='met') met,
 count(distinct r.id) filter(where pg.completed_at is not null and coalesce(pg.completion_timing,'legacy')='legacy') legacy,
 jsonb_agg(distinct jsonb_build_object('resource_id',r.id,'title',case when a.id is not null and private.training_metadata_audience_v65(a.workspace_id,u,a.access_rules) then a.title when d.id is not null and private.training_metadata_audience_v65(d.workspace_id,u,d.access_rules) then d.title else 'Recurso no disponible o restringido' end,'reading_progress',case when pg.completed_at is not null then 100 else coalesce(pg.reading_progress,0) end,'seconds',coalesce(pg.seconds,0),'completion_seconds',pg.completion_seconds,'completion_target_seconds',pg.completion_target_seconds,'completion_timing',case when pg.completed_at is not null then coalesce(pg.completion_timing,'legacy') end,'completed_at',pg.completed_at)) resources
 from public.workspace_members m join public.training_templates t on t.workspace_id=m.workspace_id and t.active and (t.role_id=m.role_id or t.position_id=m.job_title_id)
 join public.training_resources r on r.workspace_id=m.workspace_id and r.id=any(t.resource_ids) and r.active
 left join public.knowledge_articles a on r.source_kind='article' and a.id=r.source_id and a.workspace_id=m.workspace_id and a.status='published'
 left join public.knowledge_documents d on r.source_kind='document' and d.id=r.source_id and d.workspace_id=m.workspace_id and d.status='published'
 left join public.training_progress pg on pg.workspace_id=m.workspace_id and pg.user_id=m.user_id and pg.resource_id=r.id and pg.version_id=coalesce(a.active_version_id,d.version_id)
 left join public.profiles pr on pr.id=m.user_id where m.workspace_id=p_workspace and m.active group by m.user_id,pr.full_name,pr.email
 )x),'[]'::jsonb));
 end if; return result;
end $$;

revoke all on function private.training_catalog(uuid,uuid) from public,anon,authenticated;
revoke all on function public.training_config(uuid,text,jsonb),public.training_position_plan(uuid,uuid,uuid[]),public.training_snapshot(uuid) from public,anon;
grant execute on function public.training_config(uuid,text,jsonb),public.training_position_plan(uuid,uuid,uuid[]),public.training_snapshot(uuid) to authenticated;
notify pgrst,'reload schema';

commit;


begin;
-- v17.30.66: explicit Jira assistant permission.
create or replace function private.role_default_permission(p_role public.app_role,p_permission text)
returns boolean language sql immutable security invoker set search_path=public,pg_temp as $$
select case
when p_role='superadmin' then true
when p_permission='use_assistant_jira' then p_role='dev'
when p_permission='view_training' then true
when p_permission='view_vacations' then p_role in ('admin','pm','dev','qa','consulta')
when p_permission='request_vacations' then p_role in ('admin','pm','dev','qa')
when p_role='admin' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets','delete_tickets','manage_sprints','qa_review','manage_helpdesk','manage_staff','manage_products','manage_settings','use_image_compressor')
when p_role='pm' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets','delete_tickets','manage_sprints','qa_review','manage_helpdesk')
when p_role='dev' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets')
when p_role='qa' then p_permission in ('view_dashboard','view_tickets','create_tickets','edit_tickets','qa_review')
when p_role='consulta' then p_permission in ('view_dashboard','view_tickets')
else false end;
$$;
create or replace function public.jira_assistant_context(p_workspace uuid,p_user uuid,p_question text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare q text:=translate(lower(p_question),'áéíóúüñ','aeiouun'); sources jsonb; guides jsonb; begin
 if not exists(select 1 from public.workspace_members where workspace_id=p_workspace and user_id=p_user and active) then raise exception 'Miembro activo requerido' using errcode='42501'; end if;
 if not private.member_has_permission(p_workspace,p_user,'use_assistant_jira') then raise exception 'No tienes permiso para utilizar Asistente + Jira.' using errcode='42501'; end if;
 with g(k,title,terms,body) as (values
 ('board','Tablero','tickets creados|ver tickets|lista de tickets|tablero|buscar tickets|consultar tickets|tickets cerrados','Abre Tablero en el menú. Selecciona un producto autorizado o Todos los autorizados; usa los filtros y abre un ticket para revisar sus detalles y comentarios.'),
 ('create','Crear ticket','crear ticket|nuevo ticket|agregar ticket|registrar ticket|levantar ticket','En Tablero utiliza Nuevo ticket o Crear, selecciona el producto autorizado y completa el formulario.'),
 ('backlog','Backlog / Sprints','backlog|sprint|planificar|pendientes de planificacion','Abre Backlog / Sprints en el menú; selecciona el sprint para consultar su planificación y actividades o el backlog para revisar pendientes.'),
 ('timeline','Cronograma','cronograma|calendario de tickets|fechas de entrega','Abre Cronograma para consultar las fechas de los tickets autorizados.'),
 ('overview','Resumen','resumen|dashboard|indicadores','Abre Resumen para consultar indicadores de trabajo de los productos autorizados.'),
 ('reports','Reportes / AI','reportes|estadisticas|informes','Abre Reportes / AI para consultar los reportes disponibles.'),
 ('knowledge','Knowledge','knowledge|articulos|procedimientos|manuales','Abre Knowledge y selecciona Artículos para consultar publicaciones autorizadas.'),
 ('documents','Documentos','documentos|archivos publicados|pdf','Abre Knowledge y selecciona Documentos; puedes buscar y previsualizar los archivos publicados autorizados.'),
 ('training','Capacitación','capacitacion|formacion|curso|lecturas obligatorias','Abre Capacitación en el menú lateral para consultar tus lecturas asignadas y registrar el progreso.'),
 ('image-compressor','Compresor de imágenes','comprimir|compresor|compresion|optimizar imagenes','Abre Compresor de imágenes; escribe un nombre de grupo opcional y añade las imágenes.'),
 ('helpdesk','Helpdesk / Mis solicitudes','helpdesk|soporte|solicitud de soporte|mis solicitudes','Abre Helpdesk o Mis solicitudes en el menú para consultar o crear solicitudes de soporte.'),
 ('mytasks','Mis tareas','mis tareas|tickets asignados|mis tickets','Abre Mis tareas para consultar tus actividades.'),
 ('mentioned','Mencionados','menciones|mencionados','Abre Mencionados para revisar los tickets o solicitudes en que se te ha mencionado.'),
 ('vacations','Vacaciones','vacaciones|solicitar vacaciones|dias libres','Abre Vacaciones para consultar tus solicitudes y las opciones disponibles.'),
 ('team','Staff y Roles','staff|roles|puestos|colaboradores|usuarios','Abre Staff y Roles para gestionar los usuarios, puestos y roles según tus permisos.'),
 ('catalogs','Campos y módulos','campos|catalogos|modulos de tickets','Abre Campos y módulos para administrar los catálogos autorizados.'),
 ('audit','Bitácora y sesiones','bitacora|sesiones|auditoria','Abre Bitácora y sesiones para revisar la actividad disponible.'),
 ('partners','Socios','socios|expedientes','Abre Socios para consultar los expedientes disponibles.'),
 ('settings','Configuración','configuracion|ajustes','Abre Configuración desde el menú lateral para revisar los ajustes autorizados.'),
 ('assistant','Asistente','asistente|trobbu ai','Abre Asistente para seleccionar Knowledge o Knowledge + Jira.')
 ) select coalesce(jsonb_agg(jsonb_build_object('module_key',k,'title',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then title end,'content',case when private.jira_assistant_module_allowed(p_workspace,p_user,k) then body end,'terms',terms,'version','Guía','allowed',private.jira_assistant_module_allowed(p_workspace,p_user,k)) order by k),'[]'::jsonb) into guides from g;
 with terms as (select distinct x from regexp_split_to_table(q,'[^a-z0-9-]+') x where length(x)>=3 and x not in ('que','para','con','los','las','del','una','por','como','donde','hay','tiene','tener','quiero','necesito','ticket','tickets','actividad','actividades','trabajo','trabajado','existe','duplicado','duplicados','sobre','este','esta','esto','informacion','puedes','puede','saber','cual','cuales','ver','buscar','creados','jira','trobbu','son','estan','esta','todos','todas','dame','lista','listar','muestra','mostrar','cuantos','cuantas','actual','activo','activos','sprint','backlog','vencidos','vencido','cerrados','cerrado','pendientes','pendiente','planificados','planificado')),
 allowed as (
 select t.*,s.name sprint_name,s.status::text sprint_state,s.end_date sprint_end, p.name product_name,
 translate(lower(concat_ws(' ',t.ticket_key,t.title,t.description,array_to_string(t.labels,' '))),'áéíóúüñ','aeiouun') haystack
 from public.tickets t join public.products p on p.id=t.product_id and p.workspace_id=t.workspace_id left join public.sprints s on s.id=t.sprint_id and s.workspace_id=t.workspace_id
 where t.workspace_id=p_workspace and private.member_has_permission(p_workspace,p_user,'view_tickets') and private.member_has_product_access(p_workspace,p_user,t.product_id) and (private.jira_assistant_module_allowed(p_workspace,p_user,'board') or (private.jira_assistant_module_allowed(p_workspace,p_user,'mytasks') and p_user in (t.reporter_id,t.dev_owner_id,t.qa_owner_id)))
 ), ranked as (
 select a.*,case when a.ticket_key is not null and strpos(q,lower(a.ticket_key))>0 then 100 else 0 end
 + (select coalesce(sum(case when strpos(translate(lower(a.title),'áéíóúüñ','aeiouun'),x)>0 then 5 when strpos(a.haystack,x)>0 then 2 else 1 end),0) from terms where strpos(a.haystack,x)>0 or exists(select 1 from public.ticket_comments c where c.ticket_id=a.id and strpos(translate(lower(c.body),'áéíóúüñ','aeiouun'),x)>0)) score
 from allowed a
 ), picked as (
 select * from ranked where score>0 or (not exists(select 1 from terms) and ((q~'vencid' and status<>'closed' and due_date<(now() at time zone 'America/Merida')::date) or (q~'sprint' and sprint_state='active') or (q~'backlog' and sprint_id is null and status<>'closed') or (q~'cerrad' and status='closed')))
 order by score desc,updated_at desc,id limit 16
 )
 select coalesce(jsonb_agg(jsonb_build_object('ticket_id',a.id,'title',coalesce(a.ticket_key,'Ticket')||' · '||a.title,'version',a.status::text,'published_at',a.updated_at,'content',
 concat_ws(E'\n','Clave: '||a.ticket_key,'Producto: '||a.product_name,'Estado: '||a.status::text,'Sprint: '||coalesce(a.sprint_name,'Sin sprint'),'Estado del sprint: '||coalesce(a.sprint_state,'No planificado'),'Entrega: '||coalesce(a.due_date::text,'Sin fecha'),'Vencido: '||case when a.status<>'closed' and a.due_date<(now() at time zone 'America/Merida')::date then 'Sí' else 'No' end,'Descripción: '||left(coalesce(a.description,''),4500),'Historial de estados: '||coalesce((select string_agg(concat_ws(' ',x.from_value,'→',x.to_value,x.created_at::date),'; ' order by x.created_at) from (select from_value,to_value,created_at from public.ticket_activity where ticket_id=a.id and action='status_changed' order by created_at desc limit 10)x),'Sin transiciones registradas'),'Comentarios recientes: '||coalesce((select string_agg(left(c.body,1000),E'\n' order by c.created_at) from (select body,created_at from public.ticket_comments where ticket_id=a.id order by created_at desc limit 5)c),'Sin comentarios'))) order by a.score desc,a.updated_at desc),'[]'::jsonb) into sources from picked a;
 return jsonb_build_object('sources',sources,'guides',guides,'hash',md5(sources::text||guides::text));
end $$;
create or replace function public.ai_chat_jira_allowed(p_workspace uuid,p_user uuid) returns boolean
language sql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
 select private.member_has_permission(p_workspace,p_user,'use_assistant_jira')
$$;
revoke all on function public.ai_chat_jira_allowed(uuid,uuid) from public,anon,authenticated;
grant execute on function public.ai_chat_jira_allowed(uuid,uuid) to service_role;
revoke all on function public.jira_assistant_context(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.jira_assistant_context(uuid,uuid,text) to service_role;

drop policy if exists ai_chat_own_read on public.ai_chat_turns;
create policy ai_chat_own_read on public.ai_chat_turns for select to authenticated using(not slack_quarantined and not quarantined and user_id=(select auth.uid()) and private.is_workspace_member(workspace_id) and ((assistant_scope<>'jira' and not exists(select 1 from jsonb_array_elements(sources) z where z ? 'ticket_id' or z ? 'module_key')) or private.member_has_permission(workspace_id,(select auth.uid()),'use_assistant_jira')) and not exists(select 1 from jsonb_array_elements(sources) x where not (case
 when x ? 'ticket_id' then exists(select 1 from public.tickets t where t.id::text=x->>'ticket_id' and t.workspace_id=ai_chat_turns.workspace_id and private.has_workspace_permission(t.workspace_id,'view_tickets') and private.has_product_access(t.workspace_id,t.product_id) and (private.jira_assistant_module_allowed(t.workspace_id,(select auth.uid()),'board') or (private.jira_assistant_module_allowed(t.workspace_id,(select auth.uid()),'mytasks') and (select auth.uid()) in (t.reporter_id,t.dev_owner_id,t.qa_owner_id))))
 when x ? 'module_key' then private.jira_assistant_module_allowed(ai_chat_turns.workspace_id,(select auth.uid()),x->>'module_key')
 when x ? 'document_id' and x->>'document_id' is not null then exists(select 1 from public.knowledge_documents d where d.id::text=x->>'document_id' and d.version_id::text=x->>'version_id' and d.workspace_id=ai_chat_turns.workspace_id and d.status='published' and d.processing_state='ready' and private.knowledge_audience_v27(d.workspace_id,d.access_rules))
 else exists(select 1 from public.knowledge_articles a where a.id::text=x->>'article_id' and a.workspace_id=ai_chat_turns.workspace_id and a.status='published' and private.knowledge_audience_v27(a.workspace_id,a.access_rules)) end)));
notify pgrst,'reload schema';

commit;


-- v17.30.68 · Infrastructure, recurring payments and funding reconciliation
begin;
-- Infraestructura financiera: permisos independientes, datos por workspace.
create table if not exists public.infra_providers (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 name text not null check(length(trim(name)) between 1 and 180), legal_name text not null default '', details text not null default '', active boolean not null default true,
 created_at timestamptz not null default now(), unique(workspace_id,id)
);
create table if not exists public.infra_services (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 provider_id uuid not null, name text not null check(length(trim(name)) between 1 and 180), product_ids uuid[] not null check(cardinality(product_ids)>0),
 description text not null default '', months integer not null check(months in(1,2,3,4,6,12)), first_period date not null, first_due date not null,
 amount numeric(16,2) not null check(amount>0), currency text not null check(currency in('MXN','USD')), fx numeric(16,6) not null check(fx>0),
 department text not null default 'Desarrollo de Software', active boolean not null default true, created_at timestamptz not null default now(),
 unique(workspace_id,id), foreign key(workspace_id,provider_id) references public.infra_providers(workspace_id,id),
 check(first_due>=first_period)
);
create table if not exists public.infra_cycles (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null, service_id uuid not null, cycle_no integer not null check(cycle_no>=0),
 period_start date not null, period_end date not null, due_date date not null, provider_name text not null, service_name text not null,
 product_names text not null, department text not null, description text not null, months integer not null,
 estimate_amount numeric(16,2) not null check(estimate_amount>0), estimate_currency text not null check(estimate_currency in('MXN','USD')), estimate_fx numeric(16,6) not null check(estimate_fx>0),
 requested_on date, requested_by uuid, requested_name text, required_on date, request_notes text, request_amount numeric(16,2), request_currency text, request_fx numeric(16,6),
 paid_on date, paid_by uuid, paid_amount numeric(16,2), paid_currency text, paid_fx numeric(16,6), payment_reference text, payment_evidence text,
 created_at timestamptz not null default now(), unique(workspace_id,id), unique(service_id,cycle_no), foreign key(workspace_id,service_id) references public.infra_services(workspace_id,id),
 check(period_end>=period_start),check(paid_amount is null or paid_amount>0),check(paid_fx is null or paid_fx>0)
);
create table if not exists public.infra_funds (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade, label text not null check(length(trim(label)) between 1 and 180),
 requested_on date not null, requested_amount numeric(16,2) not null check(requested_amount>0), requested_currency text not null check(requested_currency in('MXN','USD')), requested_fx numeric(16,6) not null check(requested_fx>0),
 received_on date, received_amount numeric(16,2), received_currency text check(received_currency in('MXN','USD')), received_fx numeric(16,6),
 reference text not null default '', evidence_path text, created_by uuid not null default auth.uid(), created_at timestamptz not null default now(), unique(workspace_id,id),
 check((received_on is null and received_amount is null and received_currency is null and received_fx is null) or (received_on is not null and received_amount>0 and received_currency is not null and received_fx>0))
);
create table if not exists public.infra_allocations (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null, cycle_id uuid not null, fund_id uuid not null, amount_mxn numeric(16,2) not null check(amount_mxn>0),
 created_by uuid not null, created_at timestamptz not null default now(),
 foreign key(workspace_id,cycle_id) references public.infra_cycles(workspace_id,id), foreign key(workspace_id,fund_id) references public.infra_funds(workspace_id,id), unique(cycle_id,fund_id)
);
create index if not exists infra_cycles_scope on public.infra_cycles(workspace_id,due_date);
create index if not exists infra_funds_scope on public.infra_funds(workspace_id,received_on);
create index if not exists infra_alloc_funds on public.infra_allocations(fund_id);
create index if not exists infra_alloc_scope on public.infra_allocations(workspace_id,cycle_id);
-- Explicit workspace-wide financial access. Shared services are not duplicated by product.
create or replace function private.infra_can(p_workspace uuid,p_user uuid,p_manage boolean default false) returns boolean
language sql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
 select private.member_has_permission(p_workspace,p_user,'manage_infrastructure') or (not p_manage and private.member_has_permission(p_workspace,p_user,'view_infrastructure'))
$$;
revoke all on function private.infra_can(uuid,uuid,boolean) from public,anon;
grant execute on function private.infra_can(uuid,uuid,boolean) to authenticated,service_role;
do $$ declare t text; begin
 foreach t in array array['infra_providers','infra_services','infra_cycles','infra_funds','infra_allocations'] loop
 execute format('alter table public.%I enable row level security',t);
 execute format('revoke all on public.%I from anon,authenticated',t);
 execute format('grant select on public.%I to authenticated',t);
 execute format('drop policy if exists infra_read on public.%I',t);
 execute format('create policy infra_read on public.%I for select to authenticated using (private.infra_can(workspace_id,(select auth.uid()),false))',t);
 end loop;
 foreach t in array array['infra_providers','infra_services'] loop
 execute format('grant insert,update on public.%I to authenticated',t);
 execute format('drop policy if exists infra_write on public.%I',t);
 execute format('drop policy if exists infra_add on public.%I',t);
 execute format('create policy infra_write on public.%I for update to authenticated using (private.infra_can(workspace_id,(select auth.uid()),true)) with check (private.infra_can(workspace_id,(select auth.uid()),true))',t);
 execute format('create policy infra_add on public.%I for insert to authenticated with check (private.infra_can(workspace_id,(select auth.uid()),true))',t);
 end loop;
end $$;
create or replace function private.infra_service_validate() returns trigger language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 if exists(select 1 from unnest(new.product_ids) p where not exists(select 1 from public.products x where x.id=p and x.workspace_id=new.workspace_id)) then raise exception 'Producto fuera del espacio de trabajo';end if;
 if tg_op='UPDATE' and (new.workspace_id,new.id,new.first_period,new.first_due,new.months) is distinct from (old.workspace_id,old.id,old.first_period,old.first_due,old.months) then raise exception 'Para cambiar la periodicidad, archiva el servicio y registra otro'; end if;
 return new;
end $$;
drop trigger if exists infra_service_validate on public.infra_services;
create trigger infra_service_validate before insert or update on public.infra_services for each row execute function private.infra_service_validate();
-- Calendar weekdays; a per-workspace holiday calendar also excludes configured holidays.
create table if not exists public.infra_holidays(workspace_id uuid not null references public.workspaces(id) on delete cascade, day date not null, label text not null default '', primary key(workspace_id,day));
alter table public.infra_holidays enable row level security;
grant select,insert,delete on public.infra_holidays to authenticated;
drop policy if exists infra_holiday_read on public.infra_holidays;
create policy infra_holiday_read on public.infra_holidays for select to authenticated using(private.infra_can(workspace_id,(select auth.uid()),false));
drop policy if exists infra_holiday_write on public.infra_holidays;
create policy infra_holiday_write on public.infra_holidays for all to authenticated using(private.infra_can(workspace_id,(select auth.uid()),true)) with check(private.infra_can(workspace_id,(select auth.uid()),true));
create or replace function private.infra_business_before(w uuid,d date,n int) returns date language plpgsql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
declare x date:=d; i int:=0;
begin while i<n loop x:=x-1; if extract(isodow from x)<6 and not exists(select 1 from public.infra_holidays h where h.workspace_id=w and h.day=x) then i:=i+1;end if;end loop;return x;end $$;
create or replace function private.infra_mxn(a numeric,c text,fx numeric) returns numeric language sql immutable as $$select round(case when c='USD' then a*fx else a end,2)$$;
-- A calendar anchored at the first date avoids day-of-month drift in February.
create or replace function private.infra_generate(w uuid default null) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare s record; i int; d date; p date; today date:=(now() at time zone 'America/Merida')::date;
begin
 for s in select a.*, coalesce(nullif(b.legal_name,''),b.name) vendor,(select string_agg(x.name,', ' order by x.name) from public.products x where x.id=any(a.product_ids) and x.workspace_id=a.workspace_id) names from public.infra_services a join public.infra_providers b on b.id=a.provider_id and b.workspace_id=a.workspace_id where a.active and (w is null or a.workspace_id=w) loop
  select coalesce(max(cycle_no)+1,0) into i from public.infra_cycles where service_id=s.id;
  for k in 1..240 loop
   d:=(s.first_due+make_interval(months=>i*s.months))::date;
   p:=(s.first_period+make_interval(months=>i*s.months))::date;
   -- Keep all overdue cycles and one future cycle available.
   if i>0 and exists(select 1 from public.infra_cycles c where c.service_id=s.id and c.due_date>today and c.paid_on is null) then exit;end if;
   insert into public.infra_cycles(workspace_id,service_id,cycle_no,period_start,period_end,due_date,provider_name,service_name,product_names,department,description,months,estimate_amount,estimate_currency,estimate_fx)
   values(s.workspace_id,s.id,i,p,(s.first_period+make_interval(months=>(i+1)*s.months))::date-1,d,s.vendor,s.name,coalesce(s.names,''),s.department,s.description,s.months,s.amount,s.currency,s.fx) on conflict(service_id,cycle_no) do nothing;
   i:=i+1;exit when d>today;
  end loop;
 end loop;
end $$;
revoke all on function private.infra_generate(uuid) from public,anon,authenticated;
create or replace function public.infra_refresh(w uuid) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;perform private.infra_generate(w);end $$;
create or replace function public.infra_request(w uuid,c uuid,a numeric,cur text,fx numeric,notes text) returns public.infra_cycles language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles; today date:=(now() at time zone 'America/Merida')::date;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 if a is null or a<=0 or cur not in('USD','MXN') or fx is null or fx<=0 then raise exception 'Monto, moneda y TC válidos requeridos';end if;
 update public.infra_cycles set requested_on=today,requested_by=auth.uid(),requested_name=coalesce((select full_name from public.profiles where id=auth.uid()),'Solicitante'),required_on=due_date-2,request_amount=a,request_currency=cur,request_fx=fx,request_notes=left(coalesce(notes,''),1500)
 where id=c and workspace_id=w and paid_on is null and requested_on is null returning * into r;
 if r.id is null then raise exception 'La solicitud ya fue generada o el servicio ya está pagado';end if;return r;
end $$;
create or replace function public.infra_payment(w uuid,c uuid,a numeric,cur text,fx numeric,paid date,ref text,evidence text) returns public.infra_cycles language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 if a is null or a<=0 or cur not in('USD','MXN') or fx is null or fx<=0 or paid is null or paid>(now() at time zone 'America/Merida')::date then raise exception 'Datos de pago inválidos';end if;
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 update public.infra_cycles set paid_on=paid,paid_by=auth.uid(),paid_amount=a,paid_currency=cur,paid_fx=fx,payment_reference=left(coalesce(ref,''),500),payment_evidence=evidence
 where workspace_id=w and id=c and paid_on is null returning * into r;
 if r.id is null then raise exception 'Pago ya registrado o inexistente';end if;
 perform private.infra_generate(w);return r;
end $$;
create or replace function public.infra_fund(w uuid,f uuid,label text,req_date date,req_amount numeric,req_cur text,req_fx numeric,rec_date date,rec_amount numeric,rec_cur text,rec_fx numeric,ref text,evidence text) returns public.infra_funds language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_funds;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 if rec_date is not null and (rec_date>(now() at time zone 'America/Merida')::date or rec_date<req_date) then raise exception 'Fecha de fondeo inválida'; end if;
 if f is null then
 insert into public.infra_funds(workspace_id,label,requested_on,requested_amount,requested_currency,requested_fx,received_on,received_amount,received_currency,received_fx,reference,evidence_path) values(w,label,req_date,req_amount,req_cur,req_fx,rec_date,rec_amount,rec_cur,rec_fx,coalesce(ref,''),evidence) returning * into r;
 else
 update public.infra_funds set received_on=rec_date,received_amount=rec_amount,received_currency=rec_cur,received_fx=rec_fx,reference=coalesce(ref,''),evidence_path=coalesce(evidence,evidence_path) where workspace_id=w and id=f and received_on is null returning * into r;
 end if;
 if r.id is null then raise exception 'Fondeo inexistente o ya recibido';end if;return r;
end $$;
create or replace function public.infra_allocate(w uuid,c uuid,f uuid,a numeric) returns public.infra_allocations language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p public.infra_cycles; b public.infra_funds; r public.infra_allocations; u numeric; v numeric;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 select * into p from public.infra_cycles where workspace_id=w and id=c and paid_on is not null for update;
 select * into b from public.infra_funds where workspace_id=w and id=f and received_on is not null for update;
 if p.id is null or b.id is null or a is null or a<=0 then raise exception 'Selecciona un pago y un fondeo recibido válidos';end if;
 select coalesce(sum(amount_mxn),0) into u from public.infra_allocations where cycle_id=c;
 select coalesce(sum(amount_mxn),0) into v from public.infra_allocations where fund_id=f;
 if a>private.infra_mxn(p.paid_amount,p.paid_currency,p.paid_fx)-u or a>private.infra_mxn(b.received_amount,b.received_currency,b.received_fx)-v then raise exception 'El importe supera el saldo disponible del fondeo o el pago pendiente de conciliar';end if;
 insert into public.infra_allocations(workspace_id,cycle_id,fund_id,amount_mxn,created_by) values(w,c,f,a,auth.uid()) on conflict(cycle_id,fund_id) do update set amount_mxn=infra_allocations.amount_mxn+excluded.amount_mxn returning * into r;return r;
end $$;
-- Cron runs on DB, not dependent on open sessions; notification per cycle/user is idempotent.
create or replace function private.infra_daily() returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare today date:=(now() at time zone 'America/Merida')::date;
begin
 perform private.infra_generate(null);
 insert into public.notifications(workspace_id,user_id,type,category,title,body,metadata,dedupe_key)
 select c.workspace_id,m.user_id,'infra_due','infrastructure','Infraestructura · pago próximo',c.service_name||' · vence '||to_char(c.due_date,'DD/MM/YYYY')||'. Revisa la solicitud de pago.',jsonb_build_object('entity_type','infrastructure','entity_id',c.id),'infra_due:'||c.id
 from public.infra_cycles c join public.infra_services s on s.id=c.service_id join public.workspace_members m on m.workspace_id=c.workspace_id and m.active
 where c.paid_on is null and s.active and today>=private.infra_business_before(c.workspace_id,c.due_date,10) and private.infra_can(c.workspace_id,m.user_id,false)
 on conflict do nothing;
end $$;
revoke all on function private.infra_daily() from public,anon,authenticated;
create extension if not exists pg_cron;
do $$ begin
 if not exists(select 1 from cron.job where jobname='trobbu-infra-daily') then perform cron.schedule('trobbu-infra-daily','0 14 * * *','select private.infra_daily()');end if;
end $$;
do $$ declare r record; begin for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in('infra_refresh','infra_request','infra_payment','infra_fund','infra_allocate') loop execute format('revoke all on function %s from public,anon',r.sig);execute format('grant execute on function %s to authenticated',r.sig);end loop;end $$;
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('infra-evidence','infra-evidence',false,15728640,array['application/pdf','image/jpeg','image/png','image/webp','image/gif']) on conflict(id) do nothing;
drop policy if exists infra_evidence_read on storage.objects;
create policy infra_evidence_read on storage.objects for select to authenticated using(bucket_id='infra-evidence' and case when split_part(name,'/',1)~'^[0-9a-fA-F-]{36}$' then private.infra_can(split_part(name,'/',1)::uuid,(select auth.uid()),false) else false end);
drop policy if exists infra_evidence_insert on storage.objects;
create policy infra_evidence_insert on storage.objects for insert to authenticated with check(bucket_id='infra-evidence' and case when split_part(name,'/',1)~'^[0-9a-fA-F-]{36}$' then private.infra_can(split_part(name,'/',1)::uuid,(select auth.uid()),true) else false end);
notify pgrst,'reload schema';
commit;

begin;
-- Prevent scope/id updates; manage only catalog fields.
revoke update on public.infra_providers,public.infra_services from authenticated;
grant update(name,legal_name,details,active) on public.infra_providers to authenticated;
grant update(provider_id,name,product_ids,description,amount,currency,fx,department,active) on public.infra_services to authenticated;
-- Receipt fields must be complete; actual receipt evidence is mandatory.
alter table public.infra_funds drop constraint if exists infra_funds_complete_receipt;
alter table public.infra_funds add constraint infra_funds_complete_receipt check (
 (received_on is null and received_amount is null and received_currency is null and received_fx is null)
 or (received_on is not null and received_amount is not null and received_amount>0 and received_currency is not null and received_fx is not null and received_fx>0 and evidence_path is not null)
);
-- Secure evidence links must name an existing object in the correct workspace, not a guessed path.
create or replace function private.infra_evidence_validate() returns trigger language plpgsql security definer set search_path=pg_catalog,public,storage,pg_temp as $$
declare path text;
begin
 if tg_table_name='infra_funds' then path:=new.evidence_path;else path:=new.payment_evidence;end if;
 if path is not null and (split_part(path,'/',1)<>new.workspace_id::text or not exists(select 1 from storage.objects where bucket_id='infra-evidence' and name=path)) then raise exception 'Comprobante no encontrado en el espacio de trabajo';end if;
 return new;
end $$;
revoke all on function private.infra_evidence_validate() from public,anon,authenticated;
drop trigger if exists infra_evidence_validate on public.infra_funds;
create trigger infra_evidence_validate before insert or update of evidence_path on public.infra_funds for each row execute function private.infra_evidence_validate();
drop trigger if exists infra_evidence_validate on public.infra_cycles;
create trigger infra_evidence_validate before insert or update of payment_evidence on public.infra_cycles for each row execute function private.infra_evidence_validate();
-- Unrequested future cycles follow catalog updates; requested/paid records remain immutable snapshots.
create or replace function private.infra_service_update_snapshot() returns trigger language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 update public.infra_cycles c set provider_name=coalesce(nullif(p.legal_name,''),p.name), service_name=new.name,product_names=coalesce((select string_agg(x.name,', ' order by x.name) from public.products x where x.workspace_id=new.workspace_id and x.id=any(new.product_ids)),''),department=new.department,description=new.description,estimate_amount=new.amount,estimate_currency=new.currency,estimate_fx=new.fx
 from public.infra_providers p where p.workspace_id=new.workspace_id and p.id=new.provider_id and c.service_id=new.id and c.requested_on is null and c.paid_on is null and c.due_date>=(now() at time zone 'America/Merida')::date;
 return new;
end $$;
revoke all on function private.infra_service_update_snapshot() from public,anon,authenticated;
drop trigger if exists infra_service_update_snapshot on public.infra_services;
create trigger infra_service_update_snapshot after update on public.infra_services for each row execute function private.infra_service_update_snapshot();
revoke all on function private.infra_service_validate() from public,anon,authenticated;
notify pgrst,'reload schema';
commit;


-- v17.30.69: firma personal, historial de exportaciones y conciliación MXN
begin;
-- Signatures belong to each authenticated requester, not to a shared workspace.
create table if not exists public.infra_signatures (
 workspace_id uuid not null references public.workspaces(id) on delete cascade,
 user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
 png_base64 text not null check(length(png_base64) between 24 and 700000 and png_base64 ~ '^iVBORw0KGgo[A-Za-z0-9+/=]+$'),
 width integer not null check(width between 1 and 1200),height integer not null check(height between 1 and 1200),
 updated_at timestamptz not null default now(),primary key(workspace_id,user_id)
);
alter table public.infra_signatures enable row level security;
revoke all on public.infra_signatures from public,anon,authenticated;
grant select,insert,update,delete on public.infra_signatures to authenticated;
drop policy if exists own_infra_signature on public.infra_signatures;
create policy own_infra_signature on public.infra_signatures for all to authenticated
 using(user_id=(select auth.uid()) and private.infra_can(workspace_id,(select auth.uid()),true))
 with check(user_id=(select auth.uid()) and private.infra_can(workspace_id,(select auth.uid()),true));
-- Append-only log of actually generated workbooks. Legacy requests remain intact.
create table if not exists public.infra_exports (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null, cycle_id uuid not null,
 generated_by uuid not null, generated_name text not null, generated_at timestamptz not null default now(),
 amount_mxn numeric(16,2) not null, source_amount numeric(16,2) not null,source_currency text not null,fx numeric(16,6) not null,
 signed boolean not null default false,
 foreign key(workspace_id,cycle_id) references public.infra_cycles(workspace_id,id)
);
create index if not exists infra_exports_scope on public.infra_exports(workspace_id,cycle_id,generated_at desc);
alter table public.infra_exports enable row level security;
revoke all on public.infra_exports from public,anon,authenticated;
grant select on public.infra_exports to authenticated;
drop policy if exists infra_export_read on public.infra_exports;
create policy infra_export_read on public.infra_exports for select to authenticated using(private.infra_can(workspace_id,(select auth.uid()),false));
create or replace function public.infra_log_export(w uuid,c uuid,with_signature boolean) returns uuid language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles; x uuid;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 select * into r from public.infra_cycles where workspace_id=w and id=c and requested_on is not null;
 if r.id is null then raise exception 'Solicitud no encontrada';end if;
 if with_signature and (r.requested_by is distinct from auth.uid() or not exists(select 1 from public.infra_signatures where workspace_id=w and user_id=auth.uid())) then raise exception 'Solo el solicitante puede firmar su propia solicitud';end if;
 insert into public.infra_exports(workspace_id,cycle_id,generated_by,generated_name,amount_mxn,source_amount,source_currency,fx,signed)
 values(w,c,auth.uid(),coalesce((select full_name from public.profiles where id=auth.uid()),'Usuario'),private.infra_mxn(r.request_amount,r.request_currency,r.request_fx),r.request_amount,r.request_currency,r.request_fx,coalesce(with_signature,false)) returning id into x;
 return x;
end $$;
revoke all on function public.infra_log_export(uuid,uuid,boolean) from public,anon;
grant execute on function public.infra_log_export(uuid,uuid,boolean) to authenticated;
-- Automatic matching, oldest received funds and paid cycles first. Existing allocations are never removed.
create or replace function private.infra_auto_allocate(w uuid) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p record; f record; need numeric; avail numeric; amt numeric;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 for p in select c.id,private.infra_mxn(c.paid_amount,c.paid_currency,c.paid_fx)-coalesce((select sum(a.amount_mxn) from public.infra_allocations a where a.cycle_id=c.id),0) remaining from public.infra_cycles c where c.workspace_id=w and c.paid_on is not null order by c.paid_on,c.created_at,c.id loop
  need:=p.remaining; if need<=0 then continue;end if;
  for f in select b.id,private.infra_mxn(b.received_amount,b.received_currency,b.received_fx)-coalesce((select sum(a.amount_mxn) from public.infra_allocations a where a.fund_id=b.id),0) remaining from public.infra_funds b where b.workspace_id=w and b.received_on is not null order by b.received_on,b.created_at,b.id loop
   avail:=f.remaining; if avail<=0 then continue;end if; amt:=least(need,avail);
   insert into public.infra_allocations(workspace_id,cycle_id,fund_id,amount_mxn,created_by) values(w,p.id,f.id,amt,auth.uid()) on conflict(cycle_id,fund_id) do update set amount_mxn=infra_allocations.amount_mxn+excluded.amount_mxn;
   need:=need-amt;exit when need<=0;
  end loop;
 end loop;
end $$;
revoke all on function private.infra_auto_allocate(uuid) from public,anon,authenticated;
create or replace function public.infra_reconcile(w uuid) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$begin perform private.infra_auto_allocate(w);end $$;
revoke all on function public.infra_reconcile(uuid) from public,anon;
grant execute on function public.infra_reconcile(uuid) to authenticated;
create or replace function public.infra_payment(w uuid,c uuid,a numeric,cur text,fx numeric,paid date,ref text,evidence text) returns public.infra_cycles language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if a is null or a<=0 or cur not in('USD','MXN') or fx is null or fx<=0 or paid is null or paid>(now() at time zone 'America/Merida')::date then raise exception 'Datos de pago inválidos';end if;
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 update public.infra_cycles set paid_on=paid,paid_by=auth.uid(),paid_amount=a,paid_currency=cur,paid_fx=fx,payment_reference=left(coalesce(ref,''),500),payment_evidence=evidence
 where workspace_id=w and id=c and paid_on is null returning * into r;
 if r.id is null then raise exception 'Pago ya registrado o inexistente';end if;
 perform private.infra_generate(w);perform private.infra_auto_allocate(w);return r;
end $$;
create or replace function public.infra_fund(w uuid,f uuid,label text,req_date date,req_amount numeric,req_cur text,req_fx numeric,rec_date date,rec_amount numeric,rec_cur text,rec_fx numeric,ref text,evidence text) returns public.infra_funds language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_funds;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 if rec_date is not null and (rec_date>(now() at time zone 'America/Merida')::date or rec_date<req_date) then raise exception 'Fecha de fondeo inválida'; end if;
 -- Old requests in USD can still be confirmed in MXN. New requests and receipts are MXN only.
 if (f is null and (req_cur is distinct from 'MXN' or req_fx is distinct from 1)) or (rec_date is not null and (rec_cur is distinct from 'MXN' or rec_fx is distinct from 1)) then raise exception 'Los fondeos internos deben registrarse en MXN';end if;
 if f is null then
 insert into public.infra_funds(workspace_id,label,requested_on,requested_amount,requested_currency,requested_fx,received_on,received_amount,received_currency,received_fx,reference,evidence_path) values(w,label,req_date,req_amount,req_cur,req_fx,rec_date,rec_amount,rec_cur,rec_fx,coalesce(ref,''),evidence) returning * into r;
 else
 update public.infra_funds set received_on=rec_date,received_amount=rec_amount,received_currency=rec_cur,received_fx=rec_fx,reference=coalesce(ref,''),evidence_path=coalesce(evidence,evidence_path) where workspace_id=w and id=f and received_on is null returning * into r;
 end if;
 if r.id is null then raise exception 'Fondeo inexistente o ya recibido';end if;if r.received_on is not null then perform private.infra_auto_allocate(w);end if;return r;
end $$;
create or replace function public.infra_allocate(w uuid,c uuid,f uuid,a numeric) returns public.infra_allocations language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p public.infra_cycles; b public.infra_funds; r public.infra_allocations; u numeric; v numeric;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into p from public.infra_cycles where workspace_id=w and id=c and paid_on is not null for update;
 select * into b from public.infra_funds where workspace_id=w and id=f and received_on is not null for update;
 if p.id is null or b.id is null or a is null or a<=0 then raise exception 'Selecciona un pago y un fondeo recibido válidos';end if;
 select coalesce(sum(amount_mxn),0) into u from public.infra_allocations where cycle_id=c;
 select coalesce(sum(amount_mxn),0) into v from public.infra_allocations where fund_id=f;
 if a>private.infra_mxn(p.paid_amount,p.paid_currency,p.paid_fx)-u or a>private.infra_mxn(b.received_amount,b.received_currency,b.received_fx)-v then raise exception 'El importe supera el saldo disponible del fondeo o el pago pendiente de conciliar';end if;
 insert into public.infra_allocations(workspace_id,cycle_id,fund_id,amount_mxn,created_by) values(w,c,f,a,auth.uid()) on conflict(cycle_id,fund_id) do update set amount_mxn=infra_allocations.amount_mxn+excluded.amount_mxn returning * into r;return r;
end $$;
notify pgrst,'reload schema';
commit;

-- v17.30.71: vinculación opcional de fondeos al pago
begin;
-- New optional-allocation entrypoint: the payment and all explicit applications commit together.
create or replace function public.infra_payment_funded(w uuid,c uuid,a numeric,cur text,fx numeric,paid date,ref text,evidence text,sources jsonb default '[]'::jsonb)
returns public.infra_cycles language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles; item jsonb; fid uuid; amt numeric; seen uuid[]:='{}'; total numeric:=0; effective numeric;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if a is null or a::text in ('NaN','Infinity','-Infinity') or a<=0 or a<>round(a,2) or cur is null or cur not in ('USD','MXN') or paid is null or paid>(now() at time zone 'America/Merida')::date then raise exception 'Datos de pago inválidos';end if;
 if cur='MXN' then fx:=1;end if;
 if fx is null or fx::text in ('NaN','Infinity','-Infinity') or fx<=0 or fx<>round(fx,6) then raise exception 'Tipo de cambio inválido';end if;
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 if sources is null or jsonb_typeof(sources)<>'array' then raise exception 'Fondeos inválidos';end if;
 if jsonb_array_length(sources)>100 then raise exception 'Máximo 100 fondeos por pago';end if;
 effective:=private.infra_mxn(a,cur,fx);
 for item in select value from jsonb_array_elements(sources) loop
  if jsonb_typeof(item)<>'object' or jsonb_typeof(item->'fund_id') is distinct from 'string' or jsonb_typeof(item->'amount_mxn') is distinct from 'number' then raise exception 'Selecciona un fondeo y su importe en MXN';end if;
  fid:=(item->>'fund_id')::uuid;amt:=(item->>'amount_mxn')::numeric;
  if fid is null or amt is null or amt<=0 or amt<>round(amt,2) or fid=any(seen) then raise exception 'Fondeo duplicado o importe inválido';end if;
  seen:=array_append(seen,fid);total:=total+amt;
  if total>effective then raise exception 'El importe aplicado supera el total del pago';end if;
 end loop;
 update public.infra_cycles set paid_on=paid,paid_by=auth.uid(),paid_amount=a,paid_currency=cur,paid_fx=fx,payment_reference=left(coalesce(ref,''),500),payment_evidence=evidence
 where workspace_id=w and id=c and paid_on is null returning * into r;
 if r.id is null then raise exception 'Pago ya registrado o inexistente';end if;
 -- infra_allocate checks authorization, workspace, receipt, and available balance under the same lock.
 for item in select value from jsonb_array_elements(sources) loop
  perform public.infra_allocate(w,c,(item->>'fund_id')::uuid,(item->>'amount_mxn')::numeric);
 end loop;
 perform private.infra_generate(w);
 return r;
end $$;
revoke all on function public.infra_payment_funded(uuid,uuid,numeric,text,numeric,date,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.infra_payment_funded(uuid,uuid,numeric,text,numeric,date,text,text,jsonb) to authenticated;
-- Receiving new funds must not silently assign them to a payment whose source was intentionally left optional.
-- The existing explicit "Conciliar pendientes" RPC remains available for opt-in FIFO reconciliation.
create or replace function public.infra_fund(w uuid,f uuid,label text,req_date date,req_amount numeric,req_cur text,req_fx numeric,rec_date date,rec_amount numeric,rec_cur text,rec_fx numeric,ref text,evidence text) returns public.infra_funds language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_funds;
begin
 if auth.uid() is null or not private.infra_can(w,auth.uid(),true) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 if rec_date is not null and (rec_date>(now() at time zone 'America/Merida')::date or rec_date<req_date) then raise exception 'Fecha de fondeo inválida'; end if;
 -- Old requests in USD can still be confirmed in MXN. New requests and receipts are MXN only.
 if (f is null and (req_cur is distinct from 'MXN' or req_fx is distinct from 1)) or (rec_date is not null and (rec_cur is distinct from 'MXN' or rec_fx is distinct from 1)) then raise exception 'Los fondeos internos deben registrarse en MXN';end if;
 if f is null then
 insert into public.infra_funds(workspace_id,label,requested_on,requested_amount,requested_currency,requested_fx,received_on,received_amount,received_currency,received_fx,reference,evidence_path) values(w,label,req_date,req_amount,req_cur,req_fx,rec_date,rec_amount,rec_cur,rec_fx,coalesce(ref,''),evidence) returning * into r;
 else
 update public.infra_funds set received_on=rec_date,received_amount=rec_amount,received_currency=rec_cur,received_fx=rec_fx,reference=coalesce(ref,''),evidence_path=coalesce(evidence,evidence_path) where workspace_id=w and id=f and received_on is null returning * into r;
 end if;
 if r.id is null then raise exception 'Fondeo inexistente o ya recibido';end if;return r;
end $$;
notify pgrst,'reload schema';
commit;

-- v17.30.72: plantilla de correo de confirmación de pago
begin;
create table if not exists public.infra_mail_templates (
 workspace_id uuid primary key references public.workspaces(id) on delete cascade,
 subject text not null check(char_length(btrim(subject)) between 1 and 300 and position(chr(10) in subject)=0 and position(chr(13) in subject)=0),
 body text not null check(char_length(btrim(body)) between 1 and 12000),
 updated_by uuid not null default auth.uid(),
 updated_at timestamptz not null default now()
);
alter table public.infra_mail_templates enable row level security;
revoke all on public.infra_mail_templates from public,anon,authenticated;
grant select,insert,update on public.infra_mail_templates to authenticated;
create policy infra_mail_template_read on public.infra_mail_templates for select to authenticated
 using(private.infra_can(workspace_id,(select auth.uid()),false));
create policy infra_mail_template_insert on public.infra_mail_templates for insert to authenticated
 with check(private.infra_can(workspace_id,(select auth.uid()),true) and updated_by=(select auth.uid()));
create policy infra_mail_template_update on public.infra_mail_templates for update to authenticated
 using(private.infra_can(workspace_id,(select auth.uid()),true))
 with check(private.infra_can(workspace_id,(select auth.uid()),true) and updated_by=(select auth.uid()));
notify pgrst,'reload schema';
commit;

begin;
-- v17.30.73: granular permissions and auditable financial corrections.
create or replace function private.infra_action(w uuid,u uuid,k text) returns boolean
language sql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
 select k in ('infra_manage_services','infra_manage_payments','infra_manage_funds','infra_manage_requests','infra_reconcile_funds','infra_delete_services','infra_delete_payments','infra_delete_funds') and (private.member_has_permission(w,u,k) or (k like 'infra_manage_%' or k='infra_reconcile_funds') and private.member_has_permission(w,u,'manage_infrastructure'))
$$;
revoke all on function private.infra_action(uuid,uuid,text) from public,anon;
grant execute on function private.infra_action(uuid,uuid,text) to authenticated,service_role;
create or replace function private.infra_can(p_workspace uuid,p_user uuid,p_manage boolean default false) returns boolean
language sql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
 select private.member_has_permission(p_workspace,p_user,'manage_infrastructure') or (not p_manage and (private.member_has_permission(p_workspace,p_user,'view_infrastructure') or exists(select 1 from unnest(array['infra_manage_services','infra_manage_payments','infra_manage_funds','infra_manage_requests','infra_reconcile_funds','infra_delete_services','infra_delete_payments','infra_delete_funds']) k where private.infra_action(p_workspace,p_user,k))))
$$;
alter policy infra_write on public.infra_providers using (private.infra_action(workspace_id,(select auth.uid()),'infra_manage_services')) with check (private.infra_action(workspace_id,(select auth.uid()),'infra_manage_services'));
alter policy infra_add on public.infra_providers with check (private.infra_action(workspace_id,(select auth.uid()),'infra_manage_services'));
alter policy infra_write on public.infra_services using (private.infra_action(workspace_id,(select auth.uid()),'infra_manage_services')) with check (private.infra_action(workspace_id,(select auth.uid()),'infra_manage_services'));
alter policy infra_add on public.infra_services with check (private.infra_action(workspace_id,(select auth.uid()),'infra_manage_services'));
alter policy own_infra_signature on public.infra_signatures using(user_id=(select auth.uid()) and private.infra_action(workspace_id,(select auth.uid()),'infra_manage_requests')) with check(user_id=(select auth.uid()) and private.infra_action(workspace_id,(select auth.uid()),'infra_manage_requests'));
alter policy infra_evidence_insert on storage.objects with check(bucket_id='infra-evidence' and case when split_part(name,'/',1)~'^[0-9a-fA-F-]{36}$' then (private.infra_action(split_part(name,'/',1)::uuid,(select auth.uid()),'infra_manage_payments') or private.infra_action(split_part(name,'/',1)::uuid,(select auth.uid()),'infra_manage_funds')) else false end);
create or replace function public.infra_refresh(w uuid) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin if auth.uid() is null or not private.infra_can(w,auth.uid(),false) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));perform private.infra_generate(w);end $$;
create or replace function public.infra_request(w uuid,c uuid,a numeric,cur text,fx numeric,notes text) returns public.infra_cycles language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles; today date:=(now() at time zone 'America/Merida')::date;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_manage_requests') then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if a is null or a<=0 or cur not in('USD','MXN') or fx is null or fx<=0 then raise exception 'Monto, moneda y TC válidos requeridos';end if;
 update public.infra_cycles set requested_on=today,requested_by=auth.uid(),requested_name=coalesce((select full_name from public.profiles where id=auth.uid()),'Solicitante'),required_on=due_date-2,request_amount=a,request_currency=cur,request_fx=fx,request_notes=left(coalesce(notes,''),1500)
 where id=c and workspace_id=w and paid_on is null and requested_on is null returning * into r;
 if r.id is null then raise exception 'La solicitud ya fue generada o el servicio ya está pagado';end if;return r;
end $$;
create or replace function public.infra_log_export(w uuid,c uuid,with_signature boolean) returns uuid language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles; x uuid;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_manage_requests') then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into r from public.infra_cycles where workspace_id=w and id=c and requested_on is not null;
 if r.id is null then raise exception 'Solicitud no encontrada';end if;
 if with_signature and (r.requested_by is distinct from auth.uid() or not exists(select 1 from public.infra_signatures where workspace_id=w and user_id=auth.uid())) then raise exception 'Solo el solicitante puede firmar su propia solicitud';end if;
 insert into public.infra_exports(workspace_id,cycle_id,generated_by,generated_name,amount_mxn,source_amount,source_currency,fx,signed)
 values(w,c,auth.uid(),coalesce((select full_name from public.profiles where id=auth.uid()),'Usuario'),private.infra_mxn(r.request_amount,r.request_currency,r.request_fx),r.request_amount,r.request_currency,r.request_fx,coalesce(with_signature,false)) returning id into x;
 return x;
end $$;
create or replace function private.infra_auto_allocate(w uuid) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p record; f record; need numeric; avail numeric; amt numeric;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_reconcile_funds') then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 for p in select c.id,private.infra_mxn(c.paid_amount,c.paid_currency,c.paid_fx)-coalesce((select sum(a.amount_mxn) from public.infra_allocations a where a.cycle_id=c.id),0) remaining from public.infra_cycles c where c.workspace_id=w and c.paid_on is not null order by c.paid_on,c.created_at,c.id loop
  need:=p.remaining; if need<=0 then continue;end if;
  for f in select b.id,private.infra_mxn(b.received_amount,b.received_currency,b.received_fx)-coalesce((select sum(a.amount_mxn) from public.infra_allocations a where a.fund_id=b.id),0) remaining from public.infra_funds b where b.workspace_id=w and b.received_on is not null order by b.received_on,b.created_at,b.id loop
   avail:=f.remaining; if avail<=0 then continue;end if; amt:=least(need,avail);
   insert into public.infra_allocations(workspace_id,cycle_id,fund_id,amount_mxn,created_by) values(w,p.id,f.id,amt,auth.uid()) on conflict(cycle_id,fund_id) do update set amount_mxn=infra_allocations.amount_mxn+excluded.amount_mxn;
   need:=need-amt;exit when need<=0;
  end loop;
 end loop;
end $$;
create or replace function public.infra_allocate(w uuid,c uuid,f uuid,a numeric) returns public.infra_allocations language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare p public.infra_cycles; b public.infra_funds; r public.infra_allocations; u numeric; v numeric;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_reconcile_funds') then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into p from public.infra_cycles where workspace_id=w and id=c and paid_on is not null for update;
 select * into b from public.infra_funds where workspace_id=w and id=f and received_on is not null for update;
 if p.id is null or b.id is null or a is null or a<=0 then raise exception 'Selecciona un pago y un fondeo recibido válidos';end if;
 select coalesce(sum(amount_mxn),0) into u from public.infra_allocations where cycle_id=c;
 select coalesce(sum(amount_mxn),0) into v from public.infra_allocations where fund_id=f;
 if a>private.infra_mxn(p.paid_amount,p.paid_currency,p.paid_fx)-u or a>private.infra_mxn(b.received_amount,b.received_currency,b.received_fx)-v then raise exception 'El importe supera el saldo disponible del fondeo o el pago pendiente de conciliar';end if;
 insert into public.infra_allocations(workspace_id,cycle_id,fund_id,amount_mxn,created_by) values(w,c,f,a,auth.uid()) on conflict(cycle_id,fund_id) do update set amount_mxn=infra_allocations.amount_mxn+excluded.amount_mxn returning * into r;return r;
end $$;
create or replace function public.infra_payment_funded(w uuid,c uuid,a numeric,cur text,fx numeric,paid date,ref text,evidence text,sources jsonb default '[]'::jsonb)
returns public.infra_cycles language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_cycles; item jsonb; fid uuid; amt numeric; seen uuid[]:='{}'; total numeric:=0; effective numeric;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_manage_payments') then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if a is null or a::text in ('NaN','Infinity','-Infinity') or a<=0 or a<>round(a,2) or cur is null or cur not in ('USD','MXN') or paid is null or paid>(now() at time zone 'America/Merida')::date then raise exception 'Datos de pago inválidos';end if;
 if cur='MXN' then fx:=1;end if;
 if fx is null or fx::text in ('NaN','Infinity','-Infinity') or fx<=0 or fx<>round(fx,6) then raise exception 'Tipo de cambio inválido';end if;
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 if sources is null or jsonb_typeof(sources)<>'array' then raise exception 'Fondeos inválidos';end if;
 if jsonb_array_length(sources)>100 then raise exception 'Máximo 100 fondeos por pago';end if;
 effective:=private.infra_mxn(a,cur,fx);
 for item in select value from jsonb_array_elements(sources) loop
  if jsonb_typeof(item)<>'object' or jsonb_typeof(item->'fund_id') is distinct from 'string' or jsonb_typeof(item->'amount_mxn') is distinct from 'number' then raise exception 'Selecciona un fondeo y su importe en MXN';end if;
  fid:=(item->>'fund_id')::uuid;amt:=(item->>'amount_mxn')::numeric;
  if fid is null or amt is null or amt<=0 or amt<>round(amt,2) or fid=any(seen) then raise exception 'Fondeo duplicado o importe inválido';end if;
  seen:=array_append(seen,fid);total:=total+amt;
  if total>effective then raise exception 'El importe aplicado supera el total del pago';end if;
 end loop;
 update public.infra_cycles set paid_on=paid,paid_by=auth.uid(),paid_amount=a,paid_currency=cur,paid_fx=fx,payment_reference=left(coalesce(ref,''),500),payment_evidence=evidence
 where workspace_id=w and id=c and paid_on is null returning * into r;
 if r.id is null then raise exception 'Pago ya registrado o inexistente';end if;
 -- infra_allocate checks authorization, workspace, receipt, and available balance under the same lock.
 for item in select value from jsonb_array_elements(sources) loop
  perform public.infra_allocate(w,c,(item->>'fund_id')::uuid,(item->>'amount_mxn')::numeric);
 end loop;
 perform private.infra_generate(w);
 return r;
end $$;
create or replace function public.infra_fund(w uuid,f uuid,label text,req_date date,req_amount numeric,req_cur text,req_fx numeric,rec_date date,rec_amount numeric,rec_cur text,rec_fx numeric,ref text,evidence text) returns public.infra_funds language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare r public.infra_funds;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_manage_funds') then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 if rec_date is not null and (rec_date>(now() at time zone 'America/Merida')::date or rec_date<req_date) then raise exception 'Fecha de fondeo inválida'; end if;
 -- Old requests in USD can still be confirmed in MXN. New requests and receipts are MXN only.
 if (f is null and (req_cur is distinct from 'MXN' or req_fx is distinct from 1)) or (rec_date is not null and (rec_cur is distinct from 'MXN' or rec_fx is distinct from 1)) then raise exception 'Los fondeos internos deben registrarse en MXN';end if;
 if f is null then
 insert into public.infra_funds(workspace_id,label,requested_on,requested_amount,requested_currency,requested_fx,received_on,received_amount,received_currency,received_fx,reference,evidence_path) values(w,label,req_date,req_amount,req_cur,req_fx,rec_date,rec_amount,rec_cur,rec_fx,coalesce(ref,''),evidence) returning * into r;
 else
 update public.infra_funds set received_on=rec_date,received_amount=rec_amount,received_currency=rec_cur,received_fx=rec_fx,reference=coalesce(ref,''),evidence_path=coalesce(evidence,evidence_path) where workspace_id=w and id=f and received_on is null returning * into r;
 end if;
 if r.id is null then raise exception 'Fondeo inexistente o ya recibido';end if;return r;
end $$;

-- Old clients must obey the same authorization and optional reconciliation rules.
create or replace function public.infra_payment(w uuid,c uuid,a numeric,cur text,fx numeric,paid date,ref text,evidence text) returns public.infra_cycles language sql security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select public.infra_payment_funded(w,c,a,cur,fx,paid,ref,evidence,'[]'::jsonb)
$$;
create table if not exists public.infra_corrections (
 id uuid primary key default gen_random_uuid(),workspace_id uuid not null references public.workspaces(id) on delete cascade,
 entity_type text not null check(entity_type in ('payment','fund','service')), entity_id uuid not null, service_id uuid,
 reason text not null check(length(trim(reason)) between 1 and 500), removed_by uuid not null, removed_at timestamptz not null default now(),
 snapshot jsonb not null, allocations jsonb not null default '[]'::jsonb
);
create index if not exists infra_corrections_scope on public.infra_corrections(workspace_id,removed_at desc);
create index if not exists infra_corrections_service on public.infra_corrections(workspace_id,service_id);
alter table public.infra_corrections enable row level security;
revoke all on public.infra_corrections from public,anon,authenticated;
grant select on public.infra_corrections to authenticated;
drop policy if exists infra_corrections_read on public.infra_corrections;
create policy infra_corrections_read on public.infra_corrections for select to authenticated using(
 private.infra_can(workspace_id,(select auth.uid()),true) or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_payments') or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_funds') or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_services'));
create or replace function public.infra_remove(w uuid,kind text,row_id uuid,reason text) returns uuid
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare k text; c public.infra_cycles; f public.infra_funds; s public.infra_services; snap jsonb; apps jsonb:='[]'; sid uuid; audit_id uuid;
begin
 k:=case kind when 'payment' then 'infra_delete_payments' when 'fund' then 'infra_delete_funds' when 'service' then 'infra_delete_services' end;
 if k is null or auth.uid() is null or not private.infra_action(w,auth.uid(),k) then raise exception 'Sin permiso para eliminar esta clase de registro' using errcode='42501'; end if;
 if reason is null or length(trim(reason)) not between 1 and 500 then raise exception 'Indica el motivo de la corrección (máximo 500 caracteres)';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 if kind='payment' then
  select * into c from public.infra_cycles where workspace_id=w and id=row_id and paid_on is not null for update;
  if c.id is null then raise exception 'Pago inexistente o ya eliminado';end if;
  sid:=c.service_id; snap:=to_jsonb(c);
  select coalesce(jsonb_agg(to_jsonb(a)),'[]') into apps from public.infra_allocations a where a.workspace_id=w and a.cycle_id=row_id;
  delete from public.infra_allocations where workspace_id=w and cycle_id=row_id;
  update public.infra_cycles set paid_on=null,paid_by=null,paid_amount=null,paid_currency=null,paid_fx=null,payment_reference=null,payment_evidence=null where workspace_id=w and id=row_id;
 elsif kind='fund' then
  select * into f from public.infra_funds where workspace_id=w and id=row_id for update;
  if f.id is null then raise exception 'Fondeo inexistente o ya eliminado';end if;
  snap:=to_jsonb(f);
  select coalesce(jsonb_agg(to_jsonb(a)),'[]') into apps from public.infra_allocations a where a.workspace_id=w and a.fund_id=row_id;
  delete from public.infra_allocations where workspace_id=w and fund_id=row_id;
  delete from public.infra_funds where workspace_id=w and id=row_id;
 else
  select * into s from public.infra_services where workspace_id=w and id=row_id for update;
  if s.id is null then raise exception 'Servicio inexistente o ya eliminado';end if;
  if exists(select 1 from public.infra_cycles x where x.workspace_id=w and x.service_id=row_id and (x.paid_on is not null or x.requested_on is not null or exists(select 1 from public.infra_exports e where e.cycle_id=x.id))) or exists(select 1 from public.infra_corrections q where q.workspace_id=w and q.service_id=row_id) then
   raise exception 'El servicio tiene historial financiero. Archívalo para conservar sus movimientos.';
  end if;
  sid:=s.id; snap:=to_jsonb(s)||jsonb_build_object('cycles',(select coalesce(jsonb_agg(to_jsonb(x)),'[]') from public.infra_cycles x where x.workspace_id=w and x.service_id=row_id));
  delete from public.infra_cycles where workspace_id=w and service_id=row_id;
  delete from public.infra_services where workspace_id=w and id=row_id;
 end if;
 insert into public.infra_corrections(workspace_id,entity_type,entity_id,service_id,reason,removed_by,snapshot,allocations)
 values(w,kind,row_id,sid,trim(reason),auth.uid(),snap,apps) returning id into audit_id;
 return audit_id;
end $$;
revoke all on function public.infra_remove(uuid,text,uuid,text) from public,anon;
grant execute on function public.infra_remove(uuid,text,uuid,text) to authenticated;
notify pgrst,'reload schema';
commit;

begin;
create or replace function private.infra_generate(w uuid default null) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare scope_id uuid; s record; i int; d date; p date; today date:=(now() at time zone 'America/Merida')::date;
begin
 if w is null then
  for scope_id in select distinct workspace_id from public.infra_services where active order by workspace_id loop
   perform private.infra_generate(scope_id);
  end loop;
  return;
 end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 for s in select a.*, coalesce(nullif(b.legal_name,''),b.name) vendor,(select string_agg(x.name,', ' order by x.name) from public.products x where x.id=any(a.product_ids) and x.workspace_id=a.workspace_id) names from public.infra_services a join public.infra_providers b on b.id=a.provider_id and b.workspace_id=a.workspace_id where a.active and (w is null or a.workspace_id=w) loop
  select coalesce(max(cycle_no)+1,0) into i from public.infra_cycles where service_id=s.id;
  for k in 1..240 loop
   d:=(s.first_due+make_interval(months=>i*s.months))::date;
   p:=(s.first_period+make_interval(months=>i*s.months))::date;
   -- Keep all overdue cycles and one future cycle available.
   if i>0 and exists(select 1 from public.infra_cycles c where c.service_id=s.id and c.due_date>today and c.paid_on is null) then exit;end if;
   insert into public.infra_cycles(workspace_id,service_id,cycle_no,period_start,period_end,due_date,provider_name,service_name,product_names,department,description,months,estimate_amount,estimate_currency,estimate_fx)
   values(s.workspace_id,s.id,i,p,(s.first_period+make_interval(months=>(i+1)*s.months))::date-1,d,s.vendor,s.name,coalesce(s.names,''),s.department,s.description,s.months,s.amount,s.currency,s.fx) on conflict(service_id,cycle_no) do nothing;
   i:=i+1;exit when d>today;
  end loop;
 end loop;
end $$;
create or replace function public.infra_refresh(w uuid) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin if auth.uid() is null or not (private.infra_can(w,auth.uid(),true) or exists(select 1 from unnest(array['infra_manage_services','infra_manage_payments','infra_manage_funds','infra_manage_requests','infra_reconcile_funds']) k where private.infra_action(w,auth.uid(),k))) then raise exception 'Sin permiso' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));perform private.infra_generate(w);end $$;
notify pgrst,'reload schema';
commit;

begin;
-- v17.30.74: payment/request corrections with separate permissions.
create or replace function private.infra_action(w uuid,u uuid,k text) returns boolean
language sql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
 select k in ('infra_manage_services','infra_manage_payments','infra_manage_funds','infra_manage_requests','infra_reconcile_funds','infra_delete_services','infra_delete_payments','infra_delete_funds','infra_edit_payments','infra_edit_requests','infra_delete_requests') and (private.member_has_permission(w,u,k) or (k like 'infra_manage_%' or k='infra_reconcile_funds') and private.member_has_permission(w,u,'manage_infrastructure'))
$$;
revoke all on function private.infra_action(uuid,uuid,text) from public,anon;
grant execute on function private.infra_action(uuid,uuid,text) to authenticated,service_role;
create or replace function private.infra_can(p_workspace uuid,p_user uuid,p_manage boolean default false) returns boolean
language sql stable security invoker set search_path=pg_catalog,public,private,pg_temp as $$
 select private.member_has_permission(p_workspace,p_user,'manage_infrastructure') or (not p_manage and (private.member_has_permission(p_workspace,p_user,'view_infrastructure') or exists(select 1 from unnest(array['infra_manage_services','infra_manage_payments','infra_manage_funds','infra_manage_requests','infra_reconcile_funds','infra_delete_services','infra_delete_payments','infra_delete_funds','infra_edit_payments','infra_edit_requests','infra_delete_requests']) k where private.infra_action(p_workspace,p_user,k))))
$$;

alter table public.infra_corrections add column if not exists operation text not null default 'delete';
alter table public.infra_corrections add column if not exists after_snapshot jsonb;
alter table public.infra_corrections add column if not exists released_mxn numeric(16,2);
alter table public.infra_corrections drop constraint if exists infra_corrections_entity_type_check;
alter table public.infra_corrections add constraint infra_corrections_entity_type_check check(entity_type in ('payment','fund','service','request'));
alter policy infra_corrections_read on public.infra_corrections using(
 private.infra_can(workspace_id,(select auth.uid()),true) or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_payments') or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_funds') or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_services') or private.infra_action(workspace_id,(select auth.uid()),'infra_edit_payments') or private.infra_action(workspace_id,(select auth.uid()),'infra_edit_requests') or private.infra_action(workspace_id,(select auth.uid()),'infra_delete_requests'));
alter policy infra_evidence_insert on storage.objects with check(bucket_id='infra-evidence' and case when split_part(name,'/',1)~'^[0-9a-fA-F-]{36}$' then (private.infra_action(split_part(name,'/',1)::uuid,(select auth.uid()),'infra_manage_payments') or private.infra_action(split_part(name,'/',1)::uuid,(select auth.uid()),'infra_manage_funds') or private.infra_action(split_part(name,'/',1)::uuid,(select auth.uid()),'infra_edit_payments')) else false end);
create or replace function public.infra_edit_payment(w uuid,c uuid,a numeric,cur text,fx numeric,paid date,ref text,evidence text,reason text,release_excess boolean default false) returns public.infra_cycles
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare old public.infra_cycles; r public.infra_cycles; apps jsonb; total numeric; applied numeric; excess numeric; remaining numeric; x record; take numeric;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_edit_payments') then raise exception 'Sin permiso para editar pagos' using errcode='42501';end if;
 if reason is null or length(trim(reason)) not between 1 and 500 then raise exception 'Indica el motivo de la corrección (máximo 500 caracteres)';end if;
 if cur='MXN' then fx:=1;end if;
 if a is null or a<=0 or a::text in ('NaN','Infinity','-Infinity') or a<>round(a,2) or cur is null or cur not in ('MXN','USD') or fx is null or fx<=0 or fx<>round(fx,6) or fx::text in ('NaN','Infinity','-Infinity') or paid is null or paid>(now() at time zone 'America/Merida')::date then raise exception 'Monto, moneda, TC y fecha válidos requeridos';end if;
 if evidence is not null and split_part(evidence,'/',1)<>w::text then raise exception 'Evidencia fuera del workspace';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into old from public.infra_cycles where workspace_id=w and id=c and paid_on is not null for update;
 if old.id is null then raise exception 'Pago inexistente o ya eliminado';end if;
 total:=private.infra_mxn(a,cur,fx);
 select coalesce(sum(amount_mxn),0),coalesce(jsonb_agg(to_jsonb(t)),'[]') into applied,apps from public.infra_allocations t where workspace_id=w and cycle_id=c;
 excess:=greatest(0,applied-total);remaining:=excess;
 if excess>0 then
  if not private.infra_action(w,auth.uid(),'infra_reconcile_funds') then raise exception 'El nuevo importe es menor al fondeo aplicado. Se requiere permiso de conciliación.' using errcode='42501';end if;
  if not coalesce(release_excess,false) then raise exception 'Confirma la liberación del excedente de fondeo';end if;
  for x in select id,amount_mxn from public.infra_allocations where workspace_id=w and cycle_id=c order by created_at desc,id desc for update loop
   exit when remaining<=0;take:=least(remaining,x.amount_mxn);
   if take=x.amount_mxn then delete from public.infra_allocations where id=x.id and workspace_id=w;else update public.infra_allocations set amount_mxn=amount_mxn-take where id=x.id and workspace_id=w;end if;
   remaining:=remaining-take;
  end loop;
 end if;
 update public.infra_cycles set paid_amount=a,paid_currency=cur,paid_fx=fx,paid_on=paid,payment_reference=left(coalesce(ref,''),500),payment_evidence=coalesce(evidence,old.payment_evidence) where id=c and workspace_id=w returning * into r;
 insert into public.infra_corrections(workspace_id,entity_type,entity_id,service_id,reason,removed_by,snapshot,allocations,operation,after_snapshot,released_mxn) values(w,'payment',c,old.service_id,trim(reason),auth.uid(),to_jsonb(old),apps,'edit',to_jsonb(r),excess);
 return r;
end $$;
revoke all on function public.infra_edit_payment(uuid,uuid,numeric,text,numeric,date,text,text,text,boolean) from public,anon;
grant execute on function public.infra_edit_payment(uuid,uuid,numeric,text,numeric,date,text,text,text,boolean) to authenticated;
create or replace function public.infra_edit_request(w uuid,c uuid,a numeric,cur text,fx numeric,notes text,reason text) returns public.infra_cycles
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare old public.infra_cycles;r public.infra_cycles;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_edit_requests') then raise exception 'Sin permiso para editar solicitudes' using errcode='42501';end if;
 if reason is null or length(trim(reason)) not between 1 and 500 then raise exception 'Indica el motivo de la corrección';end if;
 if cur='MXN' then fx:=1;end if;
 if a is null or a<=0 or a::text in ('NaN','Infinity','-Infinity') or a<>round(a,2) or cur is null or cur not in ('MXN','USD') or fx is null or fx<=0 or fx<>round(fx,6) or fx::text in ('NaN','Infinity','-Infinity') then raise exception 'Monto, moneda y TC válidos requeridos';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into old from public.infra_cycles where id=c and workspace_id=w and requested_on is not null and paid_on is null for update;
 if old.id is null then raise exception 'Solicitud inexistente o ya pagada';end if;
 update public.infra_cycles set request_amount=a,request_currency=cur,request_fx=fx,request_notes=left(coalesce(notes,''),1500) where id=c and workspace_id=w returning * into r;
 insert into public.infra_corrections(workspace_id,entity_type,entity_id,service_id,reason,removed_by,snapshot,operation,after_snapshot,released_mxn) values(w,'request',c,old.service_id,trim(reason),auth.uid(),to_jsonb(old),'edit',to_jsonb(r),0);
 return r;
end $$;
revoke all on function public.infra_edit_request(uuid,uuid,numeric,text,numeric,text,text) from public,anon;
grant execute on function public.infra_edit_request(uuid,uuid,numeric,text,numeric,text,text) to authenticated;
create or replace function public.infra_cancel_request(w uuid,c uuid,reason text) returns uuid
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare old public.infra_cycles;r public.infra_cycles;atic uuid;
begin
 if auth.uid() is null or not private.infra_action(w,auth.uid(),'infra_delete_requests') then raise exception 'Sin permiso para cancelar solicitudes' using errcode='42501';end if;
 if reason is null or length(trim(reason)) not between 1 and 500 then raise exception 'Indica el motivo de la corrección';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into old from public.infra_cycles where id=c and workspace_id=w and requested_on is not null and paid_on is null for update;
 if old.id is null then raise exception 'Solicitud inexistente o ya pagada';end if;
 update public.infra_cycles set requested_on=null,requested_by=null,requested_name=null,required_on=null,request_amount=null,request_currency=null,request_fx=null,request_notes=null where id=c and workspace_id=w returning * into r;
 insert into public.infra_corrections(workspace_id,entity_type,entity_id,service_id,reason,removed_by,snapshot,operation,after_snapshot,released_mxn) values(w,'request',c,old.service_id,trim(reason),auth.uid(),to_jsonb(old),'delete',to_jsonb(r),0) returning id into atic;
 return atic;
end $$;
revoke all on function public.infra_cancel_request(uuid,uuid,text) from public,anon;
grant execute on function public.infra_cancel_request(uuid,uuid,text) to authenticated;
create or replace function private.infra_generate(w uuid default null) returns void language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare scope_id uuid; s record; i int; d date; p date; today date:=(now() at time zone 'America/Merida')::date;
begin
 if w is null then
  for scope_id in select distinct workspace_id from public.infra_services where active order by workspace_id loop
   perform private.infra_generate(scope_id);
  end loop;
  return;
 end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 for s in select a.*, coalesce(nullif(b.legal_name,''),b.name) vendor,(select string_agg(x.name,', ' order by x.name) from public.products x where x.id=any(a.product_ids) and x.workspace_id=a.workspace_id) names from public.infra_services a join public.infra_providers b on b.id=a.provider_id and b.workspace_id=a.workspace_id where a.active and (w is null or a.workspace_id=w) loop
  update public.infra_cycles c set provider_name=s.vendor,service_name=s.name,product_names=coalesce(s.names,''),department=s.department,description=s.description,estimate_amount=s.amount,estimate_currency=s.currency,estimate_fx=s.fx
  where c.workspace_id=w and c.service_id=s.id and c.paid_on is null and c.requested_on is null and c.due_date>=today and not exists(select 1 from public.infra_exports e where e.cycle_id=c.id) and not exists(select 1 from public.infra_corrections q where q.workspace_id=w and q.entity_id=c.id)
  and (c.provider_name,c.service_name,c.product_names,c.department,c.description,c.estimate_amount,c.estimate_currency,c.estimate_fx) is distinct from (s.vendor,s.name,coalesce(s.names,''),s.department,s.description,s.amount,s.currency,s.fx);
  select coalesce(max(cycle_no)+1,0) into i from public.infra_cycles where service_id=s.id;
  for k in 1..240 loop
   d:=(s.first_due+make_interval(months=>i*s.months))::date;
   p:=(s.first_period+make_interval(months=>i*s.months))::date;
   -- Keep all overdue cycles and one future cycle available.
   if i>0 and exists(select 1 from public.infra_cycles c where c.service_id=s.id and c.due_date>today and c.paid_on is null) then exit;end if;
   insert into public.infra_cycles(workspace_id,service_id,cycle_no,period_start,period_end,due_date,provider_name,service_name,product_names,department,description,months,estimate_amount,estimate_currency,estimate_fx)
   values(s.workspace_id,s.id,i,p,(s.first_period+make_interval(months=>(i+1)*s.months))::date-1,d,s.vendor,s.name,coalesce(s.names,''),s.department,s.description,s.months,s.amount,s.currency,s.fx) on conflict(service_id,cycle_no) do nothing;
   i:=i+1;exit when d>today;
  end loop;
 end loop;
end $$;
notify pgrst,'reload schema';
commit;

begin;
create or replace function private.infra_service_update_snapshot() returns trigger language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
begin
 update public.infra_cycles c set provider_name=coalesce(nullif(p.legal_name,''),p.name), service_name=new.name,product_names=coalesce((select string_agg(x.name,', ' order by x.name) from public.products x where x.workspace_id=new.workspace_id and x.id=any(new.product_ids)),''),department=new.department,description=new.description,estimate_amount=new.amount,estimate_currency=new.currency,estimate_fx=new.fx
 from public.infra_providers p where p.workspace_id=new.workspace_id and p.id=new.provider_id and c.service_id=new.id and c.requested_on is null and c.paid_on is null and c.due_date>=(now() at time zone 'America/Merida')::date and not exists(select 1 from public.infra_exports e where e.cycle_id=c.id) and not exists(select 1 from public.infra_corrections q where q.workspace_id=new.workspace_id and q.entity_id=c.id);
 return new;
end $$;
notify pgrst,'reload schema';
commit;

begin;
-- v17.30.75: a separately authorized, irreversible service purge; ordinary deletion stays protected.
create table if not exists private.infra_purge_files(
 workspace_id uuid not null references public.workspaces(id) on delete cascade,
 path text not null, created_at timestamptz not null default now(), primary key(workspace_id,path),
 check(split_part(path,'/',1)=workspace_id::text)
);
create table if not exists private.infra_purge_events(
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 actor_id uuid not null, performed_at timestamptz not null default now(), reason text not null,
 periods integer not null, payments integer not null, exports integer not null, corrections integer not null
);
revoke all on private.infra_purge_files,private.infra_purge_events from public,anon,authenticated;
alter table private.infra_purge_files enable row level security;
alter table private.infra_purge_events enable row level security;
create or replace function private.infra_is_superadmin(w uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select auth.uid() is not null and exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=auth.uid() and m.active and m.role='superadmin')
$$;
revoke all on function private.infra_is_superadmin(uuid) from public,anon,authenticated;
create or replace function private.infra_path_referenced(w uuid,p text) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(select 1 from public.infra_cycles where workspace_id=w and payment_evidence=p)
 or exists(select 1 from public.infra_funds where workspace_id=w and evidence_path=p)
 or exists(select 1 from public.infra_corrections q where q.workspace_id=w and (q.snapshot->>'payment_evidence'=p or q.after_snapshot->>'payment_evidence'=p or q.snapshot->>'evidence_path'=p or q.after_snapshot->>'evidence_path'=p))
$$;
revoke all on function private.infra_path_referenced(uuid,text) from public,anon,authenticated;
create or replace function private.infra_purge_storage_ok(p text) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(select 1 from private.infra_purge_files q where q.path=p and private.infra_is_superadmin(q.workspace_id) and not private.infra_path_referenced(q.workspace_id,q.path))
$$;
revoke all on function private.infra_purge_storage_ok(text) from public,anon;
grant execute on function private.infra_purge_storage_ok(text) to authenticated;
-- Physical deletion must use the Storage API, never DELETE FROM storage.objects.
drop policy if exists infra_purge_evidence on storage.objects;
create policy infra_purge_evidence on storage.objects for delete to authenticated using(bucket_id='infra-evidence' and private.infra_purge_storage_ok(name));
-- A queued object cannot be attached again between the SQL purge and Storage cleanup.
create or replace function private.infra_evidence_validate() returns trigger language plpgsql security definer set search_path=pg_catalog,public,private,storage,pg_temp as $$
declare v_path text;
begin
 if tg_table_name='infra_funds' then v_path:=new.evidence_path;else v_path:=new.payment_evidence;end if;
 if v_path is not null then
  if split_part(v_path,'/',1)<>new.workspace_id::text or not exists(select 1 from storage.objects where bucket_id='infra-evidence' and name=v_path) then raise exception 'Comprobante no encontrado en el espacio de trabajo';end if;
  if exists(select 1 from private.infra_purge_files q where q.workspace_id=new.workspace_id and q.path=v_path) then raise exception 'El comprobante pertenece a un servicio eliminado. Adjunta otro archivo.';end if;
 end if;
 return new;
end $$;
create or replace function public.infra_purge_service(w uuid,sid uuid,confirm_name text,reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare s public.infra_services; ids uuid[]; texts text[]; paths text[]; n integer; p integer; e integer; q integer; a integer; notices integer; freed numeric;
begin
 if not private.infra_is_superadmin(w) then raise exception 'Solo el Superadmin activo del espacio de trabajo puede eliminar definitivamente un servicio' using errcode='42501';end if;
 if reason is null or length(trim(reason)) not between 1 and 500 then raise exception 'Indica el motivo de la eliminación (máximo 500 caracteres)';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 select * into s from public.infra_services where workspace_id=w and id=sid for update;
 if s.id is null then raise exception 'Servicio inexistente o ya eliminado';end if;
 if confirm_name is distinct from s.name then raise exception 'Escribe exactamente el nombre actual del servicio para confirmar';end if;
 select coalesce(array_agg(c.id),'{}'),count(*)::integer,count(*) filter(where c.paid_on is not null)::integer into ids,n,p from public.infra_cycles c where c.workspace_id=w and c.service_id=sid;
 texts:=array(select unnest(ids)::text);
 select coalesce(array_agg(distinct candidate),'{}') into paths from (
  select payment_evidence candidate from public.infra_cycles where workspace_id=w and service_id=sid
  union all select snapshot->>'payment_evidence' from public.infra_corrections where workspace_id=w and (service_id=sid or entity_id=any(ids))
  union all select after_snapshot->>'payment_evidence' from public.infra_corrections where workspace_id=w and (service_id=sid or entity_id=any(ids))
 ) x where candidate is not null and split_part(candidate,'/',1)=w::text;
 select coalesce(sum(amount_mxn),0) into freed from public.infra_allocations where workspace_id=w and cycle_id=any(ids);
 delete from public.infra_allocations where workspace_id=w and cycle_id=any(ids); get diagnostics a=row_count;
 delete from public.infra_exports where workspace_id=w and cycle_id=any(ids); get diagnostics e=row_count;
 delete from public.notifications where workspace_id=w and type='infra_due' and (metadata->>'entity_id')=any(texts); get diagnostics notices=row_count;
 delete from public.infra_corrections where workspace_id=w and (service_id=sid or entity_id=any(ids)); get diagnostics q=row_count;
 -- Retain independent fund audit entries, but remove references to the purged payment periods.
 update public.infra_corrections r set allocations=(select coalesce(jsonb_agg(v.item order by v.idx),'[]'::jsonb) from jsonb_array_elements(r.allocations) with ordinality v(item,idx) where not coalesce((v.item->>'cycle_id')=any(texts),false))
 where r.workspace_id=w and exists(select 1 from jsonb_array_elements(r.allocations) j where (j->>'cycle_id')=any(texts));
 delete from public.infra_cycles where workspace_id=w and service_id=sid;
 delete from public.infra_services where workspace_id=w and id=sid;
 insert into private.infra_purge_files(workspace_id,path) select w,f.path from unnest(paths) f(path) where not private.infra_path_referenced(w,f.path) on conflict do nothing;
 -- The audit records only the administrative action and counts, not service/payment snapshots.
 insert into private.infra_purge_events(workspace_id,actor_id,reason,periods,payments,exports,corrections) values(w,auth.uid(),trim(reason),n,p,e,q);
 return jsonb_build_object('periods',n,'payments',p,'exports',e,'corrections',q,'allocations',a,'notifications',notices,'released_mxn',freed);
end $$;
revoke all on function public.infra_purge_service(uuid,uuid,text,text) from public,anon;
grant execute on function public.infra_purge_service(uuid,uuid,text,text) to authenticated;
create or replace function public.infra_purge_pending(w uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,storage,pg_temp as $$
declare paths jsonb;
begin
 if not private.infra_is_superadmin(w) then raise exception 'Solo Superadmin' using errcode='42501';end if;
 perform pg_advisory_xact_lock(hashtextextended('infra-ledger:'||w::text,0));
 delete from private.infra_purge_files q where q.workspace_id=w and not exists(select 1 from storage.objects o where o.bucket_id='infra-evidence' and o.name=q.path);
 select coalesce(jsonb_agg(q.path order by q.created_at,q.path),'[]'::jsonb) into paths from private.infra_purge_files q where q.workspace_id=w and not private.infra_path_referenced(w,q.path);
 return jsonb_build_object('paths',paths);
end $$;
revoke all on function public.infra_purge_pending(uuid) from public,anon;
grant execute on function public.infra_purge_pending(uuid) to authenticated;
notify pgrst,'reload schema';
commit;

begin;
-- Infraestructura: los servicios pueden ser corporativos o transversales sin productos.
-- El arreglo sigue siendo NOT NULL y la validación de productos del workspace se conserva.
alter table public.infra_services drop constraint if exists infra_services_product_ids_check;
alter table public.infra_services alter column product_ids set default '{}'::uuid[];
notify pgrst,'reload schema';
commit;

-- v17.30.77 — KMS encrypted in the browser, independent of Staff vault.
begin;
create table if not exists private.kms_config (
 workspace_id uuid primary key references public.workspaces(id) on delete cascade,
 owner_id uuid not null, salt text not null, verifier text not null,
 revision bigint not null default 1, updated_at timestamptz not null default now()
);
create table if not exists private.kms_members (
 workspace_id uuid not null references private.kms_config(workspace_id) on delete cascade, user_id uuid not null, primary key(workspace_id,user_id)
);
create table if not exists private.kms_credentials (
 workspace_id uuid not null references private.kms_config(workspace_id) on delete cascade,
 id uuid not null, label text not null check(length(label) between 1 and 180),
 cover text, cipher text not null, allowed uuid[] not null default '{}',
 updated_at timestamptz not null default now(), primary key(workspace_id,id)
);
create table if not exists private.kms_events (
 id uuid primary key default gen_random_uuid(), workspace_id uuid not null references public.workspaces(id) on delete cascade,
 actor_id uuid not null, action text not null, credential_id uuid, created_at timestamptz not null default now()
);
create index if not exists kms_events_workspace_time on private.kms_events(workspace_id,created_at desc);
alter table private.kms_config enable row level security;
alter table private.kms_members enable row level security;
alter table private.kms_credentials enable row level security;
alter table private.kms_events enable row level security;
revoke all on private.kms_config,private.kms_members,private.kms_credentials,private.kms_events from public,anon,authenticated,service_role;
-- Module grants are independent of ordinary staff/role editing. Only the owner may grant.
create or replace function private.kms_allowed(w uuid,u uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,public,private,pg_temp as $$
 select exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=u and m.active
 and ((m.role='superadmin' and (not exists(select 1 from private.kms_config c where c.workspace_id=w) or exists(select 1 from private.kms_config c where c.workspace_id=w and c.owner_id=u)))
 or exists(select 1 from private.kms_members g where g.workspace_id=w and g.user_id=u)))
$$;
create or replace function private.kms_cipher_valid(c text) returns boolean
language sql immutable set search_path=pg_catalog as $$
 select coalesce(length(c) between 42 and 40000 and c ~ '^[A-Za-z0-9+/]{16}\.[A-Za-z0-9+/]+={0,2}$',false)
$$;
create or replace function private.kms_dispatch(w uuid,op text,p jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); cfg private.kms_config%rowtype; admin boolean; owner boolean; cid uuid; rec private.kms_credentials%rowtype; ids uuid[]; rows jsonb; item jsonb; c text; cover_data text; label_data text; n integer;
begin
 if op='access' then return jsonb_build_object('allowed',u is not null and private.kms_allowed(w,u));end if;
 if u is null or not private.kms_allowed(w,u) then raise exception 'Sin acceso a KMS' using errcode='42501'; end if;
 admin:=exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=u and m.active and m.role='superadmin');
 -- Serialize writes and protect the rotation snapshot from concurrent changes.
 perform pg_advisory_xact_lock(hashtextextended('kms:'||w::text,0));
 select * into cfg from private.kms_config where workspace_id=w;
 owner:=admin and cfg.owner_id=u;
 if op='status' then
  return jsonb_build_object('configured',cfg.workspace_id is not null,'manage',coalesce(owner,false) or (admin and cfg.workspace_id is null),'salt',cfg.salt,'verifier',cfg.verifier,'revision',cfg.revision);
 end if;
 if op='setup' then
  if not admin or cfg.workspace_id is not null then raise exception 'Solo el superadmin propietario puede configurar KMS' using errcode='42501';end if;
  if coalesce(p->>'salt','') !~ '^[A-Za-z0-9+/]{43}=$' or not private.kms_cipher_valid(p->>'verifier') then raise exception 'Formato de cifrado inválido';end if;
  insert into private.kms_config(workspace_id,owner_id,salt,verifier) values(w,u,p->>'salt',p->>'verifier');
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'setup');
  return jsonb_build_object('ok',true);
 end if;
 if cfg.workspace_id is null then raise exception 'KMS aún no está configurado';end if;
 if op='list' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'label',e.label,'cover',e.cover,'updated_at',e.updated_at,'allowed',case when owner then to_jsonb(e.allowed) else null end) order by lower(e.label),e.id) from private.kms_credentials e where e.workspace_id=w and (owner or u=any(e.allowed))),'[]'::jsonb);
 end if;
 if op='read' then
  cid:=(p->>'id')::uuid;
  select * into rec from private.kms_credentials e where e.workspace_id=w and e.id=cid and (owner or u=any(e.allowed));
  if not found then raise exception 'Sin acceso a esta credencial' using errcode='42501';end if;
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Vuelve a desbloquear.';end if;
  insert into private.kms_events(workspace_id,actor_id,action,credential_id) values(w,u,'cipher_requested',cid);
  return jsonb_build_object('cipher',rec.cipher);
 end if;
 if not coalesce(owner,false) then raise exception 'Solo el superadmin propietario puede administrar KMS' using errcode='42501';end if;
 if op='members' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'eligible',private.kms_allowed(w,m.user_id))) from public.workspace_members m where m.workspace_id=w and m.active),'[]'::jsonb);
 end if;
 if op='grant' then
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza la configuración.';end if;
  select coalesce(array_agg(distinct v::uuid),'{}') into ids from jsonb_array_elements_text(coalesce(p->'allowed','[]'::jsonb)) x(v);
  if exists(select 1 from unnest(ids) x where not exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=x and m.active)) then raise exception 'Selecciona miembros activos';end if;
  delete from private.kms_members where workspace_id=w and not(user_id=any(ids));
  insert into private.kms_members(workspace_id,user_id) select w,x from unnest(ids) x where x<>u on conflict do nothing;
  -- Revocation is permanent for existing item ACLs (regrant does not restore them).
  update private.kms_credentials set allowed=array(select x from unnest(allowed) x where x=any(ids)) where workspace_id=w;
  update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'grant');
  return jsonb_build_object('ok',true);
 end if;
 if op='events' then
  return coalesce((select jsonb_agg(to_jsonb(e) order by created_at desc) from (select id,actor_id,action,credential_id,created_at from private.kms_events where workspace_id=w order by created_at desc limit 100) e),'[]'::jsonb);
 end if;
 if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza e introduce nuevamente la contraseña maestra.';end if;
 if op='snapshot' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'cipher',e.cipher)) from private.kms_credentials e where e.workspace_id=w),'[]'::jsonb);
 elsif op='save' then
  cid:=(p->>'id')::uuid; label_data:=trim(p->>'label'); c:=p->>'cipher'; cover_data:=nullif(p->>'cover','');
  if cid is null or coalesce(length(label_data),0) not between 1 and 180 or not private.kms_cipher_valid(c) then raise exception 'Credencial inválida';end if;
  if cover_data is not null and (length(cover_data)>400000 or cover_data !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$') then raise exception 'Portada inválida';end if;
  select coalesce(array_agg(distinct v::uuid),'{}') into ids from jsonb_array_elements_text(coalesce(p->'allowed','[]'::jsonb)) x(v);
  if exists(select 1 from unnest(ids) x where not private.kms_allowed(w,x)) then raise exception 'Selecciona usuarios activos con permiso KMS';end if;
  insert into private.kms_credentials(workspace_id,id,label,cover,cipher,allowed) values(w,cid,label_data,cover_data,c,ids)
  on conflict(workspace_id,id) do update set label=excluded.label,cover=excluded.cover,cipher=excluded.cipher,allowed=excluded.allowed,updated_at=now();
 elsif op='delete' then
  cid:=(p->>'id')::uuid; delete from private.kms_credentials where workspace_id=w and id=cid;
  if not found then raise exception 'Credencial no encontrada';end if;
 elsif op='rotate' then
  if coalesce(p->>'salt','') !~ '^[A-Za-z0-9+/]{43}=$' or not private.kms_cipher_valid(p->>'verifier') then raise exception 'Formato de cifrado inválido';end if;
  rows:=p->'rows'; if jsonb_typeof(rows) is distinct from 'array' then raise exception 'Rotación incompleta';end if;
  select count(*) into n from private.kms_credentials where workspace_id=w;
  if jsonb_array_length(rows)<>n or (select count(distinct x->>'id') from jsonb_array_elements(rows) x)<>n then raise exception 'Rotación incompleta';end if;
  for item in select * from jsonb_array_elements(rows) loop
   if not private.kms_cipher_valid(item->>'cipher') then raise exception 'Cifrado inválido';end if;
   update private.kms_credentials set cipher=item->>'cipher' where workspace_id=w and id=(item->>'id')::uuid;
   if not found then raise exception 'Rotación incompleta';end if;
  end loop;
  update private.kms_config set salt=p->>'salt',verifier=p->>'verifier' where workspace_id=w;
 else raise exception 'Operación KMS inválida';end if;
 update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
 insert into private.kms_events(workspace_id,actor_id,action,credential_id) values(w,u,op,cid);
 return jsonb_build_object('ok',true);
end $$;
revoke all on function private.kms_allowed(uuid,uuid),private.kms_cipher_valid(text),private.kms_dispatch(uuid,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function private.kms_dispatch(uuid,text,jsonb) to authenticated;
grant usage on schema private to authenticated;
create or replace function public.kms_api(w uuid,op text,p jsonb default '{}'::jsonb) returns jsonb
language sql security invoker set search_path=pg_catalog,private,pg_temp as $$ select private.kms_dispatch(w,op,p) $$;
revoke all on function public.kms_api(uuid,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.kms_api(uuid,text,jsonb) to authenticated;
notify pgrst,'reload schema';
commit;

-- v17.30.79: TOTP login + KMS fresh verification
begin;
create or replace function private.jira_mfa_ok() returns boolean
language sql stable security definer set search_path=pg_catalog,auth,pg_temp as $$
 select auth.uid() is not null and (coalesce(auth.jwt()->>'aal','')='aal2' or not exists(select 1 from auth.mfa_factors where user_id=auth.uid() and status='verified' and factor_type='totp'))
$$;
revoke all on function private.jira_mfa_ok() from public,anon,authenticated,service_role;
grant execute on function private.jira_mfa_ok() to authenticated;
create or replace function public.jira_mfa_pre_request() returns void
language plpgsql security invoker set search_path=pg_catalog,private,pg_temp as $$
begin
 if auth.jwt()->>'role'='authenticated' and not private.jira_mfa_ok() then
  raise exception 'Completa la autenticación en dos pasos' using errcode='42501';
 end if;
end $$;
revoke all on function public.jira_mfa_pre_request() from public;
grant execute on function public.jira_mfa_pre_request() to authenticated,anon,service_role;
do $$ begin
 if exists(select 1 from pg_roles where rolname='authenticator' and exists(select 1 from unnest(rolconfig) x where x like 'pgrst.db_pre_request=%' and x<>'pgrst.db_pre_request=public.jira_mfa_pre_request')) then
  raise exception 'Ya existe un pre-request: integrar antes de migrar';
 end if;
 alter role authenticator set pgrst.db_pre_request='public.jira_mfa_pre_request';
end $$;
-- Restrictive policies also cover authenticated Realtime and private Storage operations.
do $$ declare r record;begin
 for r in select n.nspname s,c.relname t from pg_class c join pg_namespace n on n.oid=c.relnamespace where c.relrowsecurity and c.relkind in ('r','p') and (n.nspname='public' or (n.nspname='storage' and c.relname='objects')) loop
  execute format('drop policy if exists jira_mfa_enrolled_required on %I.%I',r.s,r.t);
  execute format('create policy jira_mfa_enrolled_required on %I.%I as restrictive for all to authenticated using ((select private.jira_mfa_ok())) with check ((select private.jira_mfa_ok()))',r.s,r.t);
 end loop;
end $$;
create table if not exists private.kms_mfa_sessions(
 workspace_id uuid not null,user_id uuid not null,auth_session uuid not null,
 prepared_at bigint,last_totp bigint not null default 0,proof uuid,expires_at timestamptz,
 primary key(workspace_id,user_id,auth_session)
);
alter table private.kms_mfa_sessions enable row level security;
revoke all on private.kms_mfa_sessions from public,anon,authenticated,service_role;
-- Return only the actual TOTP verification time from the signed Auth JWT.
create or replace function private.kms_totp_time() returns bigint
language sql stable security definer set search_path=pg_catalog,auth,pg_temp as $$
 select case when auth.jwt()->>'aal'='aal2' and exists(select 1 from auth.mfa_factors where user_id=auth.uid() and status='verified' and factor_type='totp')
 then coalesce((select max((v->>'timestamp')::bigint) from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) v where v->>'method'='totp' and v->>'timestamp' ~ '^[0-9]{1,15}$'),0) else 0 end
$$;
revoke all on function private.kms_totp_time() from public,anon,authenticated,service_role;
create or replace function private.kms_dispatch(w uuid,op text,p jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); cfg private.kms_config%rowtype; admin boolean; owner boolean; cid uuid; rec private.kms_credentials%rowtype; ids uuid[]; rows jsonb; item jsonb; c text; cover_data text; label_data text; n integer; sid uuid; stamp bigint; nowsec bigint; proof_id uuid; ms private.kms_mfa_sessions%rowtype;
begin
 if op='access' then return jsonb_build_object('allowed',u is not null and private.kms_allowed(w,u));end if;
 if u is null or not private.kms_allowed(w,u) then raise exception 'Sin acceso a KMS' using errcode='42501'; end if;
 admin:=exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=u and m.active and m.role='superadmin');
 -- Serialize writes and protect the rotation snapshot from concurrent changes.
 perform pg_advisory_xact_lock(hashtextextended('kms:'||w::text,0));
 select * into cfg from private.kms_config where workspace_id=w;
 owner:=admin and cfg.owner_id=u;
 stamp:=private.kms_totp_time(); nowsec:=floor(extract(epoch from clock_timestamp())); sid:=nullif(auth.jwt()->>'session_id','')::uuid;
 if op='status' then
  return jsonb_build_object('configured',cfg.workspace_id is not null,'manage',coalesce(owner,false) or (admin and cfg.workspace_id is null),'mfa',stamp>0,'salt',case when stamp>0 then cfg.salt end,'verifier',case when stamp>0 then cfg.verifier end,'revision',cfg.revision);
 end if;
 if stamp<=0 or sid is null then raise exception 'KMS requiere autenticación TOTP verificada' using errcode='42501';end if;
 if op='close' then
  update private.kms_mfa_sessions set proof=null,expires_at=null,prepared_at=null where workspace_id=w and user_id=u and auth_session=sid and proof::text=p->>'proof';
  return jsonb_build_object('ok',true);
 end if;
 if op='prepare' then
  if cfg.workspace_id is null then raise exception 'KMS aún no está configurado';end if;
  delete from private.kms_mfa_sessions where expires_at<now()-interval '1 day' and prepared_at<nowsec-86400;
  insert into private.kms_mfa_sessions(workspace_id,user_id,auth_session,prepared_at) values(w,u,sid,nowsec)
   on conflict(workspace_id,user_id,auth_session) do update set prepared_at=excluded.prepared_at,proof=null,expires_at=null;
  return jsonb_build_object('ok',true);
 end if;
 if op='begin' then
  select * into ms from private.kms_mfa_sessions where workspace_id=w and user_id=u and auth_session=sid for update;
  if not found or ms.prepared_at is null or stamp<=ms.prepared_at or stamp<=ms.last_totp or stamp<nowsec-120 or stamp>nowsec+10 then raise exception 'Verifica un código TOTP nuevo para abrir la bóveda' using errcode='42501';end if;
  proof_id:=gen_random_uuid();
  update private.kms_mfa_sessions set last_totp=stamp,prepared_at=null,proof=proof_id,expires_at=now()+interval '12 hours' where workspace_id=w and user_id=u and auth_session=sid;
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'mfa_unlock');
  return jsonb_build_object('proof',proof_id);
 end if;
 if op in ('list','read','save','delete') and not exists(select 1 from private.kms_mfa_sessions where workspace_id=w and user_id=u and auth_session=sid and proof::text=p->>'proof' and expires_at>now()) then
  raise exception 'Abre la bóveda con una verificación TOTP nueva' using errcode='42501';
 end if;
 if op='setup' then
  if not admin or cfg.workspace_id is not null then raise exception 'Solo el superadmin propietario puede configurar KMS' using errcode='42501';end if;
  if coalesce(p->>'salt','') !~ '^[A-Za-z0-9+/]{43}=$' or not private.kms_cipher_valid(p->>'verifier') then raise exception 'Formato de cifrado inválido';end if;
  insert into private.kms_config(workspace_id,owner_id,salt,verifier) values(w,u,p->>'salt',p->>'verifier');
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'setup');
  return jsonb_build_object('ok',true);
 end if;
 if cfg.workspace_id is null then raise exception 'KMS aún no está configurado';end if;
 if op='list' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'label',e.label,'cover',e.cover,'updated_at',e.updated_at,'allowed',case when owner then to_jsonb(e.allowed) else null end) order by lower(e.label),e.id) from private.kms_credentials e where e.workspace_id=w and (owner or u=any(e.allowed))),'[]'::jsonb);
 end if;
 if op='read' then
  cid:=(p->>'id')::uuid;
  select * into rec from private.kms_credentials e where e.workspace_id=w and e.id=cid and (owner or u=any(e.allowed));
  if not found then raise exception 'Sin acceso a esta credencial' using errcode='42501';end if;
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Vuelve a desbloquear.';end if;
  insert into private.kms_events(workspace_id,actor_id,action,credential_id) values(w,u,'cipher_requested',cid);
  return jsonb_build_object('cipher',rec.cipher);
 end if;
 if not coalesce(owner,false) then raise exception 'Solo el superadmin propietario puede administrar KMS' using errcode='42501';end if;
 if op='members' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'eligible',private.kms_allowed(w,m.user_id))) from public.workspace_members m where m.workspace_id=w and m.active),'[]'::jsonb);
 end if;
 if op='grant' then
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza la configuración.';end if;
  select coalesce(array_agg(distinct v::uuid),'{}') into ids from jsonb_array_elements_text(coalesce(p->'allowed','[]'::jsonb)) x(v);
  if exists(select 1 from unnest(ids) x where not exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=x and m.active)) then raise exception 'Selecciona miembros activos';end if;
  delete from private.kms_members where workspace_id=w and not(user_id=any(ids));
  insert into private.kms_members(workspace_id,user_id) select w,x from unnest(ids) x where x<>u on conflict do nothing;
  -- Revocation is permanent for existing item ACLs (regrant does not restore them).
  update private.kms_credentials set allowed=array(select x from unnest(allowed) x where x=any(ids)) where workspace_id=w;
  update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'grant');
  return jsonb_build_object('ok',true);
 end if;
 if op='events' then
  return coalesce((select jsonb_agg(to_jsonb(e) order by created_at desc) from (select id,actor_id,action,credential_id,created_at from private.kms_events where workspace_id=w order by created_at desc limit 100) e),'[]'::jsonb);
 end if;
 if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza e introduce nuevamente la contraseña maestra.';end if;
 if op='snapshot' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'cipher',e.cipher)) from private.kms_credentials e where e.workspace_id=w),'[]'::jsonb);
 elsif op='save' then
  cid:=(p->>'id')::uuid; label_data:=trim(p->>'label'); c:=p->>'cipher'; cover_data:=nullif(p->>'cover','');
  if cid is null or coalesce(length(label_data),0) not between 1 and 180 or not private.kms_cipher_valid(c) then raise exception 'Credencial inválida';end if;
  if cover_data is not null and (length(cover_data)>400000 or cover_data !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$') then raise exception 'Portada inválida';end if;
  select coalesce(array_agg(distinct v::uuid),'{}') into ids from jsonb_array_elements_text(coalesce(p->'allowed','[]'::jsonb)) x(v);
  if exists(select 1 from unnest(ids) x where not private.kms_allowed(w,x)) then raise exception 'Selecciona usuarios activos con permiso KMS';end if;
  insert into private.kms_credentials(workspace_id,id,label,cover,cipher,allowed) values(w,cid,label_data,cover_data,c,ids)
  on conflict(workspace_id,id) do update set label=excluded.label,cover=excluded.cover,cipher=excluded.cipher,allowed=excluded.allowed,updated_at=now();
 elsif op='delete' then
  cid:=(p->>'id')::uuid; delete from private.kms_credentials where workspace_id=w and id=cid;
  if not found then raise exception 'Credencial no encontrada';end if;
 elsif op='rotate' then
  if coalesce(p->>'salt','') !~ '^[A-Za-z0-9+/]{43}=$' or not private.kms_cipher_valid(p->>'verifier') then raise exception 'Formato de cifrado inválido';end if;
  rows:=p->'rows'; if jsonb_typeof(rows) is distinct from 'array' then raise exception 'Rotación incompleta';end if;
  select count(*) into n from private.kms_credentials where workspace_id=w;
  if jsonb_array_length(rows)<>n or (select count(distinct x->>'id') from jsonb_array_elements(rows) x)<>n then raise exception 'Rotación incompleta';end if;
  for item in select * from jsonb_array_elements(rows) loop
   if not private.kms_cipher_valid(item->>'cipher') then raise exception 'Cifrado inválido';end if;
   update private.kms_credentials set cipher=item->>'cipher' where workspace_id=w and id=(item->>'id')::uuid;
   if not found then raise exception 'Rotación incompleta';end if;
  end loop;
  update private.kms_config set salt=p->>'salt',verifier=p->>'verifier' where workspace_id=w;
 else raise exception 'Operación KMS inválida';end if;
 update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
 insert into private.kms_events(workspace_id,actor_id,action,credential_id) values(w,u,op,cid);
 return jsonb_build_object('ok',true);
end $$;

notify pgrst,'reload schema';
notify pgrst,'reload config';
commit;

-- v17.30.81: KMS permisos de operación por miembro; sin elevar permisos existentes.
begin;
alter table private.kms_members add column if not exists can_create boolean not null default false,
 add column if not exists can_edit boolean not null default false,
 add column if not exists can_delete boolean not null default false;
create or replace function private.kms_dispatch(w uuid,op text,p jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public,private,pg_temp as $$
declare u uuid:=auth.uid(); cfg private.kms_config%rowtype; admin boolean; owner boolean; cid uuid; rec private.kms_credentials%rowtype; ids uuid[]; rows jsonb; item jsonb; c text; cover_data text; label_data text; n integer; sid uuid; stamp bigint; nowsec bigint; proof_id uuid; ms private.kms_mfa_sessions%rowtype; rights private.kms_members%rowtype; target uuid; access_flag boolean; existing boolean;
begin
 if op='access' then return jsonb_build_object('allowed',u is not null and private.kms_allowed(w,u));end if;
 if u is null or not private.kms_allowed(w,u) then raise exception 'Sin acceso a KMS' using errcode='42501'; end if;
 admin:=exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=u and m.active and m.role='superadmin');
 -- Serialize writes and protect the rotation snapshot from concurrent changes.
 perform pg_advisory_xact_lock(hashtextextended('kms:'||w::text,0));
 select * into cfg from private.kms_config where workspace_id=w;
 owner:=coalesce(admin and cfg.owner_id=u,false);
 select * into rights from private.kms_members where workspace_id=w and user_id=u;
 stamp:=private.kms_totp_time(); nowsec:=floor(extract(epoch from clock_timestamp())); sid:=nullif(auth.jwt()->>'session_id','')::uuid;
 if op='status' then
  return jsonb_build_object('configured',cfg.workspace_id is not null,'manage',coalesce(owner,false) or (admin and cfg.workspace_id is null),'can_create',owner or coalesce(rights.can_create,false),'can_edit',owner or coalesce(rights.can_edit,false),'can_delete',owner or coalesce(rights.can_delete,false),'mfa',stamp>0,'salt',case when stamp>0 then cfg.salt end,'verifier',case when stamp>0 then cfg.verifier end,'revision',cfg.revision);
 end if;
 if stamp<=0 or sid is null then raise exception 'KMS requiere autenticación TOTP verificada' using errcode='42501';end if;
 if op='close' then
  update private.kms_mfa_sessions set proof=null,expires_at=null,prepared_at=null where workspace_id=w and user_id=u and auth_session=sid and proof::text=p->>'proof';
  return jsonb_build_object('ok',true);
 end if;
 if op='prepare' then
  if cfg.workspace_id is null then raise exception 'KMS aún no está configurado';end if;
  delete from private.kms_mfa_sessions where expires_at<now()-interval '1 day' and prepared_at<nowsec-86400;
  insert into private.kms_mfa_sessions(workspace_id,user_id,auth_session,prepared_at) values(w,u,sid,nowsec)
   on conflict(workspace_id,user_id,auth_session) do update set prepared_at=excluded.prepared_at,proof=null,expires_at=null;
  return jsonb_build_object('ok',true);
 end if;
 if op='begin' then
  select * into ms from private.kms_mfa_sessions where workspace_id=w and user_id=u and auth_session=sid for update;
  if not found or ms.prepared_at is null or stamp<=ms.prepared_at or stamp<=ms.last_totp or stamp<nowsec-120 or stamp>nowsec+10 then raise exception 'Verifica un código TOTP nuevo para abrir la bóveda' using errcode='42501';end if;
  proof_id:=gen_random_uuid();
  update private.kms_mfa_sessions set last_totp=stamp,prepared_at=null,proof=proof_id,expires_at=now()+interval '12 hours' where workspace_id=w and user_id=u and auth_session=sid;
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'mfa_unlock');
  return jsonb_build_object('proof',proof_id);
 end if;
 if op in ('list','read','save','delete') and not exists(select 1 from private.kms_mfa_sessions where workspace_id=w and user_id=u and auth_session=sid and proof::text=p->>'proof' and expires_at>now()) then
  raise exception 'Abre la bóveda con una verificación TOTP nueva' using errcode='42501';
 end if;
 if op='setup' then
  if not admin or cfg.workspace_id is not null then raise exception 'Solo el superadmin propietario puede configurar KMS' using errcode='42501';end if;
  if coalesce(p->>'salt','') !~ '^[A-Za-z0-9+/]{43}=$' or not private.kms_cipher_valid(p->>'verifier') then raise exception 'Formato de cifrado inválido';end if;
  insert into private.kms_config(workspace_id,owner_id,salt,verifier) values(w,u,p->>'salt',p->>'verifier');
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'setup');
  return jsonb_build_object('ok',true);
 end if;
 if cfg.workspace_id is null then raise exception 'KMS aún no está configurado';end if;
 if op='list' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'label',e.label,'cover',e.cover,'updated_at',e.updated_at,'allowed',case when owner then to_jsonb(e.allowed) else null end) order by lower(e.label),e.id) from private.kms_credentials e where e.workspace_id=w and (owner or u=any(e.allowed))),'[]'::jsonb);
 end if;
 if op='read' then
  cid:=(p->>'id')::uuid;
  select * into rec from private.kms_credentials e where e.workspace_id=w and e.id=cid and (owner or u=any(e.allowed));
  if not found then raise exception 'Sin acceso a esta credencial' using errcode='42501';end if;
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Vuelve a desbloquear.';end if;
  insert into private.kms_events(workspace_id,actor_id,action,credential_id) values(w,u,'cipher_requested',cid);
  return jsonb_build_object('cipher',rec.cipher);
 end if;
 if not owner and op not in ('save','delete') then raise exception 'Solo el superadmin propietario puede administrar KMS' using errcode='42501';end if;
 if op='members' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',m.user_id,'eligible',private.kms_allowed(w,m.user_id),'can_create',m.user_id=cfg.owner_id or coalesce(g.can_create,false),'can_edit',m.user_id=cfg.owner_id or coalesce(g.can_edit,false),'can_delete',m.user_id=cfg.owner_id or coalesce(g.can_delete,false))) from public.workspace_members m left join private.kms_members g on g.workspace_id=m.workspace_id and g.user_id=m.user_id where m.workspace_id=w and m.active),'[]'::jsonb);
 end if;
 if op='grant_member' then
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza la configuración.';end if;
  target:=(p->>'member_id')::uuid;
  if target is null or target=cfg.owner_id then raise exception 'No se puede modificar el acceso del propietario' using errcode='42501';end if;
  if not exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=target and m.active) then raise exception 'Selecciona un colaborador activo';end if;
  if jsonb_typeof(p->'access') is distinct from 'boolean' or jsonb_typeof(p->'can_create') is distinct from 'boolean' or jsonb_typeof(p->'can_edit') is distinct from 'boolean' or jsonb_typeof(p->'can_delete') is distinct from 'boolean' then raise exception 'Permisos inválidos';end if;
  access_flag:=(p->>'access')::boolean;
  if access_flag then
   insert into private.kms_members(workspace_id,user_id,can_create,can_edit,can_delete) values(w,target,(p->>'can_create')::boolean,(p->>'can_edit')::boolean,(p->>'can_delete')::boolean)
   on conflict(workspace_id,user_id) do update set can_create=excluded.can_create,can_edit=excluded.can_edit,can_delete=excluded.can_delete;
  else
   delete from private.kms_members where workspace_id=w and user_id=target;
   update private.kms_credentials set allowed=array_remove(allowed,target) where workspace_id=w and target=any(allowed);
  end if;
  update private.kms_mfa_sessions set proof=null,expires_at=null,prepared_at=null where workspace_id=w and user_id=target;
  update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'grant_member');
  return jsonb_build_object('ok',true);
 end if;
 if op='grant' then
  if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza la configuración.';end if;
  select coalesce(array_agg(distinct v::uuid),'{}') into ids from jsonb_array_elements_text(coalesce(p->'allowed','[]'::jsonb)) x(v);
  if exists(select 1 from unnest(ids) x where not exists(select 1 from public.workspace_members m where m.workspace_id=w and m.user_id=x and m.active)) then raise exception 'Selecciona miembros activos';end if;
  update private.kms_mfa_sessions set proof=null,expires_at=null,prepared_at=null where workspace_id=w and user_id<>u and not(user_id=any(ids));
  delete from private.kms_members where workspace_id=w and not(user_id=any(ids));
  insert into private.kms_members(workspace_id,user_id) select w,x from unnest(ids) x where x<>u on conflict do nothing;
  -- Revocation is permanent for existing item ACLs (regrant does not restore them).
  update private.kms_credentials set allowed=array(select x from unnest(allowed) x where x=any(ids)) where workspace_id=w;
  update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
  insert into private.kms_events(workspace_id,actor_id,action) values(w,u,'grant');
  return jsonb_build_object('ok',true);
 end if;
 if op='events' then
  return coalesce((select jsonb_agg(to_jsonb(e) order by created_at desc) from (select id,actor_id,action,credential_id,created_at from private.kms_events where workspace_id=w order by created_at desc limit 100) e),'[]'::jsonb);
 end if;
 if coalesce((p->>'revision')::bigint,-1)<>cfg.revision then raise exception 'KMS cambió. Actualiza e introduce nuevamente la contraseña maestra.';end if;
 if op='snapshot' then
  return coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'cipher',e.cipher)) from private.kms_credentials e where e.workspace_id=w),'[]'::jsonb);
 elsif op='save' then
  cid:=(p->>'id')::uuid; label_data:=trim(p->>'label'); c:=p->>'cipher'; cover_data:=nullif(p->>'cover','');
  if cid is null or coalesce(length(label_data),0) not between 1 and 180 or not private.kms_cipher_valid(c) then raise exception 'Credencial inválida';end if;
  if cover_data is not null and (length(cover_data)>400000 or cover_data !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$') then raise exception 'Portada inválida';end if;
  select * into rec from private.kms_credentials e where e.workspace_id=w and e.id=cid;
  existing:=found;
  if not owner then
   if existing then
    if not coalesce(rights.can_edit,false) or not coalesce(u=any(rec.allowed),false) then raise exception 'Sin permiso para editar esta credencial' using errcode='42501';end if;
    ids:=rec.allowed;
   else
    if not coalesce(rights.can_create,false) then raise exception 'Sin permiso para registrar credenciales' using errcode='42501';end if;
    ids:=array[u];
   end if;
   if p ? 'allowed' then raise exception 'Solo el propietario puede cambiar las asignaciones' using errcode='42501';end if;
  else
   select coalesce(array_agg(distinct v::uuid),'{}') into ids from jsonb_array_elements_text(coalesce(p->'allowed','[]'::jsonb)) x(v);
   if exists(select 1 from unnest(ids) x where not private.kms_allowed(w,x)) then raise exception 'Selecciona usuarios activos con permiso KMS';end if;
  end if;
  insert into private.kms_credentials(workspace_id,id,label,cover,cipher,allowed) values(w,cid,label_data,cover_data,c,ids)
  on conflict(workspace_id,id) do update set label=excluded.label,cover=excluded.cover,cipher=excluded.cipher,allowed=excluded.allowed,updated_at=now();
 elsif op='delete' then
  cid:=(p->>'id')::uuid;
  if not owner and not coalesce(rights.can_delete,false) then raise exception 'Sin permiso para eliminar credenciales' using errcode='42501';end if;
  delete from private.kms_credentials where workspace_id=w and id=cid and (owner or u=any(allowed));
  if not found then raise exception 'Credencial no encontrada';end if;
 elsif op='rotate' then
  if coalesce(p->>'salt','') !~ '^[A-Za-z0-9+/]{43}=$' or not private.kms_cipher_valid(p->>'verifier') then raise exception 'Formato de cifrado inválido';end if;
  rows:=p->'rows'; if jsonb_typeof(rows) is distinct from 'array' then raise exception 'Rotación incompleta';end if;
  select count(*) into n from private.kms_credentials where workspace_id=w;
  if jsonb_array_length(rows)<>n or (select count(distinct x->>'id') from jsonb_array_elements(rows) x)<>n then raise exception 'Rotación incompleta';end if;
  for item in select * from jsonb_array_elements(rows) loop
   if not private.kms_cipher_valid(item->>'cipher') then raise exception 'Cifrado inválido';end if;
   update private.kms_credentials set cipher=item->>'cipher' where workspace_id=w and id=(item->>'id')::uuid;
   if not found then raise exception 'Rotación incompleta';end if;
  end loop;
  update private.kms_config set salt=p->>'salt',verifier=p->>'verifier' where workspace_id=w;
 else raise exception 'Operación KMS inválida';end if;
 update private.kms_config set revision=revision+1,updated_at=now() where workspace_id=w;
 insert into private.kms_events(workspace_id,actor_id,action,credential_id) values(w,u,op,cid);
 return jsonb_build_object('ok',true);
end $$;
revoke all on function private.kms_dispatch(uuid,text,jsonb) from public,anon,authenticated,service_role;
notify pgrst,'reload schema';
commit;
-- v17.30.82 · restaurar ejecución del despachador privado por la API invocadora autenticada.
begin;
grant execute on function private.kms_dispatch(uuid,text,jsonb) to authenticated;
revoke execute on function private.kms_dispatch(uuid,text,jsonb) from public,anon,service_role;
notify pgrst,'reload schema';
commit;
