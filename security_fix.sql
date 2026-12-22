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

-- ============================================================
-- Security phase 2 (2026-12-22): read lockdown.
-- Deploy frontend FIRST (it tries these RPCs, falls back to direct
-- selects only while a function is missing), THEN run this segment
-- (whole file is idempotent). After this segment:
--  * anon/authenticated cannot SELECT orders, order_items,
--    daily_closings or shop_settings directly (menu stays public).
--  * Customer reads own order(s) only with exact device session
--    token; merchant reads orders/closings/settings only with a
--    valid merchant token; public settings RPC exposes only
--    remark_presets + table_count.
--  * Storage menu-images: anon UPDATE/DELETE policies dropped and
--    INSERT narrowed to random dish/<ts>-<rand>.jpg names. Anon
--    INSERT itself remains (bucket caps 5MB + image MIME types):
--    storage RLS cannot see the merchant token, so fully closing
--    uploads needs Supabase Auth or an Edge Function issuing
--    signed upload URLs. Residual risk = strangers can add junk
--    images to the bucket (cannot overwrite/delete/list-link them
--    into the menu; menu writes still need the merchant token).
-- ============================================================

create or replace function public.order_json(p_order_id uuid)
returns jsonb language sql security definer set search_path = public as $$
  select (to_jsonb(o) - 'session_token') || jsonb_build_object(
    'items', coalesce((
      select jsonb_agg(to_jsonb(i) order by i.created_at, i.id)
      from public.order_items i where i.order_id = o.id), '[]'::jsonb))
  from public.orders o where o.id = p_order_id
$$;
revoke all on function public.order_json(uuid)
  from public, anon, authenticated;

create or replace function public.public_shop_settings()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'remark_presets',
      (select value from public.shop_settings where key = 'remark_presets'),
    'table_count',
      (select value from public.shop_settings where key = 'table_count'))
$$;
grant execute on function public.public_shop_settings()
  to anon, authenticated;

create or replace function public.customer_get_order(
  p_order_id uuid, p_session_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if p_session_token is null or length(p_session_token) < 16 then
    return null;
  end if;
  if not exists (select 1 from public.orders
                 where id = p_order_id
                   and session_token = p_session_token) then
    return null;
  end if;
  return public.order_json(p_order_id);
end $$;
grant execute on function public.customer_get_order(uuid,text)
  to anon, authenticated;

create or replace function public.customer_get_order_summaries(
  p_order_ids uuid[], p_session_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if p_session_token is null or length(p_session_token) < 16
     or p_order_ids is null or cardinality(p_order_ids) = 0
     or cardinality(p_order_ids) > 50 then
    return '[]'::jsonb;
  end if;
  select coalesce(jsonb_agg(public.order_json(o.id)
                            order by o.created_at desc), '[]'::jsonb)
    into v_out
  from public.orders o
  where o.id = any(p_order_ids)
    and o.session_token = p_session_token;
  return v_out;
end $$;
grant execute on function public.customer_get_order_summaries(uuid[],text)
  to anon, authenticated;

create or replace function public.merchant_get_order(
  p_merchant_token text, p_order_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  return public.order_json(p_order_id);
end $$;

create or replace function public.merchant_list_orders(
  p_merchant_token text, p_limit int default 200,
  p_from timestamptz default null, p_to timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_agg(public.order_json(o.id)
                            order by o.created_at desc), '[]'::jsonb)
    into v_out
  from (
    select id, created_at from public.orders
    where (p_from is null or created_at >= p_from)
      and (p_to is null or created_at < p_to)
    order by created_at desc
    limit least(10000, greatest(1, coalesce(p_limit, 200)))
  ) o;
  return v_out;
end $$;

create or replace function public.merchant_get_closing(
  p_merchant_token text, p_business_date date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select to_jsonb(c) into v_out from public.daily_closings c
  where c.business_date = p_business_date;
  return v_out;
end $$;

create or replace function public.merchant_list_closings(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_agg(to_jsonb(c) order by c.business_date),
                  '[]'::jsonb)
    into v_out from public.daily_closings c;
  return v_out;
end $$;

create or replace function public.merchant_list_settings(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb)
    into v_out from public.shop_settings;
  return v_out;
end $$;

create or replace function public.merchant_list_table_sessions(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_agg(to_jsonb(s) order by s.started_at),
                  '[]'::jsonb)
    into v_out from public.list_active_table_sessions() s;
  return v_out;
end $$;

grant execute on function
  public.merchant_get_order(text,uuid),
  public.merchant_list_orders(text,int,timestamptz,timestamptz),
  public.merchant_get_closing(text,date),
  public.merchant_list_closings(text),
  public.merchant_list_settings(text),
  public.merchant_list_table_sessions(text)
to anon, authenticated;

-- Active-table list was anon-callable; merchant-only from now on.
revoke all on function public.list_active_table_sessions()
  from public, anon, authenticated;

-- Revoke direct reads (table-level and the column-level grants the
-- table-session segment added on orders) + drop permissive policies.
revoke select on public.orders, public.order_items,
  public.daily_closings, public.shop_settings
from anon, authenticated;
do $$
declare c text;
begin
  for c in
    select column_name from information_schema.columns
    where table_schema = 'public' and table_name = 'orders'
  loop
    execute format(
      'revoke select (%I) on public.orders from anon, authenticated', c);
  end loop;
end $$;
drop policy if exists orders_select on public.orders;
drop policy if exists items_select on public.order_items;
drop policy if exists "daily_closings anon read" on public.daily_closings;
drop policy if exists "shop_settings anon read" on public.shop_settings;

-- Storage: no anon overwrite/delete; insert only random dish names
-- (frontend compresses to JPEG; bucket enforces size + MIME).
drop policy if exists menu_images_anon_update on storage.objects;
drop policy if exists menu_images_anon_delete on storage.objects;
drop policy if exists menu_images_anon_insert on storage.objects;
create policy menu_images_anon_insert on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'menu-images'
    and name ~ '^dish/[0-9]{10,}-[a-z0-9]{6,}\.jpg$');

-- Device fingerprint (2026-12-22): hash prefix only, never raw token.
-- Same device = same hash across orders; used for CSV export and
-- closing same-table multi-device first-order gap stats. Also
-- place_order now honours shop_settings.table_count (was fixed 14).
alter table public.orders add column if not exists device_hash text;
update public.orders
set device_hash = left(encode(sha256(convert_to(session_token,'UTF8')),'hex'),16)
where device_hash is null and session_token is not null;
create index if not exists idx_orders_device_hash
  on public.orders (device_hash, created_at);

create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; m public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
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
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,
          left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16))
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

-- Merchant token auto-renew (2026-12-22): 7-day expiry + refresh RPC.
-- Frontend refreshes silently before expiry; expired token prompts
-- PIN inline and retries, keeping order context.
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
          now() + interval '7 days');
  return jsonb_build_object('ok',true,'configured',true,'token',v_token,
    'expires_at',now() + interval '7 days');
end $$;
create or replace function public.merchant_refresh_token(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_exp timestamptz;
begin
  if p_merchant_token is null or length(p_merchant_token) < 32 then
    return jsonb_build_object('ok',false);
  end if;
  update public.merchant_sessions
  set expires_at = now() + interval '7 days'
  where token_hash = encode(sha256(convert_to(p_merchant_token,'UTF8')),'hex')
    and expires_at > now()
  returning expires_at into v_exp;
  if v_exp is null then return jsonb_build_object('ok',false); end if;
  return jsonb_build_object('ok',true,'expires_at',v_exp);
end $$;
grant execute on function public.merchant_refresh_token(text)
  to anon, authenticated;

-- Dashboard widget preferences (2026-12-22): merchant-chosen closing cards.
create or replace function public.merchant_save_dashboard_settings(
  p_merchant_token text, p_value jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key, value)
  values ('dashboard_widgets', coalesce(p_value, '{}'::jsonb))
  on conflict (key) do update set value = excluded.value;
  return coalesce(p_value, '{}'::jsonb);
end $$;
grant execute on function public.merchant_save_dashboard_settings(text,jsonb)
  to anon, authenticated;

-- Staff roles / operation log / combos / low-stock (2026-12-22).
-- Roles: admin (all), cashier (orders/paid/cancel/modify/closing view),
-- kitchen (order status only). Server-enforced via session role.
alter table public.merchant_sessions
  add column if not exists role text not null default 'admin';
create table if not exists public.staff_auth (
  role text primary key check (role in ('cashier','kitchen')),
  pin_salt text not null, pin_hash text not null,
  failed int not null default 0, locked_until timestamptz,
  updated_at timestamptz not null default now());
alter table public.staff_auth enable row level security;
revoke all on public.staff_auth from anon, authenticated;
create table if not exists public.operation_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  role text not null default 'admin',
  action text not null, detail jsonb not null default '{}'::jsonb);
create index if not exists idx_operation_log_at
  on public.operation_log (at desc);
alter table public.operation_log enable row level security;
revoke all on public.operation_log from anon, authenticated;
alter table public.menu_items
  add column if not exists combo_components jsonb not null default '[]'::jsonb;

create or replace function public.merchant_role(p_token text)
returns text language plpgsql security definer set search_path = public as $$
declare v_role text;
begin
  if p_token is null or length(p_token) < 32 then return null; end if;
  select role into v_role from public.merchant_sessions
  where token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex')
    and expires_at > now();
  return v_role;
end $$;
revoke all on function public.merchant_role(text)
  from public, anon, authenticated;
create or replace function public.log_operation(
  p_token text, p_action text, p_detail jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.operation_log(role,action,detail)
  values (coalesce(public.merchant_role(p_token),'admin'),
          p_action, coalesce(p_detail,'{}'::jsonb));
end $$;
revoke all on function public.log_operation(text,text,jsonb)
  from public, anon, authenticated;
create or replace function public.merchant_list_operation_log(
  p_merchant_token text, p_limit int default 100)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.at desc)
    from (select * from public.operation_log
          order by at desc limit least(500,greatest(1,coalesce(p_limit,100)))) x),
    '[]'::jsonb);
end $$;
grant execute on function public.merchant_list_operation_log(text,int)
  to anon, authenticated;
create or replace function public.merchant_set_staff_pin(
  p_merchant_token text, p_role text, p_pin text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_salt text := replace(gen_random_uuid()::text,'-','');
begin
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  if p_role not in ('cashier','kitchen') then return false; end if;
  if coalesce(p_pin,'') = '' then
    delete from public.staff_auth where role = p_role;
    delete from public.merchant_sessions where role = p_role;
  else
    if p_pin !~ '^\d{4,8}$' then return false; end if;
    insert into public.staff_auth(role,pin_salt,pin_hash,failed,locked_until)
    values (p_role,v_salt,public.merchant_pin_digest(v_salt,p_pin),0,null)
    on conflict (role) do update set pin_salt=excluded.pin_salt,
      pin_hash=excluded.pin_hash, failed=0, locked_until=null,
      updated_at=now();
    delete from public.merchant_sessions where role = p_role;
  end if;
  perform public.log_operation(p_merchant_token,'set_staff_pin',
    jsonb_build_object('role',p_role));
  return true;
end $$;
grant execute on function public.merchant_set_staff_pin(text,text,text)
  to anon, authenticated;
create or replace function public.merchant_save_low_stock_threshold(
  p_merchant_token text, p_threshold int)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int := least(999,greatest(0,coalesce(p_threshold,5)));
begin
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key,value)
  values ('low_stock_threshold', jsonb_build_object('threshold',v_n))
  on conflict (key) do update set value=excluded.value, updated_at=now();
  perform public.log_operation(p_merchant_token,'low_stock_threshold',
    jsonb_build_object('threshold',v_n));
  return v_n;
end $$;
grant execute on function public.merchant_save_low_stock_threshold(text,int)
  to anon, authenticated;


create or replace function public.public_shop_settings()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'remark_presets',
      (select value from public.shop_settings where key = 'remark_presets'),
    'table_count',
      (select value from public.shop_settings where key = 'table_count'),
    'low_stock_threshold',
      (select value from public.shop_settings
       where key = 'low_stock_threshold'))
