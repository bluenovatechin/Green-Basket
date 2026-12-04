-- Security hardening, audit logs, delivery PIN & failure reason, bulk dispatch, rider COD settlement, and free-tier email trimming.

-- ---------- 1. Immutable Audit Logs ----------
create table if not exists public.audit_logs (
  id          bigserial primary key,
  actor_id    uuid,
  action      text not null,
  target_type text,
  target_id   text,
  details     jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);
alter table public.audit_logs enable row level security;
revoke all on public.audit_logs from anon, authenticated;
grant select on public.audit_logs to authenticated;
create policy audit_logs_admin_read on public.audit_logs for select
  using (public.has_role('{admin}'));

create or replace function public._log_audit(
  p_action text,
  p_target_type text default null,
  p_target_id text default null,
  p_details jsonb default '{}'::jsonb
) returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.audit_logs (actor_id, action, target_type, target_id, details)
  values (auth.uid(), p_action, p_target_type, p_target_id, coalesce(p_details, '{}'::jsonb));
end $$;
revoke execute on function public._log_audit(text, text, text, jsonb) from public, anon, authenticated;

create or replace function public.log_settings_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public._log_audit('settings_updated', 'settings', 'true', jsonb_build_object(
    'min_order_value', new.min_order_value,
    'delivery_fee', new.delivery_fee,
    'cod_enabled', new.cod_enabled,
    'online_payment_enabled', new.online_payment_enabled
  ));
  return new;
end $$;
drop trigger if exists trg_log_settings_change on public.settings;
create trigger trg_log_settings_change
  after update on public.settings
  for each row execute function public.log_settings_change();

-- ---------- 2. Delivery PIN, Failure Reason, and COD Settlement Columns ----------
alter table public.orders
  add column if not exists delivery_pin text,
  add column if not exists failure_reason text,
  add column if not exists cod_settled_at timestamptz,
  add column if not exists cod_settled_by uuid;

create or replace function public.set_order_delivery_pin() returns trigger
language plpgsql as $$
begin
  if new.delivery_pin is null then
    new.delivery_pin := lpad(floor(random() * 10000)::int::text, 4, '0');
  end if;
  return new;
end $$;
drop trigger if exists trg_set_order_delivery_pin on public.orders;
create trigger trg_set_order_delivery_pin
  before insert on public.orders
  for each row execute function public.set_order_delivery_pin();

-- ---------- 3. Trim Brevo Free-Tier Emails (skip 'delivered' email; include delivery_pin on out_for_delivery) ----------
create or replace function public.on_order_status_change() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_note text := nullif(current_setting('app.status_note', true), '');
begin
  if tg_op = 'INSERT' or old.status is distinct from new.status then
    insert into public.order_events (order_id, from_status, to_status, actor_id, note)
    values (new.id, case when tg_op = 'INSERT' then null else old.status end, new.status, auth.uid(), v_note);

    if new.status = 'placed' then
      perform public._enqueue_email(new.user_id, 'order_placed',
        jsonb_build_object('order_id', new.id, 'order_number', new.order_number, 'total', new.total));
    elsif new.status = 'out_for_delivery' then
      perform public._enqueue_email(new.user_id, 'order_out_for_delivery',
        jsonb_build_object('order_id', new.id, 'order_number', new.order_number, 'delivery_pin', new.delivery_pin));
    elsif new.status = 'cancelled' then
      perform public._enqueue_email(new.user_id, 'order_cancelled',
        jsonb_build_object('order_id', new.id, 'order_number', new.order_number, 'reason', new.cancel_reason));
    end if;
  end if;
  return new;
end $$;

