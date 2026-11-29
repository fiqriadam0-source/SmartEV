do $$
begin
  if not exists (select 1 from pg_type where typnamespace = 'public'::regnamespace and typname = 'app_role') then
    create type public.app_role as enum ('staff', 'storekeeper', 'admin');
  end if;
  if not exists (select 1 from pg_type where typnamespace = 'public'::regnamespace and typname = 'account_status') then
    create type public.account_status as enum ('pending', 'active', 'disabled');
  end if;
end
$$;

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text not null,
  full_name text not null default '',
  role public.app_role not null default 'staff',
  status public.account_status not null default 'pending',
  created_at timestamptz not null default now(),
  approved_at timestamptz,
  approved_by uuid references auth.users (id)
);

alter table public.profiles add column if not exists approved_by uuid references auth.users (id);
alter table public.profiles drop column if exists telegram_chat_id;
alter table public.profiles enable row level security;

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, email, full_name)
  values (new.id, new.email, coalesce(new.raw_user_meta_data ->> 'full_name', ''))
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

create or replace function public.is_active_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and status = 'active' and role = 'admin'
  );
$$;

drop policy if exists "read own profile" on public.profiles;
create policy "read own profile" on public.profiles
  for select to authenticated using (id = (select auth.uid()));

drop policy if exists "admins read all profiles" on public.profiles;
create policy "admins read all profiles" on public.profiles
  for select to authenticated using (public.is_active_admin());

revoke update on public.profiles from authenticated, anon;
grant update (full_name) on public.profiles to authenticated;

drop policy if exists "update own name" on public.profiles;
create policy "update own name" on public.profiles
  for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

create or replace function public.get_my_access()
returns table (id uuid, email text, full_name text, role public.app_role, status public.account_status)
language sql stable security invoker set search_path = '' as $$
  select id, email, full_name, role, status
  from public.profiles where id = (select auth.uid());
$$;

create or replace function public.admin_set_access(target uuid, new_role public.app_role, new_status public.account_status)
returns void language plpgsql security definer set search_path = '' as $$
declare
  old_status public.account_status;
begin
  if not public.is_active_admin() then
    raise exception 'forbidden';
  end if;
  if target = (select auth.uid()) and (new_role <> 'admin' or new_status <> 'active') then
    raise exception 'admins cannot demote or disable themselves';
  end if;

  select status into old_status from public.profiles where id = target;
  update public.profiles
     set role = new_role,
         status = new_status,
         approved_at = case when new_status = 'active' and approved_at is null then now() else approved_at end,
         approved_by = case when new_status = 'active' and approved_by is null then (select auth.uid()) else approved_by end
   where id = target;

  if old_status = 'pending' and new_status = 'active' then
    insert into public.notifications (user_id, type, title, body, link)
    values (target, 'account_approved', 'Akaun diluluskan', 'Akaun anda telah diluluskan dan kini boleh digunakan.', '#usage');
  elsif new_status = 'disabled' then
    insert into public.notifications (user_id, type, title, body, link)
    values (target, 'account_disabled', 'Akaun dinyahaktifkan', 'Akaun anda telah dinyahaktifkan oleh pentadbir.', '#usage');
  end if;
end;
$$;

revoke execute on function public.admin_set_access(uuid, public.app_role, public.account_status) from anon;
grant execute on function public.admin_set_access(uuid, public.app_role, public.account_status) to authenticated;
revoke execute on function public.get_my_access() from anon;
grant execute on function public.get_my_access() to authenticated;

create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  type text not null default 'info',
  title text not null,
  body text not null default '',
  link text not null default '',
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

alter table public.notifications enable row level security;

drop policy if exists "read own notifications" on public.notifications;
create policy "read own notifications" on public.notifications
  for select to authenticated using (user_id = (select auth.uid()));

drop policy if exists "update own notifications" on public.notifications;
create policy "update own notifications" on public.notifications
  for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

revoke insert on public.notifications from anon, authenticated;

create or replace function public.create_request_notification(
  target uuid,
  notification_type text,
  notification_title text,
  notification_body text,
  notification_link text default '#myrequests'
)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_active_admin() then
    raise exception 'forbidden';
  end if;
  insert into public.notifications (user_id, type, title, body, link)
  values (target, notification_type, notification_title, notification_body, notification_link);
end;
$$;

revoke execute on function public.create_request_notification(uuid, text, text, text, text) from anon;
grant execute on function public.create_request_notification(uuid, text, text, text, text) to authenticated;

drop function if exists public.set_my_telegram_chat_id(text);
