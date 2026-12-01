-- =====================================================================
-- 升級 02：冰店功能（在 Supabase SQL Editor 整段貼上執行一次）
--   1. 品項選項：配料（任選 N 樣、超過加價）、甜度、淋醬、份量
--   2. 外帶：桌位可設為「外帶」，訂單分內用／外帶
--   3. 取餐號碼：每天從 1 號開始
--   4. 新狀態 ready（做好了，等客人取餐）
--   5. 範例冰店菜單（會刪掉原本的便當範例菜色）
-- =====================================================================

-- ---------- 1. 資料表調整 ----------
alter table public.dining_tables add column if not exists kind text not null default 'table'
  check (kind in ('table','takeout'));

create table if not exists public.option_groups (       -- 選項群組，例如「配料」「甜度」
  id bigint generated always as identity primary key,
  name text not null,
  min_select int not null default 0 check (min_select >= 0),   -- 至少選幾項（0 = 可不選）
  max_select int not null default 1 check (max_select >= 1),   -- 最多選幾項（1 = 單選）
  free_count int not null default 0 check (free_count >= 0),   -- 前幾項免費（含在基本價內）
  extra_price int not null default 0 check (extra_price >= 0), -- 超過免費數量後，每項加價
  sort int not null default 0
);

create table if not exists public.options (             -- 選項，例如「芋圓」「半糖」
  id bigint generated always as identity primary key,
  group_id bigint not null references public.option_groups(id) on delete cascade,
  name text not null,
  price int not null default 0 check (price >= 0),             -- 這個選項本身的加價（例如芒果 +20）
  available boolean not null default true,
  sort int not null default 0
);

create table if not exists public.item_option_groups (  -- 哪個品項可以選哪些群組
  item_id bigint not null references public.menu_items(id) on delete cascade,
  group_id bigint not null references public.option_groups(id) on delete cascade,
  sort int not null default 0,
  primary key (item_id, group_id)
);

alter table public.cart_items  add column if not exists option_ids bigint[] not null default '{}';
alter table public.order_items add column if not exists options jsonb;
alter table public.order_items add column if not exists options_text text;
alter table public.orders add column if not exists order_type text not null default 'dine_in'
  check (order_type in ('dine_in','takeout'));
alter table public.orders add column if not exists pickup_no int;
alter table public.orders drop constraint if exists orders_status_check;
alter table public.orders add constraint orders_status_check
  check (status in ('new','preparing','ready','served','cancelled'));

-- ---------- 2. 權限 ----------
alter table public.option_groups      enable row level security;
alter table public.options            enable row level security;
alter table public.item_option_groups enable row level security;
drop policy if exists "og read" on public.option_groups;
drop policy if exists "og admin" on public.option_groups;
drop policy if exists "op read" on public.options;
drop policy if exists "op admin" on public.options;
drop policy if exists "iog read" on public.item_option_groups;
drop policy if exists "iog admin" on public.item_option_groups;
create policy "og read"   on public.option_groups      for select using (true);
create policy "og admin"  on public.option_groups      for all using (public.is_admin()) with check (public.is_admin());
create policy "op read"   on public.options            for select using (true);
create policy "op admin"  on public.options            for all using (public.is_admin()) with check (public.is_admin());
create policy "iog read"  on public.item_option_groups for select using (true);
create policy "iog admin" on public.item_option_groups for all using (public.is_admin()) with check (public.is_admin());

-- ---------- 3. 計價函式（核心） ----------
-- 輸入：品項 id、選了哪些選項 id
-- 檢查：選項屬於這個品項、沒售完、每個群組的選擇數量在 min～max 之間
-- 輸出：單價、選項明細（json）、選項文字（例：配料：芋圓、紅豆｜甜度：半糖）
create or replace function public._price_item(p_item bigint, p_opts bigint[])
returns table(unit_price int, options jsonb, options_text text)
language plpgsql stable security definer set search_path = public as $$
declare v_total int; g record; v_cnt int; v_json jsonb := '[]'; v_txt text[] := '{}';
begin
  select price into v_total from public.menu_items where id = p_item and available;
  if v_total is null then raise exception '此品項已售完'; end if;
  p_opts := coalesce(p_opts, '{}');
  if exists (select 1 from unnest(p_opts) x(id)
             left join public.options o on o.id = x.id
             left join public.item_option_groups ig on ig.group_id = o.group_id and ig.item_id = p_item
             where o.id is null or ig.item_id is null or not o.available) then
    raise exception '選項不正確或已售完';
  end if;
  for g in select og.* from public.item_option_groups ig join public.option_groups og on og.id = ig.group_id
           where ig.item_id = p_item order by ig.sort, og.sort, og.id loop
    select count(*) into v_cnt from public.options o where o.group_id = g.id and o.id = any(p_opts);
    if v_cnt < g.min_select then raise exception '「%」至少要選 % 項', g.name, g.min_select; end if;
    if v_cnt > g.max_select then raise exception '「%」最多只能選 % 項', g.name, g.max_select; end if;
    if v_cnt > 0 then
      v_total := v_total
        + (select coalesce(sum(price), 0) from public.options where group_id = g.id and id = any(p_opts))
        + greatest(0, v_cnt - g.free_count) * g.extra_price;
      v_json := v_json || jsonb_build_array(jsonb_build_object('group', g.name,
        'items', (select jsonb_agg(name order by sort, id) from public.options where group_id = g.id and id = any(p_opts))));
      v_txt := v_txt || (g.name || '：' ||
        (select string_agg(name, '、' order by sort, id) from public.options where group_id = g.id and id = any(p_opts)));
    end if;
  end loop;
  return query select v_total, v_json, nullif(array_to_string(v_txt, '｜'), '');
