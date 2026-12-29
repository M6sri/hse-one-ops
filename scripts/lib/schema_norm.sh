#!/usr/bin/env bash
# Shared schema normalisation for the backup, restore, and fixture.
# Drop only pg_dump's randomly generated \restrict and \unrestrict commands.
# Use AWK's numeric backslash character so shell/API quoting cannot drift.
norm_schema() {
  awk 'BEGIN { slash=sprintf("%c",92) } $1 != (slash "restrict") && $1 != (slash "unrestrict") { print }'
}
