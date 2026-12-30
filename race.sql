\set pid :client_id + 1
BEGIN;
SELECT pg_advisory_xact_lock_shared(1806);
INSERT INTO attempts VALUES (:pid,reserve(:pid,1,'req-'||:pid::text));
COMMIT;
