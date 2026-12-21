#!/bin/bash
# Runs last of the scripts in /var/custom (IBM's setup runs them in `ls`
# order, one after the other). start-db2.sh and update-db2.sh wait for this
# line, so nothing they do overlaps with the custom scripts.
# Keep it the last name in sort order.
echo "(*) Custom scripts completed."
