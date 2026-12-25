
-- disable gdd

1: show gp_enable_global_deadlock_detector;

ALTER SYSTEM SET gp_enable_global_deadlock_detector TO off;
-- Use utility session on seg 0 to restart coordinator. This way avoids the
-- situation where session issuing the restart doesn't disappear
-- itself.
1U:SELECT pg_ctl(dir, 'restart') from lockmodes_datadir;

2: show gp_enable_global_deadlock_detector;
