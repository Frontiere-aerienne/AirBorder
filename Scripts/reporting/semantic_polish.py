#!/usr/bin/env python3
"""PROCEDURAL: Validate a local Claude Code editorial proposal and emit a reviewable patch."""

import argparse
import difflib
import json
from pathlib import Path
import re
import subprocess


REPORT = "Report/main.tex"
# Keep LaTeX, mathematical expressions, numbers and uppercase identifiers intact.
PLAIN = re.compile(r"[^\\{}%$&#_^~]+")
PROTECTED = re.compile(r"\d[\w.,-]*|\b[A-Z]{2,}[\w-]*")
PROSE = re.compile(r"(?m)(?<=\n\n)[A-Za-z][^\n]*(?=\n\n)")


def report_at(revision):
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("Expected a full commit SHA")
    return subprocess.check_output(["git", "show", f"{revision}:{REPORT}"]).decode()


def candidates(before, after):
    start = after.index("\\section{Introduction}")
    end = re.search(r"\\(?:appendix\b|begin\{thebibliography\})", after[start:])
    stop = start + end.start() if end else len(after)
    previous = set(before.splitlines())
    eligible = []
    for match in PROSE.finditer(after, start, stop):
        depth = sum(1 if command == "begin" else -1 for command in
                    re.findall(r"\\(begin|end)\{[^{}]+\}", after[start:match.start()]))
        paragraph = match.group()
        if (depth == 0 and paragraph not in previous and PLAIN.fullmatch(paragraph)
                and 40 <= len(paragraph) <= 2400):
            eligible.append(match)
    return eligible


def valid_rewrite(original, revised):
    return (isinstance(revised, str) and 40 <= len(revised) <= 2400
            and revised == revised.strip() and revised.isprintable()
            and PLAIN.fullmatch(revised)
            and PROTECTED.findall(original) == PROTECTED.findall(revised))


def prepare_patch(before, after, head, proposal):
    matches = candidates(before, after)
    if not isinstance(proposal, dict) or proposal.get("head") != head:
        raise ValueError("The local proposal must identify the reviewed head SHA")
    rows, review = proposal.get("paragraphs"), proposal.get("review")
    if not isinstance(rows, list) or len(rows) != len(matches):
        raise ValueError("Supply every eligible paragraph in its original order")
    if (not isinstance(review, dict) or type(review.get("approved")) is not bool
            or not isinstance(review.get("suggestions"), list)
            or any(not isinstance(item, str) for item in review["suggestions"])):
        raise ValueError("Supply the separate local semantic review decision and suggestions")
    for match, row in zip(matches, rows):
        if (not isinstance(row, dict) or row.get("original") != match.group()
                or not valid_rewrite(match.group(), row.get("proposed"))):
            raise ValueError("Proposed edit failed structural validation")
    if not review["approved"]:
        return "", review
    updated = after
    for match, row in reversed(list(zip(matches, rows))):
        updated = updated[:match.start()] + row["proposed"] + updated[match.end():]
    diff = difflib.unified_diff(after.splitlines(keepends=True), updated.splitlines(keepends=True),
                                f"a/{REPORT}", f"b/{REPORT}")
    return "".join(diff), review


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base")
    parser.add_argument("head")
    parser.add_argument("proposal", type=Path, help="JSON from local copyedit and semantic passes")
    parser.add_argument("patch", type=Path)
    args = parser.parse_args()
    before, after = report_at(args.base), report_at(args.head)
    diff, review = prepare_patch(before, after, args.head, json.loads(args.proposal.read_text()))
    args.patch.with_suffix(".review.json").write_text(json.dumps(review, indent=2) + "\n")
    # Overwrite a previous artifact even when review withholds this patch.
    args.patch.write_text(diff)
    print("Prepared a local editorial patch." if diff else "No editorial patch approved.")


if __name__ == "__main__":
    main()
