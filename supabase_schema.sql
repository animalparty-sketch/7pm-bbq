-- ============================================================
-- 扫码点餐 · Supabase 数据库脚本
-- 用法：Supabase 控制台 → SQL Editor → New query → 粘贴全部 → Run
-- 可重复执行（幂等）：表/策略已存在时不会报错重建。
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- 菜单 ----------
create table if not exists public.menu_items (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  name_en     text not null default '',
  price       numeric(10,2) not null default 0,
  category    text not null default '主食',
  category_en text not null default '',
  category_emoji text not null default '',
  description text not null default '',
  emoji       text not null default '🍽️',
  available   boolean not null default true,
  sort_order  int not null default 0,
  image_url   text not null default '',
  stock       int check (stock is null or stock >= 0),
  default_stock int check (default_stock is null or default_stock >= 0),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- ---------- 订单 ----------
-- status: pending 待接单 / cooking 制作中 / done 已完成 / cancelled 已取消
create table if not exists public.orders (
  id            uuid primary key default gen_random_uuid(),
  table_no      text not null,
  total         numeric(10,2) not null default 0,
  status        text not null default 'pending'
                check (status in ('pending','cooking','done','cancelled')),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

-- ---------- 订单明细 ----------
create table if not exists public.order_items (
  id         uuid primary key default gen_random_uuid(),
  order_id   uuid not null references public.orders(id) on delete cascade,
  menu_item_id uuid references public.menu_items(id) on delete set null,
  name       text not null,
  name_en    text not null default '',
  price      numeric(10,2) not null default 0,
  qty        int not null default 1 check (qty > 0),
  remark     text not null default '',
  created_at timestamptz not null default now()
);

-- 已部署的旧库补列（幂等）
alter table public.menu_items  add column if not exists name_en text not null default '';
alter table public.order_items add column if not exists name_en text not null default '';
alter table public.menu_items add column if not exists stock int check (stock is null or stock >= 0);
alter table public.menu_items add column if not exists default_stock int check (default_stock is null or default_stock >= 0);

create index if not exists idx_orders_status_created on public.orders (status, created_at desc);
create index if not exists idx_orders_table on public.orders (table_no, created_at desc);
create index if not exists idx_order_items_order on public.order_items (order_id);
create index if not exists idx_menu_sort on public.menu_items (category, sort_order);

-- ---------- updated_at 自动更新 ----------
create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_menu_updated on public.menu_items;
create trigger trg_menu_updated before update on public.menu_items
  for each row execute function public.set_updated_at();

drop trigger if exists trg_orders_updated on public.orders;
create trigger trg_orders_updated before update on public.orders
  for each row execute function public.set_updated_at();

-- ---------- 行级安全（RLS） ----------
-- v1 说明：顾客和商家都通过 anon key 访问，靠前端 PIN 挡商家后台。
-- 这意味着懂技术的人理论上能绕过 PIN 直接改订单/菜单。
-- 小店试用可接受；正式长期使用建议 v2 接 Supabase Auth，
-- 只给登录的商家账号开放 update/delete 策略。
alter table public.menu_items   enable row level security;
alter table public.orders       enable row level security;
alter table public.order_items  enable row level security;

-- 菜单：所有人可读；anon 可增删改（商家后台 v1 用）
drop policy if exists menu_select on public.menu_items;
create policy menu_select on public.menu_items for select using (true);
drop policy if exists menu_insert on public.menu_items;
create policy menu_insert on public.menu_items for insert with check (true);
drop policy if exists menu_update on public.menu_items;
create policy menu_update on public.menu_items for update using (true) with check (true);
drop policy if exists menu_delete on public.menu_items;
create policy menu_delete on public.menu_items for delete using (true);

-- 订单：可下单、可按 id 查自己订单（前端只查自己的 id）、商家可改状态
drop policy if exists orders_select on public.orders;
create policy orders_select on public.orders for select using (true);
drop policy if exists orders_insert on public.orders;
create policy orders_insert on public.orders for insert with check (true);
drop policy if exists orders_update on public.orders;
create policy orders_update on public.orders for update using (true) with check (true);
drop policy if exists orders_delete on public.orders;
create policy orders_delete on public.orders for delete using (true);

-- 明细：随订单读写
drop policy if exists items_select on public.order_items;
create policy items_select on public.order_items for select using (true);
drop policy if exists items_insert on public.order_items;
create policy items_insert on public.order_items for insert with check (true);
drop policy if exists items_update on public.order_items;
create policy items_update on public.order_items for update using (true) with check (true);
drop policy if exists items_delete on public.order_items;
create policy items_delete on public.order_items for delete using (true);


-- ---------- Realtime（实时推送新订单/状态变化） ----------
do $$
declare t text;
begin
  foreach t in array array['menu_items','orders','order_items'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- ---------- 示例菜单 7PM BBQ 烧烤串（只在菜单为空时插入，重复执行不会重复加；不会覆盖已上线的商家菜单） ----------
insert into public.menu_items (name, name_en, price, category, description, emoji, sort_order, stock, default_stock)
select * from (values
  ('羊肉串', 'Lamb Skewers', 5.90, '烤串', '孜然辣椒，炭火现烤', '🍢', 1, 50, 50),
  ('牛肉串', 'Beef Skewers', 5.50, '烤串', '嫩牛肉，黑胡椒孜然', '🍢', 2, 40, 40),
  ('鸡肉串', 'Chicken Skewers', 3.50, '烤串', '鸡腿肉，蜜汁微辣', '🍢', 3, 60, 60),
  ('五花肉串', 'Pork Belly Skewers', 4.50, '烤串', '肥瘦相间，焦香流油', '🥓', 4, 40, 40),
  ('烤鸡翅', 'Chicken Wings', 8.90, '烧烤', '奥尔良风味，外焦里嫩', '🍗', 1, 30, 30),
  ('烤韭菜', 'Grilled Chives', 6.90, '烧烤', '蒜蓉孜然，配啤酒一绝', '🌿', 2, 20, 20),
  ('烤香菇', 'Grilled Mushroom', 5.90, '烧烤', '蒜蓉黄油烤香菇', '🍄', 3, 20, 20),
  ('烤玉米', 'Grilled Corn', 6.90, '烧烤', '黄油蜂蜜烤玉米', '🌽', 4, 20, 20),
  ('烤茄子', 'Grilled Eggplant', 9.90, '烧烤', '蒜蓉粉丝烤茄子', '🍆', 5, 3, 15),
  ('烤馒头', 'Grilled Mantou', 4.90, '烧烤', '炼乳烤馒头片', '🍞', 6, 20, 20),
  ('炒饭', 'Fried Rice', 12.90, '主食', '扬州炒饭，虾仁鸡蛋', '🍚', 1, 30, 30),
  ('啤酒', 'Beer', 15.90, '饮品', '冰镇啤酒，BBQ 必备', '🍺', 1, 48, 48),
  ('汽水', 'Soft Drink', 3.50, '饮品', '可乐 / 雪碧 / 芬达', '🥤', 2, null, null),
  ('柠檬茶', 'Iced Lemon Tea', 5.90, '饮品', '手打柠檬茶，少甜可选', '🍋', 3, null, null)
) as seed(name, name_en, price, category, description, emoji, sort_order, stock, default_stock)
where not exists (select 1 from public.menu_items);

-- 已部署库：给现有 14 道示例菜补英文名（幂等，可重复执行；只补空的，不覆盖商家改过的）
update public.menu_items m set name_en = v.name_en
from (values
  ('椰浆饭','Nasi Lemak'),('炒粿条','Char Kway Teow'),('肉骨茶','Bak Kut Teh'),
  ('海南鸡饭','Hainanese Chicken Rice'),('咖喱面','Curry Mee'),('福建面','Hokkien Mee'),
  ('沙爹（10串）','Satay (10 skewers)'),('咖喱角（3个）','Curry Puff (3 pcs)'),
  ('咖椰吐司套餐','Kaya Toast Set'),('罗惹','Rojak'),('拉茶','Teh Tarik'),
  ('美禄冰','Iced Milo'),('酸柑酸梅水','Calamansi Sour Plum'),('煎蕊','Cendol')
) as v(name, name_en)
where m.name = v.name and (m.name_en is null or m.name_en = '');

update public.order_items oi set name_en = v.name_en
from (values
  ('椰浆饭','Nasi Lemak'),('炒粿条','Char Kway Teow'),('肉骨茶','Bak Kut Teh'),
  ('海南鸡饭','Hainanese Chicken Rice'),('咖喱面','Curry Mee'),('福建面','Hokkien Mee'),
  ('沙爹（10串）','Satay (10 skewers)'),('咖喱角（3个）','Curry Puff (3 pcs)'),
  ('咖椰吐司套餐','Kaya Toast Set'),('罗惹','Rojak'),('拉茶','Teh Tarik'),
  ('美禄冰','Iced Milo'),('酸柑酸梅水','Calamansi Sour Plum'),('煎蕊','Cendol')
) as v(name, name_en)
where oi.name = v.name and (oi.name_en is null or oi.name_en = '');

-- 完成。回到 Table Editor 应能看到 menu_items / orders / order_items 三张表，
-- menu_items 里有 14 道示例菜（新装才有）。

-- ---------- 表权限（新项目默认不给 anon 授权，必须显式 GRANT） ----------
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on public.menu_items, public.orders, public.order_items to anon, authenticated;

-- ============================================================
-- 库存 Inventory（商家库存功能）
-- stock: 当前库存，NULL = 不限量；default_stock: 每日默认库存（今日重置用）
-- 上线顺序：先跑本段 SQL，再部署带库存的新版 index.html
-- （新版下单走 place_order RPC、取消走 cancel_order RPC、存菜写 stock 列）
-- ============================================================
alter table public.menu_items add column if not exists stock int check (stock is null or stock >= 0);
alter table public.menu_items add column if not exists default_stock int check (default_stock is null or default_stock >= 0);

-- 下单：查库存 + 扣库存 + 建订单/明细，同一事务；库存不够整单回滚并报错 SOLD_OUT:<英文名>|<中文名>
create or replace function public.place_order(p_table_no text, p_total numeric, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  m public.menu_items;
  v_order public.orders;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;
  -- 按菜汇总数量并逐行锁定，避免并发超卖
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    group by 1
    order by 1
  loop
    if r.mid is null or r.mid !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
      continue;
    end if;
    select * into m from public.menu_items where id = r.mid::uuid for update;
    if not found then
      continue;
    end if;
    if not m.available or (m.stock is not null and m.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(m.name_en,''), m.name), m.name;
    end if;
    if m.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = m.id;
    end if;
  end loop;
  insert into public.orders (table_no, total, status)
  values (p_table_no, p_total, 'pending')
  returning * into v_order;
  insert into public.order_items (order_id, menu_item_id, name, name_en, price, qty, remark)
  select v_order.id,
         case when (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
              then (e->>'menu_item_id')::uuid else null end,
         e->>'name', coalesce(e->>'name_en',''),
         (e->>'price')::numeric, (e->>'qty')::int, coalesce(e->>'remark','')
  from jsonb_array_elements(p_items) e;
  return to_jsonb(v_order);
end;
$$;

-- 取消订单：状态翻转成功才补回库存（重复取消不会重复补）；完成/制作中不补
create or replace function public.cancel_order(p_order_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  update public.orders set status = 'cancelled'
  where id = p_order_id and status <> 'cancelled'
  returning id into v_id;
  if v_id is null then
    return false;
  end if;
  update public.menu_items m
  set stock = m.stock + agg.qty
  from (select menu_item_id, sum(qty) as qty
        from public.order_items
        where order_id = p_order_id and menu_item_id is not null
        group by menu_item_id) agg
  where m.id = agg.menu_item_id and m.stock is not null;
  return true;
end;
$$;

-- 商家快速 +/- 调整库存（不限量的菜返回 NULL，不动）
create or replace function public.adjust_stock(p_id uuid, p_delta int)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare v_stock int;
begin
  update public.menu_items
  set stock = greatest(0, stock + p_delta)
  where id = p_id and stock is not null
  returning stock into v_stock;
  return v_stock;
end;
$$;

-- 一键补满：只动有库存数/每日默认的菜，不限量保持不限量；返回更新道数
create or replace function public.restock_all(p_qty int)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare v_n int;
begin
  update public.menu_items
  set stock = greatest(0, p_qty)
  where stock is not null or default_stock is not null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- 今日库存重置：stock = default_stock（只动设了每日默认的菜）；返回更新道数
create or replace function public.reset_daily_stock()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare v_n int;
begin
  update public.menu_items
  set stock = default_stock
  where default_stock is not null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

grant execute on function public.place_order(text, numeric, jsonb) to anon, authenticated;
grant execute on function public.cancel_order(uuid) to anon, authenticated;
grant execute on function public.adjust_stock(uuid, int) to anon, authenticated;
grant execute on function public.restock_all(int) to anon, authenticated;
grant execute on function public.reset_daily_stock() to anon, authenticated;
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on public.menu_items, public.orders, public.order_items to anon, authenticated;

-- ============================================================
-- 商品图 Dish photos（商家上传商品图）
-- menu_items.image_url 存公开图片链接；图片文件放 Supabase Storage
-- 公开桶 menu-images（前端上传前已压到最长边 800px JPEG）。
-- 上线顺序：先跑本段 SQL，再部署带商品图的新版 index.html
-- （新版存菜会写 image_url 列、上传走 menu-images 桶）。
-- v1 轻安全说明：与全站一致，anon 可上传/替换/删除桶内图片，
-- 靠前端 PIN 挡商家后台；懂技术的人理论上能往桶里传图。
-- 桶已限制单文件 5MB + 只收图片类型。长期正式使用建议 v2 接
-- Supabase Auth，只给登录商家开放写策略。
-- ============================================================
alter table public.menu_items add column if not exists image_url text not null default '';

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('menu-images', 'menu-images', true, 5242880,
        array['image/jpeg','image/png','image/webp','image/gif'])
on conflict (id) do update
  set public = true,
      file_size_limit = 5242880,
      allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif'];

drop policy if exists menu_images_public_read on storage.objects;
create policy menu_images_public_read on storage.objects
  for select to public
  using (bucket_id = 'menu-images');

drop policy if exists menu_images_anon_insert on storage.objects;
create policy menu_images_anon_insert on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'menu-images');

drop policy if exists menu_images_anon_update on storage.objects;
create policy menu_images_anon_update on storage.objects
  for update to anon, authenticated
  using (bucket_id = 'menu-images')
  with check (bucket_id = 'menu-images');

drop policy if exists menu_images_anon_delete on storage.objects;
create policy menu_images_anon_delete on storage.objects
  for delete to anon, authenticated
  using (bucket_id = 'menu-images');

-- ============================================================
-- 视觉分类 Visual categories（商家加菜时点选分类图标）
-- category 仍存原分类名（兼容旧数据）；category_en/category_emoji
-- 存自定义分类的英文名和图标，顾客端分类 pill 显示对应图标。
-- 上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
alter table public.menu_items add column if not exists category_en text not null default '';
alter table public.menu_items add column if not exists category_emoji text not null default '';

-- ============================================================
-- Closing 结账统计（商家每日结账）
-- orders.paid_method: '' 未付 / cash 现金 / duitnow / tng，
-- 商家在订单卡手动标记（柜台付款）。place_order 不用改，新单默认 ''。
-- daily_closings: 每日结账快照，一天一行，重复结账覆盖更新。
-- 上线顺序：先跑本段 SQL，再部署带 Closing 的新版 index.html。
-- ============================================================
alter table public.orders add column if not exists paid_method text not null default ''
  check (paid_method in ('','cash','duitnow','tng'));

create table if not exists public.daily_closings (
  id            uuid primary key default gen_random_uuid(),
  business_date date not null unique,
  totals        jsonb not null default '{}'::jsonb,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

drop trigger if exists trg_daily_closings_updated on public.daily_closings;
create trigger trg_daily_closings_updated before update on public.daily_closings
  for each row execute function public.set_updated_at();

alter table public.daily_closings enable row level security;

drop policy if exists "daily_closings anon read"   on public.daily_closings;
drop policy if exists "daily_closings anon insert" on public.daily_closings;
drop policy if exists "daily_closings anon update" on public.daily_closings;
drop policy if exists "daily_closings anon delete" on public.daily_closings;
create policy "daily_closings anon read"   on public.daily_closings
  for select to anon, authenticated using (true);
create policy "daily_closings anon insert" on public.daily_closings
  for insert to anon, authenticated with check (true);
create policy "daily_closings anon update" on public.daily_closings
  for update to anon, authenticated using (true) with check (true);
create policy "daily_closings anon delete" on public.daily_closings
  for delete to anon, authenticated using (true);

grant select, insert, update, delete on public.daily_closings to anon, authenticated;

-- ============================================================
-- 顾客取消订单 Customer cancel order
-- 顾客只能取消 pending（待接单）；商家取消仍可取消任何非 cancelled 订单。
-- 状态翻转成功才补库存，因此与商家接单竞态时只有一个操作成功，
-- 重复取消也不会重复补库存。上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
drop function if exists public.cancel_order(uuid);

create or replace function public.cancel_order(
  p_order_id uuid,
  p_from_customer boolean default false
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  update public.orders
  set status = 'cancelled'
  where id = p_order_id
    and status <> 'cancelled'
    and (not coalesce(p_from_customer, false) or status = 'pending')
  returning id into v_id;

  if v_id is null then
    return false;
  end if;

  update public.menu_items m
  set stock = m.stock + agg.qty
  from (
    select menu_item_id, sum(qty) as qty
    from public.order_items
    where order_id = p_order_id
      and menu_item_id is not null
    group by menu_item_id
  ) agg
  where m.id = agg.menu_item_id
    and m.stock is not null;

  return true;
end;
$$;

grant execute on function public.cancel_order(uuid, boolean)
  to anon, authenticated;

-- ============================================================
-- 顾客修改订单 Customer modify order
-- 仅 pending 可改；同一事务校验新数量、补回旧库存、扣新库存、替换明细。
-- 与商家接单竞态时行锁保证只有一个成功；库存不足整单回滚并报 SOLD_OUT。
-- 上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
alter table public.orders
  add column if not exists modified_at timestamptz;

create or replace function public.modify_order(
  p_order_id uuid,
  p_items jsonb,
  p_total numeric
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders;
  r record;
  m public.menu_items;
  v_old_qty int;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found or v_order.status <> 'pending' then
    return null;
  end if;

  -- 先校验所有新增/增加数量；有效库存 = 当前库存 + 本单原数量
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    where (e->>'menu_item_id') ~
      '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    group by 1
    order by 1
  loop
    if r.qty <= 0 then
      raise exception 'EMPTY_ORDER';
    end if;

    select * into m
    from public.menu_items
    where id = r.mid::uuid
    for update;

    if not found then
      continue;
    end if;

    select coalesce(sum(qty), 0) into v_old_qty
    from public.order_items
    where order_id = p_order_id and menu_item_id = r.mid::uuid;

    if (not m.available and r.qty > v_old_qty)
       or (m.stock is not null and r.qty > m.stock + v_old_qty) then
      raise exception 'SOLD_OUT:%|%',
        coalesce(nullif(m.name_en, ''), m.name), m.name;
    end if;
  end loop;

  -- 补回旧库存
  update public.menu_items m
  set stock = m.stock + agg.qty
  from (
    select menu_item_id, sum(qty) as qty
    from public.order_items
    where order_id = p_order_id and menu_item_id is not null
    group by menu_item_id
  ) agg
  where m.id = agg.menu_item_id and m.stock is not null;

  -- 扣新库存
  update public.menu_items m
  set stock = m.stock - agg.qty
  from (
    select (e->>'menu_item_id')::uuid as menu_item_id,
           sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    where (e->>'menu_item_id') ~
      '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    group by 1
  ) agg
  where m.id = agg.menu_item_id and m.stock is not null;

  delete from public.order_items where order_id = p_order_id;

  insert into public.order_items
    (order_id, menu_item_id, name, name_en, price, qty, remark)
  select
    p_order_id,
    case when (e->>'menu_item_id') ~
      '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
      then (e->>'menu_item_id')::uuid else null end,
    e->>'name',
    coalesce(e->>'name_en', ''),
    (e->>'price')::numeric,
    (e->>'qty')::int,
    coalesce(e->>'remark', '')
  from jsonb_array_elements(p_items) e
  where (e->>'qty')::int > 0;

  update public.orders
  set total = p_total, modified_at = now()
  where id = p_order_id
  returning * into v_order;

  return to_jsonb(v_order);
end;
$$;

grant execute on function public.modify_order(uuid, jsonb, numeric)
  to anon, authenticated;

-- ============================================================
-- 付款简化 Paid / Unpaid（不再区分 Cash/DuitNow/TNG）
-- paid=true 已付款；旧 paid_method 非空订单迁移为 paid=true。
-- 前端仍兼容读取 paid_method，写入时同步 paid_method='cash'/'' 作旧版兜底。
-- 上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
alter table public.orders
  add column if not exists paid boolean not null default false;

update public.orders
set paid = true
where paid_method is not null and paid_method <> '' and paid = false;


-- ============================================================
-- 加料 Toppings / add-ons
-- menu_items.toppings: 商家给每道菜设置的加料列表
--   [{"id":"cheese","name":"芝士","name_en":"Cheese","price":2,"available":true}]
-- order_items.toppings: 下单时快照（含每份数量 qty），price 为含加料单价。
-- 上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
alter table public.menu_items
  add column if not exists toppings jsonb not null default '[]'::jsonb;
alter table public.order_items
  add column if not exists toppings jsonb not null default '[]'::jsonb;

create or replace function public.place_order(p_table_no text, p_total numeric, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  m public.menu_items;
  v_order public.orders;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;
  -- 按菜汇总数量并逐行锁定，避免并发超卖
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    group by 1
    order by 1
  loop
    if r.mid is null or r.mid !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
      continue;
    end if;
    select * into m from public.menu_items where id = r.mid::uuid for update;
    if not found then
      continue;
    end if;
    if not m.available or (m.stock is not null and m.stock < r.qty) then
      raise exception 'SOLD_OUT:%|%', coalesce(nullif(m.name_en,''), m.name), m.name;
    end if;
    if m.stock is not null then
      update public.menu_items set stock = stock - r.qty where id = m.id;
    end if;
  end loop;
  insert into public.orders (table_no, total, status)
  values (p_table_no, p_total, 'pending')
  returning * into v_order;
  insert into public.order_items (order_id, menu_item_id, name, name_en, price, qty, remark, toppings)
  select v_order.id,
         case when (e->>'menu_item_id') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
              then (e->>'menu_item_id')::uuid else null end,
         e->>'name', coalesce(e->>'name_en',''),
         (e->>'price')::numeric, (e->>'qty')::int, coalesce(e->>'remark',''),
         coalesce(e->'toppings','[]'::jsonb)
  from jsonb_array_elements(p_items) e;
  return to_jsonb(v_order);
end;
$$;

grant execute on function public.place_order(text, numeric, jsonb)
  to anon, authenticated;

create or replace function public.modify_order(
  p_order_id uuid,
  p_items jsonb,
  p_total numeric
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders;
  r record;
  m public.menu_items;
  v_old_qty int;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_ORDER';
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found or v_order.status <> 'pending' then
    return null;
  end if;

  -- 先校验所有新增/增加数量；有效库存 = 当前库存 + 本单原数量
  for r in
    select (e->>'menu_item_id') as mid, sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    where (e->>'menu_item_id') ~
      '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    group by 1
    order by 1
  loop
    if r.qty <= 0 then
      raise exception 'EMPTY_ORDER';
    end if;

    select * into m
    from public.menu_items
    where id = r.mid::uuid
    for update;

    if not found then
      continue;
    end if;

    select coalesce(sum(qty), 0) into v_old_qty
    from public.order_items
    where order_id = p_order_id and menu_item_id = r.mid::uuid;

    if (not m.available and r.qty > v_old_qty)
       or (m.stock is not null and r.qty > m.stock + v_old_qty) then
      raise exception 'SOLD_OUT:%|%',
        coalesce(nullif(m.name_en, ''), m.name), m.name;
    end if;
  end loop;

  -- 补回旧库存
  update public.menu_items m
  set stock = m.stock + agg.qty
  from (
    select menu_item_id, sum(qty) as qty
    from public.order_items
    where order_id = p_order_id and menu_item_id is not null
    group by menu_item_id
  ) agg
  where m.id = agg.menu_item_id and m.stock is not null;

  -- 扣新库存
  update public.menu_items m
  set stock = m.stock - agg.qty
  from (
    select (e->>'menu_item_id')::uuid as menu_item_id,
           sum((e->>'qty')::int) as qty
    from jsonb_array_elements(p_items) e
    where (e->>'menu_item_id') ~
      '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    group by 1
  ) agg
  where m.id = agg.menu_item_id and m.stock is not null;

  delete from public.order_items where order_id = p_order_id;

  insert into public.order_items
    (order_id, menu_item_id, name, name_en, price, qty, remark, toppings)
  select
    p_order_id,
    case when (e->>'menu_item_id') ~
      '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
      then (e->>'menu_item_id')::uuid else null end,
    e->>'name',
    coalesce(e->>'name_en', ''),
    (e->>'price')::numeric,
    (e->>'qty')::int,
    coalesce(e->>'remark', ''),
    coalesce(e->'toppings', '[]'::jsonb)
  from jsonb_array_elements(p_items) e
  where (e->>'qty')::int > 0;

  update public.orders
  set total = p_total, modified_at = now()
  where id = p_order_id
  returning * into v_order;

  return to_jsonb(v_order);
end;
$$;

grant execute on function public.modify_order(uuid, jsonb, numeric)
  to anon, authenticated;

-- ============================================================
-- 商家备注选项 Remark presets（shop_settings key-value，全设备同步）
-- key='remark_presets'，value={presets:[{id,name,name_en,enabled}],allow_custom:bool}
-- 上线顺序：先跑本段 SQL，再部署新版 index.html（未跑时前端回退本机 localStorage）。
-- ============================================================
create table if not exists public.shop_settings (
  key        text primary key,
  value      jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
drop trigger if exists trg_shop_settings_updated on public.shop_settings;
create trigger trg_shop_settings_updated before update on public.shop_settings
  for each row execute function public.set_updated_at();
alter table public.shop_settings enable row level security;
drop policy if exists "shop_settings anon read"   on public.shop_settings;
drop policy if exists "shop_settings anon insert" on public.shop_settings;
drop policy if exists "shop_settings anon update" on public.shop_settings;
drop policy if exists "shop_settings anon delete" on public.shop_settings;
create policy "shop_settings anon read"   on public.shop_settings
  for select to anon, authenticated using (true);
create policy "shop_settings anon insert" on public.shop_settings
  for insert to anon, authenticated with check (true);
create policy "shop_settings anon update" on public.shop_settings
  for update to anon, authenticated using (true) with check (true);
create policy "shop_settings anon delete" on public.shop_settings
  for delete to anon, authenticated using (true);
grant select, insert, update, delete on public.shop_settings to anon, authenticated;
insert into public.shop_settings (key, value) values ('remark_presets',
  '{"presets":[
    {"id":"less-spicy","name":"少辣","name_en":"Less spicy","enabled":true},
    {"id":"no-spicy","name":"不要辣","name_en":"No spicy","enabled":true},
    {"id":"no-coriander","name":"不要香菜","name_en":"No coriander","enabled":true},
    {"id":"less-sugar","name":"少糖","name_en":"Less sugar","enabled":true},
    {"id":"less-ice","name":"少冰","name_en":"Less ice","enabled":true},
    {"id":"no-spring-onion","name":"不要葱","name_en":"No spring onion","enabled":true},
    {"id":"takeaway","name":"打包","name_en":"Takeaway","enabled":true},
    {"id":"less-sweet","name":"少甜","name_en":"Less sweet","enabled":true},
    {"id":"no-ice","name":"去冰","name_en":"No ice","enabled":true}],
   "allow_custom":true}'::jsonb)
on conflict (key) do nothing;

-- ============================================================
-- 商家误触撤销 Merchant misclick undo（10 秒 Undo toast）
-- 只允许 cooking->pending / done->cooking|served /
-- cancelled->pending|cooking|served，且订单仍处于预期状态才恢复。
-- 撤销取消时同一事务重新扣库存；库存不足返回 false，订单不恢复。
-- 上线顺序：先跑本段 SQL，再部署新版 index.html。
-- ============================================================
create or replace function public.undo_order_status(
  p_order_id uuid,
  p_expected_status text,
  p_restore_status text
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_short int;
begin
  if (p_expected_status, p_restore_status) not in (
       ('cooking','pending'), ('done','cooking'), ('done','served'),
       ('cancelled','pending'), ('cancelled','cooking'),
       ('cancelled','served')) then
    return false;
  end if;

  select status into v_status
  from public.orders where id = p_order_id for update;
  if v_status is null or v_status <> p_expected_status then
    return false;
  end if;

  if p_expected_status = 'cancelled' then
    -- 先锁相关菜品行并校验有限库存足够，再扣库存
    perform m.id
    from public.menu_items m
    join (select menu_item_id, sum(qty) as qty
          from public.order_items
          where order_id = p_order_id and menu_item_id is not null
          group by menu_item_id) agg on agg.menu_item_id = m.id
    for update of m;

    select count(*) into v_short
    from public.menu_items m
    join (select menu_item_id, sum(qty) as qty
          from public.order_items
          where order_id = p_order_id and menu_item_id is not null
          group by menu_item_id) agg on agg.menu_item_id = m.id
    where m.stock is not null and m.stock < agg.qty;
    if v_short > 0 then
      return false;
    end if;

    update public.menu_items m
    set stock = m.stock - agg.qty
    from (select menu_item_id, sum(qty) as qty
          from public.order_items
          where order_id = p_order_id and menu_item_id is not null
          group by menu_item_id) agg
    where m.id = agg.menu_item_id and m.stock is not null;
  end if;

  update public.orders set status = p_restore_status
  where id = p_order_id and status = p_expected_status;
  return found;
end;
$$;

grant execute on function public.undo_order_status(uuid, text, text)
  to anon, authenticated;

-- ============================================================
-- 订单阶段计时 accepted_at（接单时间，商家订单卡 stage timer）
-- 上线顺序：先跑本段 SQL，再部署新版 index.html
-- （未跑时前端接单自动回退为只更新 status，stage timer 用 updated_at）。
-- ============================================================
alter table public.orders add column if not exists accepted_at timestamptz;

-- 撤销接单时清 accepted_at（更新 undo_order_status）
create or replace function public.undo_order_status(
  p_order_id uuid,
  p_expected_status text,
  p_restore_status text
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_short int;
begin
  if (p_expected_status, p_restore_status) not in (
       ('cooking','pending'), ('done','cooking'), ('done','served'),
       ('cancelled','pending'), ('cancelled','cooking'),
       ('cancelled','served')) then
    return false;
  end if;
  select status into v_status
  from public.orders where id = p_order_id for update;
  if v_status is null or v_status <> p_expected_status then
    return false;
  end if;
  if p_expected_status = 'cancelled' then
    perform m.id
    from public.menu_items m
    join (select menu_item_id, sum(qty) as qty
          from public.order_items
          where order_id = p_order_id and menu_item_id is not null
          group by menu_item_id) agg on agg.menu_item_id = m.id
    for update of m;
    select count(*) into v_short
    from public.menu_items m
    join (select menu_item_id, sum(qty) as qty
          from public.order_items
          where order_id = p_order_id and menu_item_id is not null
          group by menu_item_id) agg on agg.menu_item_id = m.id
    where m.stock is not null and m.stock < agg.qty;
    if v_short > 0 then
      return false;
    end if;
    update public.menu_items m
    set stock = m.stock - agg.qty
    from (select menu_item_id, sum(qty) as qty
          from public.order_items
          where order_id = p_order_id and menu_item_id is not null
          group by menu_item_id) agg
    where m.id = agg.menu_item_id and m.stock is not null;
  end if;
  update public.orders
  set status = p_restore_status,
      accepted_at = case when p_restore_status = 'pending'
                         then null else accepted_at end
  where id = p_order_id and status = p_expected_status;
  return found;
end;
$$;

grant execute on function public.undo_order_status(uuid, text, text)
  to anon, authenticated;

-- ============================================================
-- ============================================================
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