-- ---------- 4. PII-Scoped Staff Views & Role Updates ----------
-- Packers no longer see customer phone numbers in staff_orders / staff_order.
create or replace function public.staff_orders(p_date date, p_statuses public.order_status[] default null, p_slot_id uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v jsonb;
  v_is_packer boolean := public.has_role('{packer}') and not public.has_role('{admin,manager,dispatcher}');
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  select coalesce(jsonb_agg(x order by x.created_at), '[]'::jsonb) into v from (
    select o.id, o.order_number, o.status, o.payment_method,
           case when v_is_packer then o.address - 'phone' else o.address end as address,
           o.rider_id, o.slot_id, o.created_at,
           coalesce(nullif(rp.full_name, ''), 'Rider') as rider_name,
           jsonb_build_object('slot_date', s.slot_date, 'start_time', s.start_time, 'end_time', s.end_time) as delivery_slots,
           (select count(*) from public.order_items i where i.order_id = o.id and not i.is_unavailable) as item_count
    from public.orders o
    join public.delivery_slots s on s.id = o.slot_id
    left join public.profiles rp on rp.id = o.rider_id
    where s.slot_date = p_date
      and (p_statuses is null or cardinality(p_statuses) = 0 or o.status = any (p_statuses))
      and (p_slot_id is null or o.slot_id = p_slot_id)
  ) x;
  return v;
end $$;

create or replace function public.staff_order(p_order_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v jsonb;
  v_is_packer boolean := public.has_role('{packer}') and not public.has_role('{admin,manager,dispatcher}');
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  select jsonb_build_object(
    'id', o.id, 'order_number', o.order_number, 'status', o.status, 'payment_method', o.payment_method,
    'address', case when v_is_packer then o.address - 'phone' else o.address end,
    'rider_id', o.rider_id, 'slot_id', o.slot_id, 'created_at', o.created_at,
    'customer_note', o.customer_note, 'cancel_reason', o.cancel_reason, 'failure_reason', o.failure_reason,
    'delivery_slots', jsonb_build_object('slot_date', s.slot_date, 'start_time', s.start_time, 'end_time', s.end_time),
    'order_items', coalesce((
      select jsonb_agg(jsonb_build_object('id', i.id, 'product_name', i.product_name, 'variant_label', i.variant_label,
                                          'unit', i.unit, 'pack_qty', i.pack_qty, 'quantity', i.quantity,
                                          'is_unavailable', i.is_unavailable) order by i.product_name)
      from public.order_items i where i.order_id = o.id), '[]'::jsonb),
    'order_events', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id, 'from_status', e.from_status, 'to_status', e.to_status,
                                          'note', e.note, 'created_at', e.created_at) order by e.created_at)
      from public.order_events e where e.order_id = o.id), '[]'::jsonb)
  ) into v
  from public.orders o join public.delivery_slots s on s.id = o.slot_id
  where o.id = p_order_id;
  if v is null then raise exception 'ORDER_NOT_FOUND'; end if;
  return v;
end $$;

