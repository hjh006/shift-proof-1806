SELECT pg_advisory_lock(1806);
\! touch gate-ready
DO $$
DECLARE n int; cutoff timestamptz:=clock_timestamp()+interval '25 seconds';
BEGIN
    LOOP
        SELECT count(*) INTO n FROM pg_locks WHERE locktype='advisory'
          AND objid=1806 AND NOT granted AND mode='ShareLock';
        EXIT WHEN n=50;
        IF clock_timestamp()>cutoff THEN RAISE EXCEPTION 'only % waiters',n; END IF;
        PERFORM pg_sleep(0.01);
    END LOOP;
END $$;
\echo PASS simultaneous_waiters=50
SELECT pg_advisory_unlock(1806);
