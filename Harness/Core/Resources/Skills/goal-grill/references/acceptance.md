# Acceptance examples

A file edit is complete when the intended file contains the requested content, relevant surrounding behavior remains coherent, and meaningful available checks pass. Read first; a stale or ambiguous exact edit should lead to another read, not a broader destructive replacement.

A runtime task is complete when the correct files are on the runtime host, the relevant command executes, exit_code is checked, timed_out and truncated are considered, and the required result is transferred or reported. Do not assume a native file edit reached the host.

A GitHub publication is complete when the requested repository and branch have the returned commit SHA, or a requested PR has a valid returned URL. Before mutation inspect the branch head and intended native files. On a stale-head error read the updated files and reconcile; do not force overwrite. A successful API request is distinct from CI passing.

A small web app is complete when source files exist, behavior has been tested through available host tools, and a runnable/openable delivery is available. Without a browser tool or device preview, report that interaction remains unverified.

An Office edit is complete when the package opens structurally, requested content is present, and any promised recalculation or layout checks actually ran with available programs. Do not silently substitute text extraction for visual inspection.

Useful final report: what changed, where the user can find it, what was tested, what remains dependent on setup, and the actual publication SHA/URL if requested. Avoid calling an unfinished verification successful.
