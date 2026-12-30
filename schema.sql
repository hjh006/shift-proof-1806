-- Standalone synthetic proof. Run only in the ephemeral cluster created by check.sh.
CREATE TABLE site (
    id int PRIMARY KEY,
    area text NOT NULL,
    capacity int NOT NULL CHECK (capacity >= 0),
    remaining int NOT NULL CHECK (remaining BETWEEN 0 AND capacity)
);
INSERT INTO site VALUES (1,'A',5,5), (2,'A',20,20), (3,'B',20,20), (4,'B',20,20);

CREATE TYPE phase AS ENUM
    ('new','collecting','complete','booked','interviewed','hired','rejected','handoff');
CREATE TABLE person (
    id int PRIMARY KEY,
    phone_token text NOT NULL UNIQUE CHECK (phone_token ~ '^demo-[0-9]{3}$'),
    area text NOT NULL,
    preferred int NOT NULL REFERENCES site,
    state phase NOT NULL DEFAULT 'new',
    note text
);
CREATE TABLE event_queue (
    seq bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind text NOT NULL,
    person_id int NOT NULL REFERENCES person,
    prior phase,
    next_state phase NOT NULL
);

-- Illustrative graph, pending the buyer's final policy. No automated hiring or rejection.
CREATE FUNCTION may_move(a phase, b phase) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE a
        WHEN 'new' THEN b IN ('collecting','handoff')
        WHEN 'collecting' THEN b IN ('complete','handoff')
        WHEN 'complete' THEN b IN ('booked','handoff')
        WHEN 'booked' THEN b IN ('interviewed','complete','handoff')
        WHEN 'interviewed' THEN b IN ('hired','rejected','handoff')
        WHEN 'handoff' THEN b IN ('collecting','complete','rejected')
        ELSE false END
$$;

CREATE FUNCTION capture_change() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE topic text;
BEGIN
    IF TG_OP='INSERT' THEN
        IF NEW.state <> 'new' THEN RAISE EXCEPTION 'start at new' USING ERRCODE='23514'; END IF;
        topic := 'candidate.created';
    ELSE
        IF NOT may_move(OLD.state,NEW.state) THEN
            RAISE EXCEPTION 'invalid transition' USING ERRCODE='23514';
        END IF;
        IF NEW.state='rejected' AND coalesce(NEW.note,'') !~ '[^[:space:]]' THEN
            RAISE EXCEPTION 'reason required' USING ERRCODE='23514';
        END IF;
        topic := CASE
            WHEN NEW.state='handoff' THEN 'handoff.requested'
            WHEN NEW.state='complete' AND OLD.state <> 'booked' THEN 'candidate.completed'
            ELSE 'candidate.updated' END;
    END IF;
    INSERT INTO event_queue(kind,person_id,prior,next_state)
        VALUES (topic,NEW.id,OLD.state,NEW.state);
    RETURN NEW;
END $$;
CREATE TRIGGER record_state AFTER INSERT OR UPDATE OF state ON person
    FOR EACH ROW EXECUTE FUNCTION capture_change();

CREATE TABLE reservation (
    person_id int PRIMARY KEY REFERENCES person,
    site_id int NOT NULL REFERENCES site,
    request_id text NOT NULL UNIQUE
);
CREATE FUNCTION reserve(pid int, sid int, rid text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE current_state phase;
BEGIN
    SELECT state INTO STRICT current_state FROM person WHERE id=pid FOR UPDATE;
    IF EXISTS (SELECT 1 FROM reservation WHERE person_id=pid) THEN
        IF EXISTS (SELECT 1 FROM reservation
                   WHERE person_id=pid AND site_id=sid AND request_id=rid)
        THEN RETURN 'replay'; END IF;
        RETURN 'conflict';
    END IF;
    IF current_state <> 'complete' THEN RETURN 'wrong_state'; END IF;
    -- A guarded write, not a separate read followed by an unguarded decrement.
    UPDATE site SET remaining=remaining-1 WHERE id=sid AND remaining>0;
    IF NOT FOUND THEN RETURN 'full'; END IF;
    INSERT INTO reservation VALUES (pid,sid,rid);
    UPDATE person SET state='booked' WHERE id=pid;
    INSERT INTO event_queue(kind,person_id,next_state) VALUES ('booking.created',pid,'booked');
    RETURN 'created';
END $$;
CREATE TABLE attempts (person_id int PRIMARY KEY, result text NOT NULL);
