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

