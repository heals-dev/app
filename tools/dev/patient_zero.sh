#!/usr/bin/env bash
# Starts patient_zero as a named node with background traffic, in IEx.
#
#   PatientZero.Faults.inject(:crash_loop)
#   PatientZero.status()
#   HealProbe.remedies()
#
# DEV ONLY. This is plain distributed Erlang, which gives full remote code
# execution to anyone who has the cookie. So the node and epmd listen on
# 127.0.0.1 only, and the cookie comes from the owner-only ~/.erlang.cookie,
# never a flag that `ps` shows (env.sh). Production uses mTLS and a narrow
# protocol instead (docs/09-security-model.md).
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../../patients/patient_zero"
ERL_AFLAGS="$HEALS_DEV_DIST" iex --name patient_zero@127.0.0.1 -S mix
