# G3C-05 — historical database release provenance (DO NOT EXECUTE)

The live Production ledger was verified to match all 36 rows of ledger.json.
This path is a release archive, not an active migration-runner directory.

- historical-development/: exact original SQL bytes for all 36 numbered
  migrations (028–063), each matching source_sha256 in ledger.json. Preserve
  the historical files, including original 063; do not change old checksums.
- deployed-sql/: exact authorised F3 Production SQL batches and extraction
  files. Corrected 063 candidate SHA-256 is
  cb471a36a2928d8af1cbbcd7e6d708dd50632219d5f64ff37064ca4b36633e47.
  The foundation and workspace groups were executed as composite batches;
  individual Production checksums are recorded in ledger.json.
- rehearsed-scheduling-fragments/: six separately accepted D1 candidate
  fragments, with their source/candidate checksums. The exact F3 deployed
  scheduling batch is deployed-sql/scheduling.sql, not a claim that the
  separately rehearsed fragment checksums are the F3 ledger.
- scheduler_tests.rollback-only.sql is historical acceptance evidence only.
- F3-SHA256SUMS is the original package manifest, not a checksum list for
  this relocated directory. F3-deploy.py.reference.txt preserves original
  deployment plan and guards as non-executable review material.

The historical scripts may contain DDL/DML and are not safe to replay on a
database already migrated. NO execution or introduction into a live migration
runner. No customer data or runtime credentials are included.
