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
