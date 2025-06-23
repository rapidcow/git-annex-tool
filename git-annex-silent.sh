#!/bin/bash
exec git -c annex.alwayscommit=false annex "$@"
