CREATE TABLE public.t2 (id bigint NOT NULL, v text) PARTITION BY RANGE (id) DISTRIBUTED BY (id);
SELECT partman.create_parent('public.t2', 'id', '10');
INSERT INTO public.t2 SELECT g, 'x' FROM generate_series(1, 25) g;
CREATE TABLE public.t2_undo (id bigint NOT NULL, v text) DISTRIBUTED BY (id);

1: SET statement_timeout = '10s';
2: SET statement_timeout = '10s';
3: SET statement_timeout = '10s';

1: BEGIN;
1: LOCK TABLE partman.part_config IN EXCLUSIVE MODE;

2&: SELECT partman.undo_partition('public.t2', p_target_table := 'public.t2_undo');
3&: SELECT partman.run_maintenance('public.t2');

1: COMMIT;
2<:
3<:

SELECT (SELECT count(*) FROM public.t2) AS source_rows,
       (SELECT count(*) FROM public.t2_undo) AS target_rows;

DELETE FROM partman.part_config WHERE parent_table = 'public.t2';
DROP TABLE public.t2;
DROP TABLE public.t2_undo;
DROP TABLE partman.template_public_t2;

1q:
2q:
3q:
