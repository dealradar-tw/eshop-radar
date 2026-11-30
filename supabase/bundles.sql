-- 特價雷達：讓「組合包」也能被關注、標記已購買、計算點擊數（排行榜才算得到）
-- 一般遊戲編號是 6 碼；組合包編號是 14 碼（70070000 開頭＝台港、70080000 開頭＝日本），
-- 因為組合包後 6 碼可能和某款遊戲相同，所以不能只存後 6 碼。
-- 這份檔案可以重複執行。請整份貼到 Supabase 的 SQL Editor 執行。

alter table public.marks drop constraint if exists marks_id_check;
alter table public.marks add constraint marks_id_check check (id ~ '^([0-9]{6}|700[78]0000[0-9]{6})$');
alter table public.game_views drop constraint if exists game_views_id_check;
alter table public.game_views add constraint game_views_id_check check (id ~ '^([0-9]{6}|700[78]0000[0-9]{6})$');
alter table public.game_stats drop constraint if exists game_stats_id_check;
alter table public.game_stats add constraint game_stats_id_check check (id ~ '^([0-9]{6}|700[78]0000[0-9]{6})$');

create or replace function public.sync_marks(p_device uuid, p_kind text, p_ids text[])
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  ids text[];
  hdr json;
  ip text;
  iph text;
  is_new boolean;
  cnt int;
  total int;
begin
  if p_kind not in ('fav', 'buy') then raise exception 'bad kind'; end if;
  if p_device is null then raise exception 'bad device'; end if;

  select coalesce(array_agg(distinct x), '{}') into ids
    from unnest(coalesce(p_ids, '{}')) x where x ~ '^([0-9]{6}|700[78]0000[0-9]{6})$';
  if cardinality(ids) > 500 then raise exception 'too many'; end if;

  -- 來源 IP：只取雜湊，不存原始值
  begin
    hdr := nullif(current_setting('request.headers', true), '')::json;
  exception when others then
    hdr := null;
  end;
  ip := btrim(coalesce(hdr->>'cf-connecting-ip', split_part(coalesce(hdr->>'x-forwarded-for', ''), ',', 1), ''));
  if ip <> '' then iph := md5('dealradar-v1:' || ip); end if;

  select not exists (select 1 from public.devices where device = p_device) into is_new;

  if iph is not null then
    select count(*) into cnt from public.sync_log where ip_hash = iph and scope = 'sync' and ts > now() - interval '1 hour';
    if cnt >= 120 then raise exception 'rate limited'; end if;
    if is_new then
      select count(*) into cnt from public.sync_log where ip_hash = iph and scope = 'sync' and new_device and ts > now() - interval '1 day';
      if cnt >= 20 then raise exception 'too many new devices'; end if;
    end if;
    insert into public.sync_log (ip_hash, new_device) values (iph, is_new);
  end if;

  insert into public.devices (device) values (p_device)
    on conflict (device) do update set last_sync = now();

  delete from public.marks where device = p_device and kind = p_kind and id <> all(ids);
  insert into public.marks (device, id, kind)
    select p_device, x, p_kind from unnest(ids) x
    on conflict do nothing;

  select count(*)::int into total from public.marks where device = p_device;
  update public.devices set n_marks = total where device = p_device;

  -- 偶爾清理：同步紀錄只留 2 天；180 天沒有同步的裝置連同其標記一起刪除
  if random() < 0.02 then
    delete from public.sync_log where ts < now() - interval '2 days';
    delete from public.marks where device in (select device from public.devices where last_sync < now() - interval '180 days');
    delete from public.devices where last_sync < now() - interval '180 days';
  end if;
end
$$;

create or replace function public.log_view(p_device uuid, p_id text) returns void
language plpgsql security definer set search_path = public as $$
declare n int; today date := (now() at time zone 'Asia/Taipei')::date;
begin
  if p_device is null or p_id is null or p_id !~ '^([0-9]{6}|700[78]0000[0-9]{6})$' then raise exception 'bad input'; end if;
  perform public._rate('view', 600, interval '1 hour');
  perform public._touch_device(p_device);
  select count(*) into n from public.game_views where device = p_device and day = today;
  if n >= 300 then return; end if;                       -- 單一裝置一天最多計 300 款
  insert into public.game_views (device, id, day) values (p_device, p_id, today) on conflict do nothing;
  get diagnostics n = row_count;
  if n > 0 then
    insert into public.game_stats (id, views) values (p_id, 1)
      on conflict (id) do update set views = public.game_stats.views + 1;
  end if;
  if random() < 0.02 then
    delete from public.game_views where day < today - 2;
  end if;
end $$;

revoke all on function public.sync_marks(uuid, text, text[]) from public;
grant execute on function public.sync_marks(uuid, text, text[]) to anon;
revoke all on function public.log_view(uuid, text) from public;
grant execute on function public.log_view(uuid, text) to anon;