create or replace function public.staff_riders()
returns table (id uuid, name text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  return query
  select p.id, coalesce(nullif(p.full_name, ''), 'Rider ' || left(p.id::text, 4))
  from public.profiles p where p.role = 'rider' and not p.is_blocked
  order by 2;
end $$;

-- ---------- 5. Workflow, Bulk Dispatch, Delivery PIN, & COD Settlement ----------
create or replace function public.set_order_status(p_order_id uuid, p_status public.order_status, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders;
  v_role public.user_role;
begin
  select role into v_role from public.profiles where id = auth.uid() and not is_blocked;
  if v_role is null or v_role = 'customer' then raise exception 'FORBIDDEN'; end if;

  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND'; end if;

  if v_role = 'rider' and (v_order.rider_id is distinct from auth.uid() or p_status <> 'out_for_delivery') then
    raise exception 'FORBIDDEN';
  end if;
  if v_role = 'packer' and p_status not in ('confirmed', 'packed') then raise exception 'FORBIDDEN'; end if;
  if v_role = 'dispatcher' and p_status not in ('packed', 'out_for_delivery') then raise exception 'FORBIDDEN'; end if;

  if not public._transition_allowed(v_order.status, p_status) then
    raise exception 'INVALID_TRANSITION' using detail = v_order.status::text || ' -> ' || p_status::text;
  end if;
  if p_status = 'out_for_delivery' and v_order.rider_id is null then
    raise exception 'RIDER_NOT_ASSIGNED';
  end if;

  perform set_config('app.status_note', coalesce(p_note, ''), true);
  update public.orders
  set status = p_status,
      failure_reason = case
        when v_order.status = 'out_for_delivery' and p_status = 'packed' then nullif(trim(p_note), '')
        when p_status = 'out_for_delivery' then null
        else failure_reason
      end
  where id = p_order_id;
end $$;

create or replace function public.assign_rider(p_order_id uuid, p_rider_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders;
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  if p_rider_id is not null and not exists (
    select 1 from public.profiles where id = p_rider_id and role = 'rider' and not is_blocked
  ) then
    raise exception 'INVALID_RIDER';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND'; end if;
  if v_order.status not in ('placed', 'confirmed', 'packed') then
    raise exception 'INVALID_TRANSITION' using detail = 'cannot assign rider when ' || v_order.status::text;
  end if;
  update public.orders set rider_id = p_rider_id where id = p_order_id;
end $$;

create or replace function public.bulk_assign_rider(p_order_ids uuid[], p_rider_id uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
  v_count int := 0;
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  if p_order_ids is null or cardinality(p_order_ids) = 0 then return 0; end if;
  if p_rider_id is not null and not exists (
    select 1 from public.profiles where id = p_rider_id and role = 'rider' and not is_blocked
  ) then
    raise exception 'INVALID_RIDER';
  end if;
  for v_id in select unnest(p_order_ids) order by 1 loop
    perform public.assign_rider(v_id, p_rider_id);
    v_count := v_count + 1;
  end loop;
  return v_count;
end $$;

drop function if exists public.complete_delivery(uuid, text);
create or replace function public.complete_delivery(p_order_id uuid, p_collected_via text default null, p_pin text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders;
begin
  if not public.has_role('{admin,manager,rider}') then raise exception 'FORBIDDEN'; end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND'; end if;
  if public.has_role('{rider}') and v_order.rider_id is distinct from auth.uid() then raise exception 'FORBIDDEN'; end if;
  if v_order.status <> 'out_for_delivery' then
    raise exception 'INVALID_TRANSITION' using detail = v_order.status::text || ' -> delivered';
  end if;

  if p_pin is not null and v_order.delivery_pin is not null and trim(p_pin) <> v_order.delivery_pin then
    raise exception 'INVALID_DELIVERY_PIN';
  end if;

  if v_order.payment_method = 'cod' then
    if p_collected_via is null or p_collected_via not in ('cash', 'upi_qr') then
      raise exception 'COLLECTION_METHOD_REQUIRED';
    end if;
  end if;

  perform set_config('app.status_note',
    case when v_order.payment_method = 'cod' then 'Delivered, collected by ' || p_collected_via else 'Delivered' end, true);
  update public.orders
  set status = 'delivered',
      delivered_at = now(),
      payment_status = case when payment_method = 'cod' then 'paid'::public.payment_status else payment_status end,
      cod_collected_via = case when payment_method = 'cod' then p_collected_via end
  where id = p_order_id;
end $$;

create or replace function public.rider_cod_pending()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.has_role('{admin,manager,dispatcher}') then raise exception 'FORBIDDEN'; end if;
  select coalesce(jsonb_agg(x order by x.rider_name), '[]'::jsonb) into v from (
    select o.rider_id,
           coalesce(nullif(p.full_name, ''), 'Rider ' || left(o.rider_id::text, 4)) as rider_name,
           count(*) as order_count,
           coalesce(sum(o.total) filter (where o.cod_collected_via = 'cash'), 0) as cash_total,
           coalesce(sum(o.total) filter (where o.cod_collected_via = 'upi_qr'), 0) as upi_total,
           coalesce(sum(o.total), 0) as total_due,
           array_agg(o.id order by o.delivered_at) as order_ids
    from public.orders o
    left join public.profiles p on p.id = o.rider_id
    where o.status = 'delivered'
      and o.payment_method = 'cod'
      and o.payment_status = 'paid'
      and o.cod_settled_at is null
      and o.rider_id is not null
    group by o.rider_id, p.full_name
  ) x;
  return v;
end $$;

create or replace function public.settle_rider_cod(p_rider_id uuid, p_order_ids uuid[], p_note text default null)
returns int language plpgsql security definer set search_path = public as $$
declare v_count int;
begin
  if not public.has_role('{admin,manager,dispatcher}') then raise exception 'FORBIDDEN'; end if;
  update public.orders
  set cod_settled_at = now(), cod_settled_by = auth.uid()
  where rider_id = p_rider_id
    and id = any (p_order_ids)
    and status = 'delivered'
    and payment_method = 'cod'
    and cod_settled_at is null;
  get diagnostics v_count = row_count;
  if v_count > 0 then
    perform public._log_audit('settle_rider_cod', 'rider', p_rider_id::text,
      jsonb_build_object('order_count', v_count, 'note', p_note));
  end if;
  return v_count;
end $$;

-- ---------- 6. Audit Logging on Role & Block Changes + Manager Access ----------
create or replace function public.admin_set_role(p_email text, p_role public.user_role)
returns void language plpgsql security definer set search_path = public as $$
declare v_uid uuid;
begin
  if not public.has_role('{admin}') then raise exception 'FORBIDDEN'; end if;
  select id into v_uid from public.profiles where lower(email) = lower(trim(p_email));
  if not found then raise exception 'USER_NOT_FOUND' using detail = p_email; end if;
  if v_uid = auth.uid() and p_role <> 'admin' then raise exception 'CANNOT_DEMOTE_SELF'; end if;
  update public.profiles set role = p_role where id = v_uid;
  perform public._log_audit('admin_set_role', 'profile', v_uid::text, jsonb_build_object('role', p_role));
end $$;

create or replace function public.admin_set_blocked(p_user_id uuid, p_blocked boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_role('{admin,manager}') then raise exception 'FORBIDDEN'; end if;
  if p_user_id = auth.uid() then raise exception 'CANNOT_DEMOTE_SELF'; end if;
  update public.profiles set is_blocked = p_blocked where id = p_user_id;
  perform public._log_audit('admin_set_blocked', 'profile', p_user_id::text, jsonb_build_object('is_blocked', p_blocked));
end $$;

-- Update manager permissions on operational tables/functions
drop policy if exists orders_read on public.orders;
create policy orders_read on public.orders for select using (
  user_id = auth.uid() or public.has_role('{admin,manager}')
);

drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select using (
  id = auth.uid() or public.has_role('{admin,manager}')
);

drop policy if exists stock_movements_staff on public.stock_movements;
create policy stock_movements_staff on public.stock_movements for select using (
  public.has_role('{admin,manager,packer}')
);

create or replace function public.admin_order_counts(p_date date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  select coalesce(jsonb_object_agg(status, n), '{}'::jsonb) into v from (
    select o.status, count(*)::int as n
    from public.orders o join public.delivery_slots s on s.id = o.slot_id
    where s.slot_date = p_date group by o.status
  ) x;
  return v;
end $$;

create or replace function public.dashboard_summary(p_date date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.has_role('{admin,manager,dispatcher,packer}') then raise exception 'FORBIDDEN'; end if;
  select jsonb_build_object(
    'by_status', coalesce((
      select jsonb_object_agg(status, n) from (
        select o.status, count(*) n from public.orders o
        join public.delivery_slots s on s.id = o.slot_id
        where s.slot_date = p_date group by o.status) x), '{}'::jsonb),
    'low_stock', (select count(*) from public.products where is_active and stock_qty <= low_stock_threshold)
  ) into v;

  if public.has_role('{admin,manager}') then
    v := v || jsonb_build_object(
      'delivered_revenue', coalesce((
        select sum(o.total - o.refunded_amount) from public.orders o
        join public.delivery_slots s on s.id = o.slot_id
        where s.slot_date = p_date and o.status = 'delivered'), 0),
      'cod_collected', coalesce((
        select jsonb_agg(jsonb_build_object('rider', coalesce(pr.full_name, pr.email), 'via', x.via, 'amount', x.amount))
        from (
          select o.rider_id, o.cod_collected_via via, sum(o.total) amount from public.orders o
          join public.delivery_slots s on s.id = o.slot_id
          where s.slot_date = p_date and o.status = 'delivered' and o.payment_method = 'cod'
          group by o.rider_id, o.cod_collected_via) x
        left join public.profiles pr on pr.id = x.rider_id), '[]'::jsonb),
      'open_refunds', (select count(*) from public.refunds where status in ('pending', 'processing', 'failed'))
    );
  end if;
  return v;
end $$;

grant execute on function
  public.bulk_assign_rider(uuid[], uuid),
  public.complete_delivery(uuid, text, text),
  public.rider_cod_pending(),
  public.settle_rider_cod(uuid, uuid[], text)
to authenticated;