end $$;

-- 同上，但出錯時不中斷，回傳空價格（用來標示購物車裡失效的品項）
create or replace function public._price_item_safe(p_item bigint, p_opts bigint[])
returns table(unit_price int, options jsonb, options_text text)
language plpgsql stable security definer set search_path = public as $$
begin
  return query select * from public._price_item(p_item, p_opts);
exception when others then
  return query select null::int, null::jsonb, '（選項已變更或售完，請刪除後重新加入）'::text;
end $$;

revoke execute on function public._price_item(bigint, bigint[]) from public, anon, authenticated;
revoke execute on function public._price_item_safe(bigint, bigint[]) from public, anon, authenticated;

-- ---------- 4. 客人用的函式（更新版） ----------
create or replace function public.get_table_info(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then return null; end if;
  return json_build_object('id', t.id, 'name', t.name, 'kind', t.kind);
end $$;

create or replace function public.get_cart(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  return coalesce((
    select json_agg(json_build_object(
      'id', c.id, 'item_id', c.item_id, 'name', m.name, 'price', p.unit_price,
      'available', p.unit_price is not null, 'options_text', p.options_text,
      'qty', c.qty, 'note', c.note, 'added_by', c.added_by
    ) order by c.created_at)
    from public.cart_items c
    join public.menu_items m on m.id = c.item_id
    cross join lateral public._price_item_safe(c.item_id, c.option_ids) p
    where c.table_id = t.id), '[]'::json);
end $$;

drop function if exists public.cart_add(uuid, bigint, int, text, text);
create or replace function public.cart_add(p_token uuid, p_item_id bigint, p_qty int, p_note text, p_nick text,
                                           p_option_ids bigint[] default '{}')
returns void language plpgsql security definer set search_path = public as $$
declare t public.dining_tables; v_note text; v_nick text; v_opts bigint[];
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  if p_qty is null or p_qty < 1 or p_qty > 99 then raise exception '數量錯誤'; end if;
  v_opts := coalesce(array(select distinct x from unnest(p_option_ids) x where x is not null order by 1), '{}');
  perform * from public._price_item(p_item_id, v_opts);       -- 檢查選項是否合法
  v_note := nullif(left(trim(coalesce(p_note, '')), 100), '');
  v_nick := nullif(left(trim(coalesce(p_nick, '')), 20), '');
  update public.cart_items set qty = least(qty + p_qty, 99)
   where table_id = t.id and item_id = p_item_id and option_ids = v_opts
     and note is not distinct from v_note and added_by is not distinct from v_nick;
  if not found then
    insert into public.cart_items(table_id, item_id, qty, note, added_by, option_ids)
    values (t.id, p_item_id, p_qty, v_note, v_nick, v_opts);
  end if;
end $$;

drop function if exists public.submit_order(uuid);
create or replace function public.submit_order(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare t public.dining_tables; v_total int; v_order bigint; v_no int;
begin
  select * into t from public.dining_tables where token = p_token and active for update;
  if t.id is null then raise exception '桌號無效'; end if;
  if exists (select 1 from public.cart_items c cross join lateral public._price_item_safe(c.item_id, c.option_ids) p
             where c.table_id = t.id and p.unit_price is null) then
    raise exception '購物車裡有售完或選項已變更的品項，請先移除';
  end if;
  select sum(c.qty * p.unit_price) into v_total
    from public.cart_items c cross join lateral public._price_item(c.item_id, c.option_ids) p
   where c.table_id = t.id;
  if v_total is null then raise exception '購物車是空的'; end if;

  -- 取餐號：鎖住避免兩桌同時拿到同一號；以台灣時間的「今天」為準
  perform pg_advisory_xact_lock(hashtext('qr_order_pickup_no'));
  select coalesce(max(pickup_no), 0) + 1 into v_no from public.orders
   where created_at >= (date_trunc('day', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei');

  insert into public.orders(table_id, table_name, total, order_type, pickup_no)
  values (t.id, t.name, v_total, case when t.kind = 'takeout' then 'takeout' else 'dine_in' end, v_no)
  returning id into v_order;
  insert into public.order_items(order_id, item_id, name, price, qty, note, added_by, options, options_text)
  select v_order, m.id, m.name, p.unit_price, c.qty, c.note, c.added_by, p.options, p.options_text
    from public.cart_items c join public.menu_items m on m.id = c.item_id
    cross join lateral public._price_item(c.item_id, c.option_ids) p
   where c.table_id = t.id order by c.created_at;
  delete from public.cart_items where table_id = t.id;
  return json_build_object('id', v_order, 'pickup_no', v_no);
end $$;

create or replace function public.get_table_orders(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare t public.dining_tables;
begin
  t := public._table_by_token(p_token);
  if t.id is null then raise exception '桌號無效'; end if;
  return coalesce((
    select json_agg(json_build_object(
      'id', o.id, 'pickup_no', o.pickup_no, 'order_type', o.order_type, 'status', o.status,
      'total', o.total, 'created_at', o.created_at,
      'items', (select json_agg(json_build_object('name', i.name, 'qty', i.qty, 'note', i.note,
                                'options_text', i.options_text, 'added_by', i.added_by) order by i.id)
                from public.order_items i where i.order_id = o.id)
    ) order by o.created_at desc)
    from public.orders o
    where o.table_id = t.id and o.created_at > now() - interval '12 hours'), '[]'::json);
end $$;

-- 叫號螢幕：只回傳今天外帶單的號碼與狀態（沒有任何個資）
create or replace function public.get_pickup_board() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'preparing', coalesce((select json_agg(pickup_no order by pickup_no) from public.orders
       where order_type = 'takeout' and status in ('new','preparing')
         and created_at >= (date_trunc('day', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei')), '[]'),
    'ready', coalesce((select json_agg(pickup_no order by pickup_no) from public.orders
       where order_type = 'takeout' and status = 'ready'
         and created_at >= (date_trunc('day', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei')), '[]'));
$$;

grant execute on function public.get_table_info(uuid), public.get_cart(uuid),
  public.cart_add(uuid, bigint, int, text, text, bigint[]), public.cart_set_qty(uuid, bigint, int),
  public.submit_order(uuid), public.get_table_orders(uuid), public.get_pickup_board() to anon, authenticated;

-- ---------- 5. 範例冰店菜單（可依需要修改） ----------
delete from public.menu_items where name in ('招牌滷肉飯','雞腿便當','燙青菜','滷蛋','冬瓜茶','無糖綠茶');
delete from public.categories c where c.name in ('主餐','小菜','飲料')
  and not exists (select 1 from public.menu_items m where m.category_id = c.id);

insert into public.categories(name, sort) values ('自選剉冰',1),('特色冰品',2),('飲品熱食',3);

insert into public.option_groups(name, min_select, max_select, free_count, extra_price, sort) values
  ('配料', 1, 10, 4, 10, 1),   -- 任選 4 樣，第 5 樣起每樣 +$10，最多 10 樣
  ('淋醬', 1, 1, 0, 0, 2),
  ('甜度', 1, 1, 0, 0, 3),
  ('份量', 1, 1, 0, 0, 4);

insert into public.options(group_id, name, price, sort)
select g.id, v.name, v.price, v.sort from (values
  ('配料','紅豆',0,1),('配料','綠豆',0,2),('配料','花生',0,3),('配料','芋圓',0,4),('配料','地瓜圓',0,5),
  ('配料','粉粿',0,6),('配料','粉圓',0,7),('配料','仙草',0,8),('配料','愛玉',0,9),('配料','湯圓',0,10),
  ('配料','芒果丁',20,11),('配料','布丁',10,12),
  ('淋醬','黑糖',0,1),('淋醬','糖水',0,2),('淋醬','煉乳',10,3),
  ('甜度','正常',0,1),('甜度','少糖',0,2),('甜度','半糖',0,3),('甜度','微糖',0,4),
  ('份量','一般',0,1),('份量','大份',20,2)
) as v(grp, name, price, sort) join public.option_groups g on g.name = v.grp;

insert into public.menu_items(category_id, name, description, price, sort)
select c.id, v.name, v.descr, v.price, v.sort from (values
  ('自選剉冰','自選配料剉冰','配料任選 4 樣，第 5 樣起每樣 +$10',50,1),
  ('特色冰品','芒果牛奶冰','新鮮芒果＋煉乳',120,1),
  ('特色冰品','黑糖粉粿冰','手工粉粿、黑糖蜜',70,2),
  ('飲品熱食','燒仙草','附芋圓、花生',55,1),
  ('飲品熱食','綠豆湯','冰／熱皆可，請在備註寫',40,2),
  ('飲品熱食','冬瓜茶','古早味',25,3)
) as v(cat, name, descr, price, sort) join public.categories c on c.name = v.cat;

insert into public.item_option_groups(item_id, group_id, sort)
select m.id, g.id, g.sort from (values
  ('自選配料剉冰','配料'),('自選配料剉冰','淋醬'),('自選配料剉冰','甜度'),('自選配料剉冰','份量'),
  ('芒果牛奶冰','甜度'),('芒果牛奶冰','份量'),
  ('黑糖粉粿冰','甜度'),('黑糖粉粿冰','份量'),
  ('燒仙草','甜度'),('綠豆湯','甜度'),('冬瓜茶','甜度')
) as v(item, grp) join public.menu_items m on m.name = v.item join public.option_groups g on g.name = v.grp;

insert into public.dining_tables(name, kind) values ('外帶', 'takeout');
