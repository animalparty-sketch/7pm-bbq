drop table if exists public.table_sessions cascade;
drop function if exists public.table_session_status(text,text);
drop function if exists public.table_session_is_active(text);
drop function if exists public.reopen_table_join_window(text,text);
drop function if exists public.open_table_join_window(text,text);
drop function if exists public.table_session_authorize(text,text);
drop function if exists public.list_active_table_sessions();
drop function if exists public.release_table_session(text);
drop function if exists public.place_order(text,jsonb,text,text,text);
drop function if exists public.place_order(text,jsonb,text,uuid);
drop function if exists public.place_order(text,numeric,jsonb);
drop function if exists public.modify_order(uuid,jsonb,text);
drop function if exists public.modify_order(uuid,jsonb,numeric);
drop function if exists public.cancel_order(uuid,text);
drop function if exists public.cancel_order(uuid,boolean);
-- 桌台会话 Table session（防恶意扫码点餐，无码、商家零额外操作）
-- 首单自动开桌并开 5 分钟加入窗口：窗口内任何扫码设备下单即加入，
-- 可与同桌同时下单；窗口后只有已加入设备可加菜，未加入只能看菜单。
-- 已加入顾客点「允许同桌加入」重开 5 分钟窗口。
-- 全部轮次完成+付款（或取消）自动关桌；商家 Release 为兜底。
-- 上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
alter table public.orders
  add column if not exists session_token text;

create table if not exists public.table_sessions (
  table_no          text primary key,
  owner_token       text not null,
  authorized_tokens jsonb not null default '[]'::jsonb,
  join_window_until timestamptz,
  started_at        timestamptz not null default now(),
  last_order_at     timestamptz,
  expires_at        timestamptz not null default (now() + interval '6 hours'),
  released_at       timestamptz,
  updated_at        timestamptz not null default now()
);
-- 兼容已跑过本桌码草稿的环境：补新列、旧 join_code 放宽为可空。
alter table public.table_sessions
  add column if not exists join_window_until timestamptz;
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema='public' and table_name='table_sessions'
               and column_name='join_code') then
    alter table public.table_sessions alter column join_code drop not null;
  end if;
end $$;
drop trigger if exists trg_table_sessions_updated on public.table_sessions;
create trigger trg_table_sessions_updated before update on public.table_sessions
  for each row execute function public.set_updated_at();
alter table public.table_sessions enable row level security;
-- 不给 anon 直接读表：device token 只经 security definer RPC 校验，
-- 状态接口不返回任何 token。商家后台仍是 v1 PIN 模型。
revoke all on public.table_sessions from anon, authenticated;
create index if not exists idx_orders_table_session
  on public.orders (table_no, session_token, status);

-- token 是设备凭证：禁止 anon 直接 select 该列（前端订单查询已改显式列）。
-- 表级 SELECT 会覆盖列级 revoke，所以先撤表级再按列授权（除 session_token）。
revoke select on public.orders from anon, authenticated;
do $$
declare cols text;
begin
  select string_agg(quote_ident(column_name), ', ' order by ordinal_position)
    into cols
  from information_schema.columns
  where table_schema = 'public' and table_name = 'orders'
    and column_name <> 'session_token';
  execute format('grant select (%s) on public.orders to anon, authenticated', cols);
end $$;
-- Realtime 行载荷可能带 session_token，移出 orders 订阅；前端已有5秒轮询兜底。
do $$
begin
  if exists (select 1 from pg_publication_tables
             where pubname = 'supabase_realtime'
               and schemaname = 'public' and tablename = 'orders') then
    alter publication supabase_realtime drop table public.orders;
  end if;
end $$;

-- 旧本桌码草稿 RPC 全部下线，防止绕过新规则。
drop function if exists public.claim_table_session(text, text);
drop function if exists public.join_table_session(text, text, text);
drop function if exists public.reset_table_code(text);

