-- bulk_load_merge.sql — bulk loads must raise TOTAL_DELTA_ROWS and merge.
--
-- load_ntriples_into_graph writes a new predicate into vp_rare, then
-- promotion copies those rows into the dedicated delta table.  The merge
-- worker used to see TOTAL_DELTA_ROWS = 0 and skip the cycle, leaving the
-- bulk-loaded rows unmerged until a later single-triple insert.
--
-- A procedure is used so the load can COMMIT before the wait; the background
-- worker cannot see uncommitted delta rows.  When the extension is loaded
-- without shared_preload_libraries the merge worker is not running: the
-- procedure still checks that the load promoted the predicate, and checks
-- the shared counter only when shmem is initialised.

SET search_path TO pg_ripple, public;
SET client_min_messages TO warning;

CREATE PROCEDURE pg_temp.bulk_load_merge_regression()
LANGUAGE plpgsql
AS $$
DECLARE
    stats jsonb;
    pid integer;
    delta_rows bigint;
    actual_delta bigint;
    pred_delta bigint;
    pred_id bigint;
    loaded bigint;
    graph_count bigint;
    merge_threshold bigint;
    nt text;
    i integer;
    n bigint;
BEGIN
    stats := pg_ripple.stats();
    pid := COALESCE((stats->>'merge_worker_pid')::integer, 0);
    delta_rows := COALESCE((stats->>'unmerged_delta_rows')::bigint, -1);
    merge_threshold := current_setting('pg_ripple.merge_threshold')::bigint;

    -- Default pg_regress cluster: extension loaded without preload, no worker.
    IF pid = 0 OR delta_rows < 0 THEN
        IF delta_rows <> -1 THEN
            RAISE EXCEPTION 'stats unmerged_delta_rows should be -1 without shmem, got %', delta_rows;
        END IF;
    ELSE
        PERFORM pg_ripple.compact();
        COMMIT;
    END IF;

    PERFORM pg_ripple.drop_graph('http://bulk.merge.test/g');
    COMMIT;

    -- One predicate, more than merge_threshold rows, no insert_triple calls.
    -- Default bulk_load_use_copy is on, so this is the COPY-style batch path
    -- once the predicate is promoted; the first load still lands in vp_rare
    -- and is moved into delta by promotion.
    SELECT string_agg(
        format(
            '<http://bulk.merge.test/s%s> <http://bulk.merge.test/p> "v" .',
            g
        ),
        E'\n'
    )
    INTO nt
    FROM generate_series(1, merge_threshold + 50) AS g;

    loaded := pg_ripple.load_ntriples_into_graph(nt, 'http://bulk.merge.test/g');
    IF loaded <> merge_threshold + 50 THEN
        RAISE EXCEPTION 'load_ntriples_into_graph returned %, expected %',
            loaded, merge_threshold + 50;
    END IF;

    -- COPY-style reload of a second batch into the same graph after promotion
    -- would change the expected count; keep a single bulk load and no
    -- single-triple inserts.

    COMMIT;

    graph_count := pg_ripple.triple_count_in_graph('http://bulk.merge.test/g');
    IF graph_count <> merge_threshold + 50 THEN
        RAISE EXCEPTION 'graph holds % triples after bulk load, expected %',
            graph_count, merge_threshold + 50;
    END IF;

    SELECT d.id INTO pred_id
    FROM _pg_ripple.dictionary d
    WHERE d.value = 'http://bulk.merge.test/p' AND d.kind = 0;
    IF pred_id IS NULL THEN
        RAISE EXCEPTION 'bulk-load predicate was not encoded';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM _pg_ripple.predicates WHERE id = pred_id AND htap = true
    ) THEN
        RAISE EXCEPTION 'bulk-load predicate % was not promoted to an HTAP table', pred_id;
    END IF;

    EXECUTE format('SELECT count(*) FROM _pg_ripple.vp_%s_delta', pred_id) INTO pred_delta;

    actual_delta := 0;
    FOR n IN
        SELECT id FROM _pg_ripple.predicates WHERE htap = true
    LOOP
        EXECUTE format('SELECT count(*) FROM _pg_ripple.vp_%s_delta', n) INTO loaded;
        actual_delta := actual_delta + loaded;
    END LOOP;

    -- Without a merge worker the promoted predicate must still hold the
    -- bulk-loaded rows in its delta table.
    IF pid = 0 THEN
        IF pred_delta < merge_threshold THEN
            RAISE EXCEPTION 'bulk load left predicate delta at % rows, expected >= %',
                pred_delta, merge_threshold;
        END IF;
        RETURN;
    END IF;

    -- An empty merge cycle can recount TOTAL_DELTA_ROWS before this load
    -- commits, so the counter may briefly read 0 while the delta table still
    -- holds the bulk-loaded rows.  The worker must still merge those rows.
    -- Empty cycles back off for merge_interval_secs and then wait another
    -- naptime, so allow up to 150 seconds.
    FOR i IN 1..150 LOOP
        EXECUTE format('SELECT count(*) FROM _pg_ripple.vp_%s_delta', pred_id) INTO pred_delta;
        -- Release ACCESS SHARE locks so the merge worker can swap tables.
        COMMIT;
        EXIT WHEN pred_delta < merge_threshold;
        PERFORM pg_sleep(1);
    END LOOP;

    IF pred_delta >= merge_threshold THEN
        RAISE EXCEPTION 'bulk-loaded delta still has % rows after 150s (merge_threshold %)',
            pred_delta, merge_threshold;
    END IF;

    graph_count := pg_ripple.triple_count_in_graph('http://bulk.merge.test/g');
    IF graph_count <> merge_threshold + 50 THEN
        RAISE EXCEPTION 'graph holds % triples after merge, expected %',
            graph_count, merge_threshold + 50;
    END IF;

    -- Counter must match the rows actually waiting after the merge cycle.
    FOR i IN 1..70 LOOP
        delta_rows := (pg_ripple.stats()->>'unmerged_delta_rows')::bigint;
        actual_delta := 0;
        FOR n IN
            SELECT id FROM _pg_ripple.predicates WHERE htap = true
        LOOP
            EXECUTE format('SELECT count(*) FROM _pg_ripple.vp_%s_delta', n) INTO loaded;
            actual_delta := actual_delta + loaded;
        END LOOP;
        COMMIT;
        EXIT WHEN delta_rows = actual_delta;
        PERFORM pg_sleep(1);
    END LOOP;

    IF delta_rows <> actual_delta THEN
        RAISE EXCEPTION 'TOTAL_DELTA_ROWS % did not match actual delta rows %',
            delta_rows, actual_delta;
    END IF;
END $$;

CALL pg_temp.bulk_load_merge_regression();

SELECT true AS bulk_load_merge_ok;
