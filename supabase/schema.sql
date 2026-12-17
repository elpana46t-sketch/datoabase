-- GOAE Centro de Datos: esquema base Supabase
-- Ejecutar una sola vez en SQL Editor de un proyecto nuevo.
create extension if not exists pgcrypto;

do $$ begin create type public.goae_role as enum ('admin','logistics_member','project_lead');
exception when duplicate_object then null; end $$;
do $$ begin create type public.goae_access_state as enum ('pending','approved','rejected');
exception when duplicate_object then null; end $$;

create table if not exists public.profiles (
 id uuid primary key references auth.users(id) on delete cascade,
 username text not null unique check (username ~ '^[A-Za-z0-9._-]{3,32}$'),
 display_name text not null,
 role public.goae_role not null default 'logistics_member',
 access_state public.goae_access_state not null default 'pending',
 responsibilities text, work_area text,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);
create table if not exists public.access_requests (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null unique references auth.users(id) on delete cascade,
 username text not null, email text not null,
 status public.goae_access_state not null default 'pending',
 reviewed_by uuid references public.profiles(id),
 reviewed_at timestamptz, rejection_reason text,
 created_at timestamptz not null default now()
);
create table if not exists public.projects (
 id uuid primary key default gen_random_uuid(), name text not null,
 description text default '', category text default 'Otros',
 responsible text, responsible_id uuid references public.profiles(id),
 created_by uuid references public.profiles(id),
 planned_end_date date,
 status text not null default 'Pendiente' check(status in ('Pendiente','En desarrollo','En revisión','Operativo','En pausa','Finalizado')),
 progress int not null default 0 check(progress between 0 and 100),
 observations text default '', created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.tasks (
 id uuid primary key default gen_random_uuid(), title text not null, description text default '',
 project_id uuid references public.projects(id) on delete set null,
 responsible text, responsible_id uuid references public.profiles(id),
 due_date date, priority text not null default 'Media' check(priority in ('Baja','Media','Alta','Crítica')),
 status text not null default 'Pendiente' check(status in ('Pendiente','En curso','Bloqueada','Completada')),
 completed_at timestamptz, created_by uuid references public.profiles(id),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.incidents (
 id uuid primary key default gen_random_uuid(), title text not null, description text default '',
 project_id uuid references public.projects(id) on delete set null,
 severity text not null default 'Media' check(severity in ('Baja','Media','Alta','Crítica')),
 responsible text, responsible_id uuid references public.profiles(id),
 status text not null default 'Abierta' check(status in ('Abierta','En seguimiento','Resuelta')),
 follow_up text default '', resolution text default '', resolved_at timestamptz,
 created_by uuid references public.profiles(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.calendar_events (
 id uuid primary key default gen_random_uuid(), title text not null, description text default '',
 event_type text not null default 'Evento', starts_at timestamptz not null, ends_at timestamptz,
 project_id uuid references public.projects(id) on delete set null,
 created_by uuid references public.profiles(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.documents (
 id uuid primary key default gen_random_uuid(), title text not null, description text default '',
 category text not null default 'General', project_id uuid references public.projects(id) on delete set null,
 storage_path text not null, file_name text not null, mime_type text,
 uploaded_by uuid references public.profiles(id), created_at timestamptz not null default now()
);
create table if not exists public.team (
 id uuid primary key default gen_random_uuid(), profile_id uuid unique references public.profiles(id) on delete cascade,
 responsibilities text, work_area text, active boolean not null default true, created_at timestamptz not null default now()
);
create table if not exists public.activity_log (
 id bigint generated always as identity primary key,
 actor_id uuid references public.profiles(id), actor_username text not null,
 action text not null, entity_type text not null, entity_id text,
 detail jsonb not null default '{}'::jsonb, created_at timestamptz not null default now()
);

create index if not exists projects_status_idx on public.projects(status);
create index if not exists tasks_project_idx on public.tasks(project_id);
create index if not exists tasks_due_idx on public.tasks(due_date);
create index if not exists incidents_status_idx on public.incidents(status);
create index if not exists calendar_events_start_idx on public.calendar_events(starts_at);
create index if not exists activity_log_created_idx on public.activity_log(created_at desc);

create or replace function public.is_approved()
returns boolean language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.profiles where id=auth.uid() and access_state='approved') $$;
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.profiles where id=auth.uid() and role='admin' and access_state='approved') $$;

create or replace function public.goae_new_user()
returns trigger language plpgsql security definer set search_path=public
as $$
declare u text;
begin
 u:=new.raw_user_meta_data->>'username';
 if u is null or u !~ '^[A-Za-z0-9._-]{3,32}$' then raise exception 'Nombre de usuario no válido'; end if;
 insert into public.profiles(id,username,display_name) values(new.id,u,coalesce(new.raw_user_meta_data->>'display_name',u));
 insert into public.access_requests(user_id,username,email) values(new.id,u,new.email);
 return new;
end $$;
drop trigger if exists goae_auth_user_created on auth.users;
create trigger goae_auth_user_created after insert on auth.users for each row execute function public.goae_new_user();

create or replace function public.goae_review_request(p_request uuid,p_approve boolean,p_role public.goae_role default 'logistics_member',p_reason text default null)
returns void language plpgsql security definer set search_path=public
as $$
declare uid uuid; uname text;
begin
 if not public.is_admin() then raise exception 'Se requiere administrador'; end if;
 select user_id,username into uid,uname from public.access_requests where id=p_request and status='pending' for update;
 if uid is null then raise exception 'Solicitud no disponible'; end if;
 update public.access_requests set status=case when p_approve then 'approved'::public.goae_access_state else 'rejected'::public.goae_access_state end,
 reviewed_by=auth.uid(),reviewed_at=now(),rejection_reason=case when p_approve then null else p_reason end where id=p_request;
 update public.profiles set access_state=case when p_approve then 'approved'::public.goae_access_state else 'rejected'::public.goae_access_state end,
 role=case when p_approve then p_role else role end where id=uid;
 insert into public.activity_log(actor_id,actor_username,action,entity_type,entity_id,detail)
 select auth.uid(),username,case when p_approve then 'Solicitud aprobada' else 'Solicitud rechazada' end,'access_request',p_request::text,jsonb_build_object('username',uname)
 from public.profiles where id=auth.uid();
end $$;

create or replace function public.goae_audit()
returns trigger language plpgsql security definer set search_path=public
as $$
declare uname text; rec jsonb; rid text;
begin
 select username into uname from public.profiles where id=auth.uid();
 rec:=case when tg_op='DELETE' then to_jsonb(old) else to_jsonb(new) end;
 rid:=rec->>'id';
 insert into public.activity_log(actor_id,actor_username,action,entity_type,entity_id,detail)
 values(auth.uid(),coalesce(uname,'sistema'),
 case tg_op when 'INSERT' then 'Creación' when 'UPDATE' then 'Actualización' else 'Eliminación' end,
 tg_table_name,rid,jsonb_build_object('operation',tg_op,'record',rec));
 if tg_op='DELETE' then return old; else return new; end if;
end $$;

do $$ declare t text; begin
 foreach t in array array['projects','tasks','incidents','calendar_events','documents','team'] loop
  execute format('drop trigger if exists goae_audit_row on public.%I',t);
  execute format('create trigger goae_audit_row after insert or update or delete on public.%I for each row execute function public.goae_audit()',t);
 end loop;
end $$;

do $$ declare t text; begin
 foreach t in array array['profiles','access_requests','projects','tasks','incidents','calendar_events','documents','team','activity_log'] loop
  execute format('alter table public.%I enable row level security',t);
 end loop;
end $$;

create policy "profile self or admin read" on public.profiles for select to authenticated using(id=auth.uid() or (public.is_approved() and (access_state='approved' or public.is_admin())));
create policy "admin update profiles" on public.profiles for update to authenticated using(public.is_admin()) with check(public.is_admin());
create policy "admin read access requests" on public.access_requests for select to authenticated using(public.is_admin());

do $$ declare t text; begin
 foreach t in array array['projects','tasks','incidents','calendar_events','documents','team'] loop
  execute format('create policy "approved read %I" on public.%I for select to authenticated using(public.is_approved())',t,t);
  execute format('create policy "admin manage %I" on public.%I for all to authenticated using(public.is_admin()) with check(public.is_admin())',t,t);
 end loop;
end $$;
create policy "approved read activity" on public.activity_log for select to authenticated using(public.is_approved());

insert into storage.buckets(id,name,public,file_size_limit)
values('goae-documents','goae-documents',false,26214400) on conflict(id) do nothing;
create policy "approved read private docs" on storage.objects for select to authenticated using(bucket_id='goae-documents' and public.is_approved());
create policy "admin upload private docs" on storage.objects for insert to authenticated with check(bucket_id='goae-documents' and public.is_admin());
create policy "admin update private docs" on storage.objects for update to authenticated using(bucket_id='goae-documents' and public.is_admin()) with check(bucket_id='goae-documents' and public.is_admin());
create policy "admin delete private docs" on storage.objects for delete to authenticated using(bucket_id='goae-documents' and public.is_admin());

do $$ begin
 alter publication supabase_realtime add table public.projects, public.tasks, public.incidents, public.calendar_events, public.documents, public.team, public.activity_log;
exception when duplicate_object then null; when undefined_object then null; end $$;
