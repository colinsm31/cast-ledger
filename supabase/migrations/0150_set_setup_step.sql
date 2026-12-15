-- =============================================================================
-- 0150_set_setup_step.sql — ticking one setup step (AceStock, 6E code review:
-- finding 15)
--
-- The setup page saved the whole list of ticked steps, so two admins (or two
-- tabs) ticking different steps at once could lose one tick. set_setup_step()
-- adds or takes off just the one. It runs with the caller's rights: the
-- settings row's own policy decides who may (admins), and it returns false
-- when nothing was saved. Re-runnable.
-- =============================================================================

create or replace function set_setup_step(p_step text, p_checked boolean)
returns boolean
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
begin
  update settings
     set setup_checked_steps = case when p_checked then array_append(array_remove(setup_checked_steps, p_step), p_step)
                                    else array_remove(setup_checked_steps, p_step) end,
         updated_at = now()
   where id;
  return found;
end;
$$;
comment on function set_setup_step(text, boolean) is
  'Ticks one setup step off by hand, or undoes it (6E); false when nothing was saved (not an admin)';

revoke all on function set_setup_step(text, boolean) from public, anon;
grant execute on function set_setup_step(text, boolean) to authenticated;
