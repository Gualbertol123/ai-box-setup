#!/usr/bin/env bash
# Erase every disk except the one the system runs on (and USB sticks).
# Shows the disks and asks you to type ERASE first. Same code the setup uses.
exec bash "$(dirname "$(readlink -f "$0")")/setup-server.sh" wipe-disks
