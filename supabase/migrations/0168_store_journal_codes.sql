-- =============================================================================
-- 0168_store_journal_codes.sql — a store keeps its QuickBooks code
-- (AceStock, Phase 6F follow-up)
--
-- Before: the web app worked out a store's part of the journal number
-- ("AS-20261105-EASTSIDE") from its name each time. Renaming the store, or
-- opening another with a similar name, changed the number of days already
-- exported, so exporting one again could count it twice in QuickBooks.
--
-- Now each store's code is saved once, when it's added, and stays when it's
-- renamed. Stores there already keep the code they have today. The app can
-- read the code but not set it: no write grant (0152 grants by column).
--
-- Re-runnable.
-- =============================================================================

alter table locations add column if not exists journal_code text;
comment on column locations.journal_code is
  'The store''s part of a QuickBooks journal number, from its first name; never changes (0168)';

-- Internal. A name's plain letters and digits, at most 9: QuickBooks takes 21
-- characters in a journal number and "AS-20261125-" uses 12.
create or replace function plain_journal_code(p_name text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select left(regexp_replace(upper(p_name), '[^A-Z0-9]', '', 'g'), 9);
$$;
revoke all on function plain_journal_code(text) from public, anon, authenticated;

-- Internal. The code with the first p_id_length characters of the store's id on the end.
create or replace function journal_code_with_id(p_name text, p_id uuid, p_id_length integer)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select left(plain_journal_code(p_name), 9 - p_id_length) || left(upper(replace(p_id::text, '-', '')), p_id_length);
$$;
revoke all on function journal_code_with_id(text, uuid, integer) from public, anon, authenticated;

-- The stores there already: exactly what the app worked out until now, where
-- every store sharing a code gets part of its id.
update locations l
   set journal_code = case
         when plain_journal_code(l.name) = ''
           or exists (select 1 from locations o where o.id <> l.id and plain_journal_code(o.name) = plain_journal_code(l.name))
         then journal_code_with_id(l.name, l.id, 4)
         else plain_journal_code(l.name)
       end
 where journal_code is null;

create or replace function set_store_journal_code()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_id_length integer := 4;
begin
  new.journal_code := plain_journal_code(new.name);
  -- Another store has it: only the new one's is told apart, so no existing code moves.
  while new.journal_code = '' or exists (select 1 from locations where journal_code = new.journal_code) loop
    new.journal_code := journal_code_with_id(new.name, new.id, v_id_length);
    exit when v_id_length = 9;
    v_id_length := v_id_length + 1;
  end loop;
  return new;
end;
$$;
revoke all on function set_store_journal_code() from public, anon, authenticated;

drop trigger if exists trg_store_journal_code on locations;
create trigger trg_store_journal_code before insert on locations
  for each row execute function set_store_journal_code();

alter table locations alter column journal_code set not null;
create unique index if not exists uq_locations_journal_code on locations (journal_code);