$$;
grant execute on function public.public_shop_settings()
  to anon, authenticated;

-- Login tries admin PIN, then cashier, then kitchen; session carries role.
create or replace function public.merchant_login(p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.merchant_auth; s public.staff_auth;
  v_token text; v_role text;
begin
  select * into a from public.merchant_auth where id = true for update;
  if found and (a.locked_until is null or a.locked_until <= now())
     and public.merchant_pin_digest(a.pin_salt, coalesce(p_pin,'')) = a.pin_hash then
    update public.merchant_auth set failed = 0, locked_until = null,
      updated_at = now() where id = true;
    v_role := 'admin';
  else
    for s in select * from public.staff_auth
             where locked_until is null or locked_until <= now()
             order by role loop
      if public.merchant_pin_digest(s.pin_salt, coalesce(p_pin,'')) = s.pin_hash then
        update public.staff_auth set failed = 0, locked_until = null,
          updated_at = now() where role = s.role;
        v_role := s.role; exit;
      end if;
    end loop;
    if v_role is null then
      if not found then
        return jsonb_build_object('ok',false,'configured',false,
          'not_configured',true);
      end if;
      if a.locked_until is not null and a.locked_until > now() then
        return jsonb_build_object('ok',false,'configured',true,'locked',true);
      end if;
      update public.merchant_auth
      set failed = failed + 1,
          locked_until = case when failed + 1 >= 5
                              then now() + interval '5 minutes' else null end,
          updated_at = now()
      where id = true;
      return jsonb_build_object('ok',false,'configured',true);
    end if;
  end if;
  v_token := replace(gen_random_uuid()::text,'-','')
             || replace(gen_random_uuid()::text,'-','');
  insert into public.merchant_sessions(token_hash, expires_at, role)
  values (encode(sha256(convert_to(v_token,'UTF8')),'hex'),
          now() + interval '7 days', v_role);
  perform public.log_operation(v_token,'login',
    jsonb_build_object('role',v_role));
  return jsonb_build_object('ok',true,'configured',true,'token',v_token,
    'role',v_role,'expires_at',now() + interval '7 days');
end $$;
grant execute on function public.merchant_login(text) to anon, authenticated;

-- Combo stock: expand set items to component requirements.
create or replace function public.stock_requirements(p_items jsonb)
returns table(menu_item_id uuid, qty int)
language sql stable security definer set search_path = public as $$
  select mid, sum(q)::int from (
    select (e->>'menu_item_id')::uuid as mid, (e->>'qty')::int as q
    from jsonb_array_elements(coalesce(p_items,'[]'::jsonb)) e
    join public.menu_items m on m.id = (e->>'menu_item_id')::uuid
    where coalesce(jsonb_array_length(m.combo_components),0) = 0
    union all
    select (c->>'menu_item_id')::uuid,
           (e->>'qty')::int * (c->>'qty')::int
    from jsonb_array_elements(coalesce(p_items,'[]'::jsonb)) e
    join public.menu_items m on m.id = (e->>'menu_item_id')::uuid
    cross join lateral jsonb_array_elements(m.combo_components) c
  ) x group by mid
$$;
revoke all on function public.stock_requirements(jsonb)
  from public, anon, authenticated;
create or replace function public.order_stock_requirements(p_order_id uuid)
returns table(menu_item_id uuid, qty int)
language sql stable security definer set search_path = public as $$
  select * from public.stock_requirements(coalesce((
    select jsonb_agg(jsonb_build_object(
      'menu_item_id',menu_item_id,'qty',qty))
    from public.order_items
    where order_id = p_order_id and menu_item_id is not null),
    '[]'::jsonb))
$$;
revoke all on function public.order_stock_requirements(uuid)
  from public, anon, authenticated;

create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; m public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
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
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items m
               on m.id = (e->>'menu_item_id')::uuid
             where not m.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into m from public.menu_items where id = r.mid for update;
    if not m.available or (m.stock is not null and m.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(m.name_en,''),m.name), m.name;
    end if;
    if m.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = m.id;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,
          left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16))
  returning * into v_order;
  insert into public.order_items
    (order_id,menu_item_id,name,name_en,price,qty,remark,toppings)
  select v_order.id,(e->>'menu_item_id')::uuid,e->>'name',
         coalesce(e->>'name_en',''),(e->>'price')::numeric,
         (e->>'qty')::int,coalesce(e->>'remark',''),
         coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(v_items) e;
  return to_jsonb(v_order) - 'session_token';
end $$;;
grant execute on function public.place_order(text,numeric,jsonb,text,uuid)
  to anon, authenticated;
