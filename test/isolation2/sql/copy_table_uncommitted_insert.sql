CREATE TABLE public.race_src (id int, v text) DISTRIBUTED BY (id);
CREATE TABLE public.race_dst (id int, v text) DISTRIBUTED BY (id);
INSERT INTO public.race_src SELECT g, 'old' FROM generate_series(1, 10) g;

1: SET statement_timeout = '10s';
2: SET statement_timeout = '10s';

1: BEGIN;
1: INSERT INTO public.race_src VALUES (50, 'new');

2: BEGIN;
2&: LOCK TABLE public.race_src IN SHARE ROW EXCLUSIVE MODE;

1: COMMIT;
2<:
2: DELETE FROM public.race_src
WHERE (SELECT * FROM partman.__copy_table(
    'public.race_src',
    'public.race_dst',
    'id, v',
    'id >= 1 AND id < 100'))
AND id >= 1 AND id < 100;
2: COMMIT;

SELECT 'source' AS tbl, * FROM public.race_src
UNION ALL
SELECT 'destination', * FROM public.race_dst
ORDER BY id;

DROP TABLE public.race_src;
DROP TABLE public.race_dst;

1q:
2q:
