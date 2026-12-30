-- Generate 100 fictional CSV rows; exactly 20 repeat a token with a later sequence.
CREATE TEMP TABLE incoming(line int, phone_token text, area text);
\copy (SELECT i, 'demo-'||lpad(((i-1)%80+1)::text,3,'0'), CASE WHEN i%2=1 THEN 'A' ELSE 'B' END FROM generate_series(1,100) AS s(i) ORDER BY i) TO 'leads.csv' CSV HEADER
\copy incoming FROM 'leads.csv' CSV HEADER
CREATE TEMP VIEW allocation AS
WITH first_seen AS (
    SELECT DISTINCT ON (phone_token) * FROM incoming ORDER BY phone_token,line
), numbered AS (
    SELECT *,row_number() OVER (PARTITION BY area ORDER BY line)-1 AS n FROM first_seen
), pool AS (
    SELECT area,array_agg(id ORDER BY id) AS ids FROM site GROUP BY area
)
SELECT line,phone_token,area,ids[1+(n%cardinality(ids))::int] AS preferred
FROM numbered JOIN pool USING(area);
INSERT INTO person(id,phone_token,area,preferred) SELECT * FROM allocation ORDER BY line
    ON CONFLICT (phone_token) DO NOTHING;
INSERT INTO person(id,phone_token,area,preferred) SELECT * FROM allocation ORDER BY line
    ON CONFLICT (phone_token) DO NOTHING;
DO $$
BEGIN
    ASSERT (SELECT count(*)=100 FROM incoming);
    ASSERT (SELECT count(*)=80 FROM person);
    ASSERT (SELECT count(*)=80 FROM event_queue WHERE kind='candidate.created');
    ASSERT NOT EXISTS (
        SELECT 1 FROM person p JOIN site s ON p.preferred=s.id
        WHERE p.area<>s.area OR p.preferred<>1+((p.id-1)%2)*2+(((p.id-1)/2)%2)
    );
    ASSERT (SELECT count(*)=4 AND min(n)=20 AND max(n)=20
            FROM (SELECT preferred,count(*) n FROM person GROUP BY preferred) t);
END $$;
\echo PASS csv=100 unique=80 duplicates=20 replay_inserts=0 allocation=20/20/20/20

-- Independent expected edge list. Exercise the actual trigger on all 64 state pairs.
CREATE TEMP TABLE expected (a phase,b phase,PRIMARY KEY(a,b));
INSERT INTO expected VALUES
 ('new','collecting'),('new','handoff'),('collecting','complete'),('collecting','handoff'),
 ('complete','booked'),('complete','handoff'),('booked','interviewed'),('booked','complete'),
 ('booked','handoff'),('interviewed','hired'),('interviewed','rejected'),('interviewed','handoff'),
 ('handoff','collecting'),('handoff','complete'),('handoff','rejected');
-- Reach each starting state via real transitions on a fresh synthetic row. Roll back fixtures.
BEGIN;
DO $$
DECLARE src phase; dst phase; step phase; route phase[]; fixture int:=100; valid boolean; actual boolean; before_n int; passed int:=0; denied int:=0;
BEGIN
    FOREACH src IN ARRAY enum_range(NULL::phase) LOOP
        route:=CASE src
            WHEN 'new' THEN '{}'::phase[]
            WHEN 'collecting' THEN '{collecting}'::phase[]
            WHEN 'complete' THEN '{collecting,complete}'::phase[]
            WHEN 'booked' THEN '{collecting,complete,booked}'::phase[]
            WHEN 'interviewed' THEN '{collecting,complete,booked,interviewed}'::phase[]
            WHEN 'hired' THEN '{collecting,complete,booked,interviewed,hired}'::phase[]
            WHEN 'rejected' THEN '{handoff,rejected}'::phase[]
            WHEN 'handoff' THEN '{handoff}'::phase[] END;
        FOREACH dst IN ARRAY enum_range(NULL::phase) LOOP
            fixture:=fixture+1;
            INSERT INTO person(id,phone_token,area,preferred)
                VALUES (fixture,'demo-'||fixture,'A',1);
            FOREACH step IN ARRAY route LOOP
                UPDATE person SET state=step,note='synthetic reason' WHERE id=fixture;
            END LOOP;
            ASSERT (SELECT state=src FROM person WHERE id=fixture);
            SELECT EXISTS(SELECT 1 FROM expected WHERE a=src AND b=dst) INTO valid;
            SELECT count(*) INTO before_n FROM event_queue;
            BEGIN
                UPDATE person SET state=dst,note='synthetic reason' WHERE id=fixture;
                actual:=true;
            EXCEPTION WHEN check_violation THEN actual:=false;
            END;
            ASSERT actual=valid;
            ASSERT (SELECT count(*)=before_n+valid::int FROM event_queue);
            IF valid THEN
                ASSERT (SELECT prior=src AND next_state=dst FROM event_queue ORDER BY seq DESC LIMIT 1);
                passed:=passed+1;
            ELSE
                ASSERT (SELECT state=src FROM person WHERE id=fixture);
                denied:=denied+1;
            END IF;
        END LOOP;
    END LOOP;
    ASSERT passed=15 AND denied=49;
    UPDATE person SET state='collecting' WHERE id=80;
    UPDATE person SET state='handoff' WHERE id=80;
    BEGIN
        UPDATE person SET state='rejected',note=E' \t ' WHERE id=80;
        RAISE EXCEPTION 'blank reason accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
END $$;
ROLLBACK;
\echo PASS state_pairs=64 allowed=15 denied=49 blank_rejection=blocked
UPDATE person SET state='collecting';
UPDATE person SET state='complete';
BEGIN;
DO $$ BEGIN ASSERT reserve(80,1,'rollback-test')='created'; END $$;
ROLLBACK;
DO $$
BEGIN
    ASSERT (SELECT remaining=5 FROM site WHERE id=1);
    ASSERT (SELECT count(*)=0 FROM reservation);
    ASSERT (SELECT count(*)=240 FROM event_queue);
    ASSERT (SELECT count(*)=80 FROM event_queue WHERE kind='candidate.completed');
END $$;
\echo PASS rollback=quota+booking+outbox
