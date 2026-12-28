SHOW gp_enable_global_deadlock_detector;

CREATE TABLE public.race_src (id int, v text) DISTRIBUTED BY (id);
CREATE TABLE public.race_dst (id int, v text) DISTRIBUTED BY (id);
INSERT INTO public.race_src SELECT g, 'old' FROM generate_series(1, 10) g;

1: SET statement_timeout = '10s';
2: SET statement_timeout = '10s';
3: SET statement_timeout = '10s';

1: BEGIN;
1: LOCK TABLE public.race_dst IN ACCESS EXCLUSIVE MODE;

2: BEGIN;
2: LOCK TABLE public.race_src IN SHARE ROW EXCLUSIVE MODE;
2&: DELETE FROM public.race_src
WHERE (select * from partman.__copy_table('public.race_src', 'public.race_dst', 'id, v', 'id >= 1 AND id < 100'))
  AND id >= 1 AND id < 100;

3&: INSERT INTO public.race_src VALUES (50, 'new');

1: COMMIT;
2<:
2: COMMIT;
3<:

SELECT 'source' AS tbl, * FROM public.race_src
WHERE id = 50
UNION ALL
SELECT 'destination', * FROM public.race_dst WHERE id = 50
ORDER BY tbl;

DROP TABLE public.race_src;
DROP TABLE public.race_dst;

1q:
2q:
3q:
