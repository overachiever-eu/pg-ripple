//! Merge-worker cycle helpers: pending-row recount and idle backoff.
//!
//! Kept out of `worker.rs` so that file stays within the 1,000-line CI limit.

use pgrx::bgworkers::BackgroundWorker;
use pgrx::prelude::*;
use std::time::{Duration, Instant};

/// Count rows currently sitting in HTAP delta tables.
///
/// Used to reconcile `TOTAL_DELTA_ROWS` with the rows actually waiting, so a
/// stale insert counter cannot stay above `latch_trigger_threshold` forever.
pub(crate) fn recount_pending_delta_rows() -> i64 {
    let installed: bool = Spi::get_one::<bool>(
        "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'pg_ripple')",
    )
    .unwrap_or(None)
    .unwrap_or(false);
    if !installed {
        return 0;
    }

    let pred_ids: Vec<i64> = Spi::connect(|c| {
        c.select(
            "SELECT id FROM _pg_ripple.predicates WHERE htap = true",
            None,
            &[],
        )
        .unwrap_or_else(|e| pgrx::error!("merge worker: delta recount catalog error: {e}"))
        .filter_map(|row| row.get::<i64>(1).ok().flatten())
        .collect()
    });

    let mut total = 0i64;
    for p_id in pred_ids {
        let n: i64 = Spi::get_one_with_args::<i64>(
            &format!("SELECT count(*)::bigint FROM _pg_ripple.vp_{p_id}_delta"),
            &[],
        )
        .unwrap_or(None)
        .unwrap_or(0);
        total = total.saturating_add(n);
    }
    total
}

/// Reconcile the shared delta counter with the rows actually waiting.
pub(crate) fn reconcile_delta_counter() {
    let actual = recount_pending_delta_rows();
    crate::shmem::set_delta_count(actual);
}

/// Wait `secs` seconds even if the latch is already set.
///
/// A cycle that merged nothing must not immediately start another cycle just
/// because `ExecutorEnd` set the latch.  Wait in short timeout slices so
/// SIGTERM is still observed promptly.
///
/// Returns `false` when the worker should exit.
pub(crate) fn wait_naptime_ignoring_latch(secs: u64) -> bool {
    let deadline = Instant::now() + Duration::from_secs(secs.max(1));
    while Instant::now() < deadline {
        if BackgroundWorker::sigterm_received() {
            return false;
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        let slice = remaining.min(Duration::from_millis(250));
        let timeout_ms = slice.as_millis().max(1) as std::os::raw::c_long;

        // SAFETY: `MyLatch` is this worker's PGPROC latch.  Waiting with
        // `WL_TIMEOUT` (and not `WL_LATCH_SET`) ignores a latch that was set
        // during the previous cycle.  `WL_EXIT_ON_PM_DEATH` still terminates
        // the wait if the postmaster dies.
        let rc = unsafe {
            pg_sys::WaitLatch(
                pg_sys::MyLatch,
                (pg_sys::WL_TIMEOUT | pg_sys::WL_EXIT_ON_PM_DEATH) as i32,
                timeout_ms,
                pg_sys::PG_WAIT_EXTENSION,
            )
        };
        // SAFETY: ResetLatch is the matching clear for this process's latch
        // after WaitLatch returns.
        unsafe {
            pg_sys::ResetLatch(pg_sys::MyLatch);
        }
        pg_sys::check_for_interrupts!();
        if (rc as u32) & pg_sys::WL_POSTMASTER_DEATH != 0 {
            return false;
        }
        if BackgroundWorker::sigterm_received() {
            return false;
        }
    }
    true
}
