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

