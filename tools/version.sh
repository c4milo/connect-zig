#!/bin/sh
# Prints connect-zig's version at the checkout in the current folder, which each chart names under
# its title (decision 44 as amended on 2026-12-04): the release tag at the commit, or the latest
# tag before it and the count of commits after that tag, as `v0.9.2+4`. A checkout with no tag in
# its history prints `unknown`, which a chart refuses (tools/chart_version.py).
#
#   tools/version.sh
set -eu
if ! described="$(git describe --tags --match 'v[0-9]*' 2>/dev/null)"; then
    echo unknown
    exit 0
fi
# `git describe` writes a commit past a tag as `<tag>-<count>-g<hash>`.
printf '%s\n' "${described}" | sed -E 's/-([0-9]+)-g[0-9a-f]+$/+\1/'
