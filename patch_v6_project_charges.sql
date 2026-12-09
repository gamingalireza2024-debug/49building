-- =====================================================================
-- BUILDING 49 — Patch: رفع خطای «تخصیص پرداخت به پروژه»
-- ---------------------------------------------------------------------
-- اجرا در: Supabase Dashboard → SQL Editor → New query → paste → Run
-- کاملاً idempotent است (قابل اجرای مکرر، بدون خطر داده‌ای).
--
-- مشکل:
--   نسخه‌های قبلی record_payment / update_payment تخصیص پرداخت به پروژه‌ی
--   عمرانی را به «مبلغ شارژ صادرشده برای همان پروژه» محدود می‌کردند.
--   اگر برای پروژه هنوز شارژی صادر نشده بود (صادرشده: ۰)، هر تخصیصی —
--   حتی ویرایشِ یک پرداختِ موجود — با خطای
--   «تخصیص پرداخت به پروژه بیش از مبلغ شارژ صادرشده برای آن پروژه است»
--   رد می‌شد.
--
-- راه‌حل:
--   سقفِ «پرداخت ≤ شارژ صادرشده» حذف شد. مدیر می‌تواند پرداخت را در هر
--   زمان به هر پروژه‌ی عمرانی تخصیص دهد (مثلاً قبل از صدور شارژ اختصاصی).
--   شفافیت مالی حفظ شده است: گزارش پروژه «بودجه مصوب / شارژ صادرشده /
--   وصول‌شده» را جداگانه نشان می‌دهد و وصول بیش از صدور در آن دیده می‌شود.
--
-- چیزی که همچنان اعتبارسنجی می‌شود:
--   • تخصیص به پروژه فقط برای پرداختِ نوع construction (پرداخت ماهانه هرگز
--     به پروژه‌ی عمرانی تخصیص نمی‌یابد).
--   • پروژه‌ی انتخابی باید موجود باشد.
--   • مبلغ مثبت، نوع معتبر، واحد موجود، و audit کامل در همان تراکنش.

-- =====================================================================
-- بخش دوم: bulk_charge با پارامتر پروژه (p_project_id)
-- در ویزارد «صدور شارژ»، وقتی صندوق = عمرانی، مدیر می‌تواند پروژه را
-- انتخاب کند؛ شارژهای صادرشده با project_id ثبت می‌شوند و در گزارش
-- پروژه به‌عنوان «صادرشده» دیده می‌شوند.
-- =====================================================================

drop function if exists public.bulk_charge(text, text, jsonb, text);
drop function if exists public.bulk_charge(text, text, jsonb, text, bigint);
create or replace function public.bulk_charge(
  p_jmonth text, p_type text, p_rows jsonb, p_reason text default null,
  p_project_id bigint default null
) returns table(unit_id bigint, charge_id bigint, skipped boolean)
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); r jsonb; v_id bigint; v_skipped boolean; v_cnt int := 0;
  v_uid_row bigint; v_amt bigint;
begin
  if not public.is_admin() then
    raise exception 'فقط مدیر می‌تواند شارژ صادر کند';
  end if;
  if p_type not in ('monthly','construction') then
    raise exception 'نوع شارژ نامعتبر است (monthly یا construction)';
  end if;
  if p_jmonth is null or btrim(p_jmonth) = '' then
    raise exception 'ماه شارژ الزامی است';
  end if;
  if p_rows is null or jsonb_array_length(p_rows) = 0 then
    raise exception 'هیچ ردیفی برای صدور شارژ ارائه نشده است';
  end if;
  -- سازگاری پروژه: فقط شارژ عمرانی می‌تواند به پروژه تخصیص یابد
  if p_project_id is not null then
    if p_type <> 'construction' then
      raise exception 'تخصیص شارژ به پروژه فقط برای صندوق عمرانی مجاز است';
    end if;
    if not exists(select 1 from public.construction_projects where id = p_project_id) then
      raise exception 'پروژه‌ی عمرانی موردنظر وجود ندارد';
    end if;
  end if;
  for r in select * from jsonb_array_elements(p_rows)
  loop
    v_skipped := false;
    v_uid_row := nullif(r->>'unit_id','')::bigint;
    v_amt := nullif(r->>'amount_due','')::bigint;
    if v_uid_row is null then
      raise exception 'یک ردیف بدون unit_id معتبر وجود دارد';
    end if;
    if not exists(select 1 from public.units where id = v_uid_row) then
      raise exception 'واحد % وجود ندارد', v_uid_row;
    end if;
    if v_amt is null or v_amt <= 0 then
      v_skipped := true; v_id := null;
    elsif exists(select 1 from public.charges c where c.unit_id = v_uid_row and c.jmonth = p_jmonth and c.type = p_type) then
      v_skipped := true; v_id := null;
    else
      insert into public.charges (unit_id, jmonth, type, amount_due, project_id, created_by)
        values (v_uid_row, p_jmonth, p_type, v_amt, p_project_id, v_uid)
        returning id into v_id;
      v_cnt := v_cnt + 1;
    end if;
    return query select v_uid_row, v_id, v_skipped;
  end loop;
  insert into public.audit_log (table_name, record_id, action, reason, actor, change_data)
    values ('charges', 0, 'insert', p_reason, v_uid,
      jsonb_build_object('jmonth',p_jmonth,'type',p_type,'project_id',p_project_id,'rows',p_rows,'inserted_count',v_cnt));
