DO $$
DECLARE winner int;
BEGIN
    ASSERT (SELECT count(*)=50 FROM attempts);
    ASSERT (SELECT count(*)=5 FROM attempts WHERE result='created');
    ASSERT (SELECT count(*)=45 FROM attempts WHERE result='full');
    ASSERT (SELECT count(*)=5 FROM reservation WHERE site_id=1);
    ASSERT (SELECT remaining=0 FROM site WHERE id=1);
    ASSERT (SELECT count(*)=5 FROM person WHERE state='booked');
    ASSERT NOT EXISTS (SELECT 1 FROM attempts a JOIN person p ON a.person_id=p.id
                       WHERE (a.result='created')<>(p.state='booked'));
    SELECT min(person_id) INTO winner FROM reservation;
    ASSERT reserve(winner,1,'req-'||winner::text)='replay';
    ASSERT reserve(winner,2,'other')='conflict';
    ASSERT (SELECT remaining=20 FROM site WHERE id=2);
    ASSERT (SELECT count(*)=5 FROM event_queue WHERE kind='booking.created');
    ASSERT (SELECT count(*)=250 FROM event_queue);
    ASSERT (SELECT count(*)=165 FROM event_queue WHERE prior IS NOT NULL AND may_move(prior,next_state));
END $$;
SELECT 'PASS clients='||count(*)||' success='||count(*) FILTER (WHERE result='created')||
       ' full='||count(*) FILTER (WHERE result='full')||
       ' remaining='||(SELECT remaining FROM site WHERE id=1) FROM attempts;
SELECT 'PASS replay=no_extra_seat conflict=no_extra_seat events='||count(*)||
       ' booking_events='||count(*) FILTER (WHERE kind='booking.created') FROM event_queue;
