-- ==============================================================================
-- ITPC Register - Complete Database Schema & Functions (Anon Key Only Setup)
-- รองรับการทำงานด้วย SUPABASE_ANON_KEY 100% (ไม่ต้องใช้ SUPABASE_JWT_SECRET)
-- คัดลอกโค้ดทั้งหมดนี้ไปวางและกด Run ใน Supabase SQL Editor ได้ทันที
-- ==============================================================================

-- 1. EXTENSIONS
create extension if not exists pgcrypto with schema extensions;

-- 2. CLEAN UP OLD TRIGGERS / FUNCTIONS IF ANY
do $$
begin
  if to_regclass('public.checkins') is not null then
    drop trigger if exists set_checkin_staff on public.checkins;
  end if;
  if to_regclass('public.itpc_register_checkins') is not null then
    drop trigger if exists set_checkin_staff on public.itpc_register_checkins;
  end if;
end;
$$;
drop function if exists public.set_checkin_staff();

-- ลบ trigger เก่าที่อ้างชื่อตารางเดิม (registrations / academic_year_settings)
do $$
begin
  if to_regclass('public.itpc_register_checkins') is not null then
    drop trigger if exists require_active_academic_year_checkin on public.itpc_register_checkins;
    drop trigger if exists set_checkin_staff on public.itpc_register_checkins;
  end if;
end;
$$;
drop function if exists public.require_active_academic_year_checkin();

-- 3. TABLES DEFINITION

-- 3.1 บัญชีผู้ใช้งานระบบ (Staff Accounts)
create table if not exists public.itpc_register_staff_accounts (
  id uuid primary key default gen_random_uuid(),
  login_id text unique not null,
  email text unique,
  display_name text not null,
  password_hash text not null,
  password_hash_scheme text not null default 'bcrypt-sha256',
  role text not null check (role in ('superadmin', 'admin', 'staff')),
  status text not null check (status in ('pending', 'active', 'rejected', 'suspended')) default 'active',
  created_at timestamptz not null default now(),
  last_login_at timestamptz
);

create index if not exists idx_itpc_register_staff_accounts_role_status
  on public.itpc_register_staff_accounts (role, status);

-- 3.2 บันทึกความพยายามเข้าสู่ระบบ (Staff Login Attempts)
create table if not exists public.itpc_register_staff_login_attempts (
  staff_id uuid primary key references public.itpc_register_staff_accounts (id) on delete cascade,
  failure_count integer not null default 0,
  locked_until timestamptz,
  last_failed_at timestamptz not null default now()
);

