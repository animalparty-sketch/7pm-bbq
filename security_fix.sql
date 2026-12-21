-- ============================================================
-- 7PM BBQ security hardening phase 1 (2026-12-21)
-- Run ENTIRE file in Supabase SQL Editor, THEN set merchant PIN
-- (step at bottom), THEN deploy matching index.html (or deploy
-- frontend first: it falls back to legacy RPCs until this runs).
-- Fixes: price/total tampering, order-enumeration cancel/modify,
-- merchant actions without server auth, direct table writes.
-- Customer anon ordering unchanged (place_order + session token).
-- ============================================================

create table if not exists public.merchant_auth (
  id boolean primary key default true check (id),
  pin_salt text not null,
  pin_hash text not null,
  failed int not null default 0,
  locked_until timestamptz,
  updated_at timestamptz not null default now()
);
create table if not exists public.merchant_sessions (
  token_hash text primary key,
  expires_at timestamptz not null,
  created_at timestamptz not null default now()
);
alter table public.merchant_auth enable row level security;
alter table public.merchant_sessions enable row level security;
revoke all on public.merchant_auth, public.merchant_sessions
  from anon, authenticated;

create or replace function public.merchant_pin_digest(p_salt text, p_pin text)
returns text language sql immutable set search_path = public as $$
  select encode(sha256(convert_to(p_salt || ':' || p_pin, 'UTF8')), 'hex')
$$;
revoke all on function public.merchant_pin_digest(text,text)
  from public, anon, authenticated;