-- 内部：会话有效 = 未释放 + 未过期 + 有未结清订单（首单才建会话）。
-- 全部完成+付款/取消时顺手标记 released（自动关桌）。
create or replace function public.table_session_is_active(p_table_no text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  s public.table_sessions;
  v_active boolean;
begin
  select * into s from public.table_sessions where table_no = p_table_no;
  if not found then return false; end if;
  if s.released_at is not null then return false; end if;
  if s.expires_at <= now() then
    update public.table_sessions set released_at = now()
    where table_no = p_table_no;
    return false;
  end if;
  select bool_or(status in ('pending','cooking','served')
                 or (status = 'done' and coalesce(paid,false) = false))
    into v_active
  from public.orders
  where table_no = p_table_no
    and session_token in (
      select jsonb_array_elements_text(
        jsonb_build_array(s.owner_token) || coalesce(s.authorized_tokens,'[]'::jsonb)));
  if not coalesce(v_active,false) then
    update public.table_sessions set released_at = now()
    where table_no = p_table_no;
    return false;
  end if;
  return true;
end;
$$;
revoke all on function public.table_session_is_active(text) from public, anon, authenticated;

create or replace function public.table_session_status(
  p_table_no text, p_session_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s public.table_sessions;
  v_active boolean;
  v_mine boolean;
  v_join_open boolean;
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  v_active := public.table_session_is_active(p_table_no);
  select * into s from public.table_sessions where table_no = p_table_no;
  v_mine := v_active and s.table_no is not null and (
    s.owner_token = p_session_token
    or coalesce(s.authorized_tokens,'[]'::jsonb) @> jsonb_build_array(p_session_token));
  v_join_open := v_active and s.join_window_until is not null
                 and s.join_window_until > now();
  return jsonb_build_object(
    'table_no', p_table_no,
    'active', v_active,
    'mine', coalesce(v_mine,false),
    'joined', coalesce(v_mine,false),
    'join_open', coalesce(v_join_open,false),
    'join_window_until', case when v_active then s.join_window_until else null end,
    'can_order', (not v_active) or coalesce(v_mine,false) or coalesce(v_join_open,false),
    'device_count', case when v_active then
      (select count(distinct t) from jsonb_array_elements_text(
        jsonb_build_array(s.owner_token) || coalesce(s.authorized_tokens,'[]'::jsonb)) t)
      else 0 end,
    'started_at', case when v_active then s.started_at else null end,
    'last_order_at', case when v_active then s.last_order_at else null end,
    'expires_at', case when v_active then s.expires_at else null end);
end;
$$;
grant execute on function public.table_session_status(text,text) to anon, authenticated;

-- 已加入顾客重开 5 分钟加入窗口（同桌新手机加入用，无码）。
create or replace function public.reopen_table_join_window(
  p_table_no text, p_session_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare s public.table_sessions;
begin
  if p_session_token is null or length(p_session_token) < 16 then
    return jsonb_build_object('ok',false);
  end if;
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  if not public.table_session_is_active(p_table_no) then
    return jsonb_build_object('ok',false);
  end if;
  select * into s from public.table_sessions where table_no = p_table_no for update;
  if not (s.owner_token = p_session_token
          or coalesce(s.authorized_tokens,'[]'::jsonb) @> jsonb_build_array(p_session_token)) then
    return jsonb_build_object('ok',false);
  end if;
  update public.table_sessions
  set join_window_until = now() + interval '5 minutes'
  where table_no = p_table_no;
  return jsonb_build_object('ok',true);
end;
$$;
grant execute on function public.reopen_table_join_window(text,text) to anon, authenticated;

drop function if exists public.list_active_table_sessions();
create function public.list_active_table_sessions()
returns table(table_no text, started_at timestamptz,
              last_order_at timestamptz, join_window_until timestamptz,
              join_open boolean, device_count int, expires_at timestamptz)
language plpgsql
security definer
set search_path = public
as $$
declare r record;
begin
  for r in select ts.table_no from public.table_sessions ts
           where ts.released_at is null loop
    perform public.table_session_is_active(r.table_no);
  end loop;
  return query
    select ts.table_no, ts.started_at, ts.last_order_at, ts.join_window_until,
           (ts.join_window_until is not null and ts.join_window_until > now()),
           (select count(distinct t)::int from jsonb_array_elements_text(
              jsonb_build_array(ts.owner_token)
              || coalesce(ts.authorized_tokens,'[]'::jsonb)) t),
           ts.expires_at
    from public.table_sessions ts
    where ts.released_at is null and ts.expires_at > now()
    order by ts.started_at;
end;
$$;
grant execute on function public.list_active_table_sessions() to anon, authenticated;

-- 商家兜底释放（客人换手机/异常占用时）；现有订单保留。
create or replace function public.release_table_session(p_table_no text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  update public.table_sessions set released_at = now()
  where table_no = p_table_no and released_at is null;
  return found;
end;
$$;
grant execute on function public.release_table_session(text) to anon, authenticated;

-- 下单 RPC session 守卫；删除旧3参版防止绕过。
-- advisory lock 串行化同桌首单：第一单开桌+5分钟窗口，
-- 窗口内并发的同桌订单下单即加入，不互相拦截。
drop function if exists public.place_order(text, numeric, jsonb);
drop function if exists public.place_order(text, numeric, jsonb, text);
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  m public.menu_items;
  v_order public.orders;
  s public.table_sessions;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;
  if p_table_no is null or btrim(p_table_no) = ''
     or p_session_token is null or length(p_session_token) < 16 then
    raise exception 'TABLE_IN_USE';
  end if;
  perform pg_advisory_xact_lock(hashtext('table-session:' || p_table_no));
  -- 幂等：网络超时重试同一 p_order_id 返回原订单，不重复扣库存/下单
  if p_order_id is not null then
    select * into v_order from public.orders where id = p_order_id for update;
    if found then
      if v_order.session_token is distinct from p_session_token then
        raise exception 'TABLE_IN_USE';
      end if;
      return to_jsonb(v_order) - 'session_token';
    end if;
  end if;
  if public.table_session_is_active(p_table_no) then
    select * into s from public.table_sessions where table_no = p_table_no for update;
    if s.owner_token = p_session_token
       or coalesce(s.authorized_tokens,'[]'::jsonb) @> jsonb_build_array(p_session_token) then
      -- 已加入：随时加菜（不延长加入窗口）
      update public.table_sessions
      set last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    elsif s.join_window_until is not null and s.join_window_until > now() then
      -- 窗口内新设备：下单即加入
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    else
      raise exception 'TABLE_IN_USE';
    end if;
  else
    -- 首单自动开桌 + 5 分钟加入窗口
    insert into public.table_sessions
      (table_no, owner_token, authorized_tokens, join_window_until,
       started_at, last_order_at, expires_at, released_at)
    values (p_table_no, p_session_token, jsonb_build_array(p_session_token),
            now() + interval '5 minutes', now(), now(),
            now() + interval '6 hours', null)
    on conflict (table_no) do update set
      owner_token = excluded.owner_token,
      authorized_tokens = excluded.authorized_tokens,
      join_window_until = excluded.join_window_until,
      started_at = excluded.started_at,
      last_order_at = excluded.last_order_at,
      expires_at = excluded.expires_at,
      released_at = null;
  end if;
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    group by 1 order by 1
  loop
    if r.mid is null or r.mid !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
      continue;
    end if;
    select * into m from public.menu_items where id = r.mid::uuid for update;
    if not found then continue; end if;
    if not m.available or (m.stock is not null and m.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(m.name_en,''), m.name), m.name;
    end if;
    if m.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = m.id;
    end if;
  end loop;
  insert into public.orders (id, table_no, total, status, session_token)
  values (coalesce(p_order_id, gen_random_uuid()), p_table_no, p_total,
          'pending', p_session_token)
  returning * into v_order;
  insert into public.order_items (order_id, menu_item_id, name, name_en, price, qty, remark, toppings)
  select v_order.id,
         case when (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
              then (e->>'menu_item_id')::uuid else null end,
         e->>'name', coalesce(e->>'name_en',''),
         (e->>'price')::numeric, (e->>'qty')::int, coalesce(e->>'remark',''),
         coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(p_items) e;
  return to_jsonb(v_order) - 'session_token';
end;
$$;
grant execute on function public.place_order(text, numeric, jsonb, text, uuid)
  to anon, authenticated;

-- 顾客改单/取消也校验设备 token（旧订单无 token 时兼容放行）。
drop function if exists public.modify_order(uuid, jsonb, numeric);
create or replace function public.modify_order(
  p_order_id uuid, p_items jsonb, p_total numeric,
  p_session_token text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders; r record; m public.menu_items; v_old_qty int;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found or v_order.status <> 'pending' then return null; end if;
  if v_order.session_token is not null
     and v_order.session_token is distinct from p_session_token then
    return null;
  end if;
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    where (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    group by 1 order by 1
  loop
    if r.qty <= 0 then raise exception 'EMPTY_ORDER'; end if;
    select * into m from public.menu_items where id = r.mid::uuid for update;
    if not found then continue; end if;
    select coalesce(sum(qty),0) into v_old_qty from public.order_items
    where order_id = p_order_id and menu_item_id = r.mid::uuid;
    if (not m.available and r.qty > v_old_qty)
       or (m.stock is not null and r.qty > m.stock + v_old_qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(m.name_en,''),m.name), m.name;
    end if;
  end loop;
  update public.menu_items m set stock = m.stock + agg.qty
  from (select menu_item_id, sum(qty) as qty from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where m.id = agg.menu_item_id and m.stock is not null;
  update public.menu_items m set stock = m.stock - agg.qty
  from (select (e->>'menu_item_id')::uuid as menu_item_id, sum((e->>'qty')::int) as qty
        from jsonb_array_elements(p_items) e
        where (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        group by 1) agg
  where m.id = agg.menu_item_id and m.stock is not null;
  delete from public.order_items where order_id = p_order_id;
  insert into public.order_items
    (order_id, menu_item_id, name, name_en, price, qty, remark, toppings)
  select p_order_id,
    case when (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
      then (e->>'menu_item_id')::uuid else null end,
    e->>'name', coalesce(e->>'name_en',''), (e->>'price')::numeric,
    (e->>'qty')::int, coalesce(e->>'remark',''), coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(p_items) e
  where (e->>'qty')::int > 0;
  update public.orders set total = p_total, modified_at = now()
  where id = p_order_id returning * into v_order;
  return to_jsonb(v_order) - 'session_token';
end;
$$;
grant execute on function public.modify_order(uuid, jsonb, numeric, text)
  to anon, authenticated;

drop function if exists public.cancel_order(uuid, boolean);
create or replace function public.cancel_order(
  p_order_id uuid, p_from_customer boolean default false,
  p_session_token text default null)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare v_id uuid;
begin
  update public.orders set status = 'cancelled'
  where id = p_order_id and status <> 'cancelled'
    and (not coalesce(p_from_customer,false) or status = 'pending')
    and (not coalesce(p_from_customer,false)
         or session_token is null
         or session_token = p_session_token)
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items m set stock = m.stock + agg.qty
  from (select menu_item_id, sum(qty) as qty from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where m.id = agg.menu_item_id and m.stock is not null;
  return true;
end;
$$;
grant execute on function public.cancel_order(uuid, boolean, text)
  to anon, authenticated;

-- ============================================================
-- Bugfix 2026-12-21: modify_order "column reference m.id is ambiguous"
-- Cause: plpgsql variable `m` collided with table alias `m` in
-- UPDATE menu_items m ... WHERE m.id = agg.menu_item_id.
-- Fix: variable renamed v_item, table alias renamed mi everywhere.
-- Also re-assert cancel_order with unambiguous alias.
-- Run this segment in Supabase SQL Editor, then deploy index.html.
-- ============================================================
create or replace function public.modify_order(
  p_order_id uuid, p_items jsonb, p_total numeric,
  p_session_token text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders; r record; v_item public.menu_items; v_old_qty int;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found or v_order.status <> 'pending' then return null; end if;
  if v_order.session_token is not null
     and v_order.session_token is distinct from p_session_token then
    return null;
  end if;
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    where (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    group by 1 order by 1
  loop
    if r.qty <= 0 then raise exception 'EMPTY_ORDER'; end if;
    select * into v_item from public.menu_items where id = r.mid::uuid for update;
    if not found then continue; end if;
    select coalesce(sum(qty),0) into v_old_qty from public.order_items
    where order_id = p_order_id and menu_item_id = r.mid::uuid;
    if (not v_item.available and r.qty > v_old_qty)
       or (v_item.stock is not null and r.qty > v_item.stock + v_old_qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_item.name_en,''),v_item.name), v_item.name;
    end if;
  end loop;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from (select menu_item_id, sum(qty) as qty from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  update public.menu_items mi set stock = mi.stock - agg.qty
  from (select (e->>'menu_item_id')::uuid as menu_item_id, sum((e->>'qty')::int) as qty
        from jsonb_array_elements(p_items) e
        where (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        group by 1) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  delete from public.order_items where order_id = p_order_id;
  insert into public.order_items
    (order_id, menu_item_id, name, name_en, price, qty, remark, toppings)
  select p_order_id,
    case when (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
      then (e->>'menu_item_id')::uuid else null end,
    e->>'name', coalesce(e->>'name_en',''), (e->>'price')::numeric,
    (e->>'qty')::int, coalesce(e->>'remark',''), coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(p_items) e
  where (e->>'qty')::int > 0;
  update public.orders set total = p_total, modified_at = now()
  where id = p_order_id returning * into v_order;
  return to_jsonb(v_order) - 'session_token';
end;
$$;
grant execute on function public.modify_order(uuid, jsonb, numeric, text)
  to anon, authenticated;

create or replace function public.cancel_order(
  p_order_id uuid, p_from_customer boolean default false,
  p_session_token text default null)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare v_id uuid;
begin
  update public.orders set status = 'cancelled'
  where id = p_order_id and status <> 'cancelled'
    and (not coalesce(p_from_customer,false) or status = 'pending')
    and (not coalesce(p_from_customer,false)
         or session_token is null
         or session_token = p_session_token)
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from (select menu_item_id, sum(qty) as qty from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  return true;
end;
$$;
grant execute on function public.cancel_order(uuid, boolean, text)
  to anon, authenticated;
