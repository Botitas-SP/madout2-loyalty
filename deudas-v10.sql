-- MadOut2 Loyalty — Deudas, abonos parciales y puntos por abono (v10)
-- Idempotente. Deudas privadas: RLS sin políticas y sin grants; solo RPC.
-- Venta pendiente: crea deuda, sin sale/puntos/bono. Abono con puntos:
-- inserta sale por el abono (5% exacto) para reutilizar stats; el bono de
-- referido solo se genera si ese abono liquida una deuda source='sale'.
-- Abono/ajuste sin puntos: no crea sale, por lo que no suma venta/puntos en
-- estadísticas. Ejecutar después de v2 (bonos) y v9 (costos/estadísticas).

alter table public.sales
  add column if not exists bonus_eligible boolean not null default true;

alter table public.notifications
  drop constraint if exists notifications_kind_check;
alter table public.notifications
  add constraint notifications_kind_check
  check (kind = any (array[
    'offer', 'points_earned', 'points_redeemed',
    'referral_signup', 'referral_bonus', 'referral_paid',
    'referral_promoted', 'admin_promoted', 'role_changed',
    'debt_created', 'debt_payment', 'debt_paid', 'debt_cancelled'
  ]));

create table if not exists public.debts (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles(id) on delete cascade,
  original_amount numeric not null check (original_amount > 0),
  remaining_amount numeric not null check (remaining_amount >= 0),
  total_cost numeric check (total_cost is null or total_cost >= 0),
  offer_id uuid references public.offers(id) on delete set null,
  note text,
  status text not null default 'pending'
    check (status = any (array['pending', 'paid', 'cancelled'])),
  source text not null default 'sale'
    check (source = any (array['sale', 'manual'])),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  paid_at timestamptz
);
alter table public.debts enable row level security;
revoke all on table public.debts from public, anon, authenticated;
create index if not exists debts_profile_status_idx
  on public.debts(profile_id, status, created_at desc);

create table if not exists public.debt_payments (
  id uuid primary key default gen_random_uuid(),
  debt_id uuid not null references public.debts(id) on delete cascade,
  amount numeric not null check (amount > 0),
  points_registered boolean not null default false,
  points_earned numeric not null default 0,
  sale_id uuid references public.sales(id) on delete set null,
  note text,
  created_by uuid,
  created_at timestamptz not null default now()
);
alter table public.debt_payments enable row level security;
revoke all on table public.debt_payments from public, anon, authenticated;
create index if not exists debt_payments_debt_idx
  on public.debt_payments(debt_id, created_at desc);

-- Bono referido: misma lógica/notificación v2, saltando sales no elegibles
-- (abonos parciales y deudas manuales).
create or replace function public.referral_bonus_on_sale()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_referrer_id uuid;
  v_bonus_id uuid;
  v_new_balance numeric;
begin
  if coalesce(NEW.bonus_eligible, true) = false then
    return NEW;
  end if;

  select referred_by into v_referrer_id
  from public.profiles
  where id = NEW.player_profile_id;

  if v_referrer_id is null or v_referrer_id = NEW.player_profile_id then
    return NEW;
  end if;

  if not exists (
    select 1 from public.profiles
    where id = v_referrer_id and is_referrer
  ) then
    return NEW;
  end if;

  insert into public.referral_bonuses (referrer_id, buyer_id, sale_id, points)
  values (v_referrer_id, NEW.player_profile_id, NEW.id, 2)
  on conflict (sale_id) do nothing
  returning id into v_bonus_id;

  if v_bonus_id is null then
    return NEW;
  end if;

  update public.profiles
  set points_balance = points_balance + 2
  where id = v_referrer_id
  returning points_balance into v_new_balance;

  begin
    insert into public.point_movements
      (player_profile_id, kind, delta, balance_after, note, sale_id)
    values
      (v_referrer_id, 'adjustment', 2, v_new_balance,
       '🎁 Bono por referencia: compra de un referido (+2 puntos)', NEW.id);
  exception when others then
    null;
  end;

  begin
    insert into public.notifications (user_id, kind, title, body, metadata)
    values
      (v_referrer_id,
       'referral_bonus',
       '🎁 ¡Ganaste 2 USD!',
       'Un referido tuyo hizo una compra y ganaste 2 USD (2 puntos). Cada punto es equivalente a 1 USD.',
       jsonb_build_object(
         'sale_id', NEW.id::text,
         'buyer_id', NEW.player_profile_id::text
       ));
  exception when others then
    null;
  end;

  return NEW;
