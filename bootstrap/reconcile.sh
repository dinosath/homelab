#!/bin/sh
# Transitional: reconcile is now `mise run reconcile` (ansible/playbooks/pull.yml, then
# reconcile.yml). A runner still on the old bash reconcile pulls this file and re-executes it;
# hand over to the new task. fd 9 held the old run's lock: close it so the new run can take it.
# Delete this file once every runner has run the new reconcile once.
exec 9>&-
cd "$(dirname "$0")/.." && exec mise run reconcile
