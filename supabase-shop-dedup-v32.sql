-- FunRun v32. Remove overlapping products from the shop catalog.
-- Existing inventory is preserved.
create or replace function private.shop_catalog() returns jsonb language sql immutable
set search_path=pg_catalog as $$ select '{"proximity":100,"lastseen":125,"echo":125,"scanner":175,"heatmap":175,"radar":175,"gpsglimt":250,"nuke":250,"fakepackage":125,"sixth":100,"gut":100,"decoy":125,"undercover":125,"camouflage":175,"silent":175,"mirror":250,"mystery":80}'::jsonb; $$;
revoke all on function private.shop_catalog() from public,anon,authenticated;
