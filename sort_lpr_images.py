#!/usr/bin/env python3
"""
sort_lpr_images.py

Sorts ALL files in C:\\Temp\\LPR24DV whose names start with YYYYMMDD into:
    C:\\Temp\\LPR24DV\\YYYY\\MM\\DD\\<original filename, UNCHANGED>

and maintains a manifest file listing every date present:
    C:\\Temp\\LPR\\dates.txt        (one date per line, e.g. 2026/06/11)

Rules:
- File names are NEVER modified. If a file with the same name already exists
  at the destination, the file is left in place and a warning is printed.
- Same-volume moves are NTFS renames: NO extra disk space is used.
- Streams the directory with os.scandir() — never loads 1M entries into RAM.
- Date comes from the first 8 chars of the FILENAME (YYYYMMDD).
- Skips files modified within the last N seconds (may still be mid-write).
- Idempotent: safe to stop (Ctrl+C) and re-run. The manifest is rebuilt from
  the actual YYYY/MM/DD folders on disk at the end of every run, and written
  atomically (temp file + replace) so readers never see a half-written file.

Usage:
    python sort_lpr_images.py --dry-run          # preview one pass
    python sort_lpr_images.py                    # one-time sweep
    python sort_lpr_images.py --watch            # run FOREVER, sweep every 60s
    python sort_lpr_images.py --watch --interval 30

Python 3.6+ on Windows, no third-party packages.
"""

import argparse
import os
import sys
import time
from datetime import datetime

DEFAULT_ROOT = r"C:\Temp\LPR24DV"
DEFAULT_DATES_FILE = r"C:\Temp\LPR\dates.txt"


def parse_date_prefix(name):
    """Return (yyyy, mm, dd) if the filename starts with a valid YYYYMMDD, else None."""
    if len(name) < 8 or not name[:8].isdigit():
        return None
    try:
        datetime.strptime(name[:8], "%Y%m%d")  # validates real calendar date
    except ValueError:
        return None
    return name[0:4], name[4:6], name[6:8]


def collect_dates_on_disk(root):
    """Scan root/YYYY/MM/DD folder structure and return a sorted set of 'YYYY/MM/DD'."""
    dates = set()
    try:
        with os.scandir(root) as years:
            for y in years:
                if not (y.is_dir(follow_symlinks=False) and len(y.name) == 4 and y.name.isdigit()):
                    continue
                with os.scandir(y.path) as months:
                    for m in months:
                        if not (m.is_dir(follow_symlinks=False) and len(m.name) == 2 and m.name.isdigit()):
                            continue
                        with os.scandir(m.path) as days:
                            for d in days:
                                if d.is_dir(follow_symlinks=False) and len(d.name) == 2 and d.name.isdigit():
                                    dates.add("{}/{}/{}".format(y.name, m.name, d.name))
    except OSError as e:
        print("WARN: could not scan date folders: {}".format(e), file=sys.stderr)
    return sorted(dates)