end;
$$;
grant execute on function public.bulk_charge(text, text, jsonb, text, bigint) to authenticated;

-- ---------- ۱) record_payment بدون سقفِ شارژ صادرشده ----------
create or replace function public.record_payment(
  p_unit_id bigint, p_amount bigint, p_type text, p_jmonth text,
  p_payment_date date, p_method text, p_project_id bigint default null,
  p_note text default null, p_reason text default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_id bigint; v_uid uuid := auth.uid();
begin
  if not public.is_admin() then
    raise exception 'فقط مدیر می‌تواند پرداخت ثبت کند';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'مبلغ پرداخت باید مثبت و بزرگتر از صفر باشد';
  end if;
  if p_type not in ('monthly','construction') then
    raise exception 'نوع پرداخت نامعتبر است (monthly یا construction)';
  end if;
  if not exists(select 1 from public.units where id = p_unit_id) then
    raise exception 'واحد موردنظر وجود ندارد';
  end if;
  if p_project_id is not null then
    -- تخصیص به پروژه فقط برای پرداخت عمرانی (مبلغ آزاد است؛ گزارش پروژه شفافیت را حفظ می‌کند)
    if p_type <> 'construction' then
      raise exception 'تخصیص پرداخت به پروژه فقط برای پرداخت عمرانی مجاز است (پرداخت ماهانه هرگز به پروژه‌ی عمرانی تخصیص نمی‌یابد)';
    end if;
    if not exists(select 1 from public.construction_projects where id = p_project_id) then
      raise exception 'پروژه‌ی عمرانی موردنظر وجود ندارد';
    end if;
  end if;
  insert into public.payments (unit_id, amount, type, jmonth, payment_date, method, project_id, note, created_by)
    values (p_unit_id, p_amount, p_type, p_jmonth, p_payment_date, p_method, p_project_id, p_note, v_uid)
    returning id into v_id;
  -- audit در همان تراکنش: شکست → rollback کل عملیات
  insert into public.audit_log (table_name, record_id, action, reason, actor, change_data)
    values ('payments', v_id, 'insert', p_reason, v_uid,
      jsonb_build_object('unit_id',p_unit_id,'amount',p_amount,'type',p_type,'project_id',p_project_id));
  return v_id;
end;
$$;
grant execute on function public.record_payment(bigint, bigint, text, text, date, text, bigint, text, text) to authenticated;

-- ---------- ۲) update_payment بدون سقفِ شارژ صادرشده ----------
create or replace function public.update_payment(
  p_id bigint, p_unit_id bigint, p_amount bigint, p_type text, p_jmonth text,
  p_payment_date date, p_method text, p_project_id bigint default null,
  p_note text default null, p_reason text default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_lock bigint;
begin
  if not public.is_admin() then
    raise exception 'فقط مدیر می‌تواند پرداخت را ویرایش کند';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'مبلغ پرداخت باید مثبت و بزرگتر از صفر باشد';
  end if;
  if p_type not in ('monthly','construction') then
    raise exception 'نوع پرداخت نامعتبر است (monthly یا construction)';
  end if;
  if not exists(select 1 from public.units where id = p_unit_id) then
    raise exception 'واحد موردنظر وجود ندارد';
  end if;
  -- قفل ردیف پرداخت (و اعتبارسنجی وجود)
  select id into v_lock from public.payments where id = p_id for update;
  if v_lock is null then
    raise exception 'پرداختی با این شناسه وجود ندارد';
  end if;
  if p_project_id is not null then
    if p_type <> 'construction' then
      raise exception 'تخصیص پرداخت به پروژه فقط برای پرداخت عمرانی مجاز است';
    end if;
    if not exists(select 1 from public.construction_projects where id = p_project_id) then
      raise exception 'پروژه‌ی عمرانی موردنظر وجود ندارد';
    end if;
  end if;
  update public.payments set
    unit_id = p_unit_id, amount = p_amount, type = p_type, jmonth = p_jmonth,
    payment_date = p_payment_date, method = p_method, project_id = p_project_id, note = p_note
    where id = p_id;
  if not found then
    raise exception 'ویرایش پرداخت انجام نشد — رکورد یافت نشد';
  end if;
  insert into public.audit_log (table_name, record_id, action, reason, actor, change_data)
    values ('payments', p_id, 'update', p_reason, v_uid,
      jsonb_build_object('unit_id',p_unit_id,'amount',p_amount,'type',p_type,'project_id',p_project_id));
  return p_id;
end;
$$;
grant execute on function public.update_payment(bigint, bigint, bigint, text, text, date, text, bigint, text, text) to authenticated;
