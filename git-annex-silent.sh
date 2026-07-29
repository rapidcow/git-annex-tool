#!/bin/sh
exec git -c annex.alwayscommit=false annex "$@"
