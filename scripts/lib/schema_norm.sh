#!/usr/bin/env bash
# One definition of what counts as a schema difference, used by the backup
# workflow, the restore script and the fixture. Two copies drift; one does not.
#
# Excluded on purpose, because they differ between a database and its restore
# without meaning the schema changed:
#   * the random \restrict / \unrestrict token pair that recent pg_dump versions
#     emit;
#   * SELECT pg_catalog.setval(...) lines, which carry a sequence's current value.
# Everything else stays in, so a real difference is never hidden.
norm_schema() {
  grep -vE '^\(un)?restrict |^SELECT pg_catalog\.setval'
}