end;
$$;
revoke all on function public.referral_bonus_on_sale()
  from public, anon, authenticated;
drop trigger if exists trg_referral_bonus_on_sale on public.sales;
create trigger trg_referral_bonus_on_sale
  after insert on public.sales
  for each row execute function public.referral_bonus_on_sale();

create or replace function public.debt_assert_admin()
returns void
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  if auth.uid() is null or not exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin' and coalesce(active, true)
  ) then
    raise exception 'not_admin' using errcode = '42501';
  end if;
end;
$$;
revoke all on function public.debt_assert_admin() from public, anon, authenticated;

create or replace function public.debt_notify(
  p_profile_id uuid, p_kind text, p_title text, p_body text, p_metadata jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  begin
    insert into public.notifications(user_id, kind, title, body, metadata)
    values (p_profile_id, p_kind, p_title, p_body, coalesce(p_metadata, '{}'::jsonb));
  exception when others then
    null;
  end;
end;
$$;
revoke all on function public.debt_notify(uuid, text, text, text, jsonb)
  from public, anon, authenticated;

create or replace function public.debt_json(p_debt public.debts)
returns jsonb
language sql
security definer
set search_path = public
stable
as $$
  select jsonb_build_object(
    'id', p_debt.id,
    'profile_id', p_debt.profile_id,
    'original_amount', p_debt.original_amount,
    'remaining_amount', p_debt.remaining_amount,
    'total_cost', p_debt.total_cost,
    'offer_id', p_debt.offer_id,
    'note', p_debt.note,
    'status', p_debt.status,
    'source', p_debt.source,
    'created_at', p_debt.created_at,
    'updated_at', p_debt.updated_at,
    'paid_at', p_debt.paid_at
  );
$$;
revoke all on function public.debt_json(public.debts)
  from public, anon, authenticated;

-- Reduce una deuda pendiente. Si register_points, crea la sale del abono.
create or replace function public.debt_apply_reduction(
  p_debt_id uuid,
  p_amount numeric,
  p_register_points boolean,
  p_note text,
  p_is_adjustment boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_debt public.debts%rowtype;
  v_remaining numeric;
  v_points numeric := 0;
  v_sale_id uuid;
  v_balance numeric;
  v_cost_share numeric;
  v_username text;
begin
  select * into v_debt from public.debts where id = p_debt_id for update;
  if not found then raise exception 'debt_not_found'; end if;
  if v_debt.status <> 'pending' then raise exception 'debt_not_pending'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > v_debt.remaining_amount then
    raise exception 'invalid_debt_amount';
  end if;

  v_remaining := v_debt.remaining_amount - p_amount;

  if coalesce(p_register_points, false) then
    v_points := p_amount * 0.05;
    insert into public.sales(
      player_profile_id, amount_usd, points_earned, note, bonus_eligible)
    values (
      v_debt.profile_id,
      p_amount,
      v_points,
      coalesce(nullif(btrim(coalesce(p_note, '')), ''), v_debt.note),
      v_remaining = 0 and v_debt.source = 'sale'
    )
    returning id into v_sale_id;

    update public.profiles
    set points_balance = points_balance + v_points
    where id = v_debt.profile_id
    returning points_balance, username into v_balance, v_username;

    begin
      insert into public.point_movements(
        player_profile_id, kind, delta, balance_after, note, sale_id, created_by)
      values (
        v_debt.profile_id, 'sale', v_points, v_balance,
        '💳 Abono a deuda: +' || trim(to_char(v_points, 'FM999999990.00')) || ' puntos',
        v_sale_id, auth.uid());
    exception when others then
      null;
    end;

    if v_debt.total_cost is not null and v_debt.original_amount > 0 then
      v_cost_share := v_debt.total_cost * p_amount / v_debt.original_amount;
      begin
        insert into public.sale_costs(
          sale_id, sale_date, player_profile_id, amount_usd, cost_usd, offer_id)
        values (
          v_sale_id, now(), v_debt.profile_id, p_amount, v_cost_share, v_debt.offer_id);
      exception when others then
        null;
      end;
    end if;

    perform public.debt_notify(
      v_debt.profile_id, 'points_earned', '🏆 ¡Ganaste puntos!',
      'Ganaste ' || trim(to_char(v_points, 'FM999999990.00')) ||
        ' puntos por tu abono. Cada punto es equivalente a 1 USD.',
      jsonb_build_object('sale_id', v_sale_id::text, 'debt_id', v_debt.id::text,
        'points', v_points, 'amount', p_amount));
  else
    select username into v_username from public.profiles where id = v_debt.profile_id;
  end if;

  update public.debts
  set remaining_amount = v_remaining,
      status = case when v_remaining = 0 then 'paid' else 'pending' end,
      paid_at = case when v_remaining = 0 then now() else paid_at end,
      updated_at = now()
  where id = v_debt.id
  returning * into v_debt;

  insert into public.debt_payments(
    debt_id, amount, points_registered, points_earned, sale_id, note, created_by)
  values (
    v_debt.id, p_amount, coalesce(p_register_points, false), v_points,
    v_sale_id, nullif(btrim(coalesce(p_note, '')), ''), auth.uid());

  perform public.debt_notify(
    v_debt.profile_id,
    case when v_remaining = 0 then 'debt_paid' else 'debt_payment' end,
    case when v_remaining = 0 then '✅ ¡Deuda liquidada!' else '💳 Abono registrado' end,
    case when v_remaining = 0
      then 'Tu deuda quedó pagada por completo. ¡Gracias!'
      else 'Se registró un abono de $' || trim(to_char(p_amount, 'FM999999990.00')) ||
        ' USD. Tu deuda pendiente es de $' ||
        trim(to_char(v_remaining, 'FM999999990.00')) || ' USD.'
    end,
    jsonb_build_object('debt_id', v_debt.id::text, 'amount', p_amount,
      'remaining_amount', v_remaining, 'points', v_points,
      'adjustment', coalesce(p_is_adjustment, false)));

  return jsonb_build_object(
    'debt', public.debt_json(v_debt),
    'amount', p_amount,
    'points_registered', coalesce(p_register_points, false),
    'points_earned', v_points,
    'sale_id', v_sale_id,
    'username', v_username,
    'points_balance', v_balance
  );
end;
$$;
revoke all on function public.debt_apply_reduction(uuid, numeric, boolean, text, boolean)
  from public, anon, authenticated;

create or replace function public.admin_create_debt(
  p_profile_id uuid,
  p_amount numeric,
  p_cost numeric default null,
  p_offer_id uuid default null,
  p_note text default null,
  p_source text default 'sale')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_debt public.debts%rowtype;
  v_source text := coalesce(nullif(btrim(coalesce(p_source, '')), ''), 'sale');
begin
  perform public.debt_assert_admin();
  if p_profile_id is null or not exists (
    select 1 from public.profiles where id = p_profile_id
  ) then raise exception 'profile_not_found'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'invalid_debt_amount'; end if;
  if p_cost is not null and p_cost < 0 then raise exception 'invalid_cost'; end if;
  if p_offer_id is not null and not exists (
    select 1 from public.offers where id = p_offer_id
  ) then raise exception 'offer_not_found'; end if;
  if v_source not in ('sale', 'manual') then raise exception 'invalid_debt_source'; end if;

  insert into public.debts(
    profile_id, original_amount, remaining_amount, total_cost, offer_id, note, source)
  values (
    p_profile_id, p_amount, p_amount, p_cost, p_offer_id,
    nullif(btrim(coalesce(p_note, '')), ''), v_source)
  returning * into v_debt;

  perform public.debt_notify(
    p_profile_id, 'debt_created', '💳 Deuda pendiente registrada',
    'Tienes una deuda pendiente de $' ||
      trim(to_char(p_amount, 'FM999999990.00')) ||
      ' USD. Tus puntos se acreditarán conforme registres tus abonos.',
    jsonb_build_object('debt_id', v_debt.id::text, 'amount', p_amount,
      'remaining_amount', p_amount, 'source', v_source));

  return public.debt_json(v_debt);
end;
$$;

create or replace function public.admin_add_manual_debt(
  p_profile_id uuid,
  p_amount numeric,
  p_cost numeric default null,
  p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  return public.admin_create_debt(
    p_profile_id, p_amount, p_cost, null, p_note, 'manual');
end;
$$;

create or replace function public.admin_list_debts(p_profile_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  perform public.debt_assert_admin();
  return coalesce((
    select jsonb_agg(public.debt_json(d) order by d.created_at desc)
    from (
      select * from public.debts
      where status = 'pending'
        and (p_profile_id is null or profile_id = p_profile_id)
      order by created_at desc
      limit 200
    ) as d
  ), '[]'::jsonb);
end;
$$;

create or replace function public.admin_pay_debt(
  p_debt_id uuid,
  p_amount numeric,
  p_register_points boolean default true,
  p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.debt_assert_admin();
  return public.debt_apply_reduction(
    p_debt_id, p_amount, coalesce(p_register_points, true), p_note, false);
end;
$$;

create or replace function public.admin_adjust_debt(
  p_debt_id uuid,
  p_new_remaining numeric,
  p_register_points boolean default false,
  p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_debt public.debts%rowtype;
  v_delta numeric;
begin
  perform public.debt_assert_admin();
  if p_new_remaining is null or p_new_remaining < 0 then
    raise exception 'invalid_debt_amount';
  end if;

  select * into v_debt from public.debts where id = p_debt_id for update;
  if not found then raise exception 'debt_not_found'; end if;
  if v_debt.status <> 'pending' then raise exception 'debt_not_pending'; end if;

  if p_new_remaining < v_debt.remaining_amount then
    return public.debt_apply_reduction(
      p_debt_id,
      v_debt.remaining_amount - p_new_remaining,
      coalesce(p_register_points, false),
      p_note,
      true);
  end if;

  v_delta := p_new_remaining - v_debt.remaining_amount;
  update public.debts
  set remaining_amount = p_new_remaining,
      original_amount = original_amount + v_delta,
      note = coalesce(nullif(btrim(coalesce(p_note, '')), ''), note),
      updated_at = now()
  where id = v_debt.id
  returning * into v_debt;

  if v_delta > 0 then
    perform public.debt_notify(
      v_debt.profile_id, 'debt_created', '💳 Deuda actualizada',
      'Tu deuda pendiente ahora es de $' ||
        trim(to_char(p_new_remaining, 'FM999999990.00')) || ' USD.',
      jsonb_build_object('debt_id', v_debt.id::text,
        'remaining_amount', p_new_remaining, 'adjustment', true));
  end if;

  return jsonb_build_object(
    'debt', public.debt_json(v_debt),
    'amount', 0,
    'points_registered', false,
    'points_earned', 0,
    'sale_id', null);
end;
$$;

create or replace function public.admin_cancel_debt(p_debt_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_debt public.debts%rowtype;
begin
  perform public.debt_assert_admin();
  update public.debts
  set status = 'cancelled', remaining_amount = 0, updated_at = now()
  where id = p_debt_id and status = 'pending'
  returning * into v_debt;
  if not found then raise exception 'debt_not_pending'; end if;

  perform public.debt_notify(
    v_debt.profile_id, 'debt_cancelled', '✅ Deuda cancelada',
    'El administrador canceló tu deuda pendiente. Ya no debes ese monto.',
    jsonb_build_object('debt_id', v_debt.id::text));

  return public.debt_json(v_debt);
end;
$$;

create or replace function public.my_debt()
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_total numeric;
  v_count bigint;
  v_debts jsonb;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  select coalesce(sum(remaining_amount), 0), count(*)
    into v_total, v_count
  from public.debts
  where profile_id = auth.uid() and status = 'pending';
  select coalesce(jsonb_agg(public.debt_json(d) order by d.created_at desc), '[]'::jsonb)
    into v_debts
  from (
    select * from public.debts
    where profile_id = auth.uid() and status = 'pending'
    order by created_at desc
    limit 100
  ) as d;
  return jsonb_build_object(
    'total_remaining', v_total,
    'count', v_count,
    'debts', v_debts);
end;
$$;

-- Estadísticas v9 + deuda pendiente. Los abonos sin puntos no crean sale,
-- así que no inflan ventas/puntos; la deuda viva se reporta aparte.
create or replace function public.admin_stats() returns jsonb
language plpgsql security definer set search_path = public stable as $$
declare
  v_today date := (now() at time zone 'America/Mexico_City')::date;
  v_result jsonb;
begin
  if auth.uid() is null or not exists(select 1 from public.profiles
    where id=auth.uid() and role='admin' and coalesce(active,true)) then
    raise exception 'not_admin' using errcode='42501'; end if;

  with periods as (
    select 'totals' as k, null::date as f, null::date as t
    union all select 'today', v_today, v_today
    union all select 'last_7_days', v_today-6, v_today
    union all select 'last_30_days_totals', v_today-29, v_today
    union all select 'this_month', date_trunc('month',v_today)::date, v_today
  ), agg as (
    select p.k,
      coalesce(sum(d.sales_count),0) as sales_count,
      coalesce(sum(d.sales_amount),0) as sales_amount,
      coalesce(sum(d.sales_cost),0) as sales_cost,
      coalesce(sum(d.sales_without_cost),0) as sales_without_cost,
      coalesce(sum(d.points_earned),0) as points_earned,
      coalesce(sum(d.referral_bonus_points),0) as bonus_generated,
      coalesce(sum(d.referral_bonus_paid_points),0) as bonus_paid,
      coalesce(sum(d.points_redeemed),0) as points_redeemed
    from periods as p left join public.stats_daily as d
      on (p.f is null or d.day between p.f and p.t)
    group by p.k
  )
  select jsonb_object_agg(k, jsonb_build_object(
      'sales_count',sales_count,'sales_amount',sales_amount,'sales_cost',sales_cost,
      'sales_without_cost',sales_without_cost,'points_earned',points_earned,
      'bonus_generated',bonus_generated,'bonus_paid',bonus_paid,'points_redeemed',points_redeemed,
      'gross_profit',sales_amount-sales_cost,
      'net_profit',sales_amount-sales_cost-points_earned-bonus_paid))
    into v_result from agg;

  v_result := v_result || jsonb_build_object(
    'points', jsonb_build_object(
      'points_earned', coalesce((select sum(points_earned) from public.stats_daily),0),
      'bonus_generated', coalesce((select sum(referral_bonus_points) from public.stats_daily),0),
      'bonus_pending', coalesce((select sum(points) from public.referral_bonuses where paid_at is null),0),
      'bonus_paid', coalesce((select sum(referral_bonus_paid_points) from public.stats_daily),0),
      'points_redeemed', coalesce((select sum(points_redeemed) from public.stats_daily),0),
      'points_balance_total', coalesce((select sum(points_balance) from public.profiles),0)),
    'debts', jsonb_build_object(
      'debt_pending_total', coalesce((select sum(remaining_amount) from public.debts where status='pending'),0),
      'debt_pending_count', coalesce((select count(*) from public.debts where status='pending'),0),
      'debt_clients_count', coalesce((select count(distinct profile_id) from public.debts where status='pending'),0)),
    'last_30_days', coalesce((select jsonb_agg(jsonb_build_object(
        'day',g.day,'sales_count',coalesce(d.sales_count,0),'sales_amount',coalesce(d.sales_amount,0),
        'sales_cost',coalesce(d.sales_cost,0),'points_earned',coalesce(d.points_earned,0)) order by g.day)
      from generate_series(v_today-29,v_today,interval '1 day') as g(day)
      left join public.stats_daily as d on d.day=g.day::date),'[]'::jsonb),
    'users', coalesce((select jsonb_agg(u order by u.total_spent desc) from (
        select p.username,p.player_id,p.is_referrer,p.points_balance,
          coalesce(s.purchases_count,0) as purchases_count,
          coalesce(s.total_spent,0) as total_spent,
          coalesce(s.total_cost,0) as total_cost,
          coalesce(s.points_earned,0) as points_earned,
          s.last_purchase_at,
          coalesce((select sum(dd.remaining_amount) from public.debts as dd
            where dd.profile_id=p.id and dd.status='pending'),0) as debt_remaining,
          (select count(*) from public.profiles as r where r.referred_by=p.id) as referrals_count
        from public.profiles as p
        left join public.user_purchase_stats as s on s.profile_id=p.id) as u),'[]'::jsonb));
  return v_result;
end $$;

revoke all on function
  public.admin_create_debt(uuid, numeric, numeric, uuid, text, text),
  public.admin_add_manual_debt(uuid, numeric, numeric, text),
  public.admin_list_debts(uuid),
  public.admin_pay_debt(uuid, numeric, boolean, text),
  public.admin_adjust_debt(uuid, numeric, boolean, text),
  public.admin_cancel_debt(uuid),
  public.my_debt(),
  public.admin_stats()
  from public, anon;
grant execute on function
  public.admin_create_debt(uuid, numeric, numeric, uuid, text, text),
  public.admin_add_manual_debt(uuid, numeric, numeric, text),
  public.admin_list_debts(uuid),
  public.admin_pay_debt(uuid, numeric, boolean, text),
  public.admin_adjust_debt(uuid, numeric, boolean, text),
  public.admin_cancel_debt(uuid),
  public.my_debt(),
  public.admin_stats()
  to authenticated;
