// Recorded byte-exact psql --csv stdout shapes (vendored psql 16.16, toolboxcontext @ 127.0.0.1:5432).
// Ground truth for parseCsvRecords; re-record with the probes in
// docs/superpowers/plans/2026-12-14-data-plane-repair.md (Task 1 Step 1) if the transport changes.

export const JSON_ROW_OUTPUT =
  'j\n"{""metadata"":{""k"": ""v""},""content"":""l1\\nl2 \\""q\\"" x|y"",""itemkey"":7}"\n'

export const HEADER_ONLY_OUTPUT = 'j\n'
