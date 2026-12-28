#!/bin/bash
# Compatibility wrapper kept while the host user unit invokes this path.
exec /usr/bin/env python3 "$(dirname "$0")/cleanup-nodes.py" "$@"