create or replace function public.verify_merchant(p_token text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if p_token is null or length(p_token) < 32 then return false; end if;
  delete from public.merchant_sessions where expires_at <= now();
  return exists (
    select 1 from public.merchant_sessions
    where token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex')
      and expires_at > now());
end $$;
revoke all on function public.verify_merchant(text)
  from public, anon, authenticated;

create or replace function public.merchant_login(p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.merchant_auth; v_token text;
begin
  select * into a from public.merchant_auth where id = true for update;
  if not found then
    return jsonb_build_object('ok',false,'configured',false,'not_configured',true);
  end if;
  if a.locked_until is not null and a.locked_until > now() then
    return jsonb_build_object('ok',false,'configured',true,'locked',true);
  end if;
  if public.merchant_pin_digest(a.pin_salt, coalesce(p_pin,'')) <> a.pin_hash then
    update public.merchant_auth
    set failed = failed + 1,
        locked_until = case when failed + 1 >= 5
                            then now() + interval '5 minutes' else null end,
        updated_at = now()
    where id = true;
    return jsonb_build_object('ok',false,'configured',true);
  end if;
  update public.merchant_auth set failed = 0, locked_until = null,
    updated_at = now() where id = true;
  v_token := replace(gen_random_uuid()::text,'-','')
          || replace(gen_random_uuid()::text,'-','');
  insert into public.merchant_sessions(token_hash, expires_at)
  values (encode(sha256(convert_to(v_token,'UTF8')),'hex'),
          now() + interval '12 hours');
  return jsonb_build_object('ok',true,'configured',true,'token',v_token);
end $$;
grant execute on function public.merchant_login(text) to anon, authenticated;

create or replace function public.merchant_change_pin(
  p_merchant_token text, p_new_pin text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_salt text := replace(gen_random_uuid()::text,'-','');
begin
  if not public.verify_merchant(p_merchant_token) then return false; end if;
  if p_new_pin !~ '^\d{4,8}$' then return false; end if;
  insert into public.merchant_auth(id,pin_salt,pin_hash,failed,locked_until)
  values (true,v_salt,public.merchant_pin_digest(v_salt,p_new_pin),0,null)
  on conflict (id) do update set pin_salt=excluded.pin_salt,
    pin_hash=excluded.pin_hash, failed=0, locked_until=null, updated_at=now();
  delete from public.merchant_sessions
  where token_hash <> encode(sha256(convert_to(p_merchant_token,'UTF8')),'hex');
  return true;
end $$;
grant execute on function public.merchant_change_pin(text,text)
  to anon, authenticated;

-- Server-priced items: client names/prices/total are IGNORED.
-- Dish must exist; toppings must exist on that dish (id, else name).
create or replace function public.priced_order_items(
  p_items jsonb, p_strict_toppings boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e jsonb; m public.menu_items; v_out jsonb := '[]'::jsonb;
  v_qty int; t jsonb; def jsonb; v_tops jsonb; v_price numeric; v_tqty int;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0
     or jsonb_array_length(p_items) > 100 then
    raise exception 'EMPTY_ORDER';
  end if;
  for e in select value from jsonb_array_elements(p_items) loop
    if (e->>'menu_item_id') is null
       or (e->>'menu_item_id') !~ '^[0-9a-fA-F-]{36}$' then
      raise exception 'INVALID_ITEM';
    end if;
    select * into m from public.menu_items
    where id = (e->>'menu_item_id')::uuid;
    if not found then raise exception 'INVALID_ITEM'; end if;
    v_qty := coalesce((e->>'qty')::int, 0);
    if v_qty < 1 or v_qty > 99 then raise exception 'INVALID_QTY'; end if;
    v_tops := '[]'::jsonb; v_price := round(m.price,2);
    for t in select value from jsonb_array_elements(
               coalesce(e->'toppings','[]'::jsonb)) loop
      v_tqty := coalesce((t->>'qty')::int,0);
      if v_tqty <= 0 then continue; end if;
      if v_tqty > 9 then raise exception 'INVALID_TOPPING'; end if;
      select d into def from jsonb_array_elements(
               coalesce(m.toppings,'[]'::jsonb)) d
      where d->>'id' = t->>'id'
         or (coalesce(t->>'name','') <> '' and d->>'name' = t->>'name')
         or (coalesce(t->>'name_en','') <> '' and d->>'name_en' = t->>'name_en')
      limit 1;
      if def is null then raise exception 'INVALID_TOPPING'; end if;
      if p_strict_toppings
         and coalesce((def->>'available')::boolean,true) = false then
        raise exception 'INVALID_TOPPING';
      end if;
      v_price := v_price + round(coalesce((def->>'price')::numeric,0),2) * v_tqty;
      v_tops := v_tops || jsonb_build_object(
        'id',def->>'id','name',coalesce(def->>'name',''),
        'name_en',coalesce(def->>'name_en',''),
        'price',round(coalesce((def->>'price')::numeric,0),2),
        'available',true,'qty',v_tqty);
      def := null;
    end loop;
    v_out := v_out || jsonb_build_object(
      'menu_item_id',m.id,'name',m.name,'name_en',coalesce(m.name_en,''),
      'price',round(v_price,2),'qty',v_qty,
      'remark',left(coalesce(e->>'remark',''),200),'toppings',v_tops);
  end loop;
  return v_out;
end $$;
revoke all on function public.priced_order_items(jsonb,boolean)
  from public, anon, authenticated;

create or replace function public.priced_items_total(p_items jsonb)
returns numeric language sql immutable set search_path = public as $$
  select round(coalesce(sum((e->>'price')::numeric * (e->>'qty')::int),0),2)
  from jsonb_array_elements(p_items) e
$$;
revoke all on function public.priced_items_total(jsonb)
  from public, anon, authenticated;

-- place_order: same signature/session guard, server prices + total.
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; m public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > 14
     or p_session_token is null or length(p_session_token) < 16 then
    raise exception 'TABLE_IN_USE';
  end if;
  perform pg_advisory_xact_lock(hashtext('table-session:' || p_table_no));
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
    select * into s from public.table_sessions
    where table_no = p_table_no for update;
    if s.owner_token = p_session_token
       or coalesce(s.authorized_tokens,'[]'::jsonb)
          @> jsonb_build_array(p_session_token) then
      update public.table_sessions set last_order_at = now(),
        expires_at = now() + interval '6 hours' where table_no = p_table_no;
    elsif s.join_window_until is not null and s.join_window_until > now() then
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    else
      raise exception 'TABLE_IN_USE';
    end if;
  else
    insert into public.table_sessions
      (table_no,owner_token,authorized_tokens,join_window_until,
       started_at,last_order_at,expires_at,released_at)
    values (p_table_no,p_session_token,jsonb_build_array(p_session_token),
            now() + interval '5 minutes',now(),now(),
            now() + interval '6 hours',null)
    on conflict (table_no) do update set
      owner_token = excluded.owner_token,
      authorized_tokens = excluded.authorized_tokens,
      join_window_until = excluded.join_window_until,
      started_at = excluded.started_at,
      last_order_at = excluded.last_order_at,
      expires_at = excluded.expires_at, released_at = null;
  end if;
  v_items := public.priced_order_items(p_items, true);
  v_total := public.priced_items_total(v_items);
  for r in
    select (e->>'menu_item_id')::uuid as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(v_items) e group by 1 order by 1
  loop
    select * into m from public.menu_items where id = r.mid for update;
    if not m.available or (m.stock is not null and m.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(m.name_en,''),m.name), m.name;
    end if;
    if m.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = m.id;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token)
  returning * into v_order;
  insert into public.order_items
    (order_id,menu_item_id,name,name_en,price,qty,remark,toppings)
  select v_order.id,(e->>'menu_item_id')::uuid,e->>'name',
         coalesce(e->>'name_en',''),(e->>'price')::numeric,
         (e->>'qty')::int,coalesce(e->>'remark',''),
         coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(v_items) e;
  return to_jsonb(v_order) - 'session_token';
end $$;
grant execute on function public.place_order(text,numeric,jsonb,text,uuid)
  to anon, authenticated;

-- Shared modify core (customer pending / merchant pending+cooking).
create or replace function public.apply_order_modify(
  p_order_id uuid, p_items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_order public.orders; r record; v_item public.menu_items;
  v_old_qty int; v_items jsonb; v_total numeric;
begin
  v_items := public.priced_order_items(p_items, false);
  v_total := public.priced_items_total(v_items);
  for r in
    select (e->>'menu_item_id')::uuid as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(v_items) e group by 1 order by 1
  loop
    select * into v_item from public.menu_items where id = r.mid for update;
    select coalesce(sum(qty),0) into v_old_qty from public.order_items
    where order_id = p_order_id and menu_item_id = r.mid;
    if (not v_item.available and r.qty > v_old_qty)
       or (v_item.stock is not null and r.qty > v_item.stock + v_old_qty) then
      raise exception 'SOLD_OUT:%|%',
        coalesce(nullif(v_item.name_en,''),v_item.name), v_item.name;
    end if;
  end loop;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from (select menu_item_id,sum(qty) as qty from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  update public.menu_items mi set stock = mi.stock - agg.qty
  from (select (e->>'menu_item_id')::uuid as menu_item_id,
               sum((e->>'qty')::int) as qty
        from jsonb_array_elements(v_items) e group by 1) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  delete from public.order_items where order_id = p_order_id;
  insert into public.order_items
    (order_id,menu_item_id,name,name_en,price,qty,remark,toppings)
  select p_order_id,(e->>'menu_item_id')::uuid,e->>'name',
         coalesce(e->>'name_en',''),(e->>'price')::numeric,
         (e->>'qty')::int,coalesce(e->>'remark',''),
         coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(v_items) e;
  update public.orders set total = v_total, modified_at = now(),
    updated_at = now()
  where id = p_order_id returning * into v_order;
  return to_jsonb(v_order) - 'session_token';
end $$;
revoke all on function public.apply_order_modify(uuid,jsonb)
  from public, anon, authenticated;

-- Customer modify: exact device token required (legacy null denied).
create or replace function public.modify_order(
  p_order_id uuid, p_items jsonb, p_total numeric,
  p_session_token text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_order public.orders;
begin
  select * into v_order from public.orders where id = p_order_id for update;
  if not found or v_order.status <> 'pending' then return null; end if;
  if v_order.session_token is null
     or v_order.session_token is distinct from p_session_token then
    return null;
  end if;
  return public.apply_order_modify(p_order_id, p_items);
end $$;
grant execute on function public.modify_order(uuid,jsonb,numeric,text)
  to anon, authenticated;

-- Customer cancel only. Merchant mode via cancel_order is DISABLED:
-- enumerating order ids can no longer cancel other tables' orders.
create or replace function public.cancel_order(
  p_order_id uuid, p_from_customer boolean default false,
  p_session_token text default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not coalesce(p_from_customer,false) then return false; end if;
  update public.orders set status = 'cancelled', updated_at = now()
  where id = p_order_id and status = 'pending'
    and session_token is not null and session_token = p_session_token
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from (select menu_item_id,sum(qty) as qty from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  return true;
end $$;
grant execute on function public.cancel_order(uuid,boolean,text)
  to anon, authenticated;

-- ---------- merchant-token RPCs ----------
create or replace function public.merchant_cancel_order(
  p_merchant_token text, p_order_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  update public.orders set status='cancelled', updated_at=now()
  where id=p_order_id and status in ('pending','cooking','served')
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from (select menu_item_id,sum(qty) as qty from public.order_items
        where order_id=p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where mi.id=agg.menu_item_id and mi.stock is not null;
  return true;
end $$;

create or replace function public.merchant_set_order_status(
  p_merchant_token text, p_order_id uuid, p_status text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_cur text;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select status into v_cur from public.orders where id=p_order_id for update;
  if not found then return false; end if;
  if not ((v_cur='pending' and p_status='cooking')
       or (v_cur in ('cooking','served') and p_status='done')) then
    return false;
  end if;
  update public.orders set status=p_status, updated_at=now(),
    accepted_at=case when p_status='cooking' and accepted_at is null
                     then now() else accepted_at end
  where id=p_order_id;
  return true;
end $$;

create or replace function public.merchant_set_paid(
  p_merchant_token text, p_order_id uuid, p_paid boolean,
  p_expected_paid boolean default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  update public.orders
  set paid=p_paid, paid_method=case when p_paid then 'cash' else '' end,
      updated_at=now()
  where id=p_order_id and status='done'
    and (p_expected_paid is null
         or coalesce(paid,false)=p_expected_paid)
  returning id into v_id;
  return v_id is not null;
end $$;

create or replace function public.merchant_modify_order_v2(
  p_merchant_token text, p_order_id uuid, p_items jsonb, p_total numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_order public.orders;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select * into v_order from public.orders where id=p_order_id for update;
  if not found or v_order.status not in ('pending','cooking')
     or coalesce(v_order.paid,false) then return null; end if;
  return public.apply_order_modify(p_order_id,p_items);
end $$;

create or replace function public.merchant_undo_order_status(
  p_merchant_token text, p_order_id uuid,
  p_expected_status text, p_restore_status text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_cur text; r record; m public.menu_items;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if not ((p_expected_status='cooking' and p_restore_status='pending')
       or (p_expected_status='done' and p_restore_status in ('cooking','served'))
       or (p_expected_status='cancelled'
           and p_restore_status in ('pending','cooking','served'))) then
    return false;
  end if;
  select status into v_cur from public.orders where id=p_order_id for update;
  if v_cur is distinct from p_expected_status then return false; end if;
  if p_expected_status='cancelled' then
    for r in select menu_item_id,sum(qty) as qty from public.order_items
             where order_id=p_order_id and menu_item_id is not null
             group by menu_item_id loop
      select * into m from public.menu_items where id=r.menu_item_id for update;
      if m.stock is not null and m.stock < r.qty then return false; end if;
    end loop;
    update public.menu_items mi set stock=mi.stock-agg.qty
    from (select menu_item_id,sum(qty) as qty from public.order_items
          where order_id=p_order_id and menu_item_id is not null
          group by menu_item_id) agg
    where mi.id=agg.menu_item_id and mi.stock is not null;
  end if;
  update public.orders set status=p_restore_status, updated_at=now(),
    accepted_at=case when p_restore_status='pending' then null
                     else accepted_at end
  where id=p_order_id;
  return true;
end $$;

create or replace function public.merchant_release_table_session(
  p_merchant_token text, p_table_no text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform pg_advisory_xact_lock(hashtext('table-session:'||coalesce(p_table_no,'')));
  update public.table_sessions set released_at=now()
  where table_no=p_table_no and released_at is null;
  return found;
end $$;

create or replace function public.merchant_adjust_stock(
  p_merchant_token text, p_id uuid, p_delta int)
returns int language plpgsql security definer set search_path = public as $$
declare v_stock int;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  update public.menu_items
  set stock=case when stock is null then null
                 else greatest(0,stock+coalesce(p_delta,0)) end,
      updated_at=now()
  where id=p_id returning stock into v_stock;
  return v_stock;
end $$;

create or replace function public.merchant_restock_all(
  p_merchant_token text, p_qty int)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  update public.menu_items set stock=greatest(0,coalesce(p_qty,0)),
    updated_at=now()
  where stock is not null or default_stock is not null;
  get diagnostics v_n=row_count; return v_n;
end $$;

create or replace function public.merchant_reset_daily_stock(
  p_merchant_token text)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  update public.menu_items set stock=default_stock, updated_at=now()
  where default_stock is not null;
  get diagnostics v_n=row_count; return v_n;
end $$;

create or replace function public.merchant_upsert_menu_item(
  p_merchant_token text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row public.menu_items; v_price numeric;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  v_price := round(coalesce((p_item->>'price')::numeric,-1),2);
  if coalesce(btrim(p_item->>'name'),'')='' or v_price<0 or v_price>10000 then
    raise exception 'INVALID_MENU_ITEM';
  end if;
  insert into public.menu_items
    (id,name,name_en,price,category,category_en,category_emoji,emoji,
     image_url,description,sort_order,stock,default_stock,available,toppings)
  values (
    coalesce(nullif(p_item->>'id','')::uuid,gen_random_uuid()),
    left(p_item->>'name',120),left(coalesce(p_item->>'name_en',''),120),
    v_price,left(coalesce(nullif(p_item->>'category',''),'主食'),60),
    left(coalesce(p_item->>'category_en',''),60),
    left(coalesce(p_item->>'category_emoji',''),40),
    left(coalesce(p_item->>'emoji',''),20),
    left(coalesce(p_item->>'image_url',''),2000),
    left(coalesce(p_item->>'description',''),500),
    coalesce((p_item->>'sort_order')::int,0),
    case when p_item->'stock' is null or p_item->'stock'='null'::jsonb
         then null else greatest(0,(p_item->>'stock')::int) end,
    case when p_item->'default_stock' is null
              or p_item->'default_stock'='null'::jsonb
         then null else greatest(0,(p_item->>'default_stock')::int) end,
    coalesce((p_item->>'available')::boolean,true),
    coalesce(p_item->'toppings','[]'::jsonb))
  on conflict (id) do update set
    name=excluded.name,name_en=excluded.name_en,price=excluded.price,
    category=excluded.category,category_en=excluded.category_en,
    category_emoji=excluded.category_emoji,emoji=excluded.emoji,
    image_url=excluded.image_url,description=excluded.description,
    sort_order=excluded.sort_order,stock=excluded.stock,
    default_stock=excluded.default_stock,available=excluded.available,
    toppings=excluded.toppings,updated_at=now()
  returning * into v_row;
  return to_jsonb(v_row);
end $$;

create or replace function public.merchant_delete_menu_item(
  p_merchant_token text, p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  delete from public.menu_items where id=p_id;
  return found;
end $$;

create or replace function public.merchant_save_closing(
  p_merchant_token text, p_business_date date, p_totals jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row public.daily_closings;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.daily_closings(business_date,totals)
  values (p_business_date,coalesce(p_totals,'{}'::jsonb))
  on conflict (business_date) do update set totals=excluded.totals,
    updated_at=now()
  returning * into v_row;
  return to_jsonb(v_row);
end $$;

create or replace function public.merchant_save_remark_settings(
  p_merchant_token text, p_value jsonb)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key,value)
  values ('remark_presets',coalesce(p_value,'{}'::jsonb))
  on conflict (key) do update set value=excluded.value,updated_at=now();
  return true;
end $$;

create or replace function public.merchant_restore_backup(
  p_merchant_token text, p_backup jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_menu int:=0; v_orders int:=0; v_closings int:=0;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if coalesce(p_backup->>'app','') <> '7pm-bbq' then
    raise exception 'INVALID_BACKUP';
  end if;
  insert into public.menu_items
    (id,name,name_en,price,category,category_en,category_emoji,emoji,
     image_url,description,sort_order,stock,default_stock,available,toppings)
  select (e->>'id')::uuid,e->>'name',coalesce(e->>'name_en',''),
    round((e->>'price')::numeric,2),coalesce(e->>'category','主食'),
    coalesce(e->>'category_en',''),coalesce(e->>'category_emoji',''),
    coalesce(e->>'emoji',''),coalesce(e->>'image_url',''),
    coalesce(e->>'description',''),coalesce((e->>'sort_order')::int,0),
    case when e->'stock'='null'::jsonb then null else (e->>'stock')::int end,
    case when e->'default_stock'='null'::jsonb then null
         else (e->>'default_stock')::int end,
    coalesce((e->>'available')::boolean,true),
    coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(coalesce(p_backup->'menu_items','[]'::jsonb)) e
  where (e->>'id') ~ '^[0-9a-fA-F-]{36}$'
  on conflict (id) do update set name=excluded.name,
    name_en=excluded.name_en,price=excluded.price,category=excluded.category,
    category_en=excluded.category_en,category_emoji=excluded.category_emoji,
    emoji=excluded.emoji,image_url=excluded.image_url,
    description=excluded.description,sort_order=excluded.sort_order,
    stock=excluded.stock,default_stock=excluded.default_stock,
    available=excluded.available,toppings=excluded.toppings,updated_at=now();
  get diagnostics v_menu=row_count;
  insert into public.orders
    (id,table_no,total,status,paid,paid_method,modified_at,created_at)
  select (e->>'id')::uuid,e->>'table_no',
    round(coalesce((e->>'total')::numeric,0),2),
    coalesce(nullif(e->>'status',''),'pending'),
    coalesce((e->>'paid')::boolean,false),
    coalesce(e->>'paid_method',''),
    nullif(e->>'modified_at','')::timestamptz,
    coalesce(nullif(e->>'created_at','')::timestamptz,now())
  from jsonb_array_elements(coalesce(p_backup->'orders','[]'::jsonb)) e
  where (e->>'id') ~ '^[0-9a-fA-F-]{36}$'
  on conflict (id) do update set table_no=excluded.table_no,
    total=excluded.total,status=excluded.status,paid=excluded.paid,
    paid_method=excluded.paid_method,modified_at=excluded.modified_at,
    updated_at=now();
  get diagnostics v_orders=row_count;
  insert into public.order_items
    (id,order_id,menu_item_id,name,name_en,price,qty,remark,toppings)
  select coalesce(nullif(e->>'id','')::uuid,gen_random_uuid()),
    (e->>'order_id')::uuid,
    case when (e->>'menu_item_id') ~ '^[0-9a-fA-F-]{36}$'
         then (e->>'menu_item_id')::uuid else null end,
    e->>'name',coalesce(e->>'name_en',''),
    round(coalesce((e->>'price')::numeric,0),2),
    coalesce((e->>'qty')::int,0),coalesce(e->>'remark',''),
    coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(coalesce(p_backup->'order_items','[]'::jsonb)) e
  where (e->>'order_id') ~ '^[0-9a-fA-F-]{36}$'
  on conflict (id) do update set order_id=excluded.order_id,
    menu_item_id=excluded.menu_item_id,name=excluded.name,
    name_en=excluded.name_en,price=excluded.price,qty=excluded.qty,
    remark=excluded.remark,toppings=excluded.toppings;
  insert into public.daily_closings(business_date,totals)
  select (e->>'business_date')::date,coalesce(e->'totals','{}'::jsonb)
  from jsonb_array_elements(coalesce(p_backup->'daily_closings','[]'::jsonb)) e
  where coalesce(e->>'business_date','') <> ''
  on conflict (business_date) do update set totals=excluded.totals,
    updated_at=now();
  get diagnostics v_closings=row_count;
  if p_backup#>'{settings,remark}' is not null then
    insert into public.shop_settings(key,value)
    values ('remark_presets',p_backup#>'{settings,remark}')
    on conflict (key) do update set value=excluded.value,updated_at=now();
  end if;
  return jsonb_build_object('menu',v_menu,'orders',v_orders,
                            'closings',v_closings);
end $$;

grant execute on function
  public.merchant_cancel_order(text,uuid),
  public.merchant_set_order_status(text,uuid,text),
  public.merchant_set_paid(text,uuid,boolean,boolean),
  public.merchant_modify_order_v2(text,uuid,jsonb,numeric),
  public.merchant_undo_order_status(text,uuid,text,text),
  public.merchant_release_table_session(text,text),
  public.merchant_adjust_stock(text,uuid,int),
  public.merchant_restock_all(text,int),
  public.merchant_reset_daily_stock(text),
  public.merchant_upsert_menu_item(text,jsonb),
  public.merchant_delete_menu_item(text,uuid),
  public.merchant_save_closing(text,date,jsonb),
  public.merchant_save_remark_settings(text,jsonb),
  public.merchant_restore_backup(text,jsonb)
to anon, authenticated;

-- Lock down legacy merchant RPCs + direct table writes.
-- (Selects stay for phase 2 read-RPC migration; cancel/modify are
--  token-guarded above, so enumeration cannot mutate orders.)
do $$
declare f text;
begin
  foreach f in array array[
    'public.adjust_stock(uuid,int)','public.restock_all(int)',
    'public.reset_daily_stock()','public.undo_order_status(uuid,text,text)',
    'public.release_table_session(text)',
    'public.merchant_modify_order(uuid,jsonb,numeric)']
  loop
    if to_regprocedure(f) is not null then
      execute format('revoke all on function %s from public, anon, authenticated',f);
    end if;
  end loop;
end $$;

revoke insert, update, delete on
  public.menu_items, public.orders, public.order_items,
  public.daily_closings, public.shop_settings
from anon, authenticated;

-- ============================================================
-- STEP 2 (owner, once): set the SERVER merchant PIN.
-- Replace 1234 with the same PIN used in the merchant app
-- (change both later in Settings). Run ONLY this block:
--
-- with s as (select replace(gen_random_uuid()::text,'-','') as salt)
-- insert into public.merchant_auth(id,pin_salt,pin_hash)
-- select true, salt, public.merchant_pin_digest(salt,'1234') from s
-- on conflict (id) do update set pin_salt=excluded.pin_salt,
--   pin_hash=excluded.pin_hash, failed=0, locked_until=null,
--   updated_at=now();
--
-- Phase 2 (later): revoke anon SELECT on orders/order_items/
-- daily_closings + storage writes; serve reads via
-- get_customer_order(id,session_token) / merchant_list_orders(token)
-- and signed menu-image uploads. Not done here to avoid breaking
-- customer status / merchant board / backup export in one step.
-- ============================================================

-- Table count setting (2026-12-22): merchant Settings 1-50, default 14.
create or replace function public.merchant_save_table_count(
  p_merchant_token text, p_count int)
returns int language plpgsql security definer set search_path = public as $$
declare v_count int := least(50,greatest(1,coalesce(p_count,14)));
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key,value)
  values ('table_count',jsonb_build_object('count',v_count))
  on conflict (key) do update set value=excluded.value,updated_at=now();
  return v_count;
end $$;
grant execute on function public.merchant_save_table_count(text,int)
  to anon, authenticated;
