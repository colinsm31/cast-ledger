-- =============================================================================
-- 0148_protect_strings_category.sql — the Strings category stays (AceStock, 6E
-- code review: finding 8)
--
-- String jobs, player profiles and string pricing find strings by the category
-- named 'Strings' (0042, 0133, 0136). Renaming or deleting it would stop every
-- string job, and the setup checklist invites admins to tidy the starter
-- categories, so the database refuses both. Every other category can still be
-- renamed, and deleted while nothing uses it. Re-runnable.
-- =============================================================================

create or replace function guard_strings_category()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if old.name = 'Strings' and (tg_op = 'DELETE' or new.name is distinct from old.name) then
    raise exception 'String jobs use the Strings category, so it can''t be renamed or deleted';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;
revoke all on function guard_strings_category() from public, anon, authenticated;

drop trigger if exists trg_guard_strings_category on categories;
create trigger trg_guard_strings_category before update of name or delete on categories
  for each row execute function guard_strings_category();
