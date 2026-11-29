-- Removes everything 00_test_helpers.sql created.
drop function if exists public._assert(text, boolean, text);
drop function if exists public._assert_num(text, numeric, numeric);
drop function if exists public._assert_text(text, text, text);
drop function if exists public._assert_denied(text, text);
drop function if exists public._assert_no_rows(text, text);
drop function if exists public._assert_rows(text, text, int);
drop function if exists public._mk_lease(text, numeric, int, uuid);
drop function if exists public._mk_due(uuid, date, numeric, int);
drop function if exists public._mk_period(uuid, date, int);
drop function if exists public._alloc_shape(jsonb);
drop sequence if exists public._test_seq;
