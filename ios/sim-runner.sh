#!/bin/sh
# Runs a test binary built for the iOS Simulator inside the booted simulator.
exec xcrun simctl spawn booted "$@"
