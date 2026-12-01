-- =====================================================================
-- QR 點餐系統：資料庫結構（在 Supabase「SQL Editor」整段貼上執行一次）
-- =====================================================================
-- 設計邏輯：
-- 1. 客人不用登入（匿名），所以客人「不能直接碰」購物車與訂單資料表。
--    客人只能透過下面的 RPC 函式（像是櫃台窗口）操作，而且每次都要出示
--    桌子 QR code 裡的 token（一串亂數），系統用它判斷是哪一桌。
-- 2. 店家要登入，且必須登記在 admins 表裡，才能看訂單、改菜單。
-- 3. 價格一律由資料庫計算，不相信手機端傳來的金額（防止竄改）。
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- 資料表 ----------
create table if not exists public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

create table if not exists public.dining_tables (          -- 餐桌
  id bigint generated always as identity primary key,
  name text not null,                                       -- 例：A1、窗邊 3 號
  token uuid not null unique default gen_random_uuid(),     -- 放在 QR code 裡的通行碼
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.categories (             -- 菜單分類
  id bigint generated always as identity primary key,
  name text not null,
  sort int not null default 0
);

create table if not exists public.menu_items (             -- 品項
  id bigint generated always as identity primary key,
  category_id bigint references public.categories(id) on delete set null,
  name text not null,
  description text,
  price int not null check (price >= 0),
  image_url text,
  available boolean not null default true,                  -- false = 售完
  sort int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.cart_items (             -- 每桌共用的購物車
  id bigint generated always as identity primary key,
  table_id bigint not null references public.dining_tables(id) on delete cascade,
  item_id bigint not null references public.menu_items(id) on delete cascade,
  qty int not null check (qty between 1 and 99),
  note text check (char_length(note) <= 100),
  added_by text check (char_length(added_by) <= 20),        -- 誰加的（暱稱）
  created_at timestamptz not null default now()
);

create table if not exists public.orders (                 -- 已送出的訂單
  id bigint generated always as identity primary key,
  table_id bigint references public.dining_tables(id) on delete set null,
  table_name text not null,
  status text not null default 'new'
    check (status in ('new','preparing','served','cancelled')),
  total int not null,
  created_at timestamptz not null default now()
);

create table if not exists public.order_items (            -- 訂單明細（下單當下的品名與價格快照）
  id bigint generated always as identity primary key,
  order_id bigint not null references public.orders(id) on delete cascade,
  item_id bigint,
  name text not null,
  price int not null,
  qty int not null,
  note text,
  added_by text
);

create index if not exists cart_items_table_idx on public.cart_items(table_id);
create index if not exists orders_created_idx on public.orders(created_at desc);
create index if not exists order_items_order_idx on public.order_items(order_id);

-- ---------- 判斷是不是店家 ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid());
$$;

-- ---------- 權限 RLS（Row Level Security） ----------
alter table public.admins        enable row level security;
alter table public.dining_tables enable row level security;
alter table public.categories    enable row level security;
alter table public.menu_items    enable row level security;
alter table public.cart_items    enable row level security;
alter table public.orders        enable row level security;
alter table public.order_items   enable row level security;

-- 菜單：任何人都能看；只有店家能改
create policy "menu read"  on public.categories for select using (true);
create policy "menu admin" on public.categories for all using (public.is_admin()) with check (public.is_admin());
create policy "item read"  on public.menu_items for select using (true);
create policy "item admin" on public.menu_items for all using (public.is_admin()) with check (public.is_admin());

-- 其餘資料表：只有店家能直接讀寫（客人走下面的函式）
create policy "admin self"   on public.admins        for select using (user_id = auth.uid());
create policy "tables admin" on public.dining_tables for all using (public.is_admin()) with check (public.is_admin());
create policy "cart admin"   on public.cart_items    for all using (public.is_admin()) with check (public.is_admin());
create policy "orders admin" on public.orders        for all using (public.is_admin()) with check (public.is_admin());
create policy "oitems admin" on public.order_items   for all using (public.is_admin()) with check (public.is_admin());

-- ---------- 客人用的函式（都要帶桌子 token） ----------

-- 由 token 找出桌子（找不到或停用就回傳 null）
create or replace function public._table_by_token(p_token uuid) returns public.dining_tables
language sql stable security definer set search_path = public as $$
  select * from public.dining_tables where token = p_token and active;
$$;
revoke execute on function public._table_by_token(uuid) from public, anon, authenticated;

create or replace function public.get_table_info(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then return null; end if;
  return json_build_object('id', t.id, 'name', t.name);
end $$;

-- 讀取這桌的共享購物車
create or replace function public.get_cart(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  return coalesce((
    select json_agg(json_build_object(
      'id', c.id, 'item_id', c.item_id, 'name', m.name, 'price', m.price,
      'available', m.available, 'qty', c.qty, 'note', c.note, 'added_by', c.added_by
    ) order by c.created_at)
    from public.cart_items c join public.menu_items m on m.id = c.item_id
    where c.table_id = t.id), '[]'::json);
end $$;

-- 加入購物車：同一人、同品項、同備註 → 數量相加
create or replace function public.cart_add(p_token uuid, p_item_id bigint, p_qty int, p_note text, p_nick text)
returns void language plpgsql security definer set search_path = public as $$
declare t public.dining_tables; v_note text; v_nick text;
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  if p_qty is null or p_qty < 1 or p_qty > 99 then raise exception '數量錯誤'; end if;
  if not exists (select 1 from public.menu_items where id = p_item_id and available) then
    raise exception '此品項已售完';
  end if;
  v_note := nullif(left(trim(coalesce(p_note,'')), 100), '');
  v_nick := nullif(left(trim(coalesce(p_nick,'')), 20), '');
  update public.cart_items set qty = least(qty + p_qty, 99)
   where table_id = t.id and item_id = p_item_id
     and note is not distinct from v_note and added_by is not distinct from v_nick;
  if not found then
    insert into public.cart_items(table_id, item_id, qty, note, added_by)
    values (t.id, p_item_id, p_qty, v_note, v_nick);
  end if;
end $$;

-- 修改數量（0 = 刪除）；只能改自己這桌的
create or replace function public.cart_set_qty(p_token uuid, p_cart_id bigint, p_qty int)
returns void language plpgsql security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  if p_qty <= 0 then
    delete from public.cart_items where id = p_cart_id and table_id = t.id;
  else
    update public.cart_items set qty = least(p_qty, 99) where id = p_cart_id and table_id = t.id;
  end if;
end $$;

-- 送出訂單：鎖住這桌 → 用資料庫價格算總額 → 建訂單 → 清空購物車
create or replace function public.submit_order(p_token uuid) returns bigint
language plpgsql security definer set search_path = public as $$
declare t public.dining_tables; v_total int; v_order bigint;
begin
  select * into t from public.dining_tables where token = p_token and active for update;
  if t.id is null then raise exception '桌號無效'; end if;
  if exists (select 1 from public.cart_items c join public.menu_items m on m.id=c.item_id
             where c.table_id = t.id and not m.available) then
    raise exception '購物車裡有已售完的品項，請先移除';
  end if;
  select sum(c.qty * m.price) into v_total
    from public.cart_items c join public.menu_items m on m.id = c.item_id
   where c.table_id = t.id;
  if v_total is null then raise exception '購物車是空的'; end if;

  insert into public.orders(table_id, table_name, total) values (t.id, t.name, v_total)
  returning id into v_order;
  insert into public.order_items(order_id, item_id, name, price, qty, note, added_by)
  select v_order, m.id, m.name, m.price, c.qty, c.note, c.added_by
    from public.cart_items c join public.menu_items m on m.id = c.item_id
   where c.table_id = t.id order by c.created_at;
  delete from public.cart_items where table_id = t.id;
  return v_order;
end $$;

-- 這桌今天送出過的訂單與狀態
create or replace function public.get_table_orders(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  return coalesce((
    select json_agg(json_build_object(
      'id', o.id, 'status', o.status, 'total', o.total, 'created_at', o.created_at,
      'items', (select json_agg(json_build_object('name', i.name, 'qty', i.qty, 'note', i.note, 'added_by', i.added_by) order by i.id)
                from public.order_items i where i.order_id = o.id)
    ) order by o.created_at desc)
    from public.orders o
    where o.table_id = t.id and o.created_at > now() - interval '12 hours'), '[]'::json);
end $$;

grant execute on function public.get_table_info(uuid), public.get_cart(uuid),
  public.cart_add(uuid,bigint,int,text,text), public.cart_set_qty(uuid,bigint,int),
  public.submit_order(uuid), public.get_table_orders(uuid) to anon, authenticated;

-- ---------- 即時推播：讓後台即時收到新訂單 ----------
alter publication supabase_realtime add table public.orders;

-- ---------- 範例資料（可刪） ----------
insert into public.categories(name, sort) values ('主餐',1),('小菜',2),('飲料',3);
insert into public.menu_items(category_id, name, description, price, sort)
select c.id, v.name, v.descr, v.price, v.sort from (values
  ('主餐','招牌滷肉飯','慢火滷製三小時',45,1),
  ('主餐','雞腿便當','附三樣配菜',110,2),
  ('小菜','燙青菜','當季時蔬',35,1),
  ('小菜','滷蛋','',15,2),
  ('飲料','冬瓜茶','古早味',25,1),
  ('飲料','無糖綠茶','',25,2)
) as v(cat,name,descr,price,sort) join public.categories c on c.name = v.cat;
insert into public.dining_tables(name) values ('A1'),('A2'),('A3');