create or replace function public.apply_order_modify(
  p_order_id uuid, p_items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_order public.orders; r record; v_item public.menu_items;
  v_old_qty int; v_items jsonb; v_total numeric;
begin
  v_items := public.priced_order_items(p_items, false);
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_item from public.menu_items where id = r.mid for update;
    select coalesce(qty,0) into v_old_qty
    from public.order_stock_requirements(p_order_id)
    where menu_item_id = r.mid;
    v_old_qty := coalesce(v_old_qty,0);
    if (not v_item.available and r.qty > v_old_qty)
       or (v_item.stock is not null and r.qty > v_item.stock + v_old_qty) then
      raise exception 'SOLD_OUT:%|%',
        coalesce(nullif(v_item.name_en,''),v_item.name), v_item.name;
    end if;
  end loop;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from public.order_stock_requirements(p_order_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  update public.menu_items mi set stock = mi.stock - agg.qty
  from public.stock_requirements(v_items) agg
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
end $$;;
revoke all on function public.apply_order_modify(uuid,jsonb)
  from public, anon, authenticated;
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
  from public.order_stock_requirements(p_order_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  return true;
end $$;;
grant execute on function public.cancel_order(uuid,boolean,text)
  to anon, authenticated;
create or replace function public.merchant_cancel_order(
  p_merchant_token text, p_order_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_cancel_order',jsonb_build_object('order_id',p_order_id));
  update public.orders set status='cancelled', updated_at=now()
  where id=p_order_id and status in ('pending','cooking','served')
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from public.order_stock_requirements(p_order_id) agg
  where mi.id=agg.menu_item_id and mi.stock is not null;
  return true;
end $$;;
create or replace function public.merchant_undo_order_status(
  p_merchant_token text, p_order_id uuid,
  p_expected_status text, p_restore_status text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_cur text; r record; m public.menu_items;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_undo_order_status',jsonb_build_object('order_id',p_order_id));
  if not ((p_expected_status='cooking' and p_restore_status='pending')
       or (p_expected_status='done' and p_restore_status in ('cooking','served'))
       or (p_expected_status='cancelled'
           and p_restore_status in ('pending','cooking','served'))) then
    return false;
  end if;
  select status into v_cur from public.orders where id=p_order_id for update;
  if v_cur is distinct from p_expected_status then return false; end if;
  if p_expected_status='cancelled' then
    for r in select menu_item_id,qty
             from public.order_stock_requirements(p_order_id) loop
      select * into m from public.menu_items where id=r.menu_item_id for update;
      if m.stock is not null and m.stock < r.qty then return false; end if;
    end loop;
    update public.menu_items mi set stock=mi.stock-agg.qty
    from public.order_stock_requirements(p_order_id) agg
    where mi.id=agg.menu_item_id and mi.stock is not null;
  end if;
  update public.orders set status=p_restore_status, updated_at=now(),
    accepted_at=case when p_restore_status='pending' then null
                     else accepted_at end
  where id=p_order_id;
  return true;
end $$;;
create or replace function public.merchant_adjust_stock(
  p_merchant_token text, p_id uuid, p_delta int)
returns int language plpgsql security definer set search_path = public as $$
declare v_stock int;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_adjust_stock',jsonb_build_object('id',p_id));
  update public.menu_items
  set stock=case when stock is null then null
                 else greatest(0,stock+coalesce(p_delta,0)) end,
      updated_at=now()
  where id=p_id returning stock into v_stock;
  return v_stock;
end $$;;
create or replace function public.merchant_restock_all(
  p_merchant_token text, p_qty int)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_restock_all','{}'::jsonb);
  update public.menu_items set stock=greatest(0,coalesce(p_qty,0)),
    updated_at=now()
  where stock is not null or default_stock is not null;
  get diagnostics v_n=row_count; return v_n;
end $$;;
create or replace function public.merchant_reset_daily_stock(
  p_merchant_token text)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_reset_daily_stock','{}'::jsonb);
  update public.menu_items set stock=default_stock, updated_at=now()
  where default_stock is not null;
  get diagnostics v_n=row_count; return v_n;
end $$;;
create or replace function public.merchant_upsert_menu_item(
  p_merchant_token text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row public.menu_items; v_price numeric;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_upsert_menu_item','{}'::jsonb);
  v_price := round(coalesce((p_item->>'price')::numeric,-1),2);
  if coalesce(btrim(p_item->>'name'),'')='' or v_price<0 or v_price>10000 then
    raise exception 'INVALID_MENU_ITEM';
  end if;
  insert into public.menu_items
    (id,name,name_en,price,category,category_en,category_emoji,emoji,
     image_url,description,sort_order,stock,default_stock,available,toppings,combo_components)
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
    coalesce(p_item->'toppings','[]'::jsonb),
    coalesce(p_item->'combo_components','[]'::jsonb))
  on conflict (id) do update set
    name=excluded.name,name_en=excluded.name_en,price=excluded.price,
    category=excluded.category,category_en=excluded.category_en,
    category_emoji=excluded.category_emoji,emoji=excluded.emoji,
    image_url=excluded.image_url,description=excluded.description,
    sort_order=excluded.sort_order,stock=excluded.stock,
    default_stock=excluded.default_stock,available=excluded.available,
    toppings=excluded.toppings,
    combo_components=excluded.combo_components,updated_at=now()
  returning * into v_row;
  return to_jsonb(v_row);
end $$;;
create or replace function public.merchant_delete_menu_item(
  p_merchant_token text, p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_delete_menu_item',jsonb_build_object('id',p_id));
  delete from public.menu_items where id=p_id;
  return found;
end $$;;
create or replace function public.merchant_save_closing(
  p_merchant_token text, p_business_date date, p_totals jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row public.daily_closings;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_save_closing','{}'::jsonb);
  insert into public.daily_closings(business_date,totals)
  values (p_business_date,coalesce(p_totals,'{}'::jsonb))
  on conflict (business_date) do update set totals=excluded.totals,
    updated_at=now()
  returning * into v_row;
  return to_jsonb(v_row);
end $$;;
create or replace function public.merchant_save_remark_settings(
  p_merchant_token text, p_value jsonb)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_save_remark_settings','{}'::jsonb);
  insert into public.shop_settings(key,value)
  values ('remark_presets',coalesce(p_value,'{}'::jsonb))
  on conflict (key) do update set value=excluded.value,updated_at=now();
  return true;
end $$;;
create or replace function public.merchant_restore_backup(
  p_merchant_token text, p_backup jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_menu int:=0; v_orders int:=0; v_closings int:=0;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_restore_backup','{}'::jsonb);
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
end $$;;
create or replace function public.merchant_save_table_count(
  p_merchant_token text, p_count int)
returns int language plpgsql security definer set search_path = public as $$
declare v_count int := least(50,greatest(1,coalesce(p_count,14)));
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_save_table_count','{}'::jsonb);
  insert into public.shop_settings(key,value)
  values ('table_count',jsonb_build_object('count',v_count))
  on conflict (key) do update set value=excluded.value,updated_at=now();
  return v_count;
end $$;;
create or replace function public.merchant_save_dashboard_settings(
  p_merchant_token text, p_value jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_save_dashboard_settings','{}'::jsonb);
  insert into public.shop_settings(key, value)
  values ('dashboard_widgets', coalesce(p_value, '{}'::jsonb))
  on conflict (key) do update set value = excluded.value;
  return coalesce(p_value, '{}'::jsonb);
end $$;;
create or replace function public.merchant_change_pin(
  p_merchant_token text, p_new_pin text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_salt text := replace(gen_random_uuid()::text,'-','');
begin
  if not public.verify_merchant(p_merchant_token) then return false; end if;
  if public.merchant_role(p_merchant_token) <> 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_change_pin','{}'::jsonb);
  if p_new_pin !~ '^\d{4,8}$' then return false; end if;
  insert into public.merchant_auth(id,pin_salt,pin_hash,failed,locked_until)
  values (true,v_salt,public.merchant_pin_digest(v_salt,p_new_pin),0,null)
  on conflict (id) do update set pin_salt=excluded.pin_salt,
    pin_hash=excluded.pin_hash, failed=0, locked_until=null, updated_at=now();
  delete from public.merchant_sessions
  where token_hash <> encode(sha256(convert_to(p_merchant_token,'UTF8')),'hex');
  return true;
end $$;;
create or replace function public.merchant_set_paid(
  p_merchant_token text, p_order_id uuid, p_paid boolean,
  p_expected_paid boolean default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_set_paid',jsonb_build_object('order_id',p_order_id));
  update public.orders
  set paid=p_paid, paid_method=case when p_paid then 'cash' else '' end,
      updated_at=now()
  where id=p_order_id and status='done'
    and (p_expected_paid is null
         or coalesce(paid,false)=p_expected_paid)
  returning id into v_id;
  return v_id is not null;
end $$;;
create or replace function public.merchant_modify_order_v2(
  p_merchant_token text, p_order_id uuid, p_items jsonb, p_total numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_order public.orders;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_modify_order_v2',jsonb_build_object('order_id',p_order_id));
  select * into v_order from public.orders where id=p_order_id for update;
  if not found or v_order.status not in ('pending','cooking')
     or coalesce(v_order.paid,false) then return null; end if;
  return public.apply_order_modify(p_order_id,p_items);
end $$;;
create or replace function public.merchant_release_table_session(
  p_merchant_token text, p_table_no text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_release_table_session','{}'::jsonb);
  perform pg_advisory_xact_lock(hashtext('table-session:'||coalesce(p_table_no,'')));
  update public.table_sessions set released_at=now()
  where table_no=p_table_no and released_at is null;
  return found;
end $$;;
create or replace function public.merchant_set_order_status(
  p_merchant_token text, p_order_id uuid, p_status text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_cur text;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_set_order_status',jsonb_build_object('order_id',p_order_id,'status',p_status));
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
end $$;;

-- Fix place_order ambiguous m.id (2026-12-22): rename PL/pgSQL variable m -> v_menu, table alias m -> mi.
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_menu public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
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
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items mi
               on mi.id = (e->>'menu_item_id')::uuid
             where not mi.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_menu from public.menu_items where id = r.mid for update;
    if not v_menu.available or (v_menu.stock is not null and v_menu.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_menu.name_en,''),v_menu.name), v_menu.name;
    end if;
    if v_menu.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = r.mid;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,
          left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16))
  returning * into v_order;
  insert into public.order_items
    (order_id,menu_item_id,name,name_en,price,qty,remark,toppings)
  select v_order.id,(e->>'menu_item_id')::uuid,e->>'name',
         coalesce(e->>'name_en',''),(e->>'price')::numeric,
         (e->>'qty')::int,coalesce(e->>'remark',''),
         coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(v_items) e;
  return to_jsonb(v_order) - 'session_token';
end $$;;
grant execute on function public.place_order(text,numeric,jsonb,text,uuid)
  to anon, authenticated;

-- Session ended rescan (2026-12-22): after paid/release, joined phones
-- are disconnected. Their device tokens are revoked (hash only) for
-- that table; place_order/modify_order reject them with SESSION_ENDED
-- and table_session_status reports ended=true so the customer page
-- shows "rescan table QR". A fresh scan rotates the device token in
-- the frontend, so the new token can open/join the next session.
-- Pure-cancel close (no paid round) does NOT revoke: the customer can
-- reorder immediately. Deploy order: frontend first, then this segment.
create table if not exists public.table_session_revocations (
  table_no text not null,
  token_hash text not null,
  session_started_at timestamptz,
  released_at timestamptz not null default now(),
  primary key (table_no, token_hash)
);
alter table public.table_session_revocations enable row level security;
revoke all on public.table_session_revocations
  from public, anon, authenticated;

create or replace function public.revoke_table_session_tokens(p_table_no text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.table_sessions;
begin
  select * into s from public.table_sessions where table_no = p_table_no;
  if not found then return; end if;
  insert into public.table_session_revocations
    (table_no, token_hash, session_started_at, released_at)
  select distinct on (token_hash)
         p_table_no, token_hash, s.started_at, now()
  from (
    select encode(sha256(convert_to(t, 'UTF8')), 'hex') as token_hash
    from jsonb_array_elements_text(
      jsonb_build_array(s.owner_token)
      || coalesce(s.authorized_tokens, '[]'::jsonb)) t
    where t is not null and length(t) >= 16
  ) deduped
  on conflict (table_no, token_hash) do update set
    session_started_at = excluded.session_started_at,
    released_at = excluded.released_at;
end $$;
revoke all on function public.revoke_table_session_tokens(text)
  from public, anon, authenticated;

create or replace function public.table_token_revoked(
  p_table_no text, p_session_token text)
returns boolean language sql security definer set search_path = public as $$
  select p_session_token is not null and exists (
    select 1 from public.table_session_revocations
    where table_no = p_table_no
      and token_hash = encode(sha256(convert_to(p_session_token, 'UTF8')), 'hex'));
$$;
revoke all on function public.table_token_revoked(text, text)
  from public, anon, authenticated;

-- Close + revoke when no open round remains. p_require_paid=true is
-- for cancel paths: only revoke if a paid round settled the table.
create or replace function public.close_table_session_if_settled(
  p_table_no text, p_require_paid boolean default false)
returns boolean language plpgsql security definer set search_path = public as $$
declare s public.table_sessions; v_open boolean; v_paid boolean;
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no, '')));
  select * into s from public.table_sessions
  where table_no = p_table_no for update;
  if not found or s.released_at is not null then return false; end if;
  select bool_or(status in ('pending','cooking','served')
                 or (status = 'done' and coalesce(paid,false) = false)),
         bool_or(status = 'done' and coalesce(paid,false))
    into v_open, v_paid
  from public.orders
  where table_no = p_table_no
    and session_token in (
      select jsonb_array_elements_text(
        jsonb_build_array(s.owner_token)
        || coalesce(s.authorized_tokens, '[]'::jsonb)));
  if coalesce(v_open, false) then return false; end if;
  if p_require_paid and not coalesce(v_paid, false) then return false; end if;
  perform public.revoke_table_session_tokens(p_table_no);
  update public.table_sessions set released_at = now()
  where table_no = p_table_no;
  return true;
end $$;
revoke all on function public.close_table_session_if_settled(text, boolean)
  from public, anon, authenticated;

-- Backfill: tables already released with a paid round revoke old phones.
do $$
declare r record;
begin
  for r in
    select ts.table_no from public.table_sessions ts
    where ts.released_at is not null
      and exists (
        select 1 from public.orders o
        where o.table_no = ts.table_no
          and o.status = 'done' and coalesce(o.paid,false)
          and o.session_token in (
            select jsonb_array_elements_text(
              jsonb_build_array(ts.owner_token)
              || coalesce(ts.authorized_tokens, '[]'::jsonb))))
  loop
    perform public.revoke_table_session_tokens(r.table_no);
  end loop;
end $$;

create or replace function public.table_session_status(
  p_table_no text, p_session_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s public.table_sessions;
  v_active boolean;
  v_mine boolean;
  v_join_open boolean;
  v_ended boolean;
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  v_active := public.table_session_is_active(p_table_no);
  select * into s from public.table_sessions where table_no = p_table_no;
  v_mine := v_active and s.table_no is not null and (
    s.owner_token = p_session_token
    or coalesce(s.authorized_tokens,'[]'::jsonb) @> jsonb_build_array(p_session_token));
  v_join_open := v_active and s.join_window_until is not null
                 and s.join_window_until > now();
  v_ended := not coalesce(v_mine,false)
             and public.table_token_revoked(p_table_no, p_session_token);
  return jsonb_build_object(
    'table_no', p_table_no,
    'active', v_active,
    'mine', coalesce(v_mine,false),
    'joined', coalesce(v_mine,false),
    'ended', coalesce(v_ended,false),
    'released_at', case when v_ended then s.released_at else null end,
    'join_open', coalesce(v_join_open,false),
    'join_window_until', case when v_active then s.join_window_until else null end,
    'can_order', not coalesce(v_ended,false)
                 and ((not v_active) or coalesce(v_mine,false)
                      or coalesce(v_join_open,false)),
    'device_count', case when v_active then
      (select count(distinct t) from jsonb_array_elements_text(
        jsonb_build_array(s.owner_token) || coalesce(s.authorized_tokens,'[]'::jsonb)) t)
      else 0 end,
    'started_at', case when v_active then s.started_at else null end,
    'last_order_at', case when v_active then s.last_order_at else null end,
    'expires_at', case when v_active then s.expires_at else null end);
end $$;
grant execute on function public.table_session_status(text,text)
  to anon, authenticated;

create or replace function public.merchant_release_table_session(
  p_merchant_token text, p_table_no text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_release_table_session','{}'::jsonb);
  perform pg_advisory_xact_lock(hashtext('table-session:'||coalesce(p_table_no,'')));
  perform public.revoke_table_session_tokens(p_table_no);
  update public.table_sessions set released_at=now()
  where table_no=p_table_no and released_at is null;
  return found;
end $$;
grant execute on function public.merchant_release_table_session(text,text)
  to anon, authenticated;

-- Legacy anon release stays revoked; redefined only to revoke tokens.
create or replace function public.release_table_session(p_table_no text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  perform public.revoke_table_session_tokens(p_table_no);
  update public.table_sessions set released_at = now()
  where table_no = p_table_no and released_at is null;
  return found;
end $$;
revoke all on function public.release_table_session(text)
  from public, anon, authenticated;

create or replace function public.merchant_set_paid(
  p_merchant_token text, p_order_id uuid, p_paid boolean,
  p_expected_paid boolean default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_table text;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_set_paid',jsonb_build_object('order_id',p_order_id));
  select table_no into v_table from public.orders where id=p_order_id;
  if v_table is not null then
    perform pg_advisory_xact_lock(hashtext('table-session:'||v_table));
  end if;
  update public.orders
  set paid=p_paid, paid_method=case when p_paid then 'cash' else '' end,
      updated_at=now()
  where id=p_order_id and status='done'
    and (p_expected_paid is null
         or coalesce(paid,false)=p_expected_paid)
  returning id into v_id;
  if v_id is not null and p_paid and v_table is not null then
    perform public.close_table_session_if_settled(v_table, false);
  end if;
  return v_id is not null;
end $$;
grant execute on function public.merchant_set_paid(text,uuid,boolean,boolean)
  to anon, authenticated;

create or replace function public.merchant_cancel_order(
  p_merchant_token text, p_order_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_table text;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_cancel_order',jsonb_build_object('order_id',p_order_id));
  select table_no into v_table from public.orders where id=p_order_id;
  if v_table is not null then
    perform pg_advisory_xact_lock(hashtext('table-session:'||v_table));
  end if;
  update public.orders set status='cancelled', updated_at=now()
  where id=p_order_id and status in ('pending','cooking','served')
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from public.order_stock_requirements(p_order_id) agg
  where mi.id=agg.menu_item_id and mi.stock is not null;
  if v_table is not null then
    perform public.close_table_session_if_settled(v_table, true);
  end if;
  return true;
end $$;
grant execute on function public.merchant_cancel_order(text,uuid)
  to anon, authenticated;

create or replace function public.cancel_order(
  p_order_id uuid, p_from_customer boolean default false,
  p_session_token text default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_table text;
begin
  if not coalesce(p_from_customer,false) then return false; end if;
  select table_no into v_table from public.orders where id = p_order_id;
  if v_table is not null then
    perform pg_advisory_xact_lock(hashtext('table-session:'||v_table));
  end if;
  update public.orders set status = 'cancelled', updated_at = now()
  where id = p_order_id and status = 'pending'
    and session_token is not null and session_token = p_session_token
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from public.order_stock_requirements(p_order_id) agg
  where mi.id = agg.menu_item_id and mi.stock is not null;
  if v_table is not null then
    perform public.close_table_session_if_settled(v_table, true);
  end if;
  return true;
end $$;
grant execute on function public.cancel_order(uuid,boolean,text)
  to anon, authenticated;

create or replace function public.modify_order(
  p_order_id uuid, p_items jsonb, p_total numeric,
  p_session_token text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_order public.orders; s public.table_sessions; v_mine boolean;
begin
  select * into v_order from public.orders where id = p_order_id for update;
  if not found or v_order.status <> 'pending' then return null; end if;
  if v_order.session_token is null
     or v_order.session_token is distinct from p_session_token then
    return null;
  end if;
  select * into s from public.table_sessions
  where table_no = v_order.table_no;
  v_mine := found and s.released_at is null and s.expires_at > now() and (
    s.owner_token = p_session_token
    or coalesce(s.authorized_tokens,'[]'::jsonb)
       @> jsonb_build_array(p_session_token));
  if not coalesce(v_mine,false)
     and public.table_token_revoked(v_order.table_no, p_session_token) then
    raise exception 'SESSION_ENDED';
  end if;
  return public.apply_order_modify(p_order_id, p_items);
end $$;
grant execute on function public.modify_order(uuid,jsonb,numeric,text)
  to anon, authenticated;

create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_menu public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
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
    elsif public.table_token_revoked(p_table_no, p_session_token) then
      raise exception 'SESSION_ENDED';
    elsif s.join_window_until is not null and s.join_window_until > now() then
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    else
      raise exception 'TABLE_IN_USE';
    end if;
  elsif public.table_token_revoked(p_table_no, p_session_token) then
    raise exception 'SESSION_ENDED';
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
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items mi
               on mi.id = (e->>'menu_item_id')::uuid
             where not mi.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_menu from public.menu_items where id = r.mid for update;
    if not v_menu.available or (v_menu.stock is not null and v_menu.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_menu.name_en,''),v_menu.name), v_menu.name;
    end if;
    if v_menu.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = r.mid;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,
          left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16))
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

-- Device hash block 30min (2026-12-22): after paid/release, the same
-- device_hash cannot start a new order at the same table for 30 min.
-- Exceptions: merchant releases the block, or a different device opens
-- a new session and this device joins inside the join window (after
-- rescanning, which rotates its session token). device_hash is the
-- stable per-device hash sent by the frontend (p_device_hash), stored
-- on orders.device_hash; clearing browser storage mints a new device.
create table if not exists public.blocked_devices (
  table_no text not null,
  device_hash text not null,
  blocked_until timestamptz not null,
  reason text not null default 'paid_or_release',
  created_at timestamptz not null default now(),
  primary key (table_no, device_hash)
);
alter table public.blocked_devices enable row level security;
revoke all on public.blocked_devices from public, anon, authenticated;

alter table public.table_sessions
  add column if not exists owner_device_hash text;
update public.table_sessions ts
set owner_device_hash = (
  select o.device_hash from public.orders o
  where o.table_no = ts.table_no
    and o.session_token = ts.owner_token
    and o.device_hash is not null
  order by o.created_at limit 1)
where ts.owner_device_hash is null;

create or replace function public.block_table_session_devices(p_table_no text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.table_sessions;
begin
  select * into s from public.table_sessions where table_no = p_table_no;
  if not found then return; end if;
  insert into public.blocked_devices
    (table_no, device_hash, blocked_until, reason)
  select distinct p_table_no, o.device_hash,
         now() + interval '30 minutes', 'paid_or_release'
  from public.orders o
  where o.table_no = p_table_no
    and o.device_hash is not null and length(o.device_hash) >= 8
    and o.session_token in (
      select jsonb_array_elements_text(
        jsonb_build_array(s.owner_token)
        || coalesce(s.authorized_tokens, '[]'::jsonb)))
  on conflict (table_no, device_hash) do update set
    blocked_until = excluded.blocked_until,
    reason = excluded.reason, created_at = now();
end $$;
revoke all on function public.block_table_session_devices(text)
  from public, anon, authenticated;

create or replace function public.device_blocked_until(
  p_table_no text, p_device_hash text)
returns timestamptz language sql security definer set search_path = public as $$
  select blocked_until from public.blocked_devices
  where table_no = p_table_no and device_hash = p_device_hash
    and blocked_until > now();
$$;
revoke all on function public.device_blocked_until(text, text)
  from public, anon, authenticated;

-- Settled close now also blocks the sitting's devices for 30 min.
create or replace function public.close_table_session_if_settled(
  p_table_no text, p_require_paid boolean default false)
returns boolean language plpgsql security definer set search_path = public as $$
declare s public.table_sessions; v_open boolean; v_paid boolean;
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no, '')));
  select * into s from public.table_sessions
  where table_no = p_table_no for update;
  if not found or s.released_at is not null then return false; end if;
  select bool_or(status in ('pending','cooking','served')
                 or (status = 'done' and coalesce(paid,false) = false)),
         bool_or(status = 'done' and coalesce(paid,false))
    into v_open, v_paid
  from public.orders
  where table_no = p_table_no
    and session_token in (
      select jsonb_array_elements_text(
        jsonb_build_array(s.owner_token)
        || coalesce(s.authorized_tokens, '[]'::jsonb)));
  if coalesce(v_open, false) then return false; end if;
  if p_require_paid and not coalesce(v_paid, false) then return false; end if;
  perform public.revoke_table_session_tokens(p_table_no);
  perform public.block_table_session_devices(p_table_no);
  update public.table_sessions set released_at = now()
  where table_no = p_table_no;
  return true;
end $$;
revoke all on function public.close_table_session_if_settled(text, boolean)
  from public, anon, authenticated;

create or replace function public.merchant_release_table_session(
  p_merchant_token text, p_table_no text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_release_table_session','{}'::jsonb);
  perform pg_advisory_xact_lock(hashtext('table-session:'||coalesce(p_table_no,'')));
  perform public.revoke_table_session_tokens(p_table_no);
  perform public.block_table_session_devices(p_table_no);
  update public.table_sessions set released_at=now()
  where table_no=p_table_no and released_at is null;
  return found;
end $$;
grant execute on function public.merchant_release_table_session(text,text)
  to anon, authenticated;

create or replace function public.release_table_session(p_table_no text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  perform public.revoke_table_session_tokens(p_table_no);
  perform public.block_table_session_devices(p_table_no);
  update public.table_sessions set released_at = now()
  where table_no = p_table_no and released_at is null;
  return found;
end $$;
revoke all on function public.release_table_session(text)
  from public, anon, authenticated;

create or replace function public.merchant_list_device_blocks(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'table_no', table_no, 'device_hash', device_hash,
           'blocked_until', blocked_until) order by blocked_until), '[]'::jsonb)
    into v_out
  from public.blocked_devices where blocked_until > now();
  return v_out;
end $$;
grant execute on function public.merchant_list_device_blocks(text)
  to anon, authenticated;

create or replace function public.merchant_release_device_block(
  p_merchant_token text, p_table_no text, p_device_hash text default null)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_release_device_block',
    jsonb_build_object('table_no',p_table_no));
  delete from public.blocked_devices
  where table_no = p_table_no
    and (p_device_hash is null or device_hash = p_device_hash);
  return found;
end $$;
grant execute on function public.merchant_release_device_block(text,text,text)
  to anon, authenticated;

drop function if exists public.table_session_status(text, text);
create or replace function public.table_session_status(
  p_table_no text, p_session_token text, p_device_hash text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s public.table_sessions;
  v_active boolean;
  v_mine boolean;
  v_join_open boolean;
  v_ended boolean;
  v_blocked_until timestamptz;
  v_joinable boolean;
  v_device_blocked boolean;
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  v_active := public.table_session_is_active(p_table_no);
  select * into s from public.table_sessions where table_no = p_table_no;
  v_mine := v_active and s.table_no is not null and (
    s.owner_token = p_session_token
    or coalesce(s.authorized_tokens,'[]'::jsonb) @> jsonb_build_array(p_session_token));
  v_join_open := v_active and s.join_window_until is not null
                 and s.join_window_until > now();
  v_ended := not coalesce(v_mine,false)
             and public.table_token_revoked(p_table_no, p_session_token);
  v_blocked_until := public.device_blocked_until(p_table_no, p_device_hash);
  v_joinable := v_active and coalesce(v_join_open,false)
                and s.owner_device_hash is not null
                and p_device_hash is not null
                and s.owner_device_hash <> p_device_hash;
  v_device_blocked := v_blocked_until is not null
                      and not coalesce(v_mine,false)
                      and not coalesce(v_joinable,false);
  return jsonb_build_object(
    'table_no', p_table_no,
    'active', v_active,
    'mine', coalesce(v_mine,false),
    'joined', coalesce(v_mine,false),
    'ended', coalesce(v_ended,false),
    'released_at', case when v_ended then s.released_at else null end,
    'device_blocked', coalesce(v_device_blocked,false),
    'blocked_until', case when v_device_blocked then v_blocked_until else null end,
    'join_open', coalesce(v_join_open,false),
    'join_window_until', case when v_active then s.join_window_until else null end,
    'can_order', not coalesce(v_ended,false)
                 and not coalesce(v_device_blocked,false)
                 and ((not v_active) or coalesce(v_mine,false)
                      or coalesce(v_join_open,false)),
    'device_count', case when v_active then
      (select count(distinct t) from jsonb_array_elements_text(
        jsonb_build_array(s.owner_token) || coalesce(s.authorized_tokens,'[]'::jsonb)) t)
      else 0 end,
    'started_at', case when v_active then s.started_at else null end,
    'last_order_at', case when v_active then s.last_order_at else null end,
    'expires_at', case when v_active then s.expires_at else null end);
end $$;
grant execute on function public.table_session_status(text,text,text)
  to anon, authenticated;

drop function if exists public.place_order(text,numeric,jsonb,text,uuid);
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null, p_device_hash text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_menu public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
  v_hash text; v_blocked_until timestamptz; v_joinable boolean;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
     or p_session_token is null or length(p_session_token) < 16 then
    raise exception 'TABLE_IN_USE';
  end if;
  v_hash := coalesce(nullif(btrim(p_device_hash), ''),
    left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16));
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
  v_blocked_until := public.device_blocked_until(p_table_no, v_hash);
  if public.table_session_is_active(p_table_no) then
    select * into s from public.table_sessions
    where table_no = p_table_no for update;
    if s.owner_token = p_session_token
       or coalesce(s.authorized_tokens,'[]'::jsonb)
          @> jsonb_build_array(p_session_token) then
      delete from public.blocked_devices
      where table_no = p_table_no and device_hash = v_hash;
      update public.table_sessions set last_order_at = now(),
        expires_at = now() + interval '6 hours' where table_no = p_table_no;
    elsif public.table_token_revoked(p_table_no, p_session_token) then
      raise exception 'SESSION_ENDED';
    elsif s.join_window_until is not null and s.join_window_until > now() then
      v_joinable := s.owner_device_hash is not null
                    and s.owner_device_hash <> v_hash;
      if v_blocked_until is not null and not v_joinable then
        raise exception 'DEVICE_BLOCKED';
      end if;
      delete from public.blocked_devices
      where table_no = p_table_no and device_hash = v_hash;
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    elsif v_blocked_until is not null then
      raise exception 'DEVICE_BLOCKED';
    else
      raise exception 'TABLE_IN_USE';
    end if;
  elsif public.table_token_revoked(p_table_no, p_session_token) then
    raise exception 'SESSION_ENDED';
  elsif v_blocked_until is not null then
    raise exception 'DEVICE_BLOCKED';
  else
    insert into public.table_sessions
      (table_no,owner_token,owner_device_hash,authorized_tokens,
       join_window_until,started_at,last_order_at,expires_at,released_at)
    values (p_table_no,p_session_token,v_hash,
            jsonb_build_array(p_session_token),
            now() + interval '5 minutes',now(),now(),
            now() + interval '6 hours',null)
    on conflict (table_no) do update set
      owner_token = excluded.owner_token,
      owner_device_hash = excluded.owner_device_hash,
      authorized_tokens = excluded.authorized_tokens,
      join_window_until = excluded.join_window_until,
      started_at = excluded.started_at,
      last_order_at = excluded.last_order_at,
      expires_at = excluded.expires_at, released_at = null;
  end if;
  v_items := public.priced_order_items(p_items, true);
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items mi
               on mi.id = (e->>'menu_item_id')::uuid
             where not mi.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_menu from public.menu_items where id = r.mid for update;
    if not v_menu.available or (v_menu.stock is not null and v_menu.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_menu.name_en,''),v_menu.name), v_menu.name;
    end if;
    if v_menu.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = r.mid;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,v_hash)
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
grant execute on function
  public.place_order(text,numeric,jsonb,text,uuid,text)
  to anon, authenticated;

-- Device cooldown adjustable (2026-12-22): merchant Settings
-- 0/15/30/60 minutes, default 30, stored in shop_settings
-- key device_cooldown_minutes = {"minutes": n}. 0 disables blocking
-- (token revocation/rescan still applies).
create or replace function public.device_cooldown_minutes()
returns int language sql security definer set search_path = public as $$
  select case when v in (0,15,30,60) then v else 30 end
  from (select coalesce(
    (select (value->>'minutes')::int from public.shop_settings
     where key = 'device_cooldown_minutes'), 30) as v) t;
$$;
revoke all on function public.device_cooldown_minutes()
  from public, anon, authenticated;

create or replace function public.merchant_save_device_cooldown(
  p_merchant_token text, p_minutes int)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int := case when p_minutes in (0,15,30,60)
                         then p_minutes else 30 end;
begin
  if public.merchant_role(p_merchant_token) is distinct from 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key, value)
  values ('device_cooldown_minutes', jsonb_build_object('minutes', v_n))
  on conflict (key) do update set value = excluded.value,
    updated_at = now();
  perform public.log_operation(p_merchant_token, 'device_cooldown',
    jsonb_build_object('minutes', v_n));
  return v_n;
end $$;
grant execute on function public.merchant_save_device_cooldown(text,int)
  to anon, authenticated;

create or replace function public.public_shop_settings()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'remark_presets',
      (select value from public.shop_settings where key = 'remark_presets'),
    'table_count',
      (select value from public.shop_settings where key = 'table_count'),
    'low_stock_threshold',
      (select value from public.shop_settings
       where key = 'low_stock_threshold'),
    'device_cooldown_minutes',
      (select value from public.shop_settings
       where key = 'device_cooldown_minutes'))
$$;
grant execute on function public.public_shop_settings()
  to anon, authenticated;

create or replace function public.block_table_session_devices(p_table_no text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.table_sessions; v_minutes int;
begin
  v_minutes := public.device_cooldown_minutes();
  if v_minutes = 0 then return; end if;
  select * into s from public.table_sessions where table_no = p_table_no;
  if not found then return; end if;
  insert into public.blocked_devices
    (table_no, device_hash, blocked_until, reason)
  select distinct p_table_no, o.device_hash,
         now() + make_interval(mins => v_minutes), 'paid_or_release'
  from public.orders o
  where o.table_no = p_table_no
    and o.device_hash is not null and length(o.device_hash) >= 8
    and o.session_token in (
      select jsonb_array_elements_text(
        jsonb_build_array(s.owner_token)
        || coalesce(s.authorized_tokens, '[]'::jsonb)))
  on conflict (table_no, device_hash) do update set
    blocked_until = excluded.blocked_until,
    reason = excluded.reason, created_at = now();
end $$;
revoke all on function public.block_table_session_devices(text)
  from public, anon, authenticated;

-- Merchant cancel blocks + whitelist (2026-12-22): merchant
-- cancel/reject blocks that order's device_hash at the same table for
-- the cooldown minutes. Whitelisted devices skip cooldown entirely
-- (order-card Whitelist button; Settings list/remove). Undo cancel
-- restores the order, unblocks the device, un-revokes its token and
-- reopens the table session.
create table if not exists public.whitelisted_devices (
  device_hash text primary key,
  label text not null default '',
  created_at timestamptz not null default now()
);
alter table public.whitelisted_devices enable row level security;
revoke all on public.whitelisted_devices from public, anon, authenticated;

create or replace function public.device_whitelisted(p_device_hash text)
returns boolean language sql security definer set search_path = public as $$
  select p_device_hash is not null and exists (
    select 1 from public.whitelisted_devices
    where device_hash = p_device_hash);
$$;
revoke all on function public.device_whitelisted(text)
  from public, anon, authenticated;

create or replace function public.device_blocked_until(
  p_table_no text, p_device_hash text)
returns timestamptz language sql security definer set search_path = public as $$
  select blocked_until from public.blocked_devices
  where table_no = p_table_no and device_hash = p_device_hash
    and blocked_until > now()
    and not public.device_whitelisted(p_device_hash);
$$;
revoke all on function public.device_blocked_until(text, text)
  from public, anon, authenticated;

create or replace function public.block_one_device(
  p_table_no text, p_device_hash text)
returns void language plpgsql security definer set search_path = public as $$
declare v_minutes int;
begin
  v_minutes := public.device_cooldown_minutes();
  if v_minutes = 0 or p_device_hash is null
     or length(p_device_hash) < 8
     or public.device_whitelisted(p_device_hash) then
    return;
  end if;
  insert into public.blocked_devices
    (table_no, device_hash, blocked_until, reason)
  values (p_table_no, p_device_hash,
          now() + make_interval(mins => v_minutes), 'paid_or_release')
  on conflict (table_no, device_hash) do update set
    blocked_until = excluded.blocked_until,
    reason = excluded.reason, created_at = now();
end $$;
revoke all on function public.block_one_device(text, text)
  from public, anon, authenticated;

create or replace function public.merchant_whitelist_device(
  p_merchant_token text, p_device_hash text, p_label text default '')
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  if p_device_hash is null or length(p_device_hash) < 8 then
    return false;
  end if;
  insert into public.whitelisted_devices(device_hash, label)
  values (p_device_hash, coalesce(p_label,''))
  on conflict (device_hash) do update set label = excluded.label;
  delete from public.blocked_devices where device_hash = p_device_hash;
  perform public.log_operation(p_merchant_token,'merchant_whitelist_device',
    jsonb_build_object('device_hash', left(p_device_hash,8)));
  return true;
end $$;
grant execute on function public.merchant_whitelist_device(text,text,text)
  to anon, authenticated;

create or replace function public.merchant_list_whitelisted_devices(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'device_hash', device_hash, 'label', label,
           'created_at', created_at) order by created_at), '[]'::jsonb)
    into v_out
  from public.whitelisted_devices;
  return v_out;
end $$;
grant execute on function public.merchant_list_whitelisted_devices(text)
  to anon, authenticated;

create or replace function public.merchant_remove_whitelisted_device(
  p_merchant_token text, p_device_hash text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if public.merchant_role(p_merchant_token) is distinct from 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  delete from public.whitelisted_devices where device_hash = p_device_hash;
  perform public.log_operation(p_merchant_token,
    'merchant_remove_whitelisted_device',
    jsonb_build_object('device_hash', left(coalesce(p_device_hash,''),8)));
  return found;
end $$;
grant execute on function public.merchant_remove_whitelisted_device(text,text)
  to anon, authenticated;

-- Merchant cancel/reject: block that device at this table.
create or replace function public.merchant_cancel_order(
  p_merchant_token text, p_order_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_table text; v_hash text;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_cancel_order',jsonb_build_object('order_id',p_order_id));
  select table_no, device_hash into v_table, v_hash
  from public.orders where id=p_order_id;
  if v_table is not null then
    perform pg_advisory_xact_lock(hashtext('table-session:'||v_table));
  end if;
  update public.orders set status='cancelled', updated_at=now()
  where id=p_order_id and status in ('pending','cooking','served')
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from public.order_stock_requirements(p_order_id) agg
  where mi.id=agg.menu_item_id and mi.stock is not null;
  perform public.block_one_device(v_table, v_hash);
  if v_table is not null then
    perform public.close_table_session_if_settled(v_table, true);
  end if;
  return true;
end $$;
grant execute on function public.merchant_cancel_order(text,uuid)
  to anon, authenticated;

-- Undo cancel: restore order + unblock + un-revoke + reopen session.
create or replace function public.merchant_undo_order_status(
  p_merchant_token text, p_order_id uuid,
  p_expected_status text, p_restore_status text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_cur text; r record; m public.menu_items; v_order public.orders;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_undo_order_status',jsonb_build_object('order_id',p_order_id));
  if not ((p_expected_status='cooking' and p_restore_status='pending')
       or (p_expected_status='done' and p_restore_status in ('cooking','served'))
       or (p_expected_status='cancelled'
           and p_restore_status in ('pending','cooking','served'))) then
    return false;
  end if;
  select * into v_order from public.orders where id=p_order_id for update;
  if not found or v_order.status is distinct from p_expected_status then
    return false;
  end if;
  v_cur := v_order.status;
  if p_expected_status='cancelled' then
    for r in select menu_item_id,qty
             from public.order_stock_requirements(p_order_id) loop
      select * into m from public.menu_items where id=r.menu_item_id for update;
      if m.stock is not null and m.stock < r.qty then return false; end if;
    end loop;
    update public.menu_items mi set stock=mi.stock-agg.qty
    from public.order_stock_requirements(p_order_id) agg
    where mi.id=agg.menu_item_id and mi.stock is not null;
  end if;
  update public.orders set status=p_restore_status, updated_at=now(),
    accepted_at=case when p_restore_status='pending' then null
                     else accepted_at end
  where id=p_order_id;
  if p_expected_status='cancelled' then
    delete from public.blocked_devices
    where table_no = v_order.table_no
      and device_hash = v_order.device_hash;
    if v_order.session_token is not null then
      delete from public.table_session_revocations
      where table_no = v_order.table_no
        and token_hash = encode(
          sha256(convert_to(v_order.session_token,'UTF8')),'hex');
      update public.table_sessions set
        released_at = null,
        expires_at = now() + interval '6 hours',
        authorized_tokens =
          case when coalesce(authorized_tokens,'[]'::jsonb)
                    @> jsonb_build_array(v_order.session_token)
               then authorized_tokens
               else coalesce(authorized_tokens,'[]'::jsonb)
                    || jsonb_build_array(v_order.session_token) end
      where table_no = v_order.table_no;
    end if;
  end if;
  return true;
end $$;
grant execute on function
  public.merchant_undo_order_status(text,uuid,text,text)
  to anon, authenticated;

-- Blocked joined device cannot add more (merchant-cancel case):
-- place_order mine branch no longer clears the block.
drop function if exists public.place_order(text,numeric,jsonb,text,uuid,text);
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null, p_device_hash text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_menu public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
  v_hash text; v_blocked_until timestamptz; v_joinable boolean;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
     or p_session_token is null or length(p_session_token) < 16 then
    raise exception 'TABLE_IN_USE';
  end if;
  v_hash := coalesce(nullif(btrim(p_device_hash), ''),
    left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16));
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
  v_blocked_until := public.device_blocked_until(p_table_no, v_hash);
  if public.table_session_is_active(p_table_no) then
    select * into s from public.table_sessions
    where table_no = p_table_no for update;
    if s.owner_token = p_session_token
       or coalesce(s.authorized_tokens,'[]'::jsonb)
          @> jsonb_build_array(p_session_token) then
      if v_blocked_until is not null then
        raise exception 'DEVICE_BLOCKED';
      end if;
      update public.table_sessions set last_order_at = now(),
        expires_at = now() + interval '6 hours' where table_no = p_table_no;
    elsif public.table_token_revoked(p_table_no, p_session_token) then
      raise exception 'SESSION_ENDED';
    elsif s.join_window_until is not null and s.join_window_until > now() then
      v_joinable := s.owner_device_hash is not null
                    and s.owner_device_hash <> v_hash;
      if v_blocked_until is not null and not v_joinable then
        raise exception 'DEVICE_BLOCKED';
      end if;
      delete from public.blocked_devices
      where table_no = p_table_no and device_hash = v_hash;
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    elsif v_blocked_until is not null then
      raise exception 'DEVICE_BLOCKED';
    else
      raise exception 'TABLE_IN_USE';
    end if;
  elsif public.table_token_revoked(p_table_no, p_session_token) then
    raise exception 'SESSION_ENDED';
  elsif v_blocked_until is not null then
    raise exception 'DEVICE_BLOCKED';
  else
    insert into public.table_sessions
      (table_no,owner_token,owner_device_hash,authorized_tokens,
       join_window_until,started_at,last_order_at,expires_at,released_at)
    values (p_table_no,p_session_token,v_hash,
            jsonb_build_array(p_session_token),
            now() + interval '5 minutes',now(),now(),
            now() + interval '6 hours',null)
    on conflict (table_no) do update set
      owner_token = excluded.owner_token,
      owner_device_hash = excluded.owner_device_hash,
      authorized_tokens = excluded.authorized_tokens,
      join_window_until = excluded.join_window_until,
      started_at = excluded.started_at,
      last_order_at = excluded.last_order_at,
      expires_at = excluded.expires_at, released_at = null;
  end if;
  v_items := public.priced_order_items(p_items, true);
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items mi
               on mi.id = (e->>'menu_item_id')::uuid
             where not mi.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_menu from public.menu_items where id = r.mid for update;
    if not v_menu.available or (v_menu.stock is not null and v_menu.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_menu.name_en,''),v_menu.name), v_menu.name;
    end if;
    if v_menu.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = r.mid;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,v_hash)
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
grant execute on function
  public.place_order(text,numeric,jsonb,text,uuid,text)
  to anon, authenticated;

-- Status: blocked joined device reports device_blocked too.
drop function if exists public.table_session_status(text,text,text);
create or replace function public.table_session_status(
  p_table_no text, p_session_token text, p_device_hash text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s public.table_sessions;
  v_active boolean;
  v_mine boolean;
  v_join_open boolean;
  v_ended boolean;
  v_blocked_until timestamptz;
  v_joinable boolean;
  v_device_blocked boolean;
begin
  perform pg_advisory_xact_lock(hashtext('table-session:' || coalesce(p_table_no,'')));
  v_active := public.table_session_is_active(p_table_no);
  select * into s from public.table_sessions where table_no = p_table_no;
  v_mine := v_active and s.table_no is not null and (
    s.owner_token = p_session_token
    or coalesce(s.authorized_tokens,'[]'::jsonb) @> jsonb_build_array(p_session_token));
  v_join_open := v_active and s.join_window_until is not null
                 and s.join_window_until > now();
  v_ended := not coalesce(v_mine,false)
             and public.table_token_revoked(p_table_no, p_session_token);
  v_blocked_until := public.device_blocked_until(p_table_no, p_device_hash);
  v_joinable := not coalesce(v_mine,false) and v_active
                and coalesce(v_join_open,false)
                and s.owner_device_hash is not null
                and p_device_hash is not null
                and s.owner_device_hash <> p_device_hash;
  v_device_blocked := v_blocked_until is not null
                      and not coalesce(v_joinable,false);
  return jsonb_build_object(
    'table_no', p_table_no,
    'active', v_active,
    'mine', coalesce(v_mine,false),
    'joined', coalesce(v_mine,false),
    'ended', coalesce(v_ended,false),
    'released_at', case when v_ended then s.released_at else null end,
    'device_blocked', coalesce(v_device_blocked,false),
    'blocked_until', case when v_device_blocked then v_blocked_until else null end,
    'join_open', coalesce(v_join_open,false),
    'join_window_until', case when v_active then s.join_window_until else null end,
    'can_order', not coalesce(v_ended,false)
                 and not coalesce(v_device_blocked,false)
                 and ((not v_active) or coalesce(v_mine,false)
                      or coalesce(v_join_open,false)),
    'device_count', case when v_active then
      (select count(distinct t) from jsonb_array_elements_text(
        jsonb_build_array(s.owner_token) || coalesce(s.authorized_tokens,'[]'::jsonb)) t)
      else 0 end,
    'started_at', case when v_active then s.started_at else null end,
    'last_order_at', case when v_active then s.last_order_at else null end,
    'expires_at', case when v_active then s.expires_at else null end);
end $$;
grant execute on function public.table_session_status(text,text,text)
  to anon, authenticated;

-- Reviews after paid (2026-12-22)
create table if not exists public.reviews (
  id uuid primary key default gen_random_uuid(),
  table_no text not null,
  order_id uuid not null references public.orders(id) on delete cascade,
  device_hash text not null default '',
  rating integer not null check (rating between 1 and 5),
  comment text not null default '' check (char_length(comment) <= 500),
  created_at timestamptz not null default now(),
  unique (order_id, device_hash)
);
create index if not exists reviews_created_idx
  on public.reviews (created_at desc);
alter table public.reviews enable row level security;
revoke all on public.reviews from anon, authenticated;

create or replace function public.submit_review(
  p_order_id uuid, p_session_token text, p_device_hash text,
  p_rating integer, p_comment text)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare v_o public.orders%rowtype; v_id uuid;
begin
  if p_rating is null or p_rating < 1 or p_rating > 5 then
    raise exception 'BAD_RATING';
  end if;
  select * into v_o from public.orders where id = p_order_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if v_o.status <> 'done' or not coalesce(v_o.paid,false) then
    raise exception 'NOT_PAID';
  end if;
  if coalesce(v_o.session_token,'') = ''
     or coalesce(p_session_token,'') <> v_o.session_token then
    raise exception 'NOT_YOURS';
  end if;
  insert into public.reviews(table_no,order_id,device_hash,rating,comment)
  values (v_o.table_no, v_o.id, coalesce(p_device_hash,''),
          p_rating, left(coalesce(p_comment,''),500))
  on conflict (order_id, device_hash) do update
    set rating=excluded.rating, comment=excluded.comment,
        created_at=now()
  returning id into v_id;
  return jsonb_build_object('ok',true,'id',v_id);
end $$;
revoke all on function public.submit_review(uuid,text,text,integer,text)
  from public;
grant execute on function public.submit_review(uuid,text,text,integer,text)
  to anon, authenticated;

create or replace function public.merchant_list_reviews(
  p_merchant_token text, p_limit integer default 20)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare v_avg numeric; v_count integer; v_rows jsonb;
begin
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(round(avg(rating)::numeric,1),0), count(*)
    into v_avg, v_count from public.reviews;
  select coalesce(jsonb_agg(x order by x.created_at desc),'[]'::jsonb)
    into v_rows
  from (select id, table_no, order_id, rating, comment, created_at
        from public.reviews
        order by created_at desc
        limit greatest(1, least(coalesce(p_limit,20),100))) x;
  return jsonb_build_object('avg',v_avg,'count',v_count,'reviews',v_rows);
end $$;
revoke all on function public.merchant_list_reviews(text,integer)
  from public;
grant execute on function public.merchant_list_reviews(text,integer)
  to anon, authenticated;

-- Fix revoke_table_session_tokens ON CONFLICT duplicate (2026-12-22):
-- owner_token also appears in authorized_tokens, so the same
-- (table_no, token_hash) could be inserted twice in one statement and
-- Postgres rejects ON CONFLICT DO UPDATE affecting a row twice.
-- Dedupe by token_hash with DISTINCT ON before insert.
create or replace function public.revoke_table_session_tokens(p_table_no text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.table_sessions;
begin
  select * into s from public.table_sessions where table_no = p_table_no;
  if not found then return; end if;
  insert into public.table_session_revocations
    (table_no, token_hash, session_started_at, released_at)
  select distinct on (token_hash)
         p_table_no, token_hash, s.started_at, now()
  from (
    select encode(sha256(convert_to(t, 'UTF8')), 'hex') as token_hash
    from jsonb_array_elements_text(
      jsonb_build_array(s.owner_token)
      || coalesce(s.authorized_tokens, '[]'::jsonb)) t
    where t is not null and length(t) >= 16
  ) deduped
  on conflict (table_no, token_hash) do update set
    session_started_at = excluded.session_started_at,
    released_at = excluded.released_at;
end $$;
revoke all on function public.revoke_table_session_tokens(text)
  from public, anon, authenticated;

-- Device management list (2026-12-22): blocked devices with reason.
create or replace function public.merchant_list_blocked_devices(
  p_merchant_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'table_no', table_no, 'device_hash', device_hash,
           'blocked_until', blocked_until, 'reason', reason,
           'created_at', created_at) order by blocked_until), '[]'::jsonb)
    into v_out
  from public.blocked_devices where blocked_until > now();
  return v_out;
end $$;
grant execute on function public.merchant_list_blocked_devices(text)
  to anon, authenticated;

-- Fix blocked device reason merchant_cancel (2026-12-22): merchant
-- cancel/reject must label the block 'merchant_cancel', not the
-- default 'paid_or_release' that block_one_device hardcoded.
drop function if exists public.block_one_device(text, text);
create or replace function public.block_one_device(
  p_table_no text, p_device_hash text,
  p_reason text default 'paid_or_release')
returns void language plpgsql security definer set search_path = public as $$
declare v_minutes int;
begin
  v_minutes := public.device_cooldown_minutes();
  if v_minutes = 0 or p_device_hash is null
     or length(p_device_hash) < 8
     or public.device_whitelisted(p_device_hash) then
    return;
  end if;
  insert into public.blocked_devices
    (table_no, device_hash, blocked_until, reason)
  values (p_table_no, p_device_hash,
          now() + make_interval(mins => v_minutes),
          case when p_reason = 'merchant_cancel'
               then 'merchant_cancel' else 'paid_or_release' end)
  on conflict (table_no, device_hash) do update set
    blocked_until = excluded.blocked_until,
    reason = excluded.reason, created_at = now();
end $$;
revoke all on function public.block_one_device(text, text, text)
  from public, anon, authenticated;

-- Paid/release session block must not overwrite a still-active
-- merchant_cancel label for the same device.
create or replace function public.block_table_session_devices(p_table_no text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.table_sessions; v_minutes int;
begin
  v_minutes := public.device_cooldown_minutes();
  if v_minutes = 0 then return; end if;
  select * into s from public.table_sessions where table_no = p_table_no;
  if not found then return; end if;
  insert into public.blocked_devices
    (table_no, device_hash, blocked_until, reason)
  select distinct p_table_no, o.device_hash,
         now() + make_interval(mins => v_minutes), 'paid_or_release'
  from public.orders o
  where o.table_no = p_table_no
    and o.device_hash is not null and length(o.device_hash) >= 8
    and not public.device_whitelisted(o.device_hash)
    and o.session_token in (
      select jsonb_array_elements_text(
        jsonb_build_array(s.owner_token)
        || coalesce(s.authorized_tokens, '[]'::jsonb)))
  on conflict (table_no, device_hash) do update set
    blocked_until = excluded.blocked_until,
    reason = case
      when public.blocked_devices.reason = 'merchant_cancel'
       and public.blocked_devices.blocked_until > now()
      then 'merchant_cancel' else excluded.reason end,
    created_at = now();
end $$;
revoke all on function public.block_table_session_devices(text)
  from public, anon, authenticated;

create or replace function public.merchant_cancel_order(
  p_merchant_token text, p_order_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_table text; v_hash text;
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,'merchant_cancel_order',jsonb_build_object('order_id',p_order_id));
  select table_no, device_hash into v_table, v_hash
  from public.orders where id=p_order_id;
  if v_table is not null then
    perform pg_advisory_xact_lock(hashtext('table-session:'||v_table));
  end if;
  update public.orders set status='cancelled', updated_at=now()
  where id=p_order_id and status in ('pending','cooking','served')
  returning id into v_id;
  if v_id is null then return false; end if;
  update public.menu_items mi set stock = mi.stock + agg.qty
  from public.order_stock_requirements(p_order_id) agg
  where mi.id=agg.menu_item_id and mi.stock is not null;
  perform public.block_one_device(v_table, v_hash, 'merchant_cancel');
  if v_table is not null then
    perform public.close_table_session_if_settled(v_table, true);
  end if;
  return true;
end $$;
grant execute on function public.merchant_cancel_order(text,uuid)
  to anon, authenticated;


-- Rescan clears cooldown (2026-12-22): a fresh in-store rescan of
-- the table QR (scanner button or fresh scan arrival, carrying a
-- fresh scan timestamp) clears this device's paid/release cooldown
-- for that table so people still in the shop can keep ordering.
-- Remote refresh never calls this. Merchant-cancel blocks are NOT
-- cleared (a rejected malicious order must not rescan back in);
-- those end by cooldown expiry, merchant release, or whitelist.
-- Note: the timestamp is client-supplied and the static QR link is
-- identical to a saved link, so this is a presence signal, not
-- cryptographic proof -- same limitation as rescan session unlock.
create or replace function public.clear_device_block_on_scan(
  p_table_no text, p_device_hash text, p_scan_ts bigint)
returns boolean language plpgsql security definer
set search_path = public as $$
declare v_deleted int;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
     or p_device_hash is null or length(p_device_hash) < 8
     or p_scan_ts is null
     or abs(extract(epoch from now()) * 1000 - p_scan_ts) > 600000 then
    return false;
  end if;
  perform pg_advisory_xact_lock(
    hashtext('table-session:' || p_table_no));
  delete from public.blocked_devices
  where table_no = p_table_no
    and device_hash = p_device_hash
    and reason <> 'merchant_cancel';
  get diagnostics v_deleted = row_count;
  return v_deleted > 0;
end $$;
grant execute on function
  public.clear_device_block_on_scan(text, text, bigint)
  to anon, authenticated;

-- API abuse: idempotent replay + rate limit (2026-12-22):
-- replaying the same p_order_id with the same session token
-- returns the existing order (no second order, no second stock
-- deduction, exempt from rate limits so offline retries succeed);
-- a different token replaying someone else's id gets TABLE_IN_USE.
-- New orders: max 3 pending per device, 1 per 10 seconds per
-- device, max 15 pending per table (RATE_LIMIT_* exceptions).
create index if not exists idx_orders_table_status_created
  on public.orders (table_no, status, created_at desc);
drop function if exists public.place_order(text,numeric,jsonb,text,uuid,text);
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null, p_device_hash text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_menu public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
  v_hash text; v_blocked_until timestamptz; v_joinable boolean;
  v_pending int;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
     or p_session_token is null or length(p_session_token) < 16 then
    raise exception 'TABLE_IN_USE';
  end if;
  v_hash := coalesce(nullif(btrim(p_device_hash), ''),
    left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16));
  perform pg_advisory_xact_lock(hashtext('table-session:' || p_table_no));
  -- Serialize same device (any table) and same order id (any
  -- table/device) so rate checks and idempotent replay cannot race.
  perform pg_advisory_xact_lock(hashtext('place-order-device:' || v_hash));
  if p_order_id is not null then
    perform pg_advisory_xact_lock(
      hashtext('place-order-id:' || p_order_id::text));
  end if;
  if p_order_id is not null then
    select * into v_order from public.orders where id = p_order_id for update;
    if found then
      if v_order.session_token is distinct from p_session_token then
        raise exception 'TABLE_IN_USE';
      end if;
      return to_jsonb(v_order) - 'session_token';
    end if;
  end if;

  -- API abuse rate limit (new orders only; idempotent replay above
  -- already returned, so offline-queue retries are never limited):
  -- max 3 pending orders per device, 1 new order per 10s per
  -- device, max 15 pending orders per table. Rotating device_hash
  -- evades the device rules but not the table cap or merchant
  -- acceptance; tablemates ordering at once are unaffected.
  select count(*) into v_pending from public.orders
  where device_hash = v_hash and status = 'pending';
  if v_pending >= 3 then
    raise exception 'RATE_LIMIT_PENDING';
  end if;
  if exists (select 1 from public.orders
             where device_hash = v_hash
               and status <> 'cancelled'
               and created_at > now() - interval '10 seconds') then
    raise exception 'RATE_LIMIT_TOO_FAST';
  end if;
  select count(*) into v_pending from public.orders
  where table_no = p_table_no and status = 'pending';
  if v_pending >= 15 then
    raise exception 'RATE_LIMIT_TABLE';
  end if;
  v_blocked_until := public.device_blocked_until(p_table_no, v_hash);
  if public.table_session_is_active(p_table_no) then
    select * into s from public.table_sessions
    where table_no = p_table_no for update;
    if s.owner_token = p_session_token
       or coalesce(s.authorized_tokens,'[]'::jsonb)
          @> jsonb_build_array(p_session_token) then
      if v_blocked_until is not null then
        raise exception 'DEVICE_BLOCKED';
      end if;
      update public.table_sessions set last_order_at = now(),
        expires_at = now() + interval '6 hours' where table_no = p_table_no;
    elsif public.table_token_revoked(p_table_no, p_session_token) then
      raise exception 'SESSION_ENDED';
    elsif s.join_window_until is not null and s.join_window_until > now() then
      v_joinable := s.owner_device_hash is not null
                    and s.owner_device_hash <> v_hash;
      if v_blocked_until is not null and not v_joinable then
        raise exception 'DEVICE_BLOCKED';
      end if;
      delete from public.blocked_devices
      where table_no = p_table_no and device_hash = v_hash;
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    elsif v_blocked_until is not null then
      raise exception 'DEVICE_BLOCKED';
    else
      raise exception 'TABLE_IN_USE';
    end if;
  elsif public.table_token_revoked(p_table_no, p_session_token) then
    raise exception 'SESSION_ENDED';
  elsif v_blocked_until is not null then
    raise exception 'DEVICE_BLOCKED';
  else
    insert into public.table_sessions
      (table_no,owner_token,owner_device_hash,authorized_tokens,
       join_window_until,started_at,last_order_at,expires_at,released_at)
    values (p_table_no,p_session_token,v_hash,
            jsonb_build_array(p_session_token),
            now() + interval '5 minutes',now(),now(),
            now() + interval '6 hours',null)
    on conflict (table_no) do update set
      owner_token = excluded.owner_token,
      owner_device_hash = excluded.owner_device_hash,
      authorized_tokens = excluded.authorized_tokens,
      join_window_until = excluded.join_window_until,
      started_at = excluded.started_at,
      last_order_at = excluded.last_order_at,
      expires_at = excluded.expires_at, released_at = null;
  end if;
  v_items := public.priced_order_items(p_items, true);
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items mi
               on mi.id = (e->>'menu_item_id')::uuid
             where not mi.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_menu from public.menu_items where id = r.mid for update;
    if not v_menu.available or (v_menu.stock is not null and v_menu.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_menu.name_en,''),v_menu.name), v_menu.name;
    end if;
    if v_menu.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = r.mid;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,v_hash)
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
grant execute on function
  public.place_order(text,numeric,jsonb,text,uuid,text)
  to anon, authenticated;

-- Device idle expiry setting (2026-12-22):
create or replace function public.merchant_save_device_idle(
  p_merchant_token text, p_minutes int)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int := case when p_minutes in (0,5,10,15,30)
                         then p_minutes else 15 end;
begin
  if public.merchant_role(p_merchant_token) is distinct from 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key, value)
  values ('device_idle_minutes', jsonb_build_object('minutes', v_n))
  on conflict (key) do update set value = excluded.value,
    updated_at = now();
  perform public.log_operation(p_merchant_token, 'device_idle',
    jsonb_build_object('minutes', v_n));
  return v_n;
end $$;
grant execute on function public.merchant_save_device_idle(text,int)
  to anon, authenticated;
create or replace function public.public_shop_settings()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'remark_presets',
      (select value from public.shop_settings where key = 'remark_presets'),
    'table_count',
      (select value from public.shop_settings where key = 'table_count'),
    'low_stock_threshold',
      (select value from public.shop_settings
       where key = 'low_stock_threshold'),
    'device_cooldown_minutes',
      (select value from public.shop_settings
       where key = 'device_cooldown_minutes'),
    'device_idle_minutes',
      (select value from public.shop_settings
       where key = 'device_idle_minutes'))
$$;
grant execute on function public.public_shop_settings()
  to anon, authenticated;

-- Round 8 review/history sync (2026-12-22):
-- After paid/rescan the session token rotates, so summaries keyed only
-- by session_token returned [] and history stayed Pending / review
-- candidates vanished. Accept the stable device_hash as ownership too.
create or replace function public.customer_get_order_summaries_v2(
  p_order_ids uuid[], p_session_token text, p_device_hash text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_out jsonb;
begin
  if p_order_ids is null or cardinality(p_order_ids) = 0
     or cardinality(p_order_ids) > 50 then
    return '[]'::jsonb;
  end if;
  if coalesce(length(p_session_token),0) < 16
     and coalesce(length(p_device_hash),0) < 16 then
    return '[]'::jsonb;
  end if;
  select coalesce(jsonb_agg(public.order_json(o.id)
                            order by o.created_at desc), '[]'::jsonb)
    into v_out
  from public.orders o
  where o.id = any(p_order_ids)
    and ((coalesce(length(p_session_token),0) >= 16
          and o.session_token = p_session_token)
      or (coalesce(length(p_device_hash),0) >= 16
          and o.device_hash = p_device_hash));
  return v_out;
end $$;
grant execute on function
  public.customer_get_order_summaries_v2(uuid[],text,text)
  to anon, authenticated;
create or replace function public.submit_review(
  p_order_id uuid, p_session_token text, p_device_hash text,
  p_rating integer, p_comment text)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare v_o public.orders%rowtype; v_id uuid;
begin
  if p_rating is null or p_rating < 1 or p_rating > 5 then
    raise exception 'BAD_RATING';
  end if;
  select * into v_o from public.orders where id = p_order_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if v_o.status <> 'done' or not coalesce(v_o.paid,false) then
    raise exception 'NOT_PAID';
  end if;
  if not ((coalesce(v_o.session_token,'') <> ''
           and coalesce(p_session_token,'') = v_o.session_token)
       or (coalesce(v_o.device_hash,'') <> ''
           and coalesce(p_device_hash,'') = v_o.device_hash)) then
    raise exception 'NOT_YOURS';
  end if;
  insert into public.reviews(table_no,order_id,device_hash,rating,comment)
  values (v_o.table_no, v_o.id, coalesce(p_device_hash,''),
          p_rating, left(coalesce(p_comment,''),500))
  on conflict (order_id, device_hash) do update
    set rating=excluded.rating, comment=excluded.comment,
        created_at=now()
  returning id into v_id;
  return jsonb_build_object('ok',true,'id',v_id);
end $$;
revoke all on function public.submit_review(uuid,text,text,integer,text)
  from public;
grant execute on function public.submit_review(uuid,text,text,integer,text)
  to anon, authenticated;

-- Round 9 order cooldown setting (2026-12-22):
-- Merchant-adjustable per-device minimum interval between new
-- orders (0/10/30/60s, default 30s), enforced in place_order.
-- Round 9 test: two orders 24s apart were both accepted under
-- the old hard-coded 10s limit while the setting said 30s.
create or replace function public.merchant_save_order_cooldown(
  p_merchant_token text, p_seconds int)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int := case when p_seconds in (0,10,30,60)
                         then p_seconds else 30 end;
begin
  if public.merchant_role(p_merchant_token) is distinct from 'admin' then
    raise exception 'MERCHANT_AUTH';
  end if;
  insert into public.shop_settings(key, value)
  values ('order_cooldown_seconds', jsonb_build_object('seconds', v_n))
  on conflict (key) do update set value = excluded.value,
    updated_at = now();
  perform public.log_operation(p_merchant_token, 'order_cooldown',
    jsonb_build_object('seconds', v_n));
  return v_n;
end $$;
grant execute on function public.merchant_save_order_cooldown(text,int)
  to anon, authenticated;
create or replace function public.public_shop_settings()
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'remark_presets',
      (select value from public.shop_settings where key = 'remark_presets'),
    'table_count',
      (select value from public.shop_settings where key = 'table_count'),
    'low_stock_threshold',
      (select value from public.shop_settings
       where key = 'low_stock_threshold'),
    'device_cooldown_minutes',
      (select value from public.shop_settings
       where key = 'device_cooldown_minutes'),
    'device_idle_minutes',
      (select value from public.shop_settings
       where key = 'device_idle_minutes'),
    'order_cooldown_seconds',
      (select value from public.shop_settings
       where key = 'order_cooldown_seconds'))
$$;
grant execute on function public.public_shop_settings()
  to anon, authenticated;
drop function if exists public.place_order(text,numeric,jsonb,text,uuid,text);
create or replace function public.place_order(
  p_table_no text, p_total numeric, p_items jsonb, p_session_token text,
  p_order_id uuid default null, p_device_hash text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_menu public.menu_items; v_order public.orders;
  s public.table_sessions; v_items jsonb; v_total numeric;
  v_hash text; v_blocked_until timestamptz; v_joinable boolean;
  v_pending int; v_cool int;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
     or p_session_token is null or length(p_session_token) < 16 then
    raise exception 'TABLE_IN_USE';
  end if;
  v_hash := coalesce(nullif(btrim(p_device_hash), ''),
    left(encode(sha256(convert_to(p_session_token,'UTF8')),'hex'),16));
  perform pg_advisory_xact_lock(hashtext('table-session:' || p_table_no));
  -- Serialize same device (any table) and same order id (any
  -- table/device) so rate checks and idempotent replay cannot race.
  perform pg_advisory_xact_lock(hashtext('place-order-device:' || v_hash));
  if p_order_id is not null then
    perform pg_advisory_xact_lock(
      hashtext('place-order-id:' || p_order_id::text));
  end if;
  if p_order_id is not null then
    select * into v_order from public.orders where id = p_order_id for update;
    if found then
      if v_order.session_token is distinct from p_session_token then
        raise exception 'TABLE_IN_USE';
      end if;
      return to_jsonb(v_order) - 'session_token';
    end if;
  end if;

  -- API abuse rate limit (new orders only; idempotent replay above
  -- already returned, so offline-queue retries are never limited):
  -- max 3 pending orders per device, 1 new order per
  -- order_cooldown_seconds (merchant setting, default 30s) per
  -- device, max 15 pending orders per table. Rotating device_hash
  -- evades the device rules but not the table cap or merchant
  -- acceptance; tablemates ordering at once are unaffected.
  select count(*) into v_pending from public.orders
  where device_hash = v_hash and status = 'pending';
  if v_pending >= 3 then
    raise exception 'RATE_LIMIT_PENDING';
  end if;
  v_cool := coalesce((select (value->>'seconds')::int
                      from public.shop_settings
                      where key = 'order_cooldown_seconds'), 30);
  if v_cool not in (0,10,30,60) then v_cool := 30; end if;
  if v_cool > 0 and exists (select 1 from public.orders
             where device_hash = v_hash
               and status <> 'cancelled'
               and created_at > now() - make_interval(secs => v_cool)) then
    raise exception 'RATE_LIMIT_TOO_FAST';
  end if;
  select count(*) into v_pending from public.orders
  where table_no = p_table_no and status = 'pending';
  if v_pending >= 15 then
    raise exception 'RATE_LIMIT_TABLE';
  end if;
  v_blocked_until := public.device_blocked_until(p_table_no, v_hash);
  if public.table_session_is_active(p_table_no) then
    select * into s from public.table_sessions
    where table_no = p_table_no for update;
    if s.owner_token = p_session_token
       or coalesce(s.authorized_tokens,'[]'::jsonb)
          @> jsonb_build_array(p_session_token) then
      if v_blocked_until is not null then
        raise exception 'DEVICE_BLOCKED';
      end if;
      update public.table_sessions set last_order_at = now(),
        expires_at = now() + interval '6 hours' where table_no = p_table_no;
    elsif public.table_token_revoked(p_table_no, p_session_token) then
      raise exception 'SESSION_ENDED';
    elsif s.join_window_until is not null and s.join_window_until > now() then
      v_joinable := s.owner_device_hash is not null
                    and s.owner_device_hash <> v_hash;
      if v_blocked_until is not null and not v_joinable then
        raise exception 'DEVICE_BLOCKED';
      end if;
      delete from public.blocked_devices
      where table_no = p_table_no and device_hash = v_hash;
      update public.table_sessions
      set authorized_tokens = coalesce(authorized_tokens,'[]'::jsonb)
                              || jsonb_build_array(p_session_token),
          last_order_at = now(), expires_at = now() + interval '6 hours'
      where table_no = p_table_no;
    elsif v_blocked_until is not null then
      raise exception 'DEVICE_BLOCKED';
    else
      raise exception 'TABLE_IN_USE';
    end if;
  elsif public.table_token_revoked(p_table_no, p_session_token) then
    raise exception 'SESSION_ENDED';
  elsif v_blocked_until is not null then
    raise exception 'DEVICE_BLOCKED';
  else
    insert into public.table_sessions
      (table_no,owner_token,owner_device_hash,authorized_tokens,
       join_window_until,started_at,last_order_at,expires_at,released_at)
    values (p_table_no,p_session_token,v_hash,
            jsonb_build_array(p_session_token),
            now() + interval '5 minutes',now(),now(),
            now() + interval '6 hours',null)
    on conflict (table_no) do update set
      owner_token = excluded.owner_token,
      owner_device_hash = excluded.owner_device_hash,
      authorized_tokens = excluded.authorized_tokens,
      join_window_until = excluded.join_window_until,
      started_at = excluded.started_at,
      last_order_at = excluded.last_order_at,
      expires_at = excluded.expires_at, released_at = null;
  end if;
  v_items := public.priced_order_items(p_items, true);
  if exists (select 1 from jsonb_array_elements(v_items) e
             join public.menu_items mi
               on mi.id = (e->>'menu_item_id')::uuid
             where not mi.available) then
    raise exception 'SOLD_OUT:Set|套餐';
  end if;
  v_total := public.priced_items_total(v_items);
  for r in
    select menu_item_id as mid, qty
    from public.stock_requirements(v_items) order by 1
  loop
    select * into v_menu from public.menu_items where id = r.mid for update;
    if not v_menu.available or (v_menu.stock is not null and v_menu.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(v_menu.name_en,''),v_menu.name), v_menu.name;
    end if;
    if v_menu.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = r.mid;
    end if;
  end loop;
  insert into public.orders(id,table_no,total,status,session_token,device_hash)
  values (coalesce(p_order_id,gen_random_uuid()),p_table_no,v_total,
          'pending',p_session_token,v_hash)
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
grant execute on function
  public.place_order(text,numeric,jsonb,text,uuid,text)
  to anon, authenticated;

-- Round 12 global device block + staff unlock (2026-12-22):
-- Paid/cooldown block is device-global (changing table in URL does
-- not bypass). In-store rescan clears it at any table; merchant
-- cancel blocks still survive rescan. Staff unlock verifies PIN
-- server-side with per-device attempt limit and issues NO merchant
-- session/token (one-time release of this device only).
create or replace function public.device_blocked_until(
  p_table_no text, p_device_hash text)
returns timestamptz language sql security definer
set search_path = public as $$
  select max(blocked_until) from public.blocked_devices
  where device_hash = p_device_hash and blocked_until > now();
$$;
revoke all on function public.device_blocked_until(text, text)
  from public, anon, authenticated;
create or replace function public.clear_device_block_on_scan(
  p_table_no text, p_device_hash text, p_scan_ts bigint)
returns boolean language plpgsql security definer
set search_path = public as $$
declare v_deleted int;
begin
  if p_table_no is null or p_table_no !~ '^[1-9][0-9]*$'
     or p_table_no::int > least(50,greatest(1,coalesce(
          (select (value->>'count')::int from public.shop_settings
           where key = 'table_count'),14)))
     or p_device_hash is null or length(p_device_hash) < 8
     or p_scan_ts is null
     or abs(extract(epoch from now()) * 1000 - p_scan_ts) > 600000 then
    return false;
  end if;
  delete from public.blocked_devices
  where device_hash = p_device_hash
    and reason <> 'merchant_cancel';
  get diagnostics v_deleted = row_count;
  return v_deleted > 0;
end $$;
grant execute on function
  public.clear_device_block_on_scan(text, text, bigint)
  to anon, authenticated;
create or replace function public.merchant_release_device_block(
  p_merchant_token text, p_table_no text, p_device_hash text default null)
returns boolean language plpgsql security definer
set search_path = public as $$
begin
  if not public.verify_merchant(p_merchant_token) then
    raise exception 'MERCHANT_AUTH';
  end if;
  if public.merchant_role(p_merchant_token) not in ('admin','cashier') then
    raise exception 'MERCHANT_AUTH';
  end if;
  perform public.log_operation(p_merchant_token,
    'merchant_release_device_block',
    jsonb_build_object('table_no',p_table_no));
  if p_device_hash is not null then
    delete from public.blocked_devices where device_hash = p_device_hash;
  else
    delete from public.blocked_devices where table_no = p_table_no;
  end if;
  return found;
end $$;
grant execute on function
  public.merchant_release_device_block(text,text,text)
  to anon, authenticated;
create table if not exists public.staff_unlock_attempts (
  device_hash text primary key,
  failed int not null default 0,
  locked_until timestamptz,
  updated_at timestamptz not null default now());
alter table public.staff_unlock_attempts enable row level security;
revoke all on public.staff_unlock_attempts
  from public, anon, authenticated;
create or replace function public.staff_unlock_device(
  p_table_no text, p_device_hash text, p_pin text)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare a public.merchant_auth; s public.staff_auth;
  v_role text; v_failed int; v_locked timestamptz;
begin
  if p_device_hash is null or length(p_device_hash) < 8
     or p_table_no is null or p_table_no !~ '^[1-9][0-9]*$' then
    return jsonb_build_object('ok',false);
  end if;
  insert into public.staff_unlock_attempts(device_hash)
  values (p_device_hash) on conflict (device_hash) do nothing;
  select failed, locked_until into v_failed, v_locked
  from public.staff_unlock_attempts
  where device_hash = p_device_hash for update;
  if v_locked is not null and v_locked > now() then
    return jsonb_build_object('ok',false,'locked',true,
      'locked_until',v_locked);
  end if;
  select * into a from public.merchant_auth where id = true;
  if found and (a.locked_until is null or a.locked_until <= now())
     and public.merchant_pin_digest(a.pin_salt, coalesce(p_pin,''))
         = a.pin_hash then
    v_role := 'admin';
  else
    select * into s from public.staff_auth where role = 'cashier'
      and (locked_until is null or locked_until <= now());
    if found and public.merchant_pin_digest(
         s.pin_salt, coalesce(p_pin,'')) = s.pin_hash then
      v_role := 'cashier';
    end if;
  end if;
  if v_role is null then
    update public.staff_unlock_attempts
    set failed = failed + 1,
        locked_until = case when failed + 1 >= 3
                            then now() + interval '5 minutes'
                            else null end,
        updated_at = now()
    where device_hash = p_device_hash
    returning failed, locked_until into v_failed, v_locked;
    return jsonb_build_object('ok',false,'failed',v_failed,
      'locked',v_locked is not null and v_locked > now());
  end if;
  update public.staff_unlock_attempts
  set failed = 0, locked_until = null, updated_at = now()
  where device_hash = p_device_hash;
  delete from public.blocked_devices where device_hash = p_device_hash;
  insert into public.operation_log(role,action,detail)
  values (v_role,'staff_unlock_device',
          jsonb_build_object('table_no',p_table_no));
  return jsonb_build_object('ok',true,'role',v_role);
end $$;
grant execute on function
  public.staff_unlock_device(text,text,text) to anon, authenticated;
