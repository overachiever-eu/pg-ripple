-- merge_worker_latch.sql — merge worker must not spin when delta rows are
-- spread across predicates below merge_threshold.
--
-- A procedure is used so loads can COMMIT before the wait; the background
-- worker cannot see uncommitted delta rows.  When the extension is loaded
-- without shared_preload_libraries the merge worker is not running and the
-- procedure only checks that stats() reports that state.

SET search_path TO pg_ripple, public;
SET client_min_messages TO warning;

CREATE PROCEDURE pg_temp.merge_worker_latch_regression()
LANGUAGE plpgsql
AS $$
DECLARE
    stats jsonb;
    pid integer;
    delta_rows bigint;
    cycles_before bigint;
    cycles_after bigint;
    actual_delta bigint;
    max_pred_delta bigint;
    pred_id bigint;
    n bigint;
    i integer;
    p integer;
    batch integer;
    nt text;
BEGIN
    stats := pg_ripple.stats();
    pid := COALESCE((stats->>'merge_worker_pid')::integer, 0);
    delta_rows := COALESCE((stats->>'unmerged_delta_rows')::bigint, -1);

    -- Default pg_regress cluster: extension loaded without preload, no worker.
    IF pid = 0 OR delta_rows < 0 THEN
        IF delta_rows <> -1 THEN
            RAISE EXCEPTION 'stats unmerged_delta_rows should be -1 without shmem, got %', delta_rows;
        END IF;
        RETURN;
    END IF;

    SET LOCAL pg_ripple.vp_promotion_threshold = 100;
    PERFORM pg_ripple.enable_er_monitoring();
    PERFORM pg_ripple.compact();

    nt := '';
    FOR p IN 1..12 LOOP
        FOR i IN 1..120 LOOP
            nt := nt || format(
                '<http://latch.spin.test/s%s_%s> <http://latch.spin.test/p%s> "seed" .%s',
                p, i, p, E'\n'
            );
        END LOOP;
    END LOOP;
    PERFORM pg_ripple.load_ntriples(nt, false);

    -- Two loads of 12 * 450 stay under the 10,000-triple bulk-load batch size
    -- and push TOTAL_DELTA_ROWS over latch_trigger_threshold (10,000) while
    -- every predicate stays below merge_threshold (10,000).
    FOR batch IN 1..2 LOOP
        nt := '';
        FOR p IN 1..12 LOOP
            FOR i IN 1..450 LOOP
                nt := nt || format(
                    '<http://latch.spin.test/d%s_%s_%s> <http://latch.spin.test/p%s> "delta" .%s',
                    batch, p, i, p, E'\n'
                );
            END LOOP;
        END LOOP;
        PERFORM pg_ripple.load_ntriples(nt, false);
    END LOOP;

    -- Commit so the merge worker can see the delta rows.
    COMMIT;

    stats := pg_ripple.stats();
    delta_rows := (stats->>'unmerged_delta_rows')::bigint;
    IF delta_rows < current_setting('pg_ripple.latch_trigger_threshold')::bigint THEN
        RAISE EXCEPTION 'TOTAL_DELTA_ROWS % is below latch_trigger_threshold', delta_rows;
    END IF;

    max_pred_delta := 0;
    actual_delta := 0;
    FOR pred_id IN
        SELECT id FROM _pg_ripple.predicates WHERE htap = true
    LOOP
        EXECUTE format('SELECT count(*) FROM _pg_ripple.vp_%s_delta', pred_id) INTO n;
        actual_delta := actual_delta + n;
        IF n > max_pred_delta THEN
            max_pred_delta := n;
        END IF;
    END LOOP;

    IF max_pred_delta >= current_setting('pg_ripple.merge_threshold')::bigint THEN
        RAISE EXCEPTION 'a predicate delta has % rows, which meets merge_threshold', max_pred_delta;
    END IF;

    cycles_before := COALESCE((pg_ripple.stats()->>'merge_cycle_count')::bigint, 0);
    PERFORM pg_sleep(5);
    stats := pg_ripple.stats();
    cycles_after := COALESCE((stats->>'merge_cycle_count')::bigint, 0);

    IF cycles_after - cycles_before > 8 THEN
        RAISE EXCEPTION 'merge worker spun: % cycles in 5 seconds', cycles_after - cycles_before;
    END IF;

    -- Empty cycles back off for merge_interval_secs, so wait up to one naptime
    -- for TOTAL_DELTA_ROWS to match the rows actually waiting.
    FOR i IN 1..70 LOOP
        delta_rows := (pg_ripple.stats()->>'unmerged_delta_rows')::bigint;
        actual_delta := 0;
        FOR pred_id IN
            SELECT id FROM _pg_ripple.predicates WHERE htap = true
        LOOP
            EXECUTE format('SELECT count(*) FROM _pg_ripple.vp_%s_delta', pred_id) INTO n;
            actual_delta := actual_delta + n;
        END LOOP;
        EXIT WHEN delta_rows = actual_delta;
        PERFORM pg_sleep(1);
    END LOOP;

    IF delta_rows <> actual_delta THEN
        RAISE EXCEPTION 'TOTAL_DELTA_ROWS % did not reconcile to actual delta rows %',
            delta_rows, actual_delta;
    END IF;

    cycles_after := COALESCE((pg_ripple.stats()->>'merge_cycle_count')::bigint, 0);
    IF cycles_after - cycles_before > 12 THEN
        RAISE EXCEPTION 'merge worker spun while waiting for reconcile: % cycles',
            cycles_after - cycles_before;
    END IF;
END $$;

CALL pg_temp.merge_worker_latch_regression();

SELECT true AS merge_worker_latch_ok;
