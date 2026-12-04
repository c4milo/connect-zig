"""The first line under each chart's title: connect-zig's version and the commit the run measured,
as `connect-zig v0.9.2, commit 116d64b` (decision 44 as amended on 2026-12-04).

tools/ci.sh gives each chart the version that tools/version.sh names for the checkout it measured:
a release tag, or the latest tag and the count of commits after it, as `v0.9.2+4`. A chart exits
when the version is not of that form, so no chart goes out without the line.
"""

import re
import sys

# A version: a release tag, or a tag and the count of commits after it.
version_form = re.compile(r"v\d+\.\d+\.\d+(\+\d+)?")
# The height the line takes under the title, which moves the rest of each chart down.
line_h = 18


def line(version, commit):
    """The line's text, or an exit where the version is not of its form or no commit is named."""
    if not version_form.fullmatch(version):
        sys.exit(f"chart_version: {version!r} is no version of connect-zig, as v0.9.2 or v0.9.2+4")
    if not commit:
        sys.exit("chart_version: the run names no commit")
    return f"connect-zig {version}, commit {commit}"
