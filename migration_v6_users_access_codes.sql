-- =====================================================================
-- BUILDING 49 — Migration v6: کاربران، کد اختصاصی واحد، دسترسی ساکن
-- ---------------------------------------------------------------------
-- اجرا در: Supabase Dashboard → SQL Editor → New query → paste → Run
-- کاملاً idempotent است (قابل اجرای مکرر، بدون خطر داده‌ای).
--
-- کاری که می‌کند:
--   1) ستون invite_code روی units + تولید کد یکتا برای واحدهای فاقد کد
--   2) RPC link_unit_by_code: اتصال کاربر وارد‌شده به واحد با کد اختصاصی
--   3) RPC regenerate_unit_code: تولید کد جدید توسط مدیر
--   4) ساکن وارد‌شده بتواند «اطلاعات عمومی ساختمان» (building_settings)
--      را بخواند — فقط select، بدون دسترسی نوشتن
--   5) grants امنیتی idempotent برای RPCها و توابع RLS
--
-- امنیت:
--   - تغییر نقش (ارتقا/تنزل) فقط از طریق RLS «rls prof upd» ممکن است که
--     برای غیرمدیر اجازه نمی‌دهد نقش دیگران را تغییر دهد.
--   - link_unit_by_code فقط رکورد جدول resident_units همان کاربر واردشده
--     را می‌سازد؛ کاربر نمی‌تواند خودش را به واحد دیگری بدون کد معتبر
--     وصل کند و نقشش را تغییر دهد (نقش کلاً در این RPC دست نمی‌خورد).
-- =====================================================================

-- ---------- 1) کد اختصاصی هر واحد ----------
alter table public.units add column if not exists invite_code text;

-- تولید کد برای واحدهای فاقد کد (اجرای مکرر فقط خالی‌ها را پر می‌کند)
do $$
begin
  update public.units u
    set invite_code = 'B49-' || upper(substr(md5(random()::text || u.id::text || clock_timestamp()::text), 1, 6))
    where u.invite_code is null;
end $$;

-- رفع احتمالی تداخل: هر واحدی که کدش تکراری است کد تازه می‌گیرد
do $$
declare r record;
begin
  for r in select id from (
    select id, row_number() over (partition by invite_code order by id) as rn
    from public.units where invite_code is not null
  ) t where t.rn > 1 loop
    update public.units
      set invite_code = 'B49-' || upper(substr(md5(random()::text || id::text || clock_timestamp()::text), 1, 6))
      where id = r.id;
  end loop;
end $$;

-- ایندکس یکتا فقط برای کدهای غیرتهی (بعد از رفع تداخل ساخته می‌شود)
create unique index if not exists units_invite_code_uidx
  on public.units (invite_code) where invite_code is not null;

-- ---------- 2) اتصال ساکن به واحد با کد ----------
create or replace function public.link_unit_by_code(p_code text)
returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_unit bigint;
  v_code text;
begin
  if v_uid is null then
    raise exception 'ابتدا وارد حساب شوید';
  end if;
  v_code := upper(btrim(coalesce(p_code, '')));
  if v_code = '' then
    raise exception 'کد دسترسی را وارد کنید';
  end if;
  select id into v_unit from public.units where upper(btrim(invite_code)) = v_code limit 1;
  if v_unit is null then
    raise exception 'کد دسترسی معتبر نیست';
  end if;
  insert into public.resident_units (user_id, unit_id) values (v_uid, v_unit)
    on conflict (user_id, unit_id) do nothing;
  update public.profiles set unit_id = v_unit where id = v_uid;
  insert into public.audit_log (table_name, record_id, action, reason, actor, change_data)
    values ('resident_units', v_unit, 'insert', 'اتصال ساکن به واحد با کد اختصاصی', v_uid, jsonb_build_object('unit_id', v_unit));
  return v_unit;
end $$;

-- ---------- 3) بازتولید کد (فقط مدیر) ----------
create or replace function public.regenerate_unit_code(p_unit_id bigint)
returns text
language plpgsql security definer set search_path = public as $$
declare
  v_code text;
begin
  if not public.is_admin() then
    raise exception 'فقط مدیر می‌تواند کد تولید کند';
  end if;
  loop
    v_code := 'B49-' || upper(substr(md5(random()::text || p_unit_id::text || clock_timestamp()::text), 1, 6));
    exit when not exists (select 1 from public.units where invite_code = v_code);
  end loop;
  update public.units set invite_code = v_code where id = p_unit_id;
  insert into public.audit_log (table_name, record_id, action, reason, actor, change_data)
    values ('units', p_unit_id, 'update', 'بازتولید کد اختصاصی واحد', auth.uid(), jsonb_build_object('unit_id', p_unit_id));
  return v_code;
end $$;

-- ---------- 4) ساکن: خواندن اطلاعات عمومی ساختمان ----------
drop policy if exists "auth read settings pub" on public.building_settings;
create policy "auth read settings pub" on public.building_settings
  for select using (auth.role() = 'authenticated');

-- ---------- 5) grants امنیتی (idempotent) ----------
grant execute on function public.link_unit_by_code(text)   to authenticated;
grant execute on function public.regenerate_unit_code(bigint) to authenticated;
grant execute on function public.is_admin()     to authenticated;
grant execute on function public.my_unit_ids()  to authenticated;

-- ---------- 6) گزارش تطبیق برای بازبینی دستی ----------
-- تعداد واحدهای دارای کد نسبت به کل:
--   select count(*) filter (where invite_code is not null) as units_with_code,
--          count(*) as units_total from public.units;
-- تعداد اتصال‌های ساکن به واحد:
--   select count(*) as resident_links from public.resident_units;