def write_dates_file(path, dates):
    """Atomically write the manifest (temp file then replace)."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", newline="\r\n") as f:
        for d in dates:
            f.write(d + "\n")
    os.replace(tmp, path)  # atomic on the same volume


def main():
    ap = argparse.ArgumentParser(description="Sort LPR images into YYYY\\MM\\DD folders (names unchanged).")
    ap.add_argument("--root", default=DEFAULT_ROOT, help="Folder containing the flat images")
    ap.add_argument("--dates-file", default=DEFAULT_DATES_FILE,
                    help="Manifest file listing all dates found (default C:\\Temp\\LPR\\dates.txt)")
    ap.add_argument("--dry-run", action="store_true", help="Preview only; move nothing, write no manifest")
    ap.add_argument("--min-age", type=int, default=30,
                    help="Skip files modified within this many seconds (default 30)")
    ap.add_argument("--ext", default="", help="Only process this extension, e.g. .jpg (default: all files)")
    ap.add_argument("--watch", action="store_true",
                    help="Run forever: sweep, sleep, repeat. Use with Task Scheduler ONSTART or NSSM.")
    ap.add_argument("--interval", type=int, default=60,
                    help="Seconds between sweeps in --watch mode (default 60)")
    args = ap.parse_args()

    root = args.root
    if not os.path.isdir(root):
        print("ERROR: root folder not found: {}".format(root), file=sys.stderr)
        sys.exit(1)

    ext = args.ext.lower()

    def sweep(quiet=False):
        """One pass over the root. Returns (moved, skipped, collisions, errors)."""
        now = time.time()
        moved = skipped = collisions = errors = 0
        made_dirs = set()
        start = time.time()
        with os.scandir(root) as it:
            for entry in it:
                if not entry.is_file(follow_symlinks=False):
                    continue

                name = entry.name
                if ext and not name.lower().endswith(ext):
                    skipped += 1
                    continue

                parsed = parse_date_prefix(name)
                if parsed is None:
                    skipped += 1  # weird name -> stays in root for manual review
                    continue

                try:
                    if now - entry.stat().st_mtime < args.min_age:
                        skipped += 1
                        continue
                except OSError:
                    skipped += 1
                    continue

                yyyy, mm, dd = parsed
                dest_dir = os.path.join(root, yyyy, mm, dd)
                dest = os.path.join(dest_dir, name)  # SAME name, always

                try:
                    if args.dry_run:
                        if moved < 20:
                            print("[DRYRUN] {} -> {}\\{}\\{}\\".format(name, yyyy, mm, dd))
                        moved += 1
                    else:
                        if dest_dir not in made_dirs:
                            os.makedirs(dest_dir, exist_ok=True)
                            made_dirs.add(dest_dir)

                        if os.path.exists(dest):
                            # Never rename. Leave the file where it is and flag it.
                            collisions += 1
                            if collisions <= 20:
                                print("WARN: collision, left in root: {}".format(name), file=sys.stderr)
                            continue

                        os.rename(entry.path, dest)  # same volume = instant, no space used
                        moved += 1
                except OSError as e:
                    errors += 1
                    if errors <= 20:
                        print("WARN: failed on {}: {}".format(name, e), file=sys.stderr)

                if not quiet and (moved + skipped) % 10000 == 0:
                    print("Progress: moved={:,}  skipped={:,}  collisions={:,}  errors={:,}  elapsed={:.0f}s".format(
                        moved, skipped, collisions, errors, time.time() - start), flush=True)

        # Rebuild the dates manifest from what's actually on disk.
        if not args.dry_run and (moved or not os.path.exists(args.dates_file)):
            dates = collect_dates_on_disk(root)
            try:
                write_dates_file(args.dates_file, dates)
                if not quiet:
                    print("Manifest: {} dates written to {}".format(len(dates), args.dates_file), flush=True)
            except OSError as e:
                print("WARN: could not write dates file: {}".format(e), file=sys.stderr)

        return moved, skipped, collisions, errors

    if args.watch:
        print("Watch mode: sweeping {} every {}s. Ctrl+C to stop.".format(root, args.interval), flush=True)
        try:
            while True:
                try:
                    m, s, c, e = sweep(quiet=True)
                    if m or c or e:
                        print("{}  moved={:,}  collisions={:,}  errors={:,}".format(
                            datetime.now().strftime("%Y-%m-%d %H:%M:%S"), m, c, e), flush=True)
                except OSError as e:
                    # Root temporarily unavailable etc. — log and keep running.
                    print("WARN: sweep failed: {}".format(e), file=sys.stderr)
                time.sleep(args.interval)
        except KeyboardInterrupt:
            print("\nStopped.")
        return

    try:
        m, s, c, e = sweep()
    except KeyboardInterrupt:
        print("\nInterrupted — safe to re-run later; progress is preserved.")
        return

    print("\nDONE. moved={:,}  skipped={:,}  collisions={:,}  errors={:,}".format(m, s, c, e))
    if args.dry_run:
        print("(Dry run — nothing was moved, no manifest written.)")


if __name__ == "__main__":
    main()
