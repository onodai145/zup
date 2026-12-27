#!/bin/sh
# Starts the image's zup on an emulated old CPU of the same architecture and prints what it says.
# The image is built on one machine and run on others: code for the build machine's own CPU dies with SIGILL
# before the first log line, and no test on that same machine can see it.
#   scripts/docker-cpu-check.sh <image>
# Without any setting zup stops at "invalid configuration: MissingSetting": printing that is a pass.
# qemu-user is installed into a throwaway container, so this needs the Debian mirrors.
set -eu
# --init: as PID 1 qemu would ignore the signal it raises when the program crashes, and hang.
docker run --rm --init --user 0:0 --entrypoint sh "$1" -c '
  set -e
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends qemu-user >/dev/null
  case "$(uname -m)" in
    x86_64) cpu=qemu64 ;;      # x86-64-v1: no AVX
    aarch64) cpu=cortex-a53 ;; # ARMv8.0: no LSE, no SVE (Raspberry Pi 3)
    *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
  esac
  timeout 60 "qemu-$(uname -m)" -cpu "$cpu" /usr/local/bin/zup
'
