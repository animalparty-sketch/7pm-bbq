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
