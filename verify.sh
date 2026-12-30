#!/bin/sh
set -eu
cd "$(dirname "$0")"
sh check.sh
python3.12 -B webhook.py
