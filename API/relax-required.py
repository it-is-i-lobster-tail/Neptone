#!/usr/bin/env python3 -I
"""Writes a copy of the contract with fields the app must tolerate missing made optional.

The app no longer has an offline limit: downloads stay playable however long the device is
offline. NeptoneD may still send `offline_policy` (in `/v1/me`) and `offline_until` (in
downloads), or may stop sending them; the app reads neither. The checked-in contract is
synced verbatim from NeptoneD, so the generator works on a copy with them taken out of
`required`, and decoding succeeds with or without them.

Usage: relax-required.py IN.yaml OUT.yaml
"""
import re
import sys

OPTIONAL = ["offline_policy", "offline_until"]

source, target = sys.argv[1], sys.argv[2]
text = open(source, encoding="utf-8").read()


def relax(match):
    names = [n.strip() for n in match.group(2).split(",")]
    kept = [n for n in names if n not in OPTIONAL]
    return f"{match.group(1)}[{', '.join(kept)}]"


relaxed, count = re.subn(r"^(\s*required: )\[([^\]\n]*)\]", relax, text, flags=re.M)
open(target, "w", encoding="utf-8").write(relaxed)
