  to anon, authenticated;

-- ============================================================
-- Merchant modify order 商家修改订单 (2026-12-21)
-- Pending/cooking + unpaid only; bypasses customer session token.
-- Stock delta + total recalc + modified_at. Run in Supabase SQL Editor.
-- ============================================================
create or replace function public.merchant_modify_order(
  p_order_id uuid, p_items jsonb, p_total numeric)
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
  if not found or v_order.status not in ('pending','cooking')
     or coalesce(v_order.paid,false) then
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
  update public.orders set total = p_total, modified_at = now(), updated_at = now()
  where id = p_order_id returning * into v_order;
  return to_jsonb(v_order) - 'session_token';
end;
$$;
grant execute on function public.merchant_modify_order(uuid, jsonb, numeric)
  to anon, authenticated;