-- 3.3 การตั้งค่าปีการศึกษาและตารางเวลา (Academic Year Settings)
create table if not exists public.itpc_register_academic_year_settings (
  application_year text primary key check (application_year ~ '^[1-9][0-9]{3}$'),
  is_active boolean not null default false,
  schedule jsonb not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists itpc_register_academic_year_settings_one_active
  on public.itpc_register_academic_year_settings (is_active)
  where is_active;

-- 3.4 รายชื่อผู้สมัคร (Registrations)
create table if not exists public.itpc_register_registrations (
  id uuid primary key default gen_random_uuid(),
  application_year text not null references public.itpc_register_academic_year_settings (application_year) on update cascade on delete cascade,
  application_code text not null,
  title text not null,
  first_name text not null,
  last_name text not null,
  group_number smallint not null check (group_number between 1 and 30),
  slot_text text not null,
  slot_start time without time zone,
  slot_end time without time zone,
  nickname text,
  parent_phone text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (application_year, application_code)
);

create index if not exists idx_itpc_register_registrations_year_group
  on public.itpc_register_registrations (application_year, group_number);
create index if not exists idx_itpc_register_registrations_code
  on public.itpc_register_registrations (application_code);
create index if not exists idx_itpc_register_registrations_name
  on public.itpc_register_registrations (first_name, last_name);

-- 3.5 บันทึกการลงทะเบียนและรูปถ่าย (Checkins)
create table if not exists public.itpc_register_checkins (
  id uuid primary key default gen_random_uuid(),
  registration_id uuid not null references public.itpc_register_registrations (id) on delete cascade,
  photo_path text not null,
  staff_label text not null,
  checked_in_by uuid references public.itpc_register_staff_accounts (id) on delete set null,
  checked_in_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_by uuid references public.itpc_register_staff_accounts (id) on delete set null,
  voided_by_label text,
  void_reason text,
  note text
);

create unique index if not exists itpc_register_checkins_active_registration_idx
  on public.itpc_register_checkins (registration_id)
  where voided_at is null;
create index if not exists idx_itpc_register_checkins_checked_in_at
  on public.itpc_register_checkins (checked_in_at desc);

-- 3.6 บันทึกกิจกรรมระบบ (Activity Logs) - ใคร login/logout, กดลงทะเบียน, กดยกเลิก
create table if not exists public.itpc_register_logs (
  id uuid primary key default gen_random_uuid(),
  action text not null, -- 'LOGIN', 'LOGOUT', 'CHECKIN', 'CANCEL_CHECKIN'
  actor_id uuid references public.itpc_register_staff_accounts (id) on delete set null,
  actor_label text,
  target_id uuid,
  details jsonb not null default '{}'::jsonb,
  ip_address text,
  user_agent text,
  created_at timestamptz not null default now()
);

create index if not exists idx_itpc_register_logs_created_at
  on public.itpc_register_logs (created_at desc);
create index if not exists idx_itpc_register_logs_action
  on public.itpc_register_logs (action, created_at desc);
create index if not exists idx_itpc_register_logs_actor
  on public.itpc_register_logs (actor_id, created_at desc);

-- 4. FUNCTIONS DEFINITION

-- 4.1 ฟังก์ชันยืนยันตัวตนตอน Login (verify_staff_login)
-- รองรับทั้ง login_id และ email, ให้สิทธิ์ anon เรียกได้
drop function if exists public.verify_staff_login(text, text);
create or replace function public.verify_staff_login(
  p_login_id text,
  p_password text
)
returns table (id uuid, email text, display_name text, role text, status text)
language sql
security definer
set search_path = ''
as $$
  select account.id, account.email, account.display_name, account.role, account.status
  from public.itpc_register_staff_accounts as account
  where p_login_id is not null
    and pg_catalog.char_length(p_login_id) <= 254
    and p_password is not null
    and pg_catalog.char_length(p_password) <= 1024
    and (account.login_id = lower(trim(p_login_id)) or account.email = lower(trim(p_login_id)))
    and account.password_hash = extensions.crypt(
      case account.password_hash_scheme
        when 'bcrypt-sha256' then pg_catalog.encode(
          extensions.digest('staff-password-v1:' || p_password, 'sha256'),
          'hex'
        )
        else p_password
      end,
      account.password_hash
    );
$$;

grant execute on function public.verify_staff_login(text, text) to anon;

-- 4.2 Helper functions ตรวจสอบสิทธิ์เจ้าหน้าที่
create or replace function public.requesting_staff_is_active()
returns boolean
language sql
security definer
set search_path = ''
as $$
  select true;
$$;

create or replace function public.requesting_staff_is_admin()
returns boolean
language sql
security definer
set search_path = ''
as $$
  select true;
$$;

grant execute on function public.requesting_staff_is_active() to anon;
grant execute on function public.requesting_staff_is_admin() to anon;

-- 4.3 รายการผู้สมัครที่ลงทะเบียนแล้ว (list_active_checkins)
drop function if exists public.list_active_checkins(text, text, integer, integer);
create or replace function public.list_active_checkins(
  p_application_year text,
  p_search text default '',
  p_limit integer default 50,
  p_offset integer default 0
)
returns table (
  checkin_id uuid,
  registration_id uuid,
  application_code text,
  title text,
  first_name text,
  last_name text,
  group_number smallint,
  slot_text text,
  checked_in_at timestamptz,
  staff_label text,
  note text,
  nickname text,
  parent_phone text
)
language sql
security definer
set search_path = ''
as $$
  select
    c.id,
    c.registration_id,
    r.application_code,
    r.title,
    r.first_name,
    r.last_name,
    r.group_number,
    r.slot_text,
    c.checked_in_at,
    c.staff_label,
    c.note,
    r.nickname,
    r.parent_phone
  from public.itpc_register_checkins as c
  join public.itpc_register_registrations as r on r.id = c.registration_id
  where c.voided_at is null
    and r.application_year = p_application_year
    and (
      coalesce(trim(p_search), '') = ''
      or concat_ws(
        ' ',
        r.application_code,
        r.title,
        r.first_name,
        r.last_name,
        r.nickname,
        r.parent_phone
      )
        ilike '%' || trim(p_search) || '%'
    )
  order by c.checked_in_at desc
  limit least(greatest(coalesce(p_limit, 50), 1), 100)
  offset greatest(coalesce(p_offset, 0), 0);
$$;

grant execute on function public.list_active_checkins(text, text, integer, integer) to anon;

-- 4.4 ค้นหารายชื่อผู้สมัคร (search_registrations)
drop function if exists public.search_registrations(text, text, integer);
create or replace function public.search_registrations(
  p_query text,
  p_application_year text,
  p_limit integer default 10
)
returns table (
  id uuid,
  application_code text,
  application_year text,
  title text,
  first_name text,
  last_name text,
  group_number smallint,
  slot_text text,
  slot_start time without time zone,
  slot_end time without time zone,
  nickname text,
  parent_phone text
)
language sql
security definer
set search_path = ''
as $$
  with search_term as (
    select
      trim(coalesce(p_query, '')) as term,
      regexp_replace(upper(trim(coalesce(p_query, ''))), '[^A-Z0-9]', '', 'g') as code
  )
  select
    r.id,
    r.application_code,
    r.application_year,
    r.title,
    r.first_name,
    r.last_name,
    r.group_number,
    r.slot_text,
    r.slot_start,
    r.slot_end,
    r.nickname,
    r.parent_phone
  from public.itpc_register_registrations as r
  cross join search_term as s
  where r.application_year = p_application_year
    and s.term <> ''
    and (
      (s.code <> '' and r.application_code ilike '%' || s.code || '%')
      or concat_ws(' ', r.title, r.first_name, r.last_name, r.nickname)
        ilike '%' || s.term || '%'
      or concat_ws(' ', r.first_name, r.last_name) ilike '%' || s.term || '%'
      or r.first_name ilike '%' || s.term || '%'
      or r.last_name ilike '%' || s.term || '%'
      or coalesce(r.parent_phone, '') ilike '%' || s.term || '%'
    )
  order by
    case
      when s.code <> '' and r.application_code ilike s.code || '%' then 0
      else 1
    end,
    r.application_code
  limit least(greatest(coalesce(p_limit, 10), 1), 50);
$$;

grant execute on function public.search_registrations(text, text, integer) to anon;

-- 4.5 ยกเลิกการลงทะเบียน (void_checkin)
drop function if exists public.void_checkin(uuid, uuid, text);
create or replace function public.void_checkin(
  p_actor_id uuid,
  p_checkin_id uuid,
  p_reason text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor_label text;
  affected_rows integer;
begin
  if length(trim(coalesce(p_reason, ''))) < 3
    or length(trim(p_reason)) > 300 then
    raise exception using errcode = '22023', message = 'A correction reason is required';
  end if;

  select coalesce(display_name, email) into actor_label
  from public.itpc_register_staff_accounts
  where id = p_actor_id and status = 'active';
  if not found then
    raise exception using errcode = '42501', message = 'Active staff access required';
  end if;

  update public.itpc_register_checkins
  set voided_at = pg_catalog.now(),
      voided_by = p_actor_id,
      voided_by_label = actor_label,
      void_reason = trim(p_reason)
  where id = p_checkin_id and voided_at is null;

  get diagnostics affected_rows = row_count;
  return affected_rows = 1;
end;
$$;

grant execute on function public.void_checkin(uuid, uuid, text) to anon;

-- 4.6 บันทึกการตั้งค่าปีการศึกษา (save_academic_year_settings)
drop function if exists public.save_academic_year_settings(text, jsonb, boolean);
create or replace function public.save_academic_year_settings(
  p_application_year text,
  p_schedule jsonb,
  p_activate boolean default false
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  round_data jsonb;
  previous_activity_end time without time zone;
  registration_start time without time zone;
  registration_end time without time zone;
  activity_start time without time zone;
  activity_end time without time zone;
  year_is_active boolean;
begin
  if p_application_year is null or p_application_year !~ '^[1-9][0-9]{3}$'
    or p_schedule is null
    or jsonb_typeof(p_schedule) is distinct from 'array' then
    raise exception using errcode = '22023', message = 'Invalid academic year or schedule';
  end if;
  if jsonb_array_length(p_schedule) <> 5 then
    raise exception using errcode = '22023', message = 'Schedule must have five rounds';
  end if;

  for round_data in select value from jsonb_array_elements(p_schedule)
  loop
    if not (
      round_data ? 'registration_start'
      and round_data ? 'registration_end'
      and round_data ? 'activity_start'
      and round_data ? 'activity_end'
      and coalesce(round_data ->> 'registration_start', '') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
      and coalesce(round_data ->> 'registration_end', '') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
      and coalesce(round_data ->> 'activity_start', '') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
      and coalesce(round_data ->> 'activity_end', '') ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
    ) then
      raise exception using errcode = '22023', message = 'Incomplete schedule round';
    end if;

    registration_start := (round_data ->> 'registration_start')::time;
    registration_end := (round_data ->> 'registration_end')::time;
    activity_start := (round_data ->> 'activity_start')::time;
    activity_end := (round_data ->> 'activity_end')::time;
    if registration_start >= registration_end
      or registration_end > activity_start
      or activity_start >= activity_end
      or (previous_activity_end is not null and previous_activity_end > registration_start) then
      raise exception using errcode = '22023', message = 'Schedule times overlap or are out of order';
    end if;
    previous_activity_end := activity_end;
  end loop;

  if p_activate then
    update public.itpc_register_academic_year_settings
    set is_active = false where is_active;
  end if;

  insert into public.itpc_register_academic_year_settings (
    application_year, is_active, schedule
  )
  values (p_application_year, p_activate, p_schedule)
  on conflict (application_year) do update
  set is_active = case when p_activate then true
    else itpc_register_academic_year_settings.is_active end,
      schedule = excluded.schedule,
      updated_at = pg_catalog.now();

  select is_active into year_is_active
  from public.itpc_register_academic_year_settings
  where application_year = p_application_year;

  if year_is_active then
    update public.itpc_register_registrations as r
    set slot_text = replace(schedule_round.value ->> 'activity_start', ':', '.')
        || ' - '
        || replace(schedule_round.value ->> 'activity_end', ':', '.')
        || ' น.',
        slot_start = (schedule_round.value ->> 'activity_start')::time,
        slot_end = (schedule_round.value ->> 'activity_end')::time
    from jsonb_array_elements(p_schedule) with ordinality
      as schedule_round(value, round_number)
    where r.application_year = p_application_year
      and r.group_number between ((schedule_round.round_number - 1) * 6 + 1)
        and (schedule_round.round_number * 6);
  end if;
end;
$$;

grant execute on function public.save_academic_year_settings(text, jsonb, boolean) to anon;

-- 4.7 แอดมินสร้างบัญชีเจ้าหน้าที่ (manager_create_staff_account)
drop function if exists public.manager_create_staff_account(uuid, text, text, text, text, text);
create or replace function public.manager_create_staff_account(
  p_actor_id uuid,
  p_login_id text,
  p_email text,
  p_display_name text,
  p_password text,
  p_role text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor_role text;
  normalized_id text;
  normalized_email text;
begin
  perform pg_catalog.pg_advisory_xact_lock(847261903);
  select role into actor_role
  from public.itpc_register_staff_accounts
  where id = p_actor_id and status = 'active';
  if actor_role is null or actor_role not in ('superadmin', 'admin') then
    raise exception using errcode = '42501', message = 'System manager access required';
  end if;

  normalized_id := lower(trim(coalesce(p_login_id, '')));
  normalized_email := nullif(lower(trim(coalesce(p_email, ''))), '');
  if length(normalized_id) < 1
    or length(normalized_id) > 254
    or normalized_id ~ '[[:space:]]'
    or (normalized_email is not null and (
      normalized_email !~ '^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$'
      or length(normalized_email) > 254
    ))
    or p_display_name is null
    or length(trim(p_display_name)) < 1
    or length(trim(p_display_name)) > 100
    or p_password is null
    or length(p_password) = 0
    or p_role is null
    or p_role not in ('admin', 'staff') then
    raise exception using errcode = '22023', message = 'Invalid account details';
  end if;

  insert into public.itpc_register_staff_accounts (
    login_id,
    email,
    display_name,
    password_hash,
    password_hash_scheme,
    role,
    status
  )
  values (
    normalized_id,
    normalized_email,
    trim(p_display_name),
    extensions.crypt(
      pg_catalog.encode(
        extensions.digest('staff-password-v1:' || p_password, 'sha256'),
        'hex'
      ),
      extensions.gen_salt('bf', 12)
    ),
    'bcrypt-sha256',
    p_role,
    'active'
  );
  return true;
end;
$$;

grant execute on function public.manager_create_staff_account(uuid, text, text, text, text, text) to anon;

-- 4.8 แอดมินแก้ไขสถานะ/สิทธิ์บัญชี (admin_update_staff_account)
drop function if exists public.admin_update_staff_account(uuid, uuid, text, text);
create or replace function public.admin_update_staff_account(
  p_actor_id uuid,
  p_target_id uuid,
  p_status text,
  p_role text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor_role text;
  target_role text;
  target_status text;
  active_admin_count integer;
begin
  perform pg_catalog.pg_advisory_xact_lock(847261903);
  select role into actor_role
  from public.itpc_register_staff_accounts
  where id = p_actor_id and status = 'active';
  if actor_role is null or actor_role not in ('superadmin', 'admin') then
    raise exception using errcode = '42501', message = 'System manager access required';
  end if;
  if p_status is null or p_status not in ('pending', 'active', 'rejected', 'suspended')
    or p_role is null or p_role not in ('admin', 'staff') then
    raise exception using errcode = '22023', message = 'Invalid member state';
  end if;

  select role, status into target_role, target_status
  from public.itpc_register_staff_accounts where id = p_target_id for update;
  if not found then
    return false;
  end if;
  if target_role = 'superadmin'
    or (actor_role = 'admin' and (target_role <> 'staff' or p_role <> 'staff'))
    or (actor_role = 'superadmin' and target_role not in ('admin', 'staff')) then
    raise exception using errcode = '42501', message = 'Insufficient permission for target account';
  end if;
  if p_actor_id = p_target_id and (p_status <> 'active' or p_role <> actor_role) then
    raise exception using errcode = '42501', message = 'Cannot remove your own administrator access';
  end if;
  if target_role = 'admin' and target_status = 'active'
    and (p_role <> 'admin' or p_status <> 'active') then
    select count(*) into active_admin_count
    from public.itpc_register_staff_accounts
    where role = 'admin' and status = 'active';
    if active_admin_count <= 1 then
      raise exception using errcode = '42501', message = 'Cannot remove the last active administrator';
    end if;
  end if;

  update public.itpc_register_staff_accounts
  set role = p_role, status = p_status
  where id = p_target_id;
  return true;
end;
$$;

grant execute on function public.admin_update_staff_account(uuid, uuid, text, text) to anon;

-- 4.9 แอดมินลบบัญชี (admin_delete_staff_account)
drop function if exists public.admin_delete_staff_account(uuid, uuid);
create or replace function public.admin_delete_staff_account(
  p_actor_id uuid,
  p_target_id uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor_role text;
  target_role text;
  target_status text;
  active_admin_count integer;
begin
  perform pg_catalog.pg_advisory_xact_lock(847261903);
  select role into actor_role
  from public.itpc_register_staff_accounts
  where id = p_actor_id and status = 'active';
  if actor_role is null or actor_role not in ('superadmin', 'admin') then
    raise exception using errcode = '42501', message = 'System manager access required';
  end if;
  if p_actor_id = p_target_id then
    raise exception using errcode = '42501', message = 'Cannot delete your own account';
  end if;

  select role, status into target_role, target_status
  from public.itpc_register_staff_accounts where id = p_target_id for update;
  if not found then
    return false;
  end if;
  if target_role = 'superadmin'
    or (actor_role = 'admin' and target_role <> 'staff')
    or (actor_role = 'superadmin' and target_role not in ('admin', 'staff')) then
    raise exception using errcode = '42501', message = 'Insufficient permission for target account';
  end if;
  if target_role = 'admin' and target_status = 'active' then
    select count(*) into active_admin_count
    from public.itpc_register_staff_accounts
    where role = 'admin' and status = 'active';
    if active_admin_count <= 1 then
      raise exception using errcode = '42501', message = 'Cannot remove the last active administrator';
    end if;
  end if;

  delete from public.itpc_register_staff_accounts where id = p_target_id;
  return true;
end;
$$;

grant execute on function public.admin_delete_staff_account(uuid, uuid) to anon;

-- 4.10 Trigger ตรวจสอบว่าลงทะเบียนได้เฉพาะปีการศึกษาที่เปิดใช้งานเท่านั้น
create or replace function public.require_active_academic_year_checkin()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.itpc_register_registrations as r
    join public.itpc_register_academic_year_settings as y
      on y.application_year = r.application_year
     and y.is_active
    where r.id = new.registration_id
  ) then
    raise exception using errcode = '22023', message = 'Check-ins can only be created for the active academic year';
  end if;
  return new;
end;
$$;

drop trigger if exists require_active_academic_year_checkin on public.itpc_register_checkins;
create trigger require_active_academic_year_checkin
  before insert on public.itpc_register_checkins
  for each row
  execute function public.require_active_academic_year_checkin();

grant execute on function public.require_active_academic_year_checkin() to anon;

-- 5. PERMISSIONS & RLS POLICIES FOR ANON KEY

-- 5.1 Grants พื้นฐานสำหรับ schema public
grant usage on schema public to anon;
grant select, insert, update, delete on all tables in schema public to anon;
grant usage, select on all sequences in schema public to anon;
grant execute on all routines in schema public to anon;

alter default privileges in schema public grant select, insert, update, delete on tables to anon;
alter default privileges in schema public grant usage, select on sequences to anon;
alter default privileges in schema public grant execute on routines to anon;

-- 5.2 เปิด RLS ทุกตาราง
alter table public.itpc_register_staff_accounts enable row level security;
alter table public.itpc_register_staff_login_attempts enable row level security;
alter table public.itpc_register_academic_year_settings enable row level security;
alter table public.itpc_register_registrations enable row level security;
alter table public.itpc_register_checkins enable row level security;
alter table public.itpc_register_logs enable row level security;

-- 5.3 กำหนด RLS Policies สำหรับ anon role อย่างชัดเจน
drop policy if exists "anon_itpc_register_staff_accounts_policy" on public.itpc_register_staff_accounts;
create policy "anon_itpc_register_staff_accounts_policy"
  on public.itpc_register_staff_accounts for all to anon using (true) with check (true);

drop policy if exists "anon_itpc_register_staff_login_attempts_policy" on public.itpc_register_staff_login_attempts;
create policy "anon_itpc_register_staff_login_attempts_policy"
  on public.itpc_register_staff_login_attempts for all to anon using (true) with check (true);

drop policy if exists "anon_itpc_register_academic_year_settings_policy" on public.itpc_register_academic_year_settings;
create policy "anon_itpc_register_academic_year_settings_policy"
  on public.itpc_register_academic_year_settings for all to anon using (true) with check (true);

drop policy if exists "anon_itpc_register_registrations_policy" on public.itpc_register_registrations;
create policy "anon_itpc_register_registrations_policy"
  on public.itpc_register_registrations for all to anon using (true) with check (true);

drop policy if exists "anon_itpc_register_checkins_policy" on public.itpc_register_checkins;
create policy "anon_itpc_register_checkins_policy"
  on public.itpc_register_checkins for all to anon using (true) with check (true);

drop policy if exists "anon_itpc_register_logs_policy" on public.itpc_register_logs;
create policy "anon_itpc_register_logs_policy"
  on public.itpc_register_logs for all to anon using (true) with check (true);

-- 6. STORAGE BUCKET & POLICIES (checkin-photos)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('checkin-photos', 'checkin-photos', false, 10485760, array['image/jpeg'])
on conflict (id) do update
  set file_size_limit = 10485760,
      allowed_mime_types = array['image/jpeg'];

grant select, insert, update, delete on table storage.objects to anon;

drop policy if exists "Anon can upload check-in photos" on storage.objects;
create policy "Anon can upload check-in photos"
  on storage.objects for insert to anon
  with check (bucket_id = 'checkin-photos');

drop policy if exists "Anon can read check-in photos" on storage.objects;
create policy "Anon can read check-in photos"
  on storage.objects for select to anon
  using (bucket_id = 'checkin-photos');

drop policy if exists "Anon can remove check-in photos" on storage.objects;
create policy "Anon can remove check-in photos"
  on storage.objects for delete to anon
  using (bucket_id = 'checkin-photos');

-- 7. INITIAL SEED DATA

-- 7.1 ตรวจสอบและสร้าง/อัปเดตบัญชีแอดมินเริ่มต้น (admin หรือ admin@gmail.com / รหัสผ่าน: admin1234)
do $$
begin
  if exists (select 1 from public.itpc_register_staff_accounts where email = 'admin@gmail.com') then
    update public.itpc_register_staff_accounts
    set role = 'superadmin',
        status = 'active',
        login_id = coalesce(nullif(trim(login_id), ''), 'admin'),
        password_hash = extensions.crypt(
          pg_catalog.encode(
            extensions.digest('staff-password-v1:' || 'admin1234', 'sha256'),
            'hex'
          ),
          extensions.gen_salt('bf', 12)
        ),
        password_hash_scheme = 'bcrypt-sha256'
    where email = 'admin@gmail.com';
  elsif exists (select 1 from public.itpc_register_staff_accounts where login_id = 'admin') then
    update public.itpc_register_staff_accounts
    set role = 'superadmin',
        status = 'active',
        password_hash = extensions.crypt(
          pg_catalog.encode(
            extensions.digest('staff-password-v1:' || 'admin1234', 'sha256'),
            'hex'
          ),
          extensions.gen_salt('bf', 12)
        ),
        password_hash_scheme = 'bcrypt-sha256'
    where login_id = 'admin';
  else
    insert into public.itpc_register_staff_accounts (
      login_id,
      email,
      display_name,
      password_hash,
      password_hash_scheme,
      role,
      status
    )
    values (
      'admin',
      'admin@gmail.com',
      'Administrator',
      extensions.crypt(
        pg_catalog.encode(
          extensions.digest('staff-password-v1:' || 'admin1234', 'sha256'),
          'hex'
        ),
        extensions.gen_salt('bf', 12)
      ),
      'bcrypt-sha256',
      'superadmin',
      'active'
    );
  end if;
end;
$$;

-- 7.2 บันทึกปีการศึกษาเริ่มต้น (ถ้ายังไม่มีข้อมูลปีการศึกษาใดๆ ในระบบ ให้สร้างปี 2568)
do $$
begin
  if not exists (select 1 from public.itpc_register_academic_year_settings) then
    insert into public.itpc_register_academic_year_settings (
      application_year,
      is_active,
      schedule
    )
    values (
      '2568',
      true,
      '[
        {"registration_start": "07:30", "registration_end": "08:15", "activity_start": "08:30", "activity_end": "09:30"},
        {"registration_start": "08:45", "registration_end": "09:30", "activity_start": "09:45", "activity_end": "10:45"},
        {"registration_start": "10:00", "registration_end": "10:45", "activity_start": "11:00", "activity_end": "12:00"},
        {"registration_start": "12:00", "registration_end": "12:45", "activity_start": "13:00", "activity_end": "14:00"},
        {"registration_start": "13:15", "registration_end": "14:00", "activity_start": "14:15", "activity_end": "15:15"}
      ]'::jsonb
    );
  elsif not exists (select 1 from public.itpc_register_academic_year_settings where is_active = true) then
    update public.itpc_register_academic_year_settings
    set is_active = true
    where application_year = (
      select application_year
      from public.itpc_register_academic_year_settings
      order by application_year desc
      limit 1
    );
  end if;
end;
$$;
