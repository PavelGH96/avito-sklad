-- =====================================================================
-- Склад Авито · миграция для версии 3.3
-- Запустить ОДИН раз: Supabase → SQL Editor → New query → вставить всё → Run.
-- Повторный запуск безопасен.
-- =====================================================================

-- 0. Вспомогательные функции -------------------------------------------
create or replace function public.sklad_am_member() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.sklad_members
                 where email = lower(coalesce(auth.jwt()->>'email', '')));
$$;

-- Владелец = тот, кто первым попал в sklad_members (так работает sklad_claim).
-- Пока таблица пустая, «владельцем» считается любой — чтобы первый вход сработал.
create or replace function public.sklad_is_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.sklad_members)
      or lower(coalesce(auth.jwt()->>'email', '')) =
         (select email from public.sklad_members order by added_at asc, email asc limit 1);
$$;

grant execute on function public.sklad_am_member() to authenticated;
grant execute on function public.sklad_is_owner()  to authenticated;

-- 1. Доступ: добавлять, менять и убирать помощников может только владелец --
-- RESTRICTIVE-политики добавляются к уже существующим и сужают их,
-- поэтому старые политики трогать не нужно.
drop policy if exists "sklad owner: insert members" on public.sklad_members;
create policy "sklad owner: insert members" on public.sklad_members
  as restrictive for insert to authenticated
  with check (public.sklad_is_owner());

drop policy if exists "sklad owner: update members" on public.sklad_members;
create policy "sklad owner: update members" on public.sklad_members
  as restrictive for update to authenticated
  using (public.sklad_is_owner()) with check (public.sklad_is_owner());

drop policy if exists "sklad owner: delete members" on public.sklad_members;
create policy "sklad owner: delete members" on public.sklad_members
  as restrictive for delete to authenticated
  using (public.sklad_is_owner() and email <> lower(coalesce(auth.jwt()->>'email', '')));

-- 2. Фото товаров в Storage -------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('sklad-photos', 'sklad-photos', true, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true;

drop policy if exists "sklad photos: select" on storage.objects;
create policy "sklad photos: select" on storage.objects for select to authenticated
  using (bucket_id = 'sklad-photos' and public.sklad_am_member());
drop policy if exists "sklad photos: insert" on storage.objects;
create policy "sklad photos: insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'sklad-photos' and public.sklad_am_member());
drop policy if exists "sklad photos: update" on storage.objects;
create policy "sklad photos: update" on storage.objects for update to authenticated
  using (bucket_id = 'sklad-photos' and public.sklad_am_member());
drop policy if exists "sklad photos: delete" on storage.objects;
create policy "sklad photos: delete" on storage.objects for delete to authenticated
  using (bucket_id = 'sklad-photos' and public.sklad_am_member());

-- 3. История движения товара в отдельной таблице ----------------------
create table if not exists public.sklad_moves (
  id         text primary key,
  data       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table public.sklad_moves enable row level security;
drop policy if exists "sklad moves: members" on public.sklad_moves;
create policy "sklad moves: members" on public.sklad_moves for all to authenticated
  using (public.sklad_am_member()) with check (public.sklad_am_member());
grant select, insert, update, delete on public.sklad_moves to authenticated;
create index if not exists sklad_moves_product on public.sklad_moves ((data->>'productId'));

do $$ begin
  alter publication supabase_realtime add table public.sklad_moves;
exception when duplicate_object or undefined_object then null; end $$;

-- перенос старой истории из карточек товаров (то, что ещё не обрезалось)
insert into public.sklad_moves (id, data)
select p.id || '-h' || t.ord,
       jsonb_build_object(
         'productId', p.id,
         'date',      t.h->>'date',
         'qty',       coalesce((t.h->>'qty')::numeric, 0),
         'note',      coalesce(t.h->>'note', ''),
         'created',   (coalesce(extract(epoch from (t.h->>'date')::date), 0) * 1000)::bigint + t.ord,
         'legacy',    true)
from public.sklad_products p
cross join lateral jsonb_array_elements(
  case when jsonb_typeof(p.data->'history') = 'array' then p.data->'history' else '[]'::jsonb end
) with ordinality as t(h, ord)
on conflict (id) do nothing;

-- 4. Проверка: у всех таблиц склада должно быть «RLS включён = true» ------
select c.relname as "таблица", c.relrowsecurity as "RLS включён"
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and c.relname like 'sklad_%' and c.relkind = 'r'
order by 1;
