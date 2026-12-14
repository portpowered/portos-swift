#!/usr/bin/env bash
# Checks that README.md's "Testing your integration" snippet equals Tests/PortOSTests/ReadmeTests.swift
# (the part between README-SNIPPET-START and README-SNIPPET-END), so the documented code is a real test.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
test_snippet="$(sed -n '/README-SNIPPET-START/,/README-SNIPPET-END/p' "$root/Tests/PortOSTests/ReadmeTests.swift" | sed '1d;$d')"
readme_snippet="$(sed -n '/<!-- README-SNIPPET-START -->/,/<!-- README-SNIPPET-END -->/p' "$root/README.md" | sed '1,2d;$d' | sed '$d')"
if [ "$test_snippet" != "$readme_snippet" ]; then
  diff <(echo "$test_snippet") <(echo "$readme_snippet") || true
  echo "README.md's testing snippet differs from Tests/PortOSTests/ReadmeTests.swift" >&2
  exit 1
fi
echo "README snippet matches ReadmeTests.swift"
