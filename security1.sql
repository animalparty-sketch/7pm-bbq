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
