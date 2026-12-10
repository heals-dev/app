#!/usr/bin/env bash
# Starts patient_zero as a named node with background traffic, in IEx.
#
#   PatientZero.Faults.inject(:crash_loop)
#   PatientZero.status()
#   HealProbe.remedies()
#
# DEV ONLY. This uses plain distributed Erlang with a shared cookie, which
# gives full remote code execution to anyone who has the cookie. Production
# uses mTLS and a narrow protocol instead (docs/09-security-model.md).
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../../patients/patient_zero"
iex --sname patient_zero --cookie "${AFAIK_DEV_COOKIE:-afaik-dev-only}" -S mix
