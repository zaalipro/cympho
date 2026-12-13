"""Measures and removes saved Claude Code files in scoped local sandbox homes,
and measures the application and issue checkouts with the same walk.

Run only by Cympho.Monitor.Home, as
  python3 -I monitor_home.py scan ROOT COMPANY
  python3 -I monitor_home.py delete ROOT COMPANY AGENT ISSUE KIND FINGERPRINT
  python3 -I monitor_home.py app ROOT [SKIP ...]
  python3 -I monitor_home.py workspaces ROOT   (stdin: {"issues": [...], "max_entries": n})
It prints one JSON object. It never prints paths or reads file contents, opens
every directory relative to its verified parent without following links, and
stops at a fixed depth, entry budget and deadline.
"""

import hashlib
import json
import os
import re
import stat
import sys
import time

UUID = re.compile(r"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z")
SESSION = re.compile(
    r"\A([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl\Z"
)
SUBAGENT = re.compile(r"\Aagent-[A-Za-z0-9_-]{1,128}\.jsonl\Z")
FINGERPRINT = re.compile(r"\A[0-9a-f]{64}\Z")
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)
MAX_DEPTH = 64
SIZE_BUDGET = 200000
DEADLINE = time.monotonic() + 20
budget = [500000]


class Unavailable(Exception):
    pass


def tick():
    budget[0] -= 1
    if budget[0] < 0 or time.monotonic() > DEADLINE:
        raise Unavailable()


def entries(fd):
    """Yields (name, lstat) for each entry of an open directory, in name order."""
    for name in sorted(os.listdir(fd)):
        tick()
        try:
            yield name, os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            continue


def open_dir(fd, name, st=None):
    """Opens a real subdirectory without following a link; None if it is not one."""
    if st is None:
        try:
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            return None
    if not stat.S_ISDIR(st.st_mode):
        return None
    sub = os.open(name, DIR_FLAGS, dir_fd=fd)
    opened = os.fstat(sub)
    if (opened.st_dev, opened.st_ino) != (st.st_dev, st.st_ino):
        os.close(sub)
        raise Unavailable()
    return sub


def open_path(fd, names):
    current = fd
    for name in names:
        sub = open_dir(current, name)
        if current != fd:
            os.close(current)
        if sub is None:
            return None
        current = sub
    return os.dup(current) if current == fd else current


def open_root(path, private=True):
    """Opens a root one component at a time without links; the sandbox root must be private."""
    parts = path.split("/")
    if parts[0] != "" or any(part in ("", ".", "..") for part in parts[1:]):
        raise Unavailable()
    fd = os.open("/", DIR_FLAGS)
    try:
        for part in parts[1:]:
            sub = os.open(part, DIR_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = sub
        st = os.fstat(fd)
        if private and (st.st_uid != os.geteuid() or st.st_mode & 0o077):
            raise Unavailable()
        return fd
    except BaseException:
        os.close(fd)
        raise


def identity(st):
    return [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]


def removable(fd, name, st=None):
    """The identity of a regular, singly linked file this user owns, or None."""
    if st is None:
        try:
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            return None
    if stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.geteuid():
        return identity(st)
    return None


def candidates(home):
    """Removable items: the changelog cache, and each session transcript with its subagent files."""
    items = []
    cache = open_path(home, [".claude", "cache"])
    if cache is not None:
        try:
            found = removable(cache, "changelog.md")
            if found:
                items.append(["cache", [[[".claude", "cache"], "changelog.md", found]]])
        finally:
            os.close(cache)

    projects = open_path(home, [".claude", "projects"])
    if projects is None:
        return items
    try:
        for project, st in entries(projects):
            folder = open_dir(projects, project, st)
            if folder is None:
                continue
            try:
                items.extend(sessions(folder, [".claude", "projects", project]))
            finally:
                os.close(folder)
    finally:
        os.close(projects)
    return items


def sessions(folder, dirs):
    items = []
    for name, st in entries(folder):
        match = SESSION.match(name)
        found = match and removable(folder, name, st)
        if not found:
            continue
        # Subagent files go first, so an interrupted cleanup keeps the transcript.
        files = []
        subagents = open_path(folder, [match.group(1), "subagents"])
        if subagents is not None:
            try:
                for agent, agent_st in entries(subagents):
                    agent_found = SUBAGENT.match(agent) and removable(subagents, agent, agent_st)
                    if agent_found:
                        files.append([dirs + [match.group(1), "subagents"], agent, agent_found])
            finally:
                os.close(subagents)
        items.append(["sessions", files + [[dirs, name, found]]])
    return items


def fingerprint(home, items):
    st = os.fstat(home)
    data = [[st.st_dev, st.st_ino], sorted(json.dumps(item) for item in items)]
    return hashlib.sha256(json.dumps(data).encode()).hexdigest()


def measure(fd, depth, seen, skip=frozenset()):
    """Bytes and newest mtime of the regular files below fd, each inode once,
    leaving out the directories whose (device, inode) is in skip."""
    if depth > MAX_DEPTH:
        raise Unavailable()
    total, newest = 0, None
    for name, st in entries(fd):
        if stat.S_ISREG(st.st_mode):
            if (st.st_dev, st.st_ino) not in seen:
                seen.add((st.st_dev, st.st_ino))
                total += st.st_size
            newest = st.st_mtime if newest is None else max(newest, st.st_mtime)
        elif stat.S_ISDIR(st.st_mode) and (st.st_dev, st.st_ino) not in skip:
            sub = open_dir(fd, name, st)
            try:
                size, latest = measure(sub, depth + 1, seen, skip)
            finally:
                os.close(sub)
            total += size
            if latest is not None:
                newest = latest if newest is None else max(newest, latest)
    return total, newest


def sizes(root, names, skip=()):
    """Bytes below each named real directory of root (None: root itself), sharing one
    inode set and entry budget: 0 if missing or not a directory, None if unknown."""
    root_fd = open_root(root, private=False)
    try:
        skipped = set()
        for path in skip:
            try:
                st = os.stat(path)
                skipped.add((st.st_dev, st.st_ino))
            except OSError:
                pass
        seen = set()
        return [size(root_fd, name, seen, skipped) for name in names]
    finally:
        os.close(root_fd)


def size(fd, name, seen, skip):
    """One entry of sizes(); a spent budget or deadline stays spent for the rest."""
    try:
        tick()
        sub = os.dup(fd) if name is None else open_dir(fd, name)
        if sub is None:
            return 0
        try:
            return measure(sub, 0, seen, skip)[0]
        finally:
            os.close(sub)
    except (OSError, Unavailable):
        return None


def workspaces(root, request):
    issues = request.get("issues") if isinstance(request, dict) else None
    limit = request.get("max_entries", SIZE_BUDGET) if isinstance(request, dict) else None
    if (
        not isinstance(issues, list)
        or not all(isinstance(issue, str) and UUID.match(issue) for issue in issues)
        or not isinstance(limit, int)
        or not 0 < limit <= SIZE_BUDGET
    ):
        return {"error": "invalid"}
    budget[0] = limit
    return {"sizes": sizes(root, ["issue-" + issue for issue in issues])}


def kind_bytes(items, kind):
    return sum(found[2] for k, files in items if k == kind for _dirs, _name, found in files)


def describe(agent, issue, home):
    items = candidates(home)
    total, newest = measure(home, 0, set())
    return {
        "agent_id": agent,
        "issue_id": issue,
        "bytes": total,
        "cache_bytes": kind_bytes(items, "cache"),
        "session_bytes": kind_bytes(items, "sessions"),
        "session_count": sum(1 for kind, _files in items if kind == "sessions"),
        "fingerprint": fingerprint(home, items),
        "last_modified": None if newest is None else int(newest),
    }


def scan(root, company):
    root_fd = open_root(root)
    company_fd = open_path(root_fd, ["homes", company])
    if company_fd is None:
        return {"homes": []}
    homes = []
    for agent, st in entries(company_fd):
        agent_fd = open_dir(company_fd, agent, st) if UUID.match(agent) else None
        if agent_fd is None:
            continue
        for issue, issue_st in entries(agent_fd):
            home = open_dir(agent_fd, issue, issue_st) if UUID.match(issue) else None
            if home is not None:
                try:
                    homes.append(describe(agent, issue, home))
                finally:
                    os.close(home)
        os.close(agent_fd)
    return {"homes": homes}


def remove(home, dirs, name, expected):
    """Unlinks one file only if it is still the singly linked file that was listed."""
    fd = open_path(home, dirs)
    if fd is None:
        return False
    try:
        if removable(fd, name) != expected:
            return False
        os.unlink(name, dir_fd=fd)
        return True
    finally:
        os.close(fd)


def delete(root, company, agent, issue, kind, expected):
    home = open_path(open_root(root), ["homes", company, agent, issue])
    if home is None:
        return {"error": "not_found"}
    items = candidates(home)
    if fingerprint(home, items) != expected:
        return {"error": "changed"}
    removed = count = skipped = 0
    for item_kind, files in items:
        if item_kind != kind:
            continue
        done = True
        for dirs, name, found in files:
            try:
                tick()
                done = remove(home, dirs, name, found)
            except (OSError, Unavailable):
                done = False
            if not done:
                break
            removed += found[2]
        if done:
            count += 1
        else:
            skipped += 1
    return {"bytes": removed, "count": count, "skipped": skipped}


def main(argv):
    try:
        if len(argv) == 3 and argv[0] == "scan" and UUID.match(argv[2]):
            return scan(argv[1], argv[2])
        if (
            len(argv) == 7
            and argv[0] == "delete"
            and all(UUID.match(value) for value in argv[2:5])
            and argv[5] in ("cache", "sessions")
            and FINGERPRINT.match(argv[6])
        ):
            return delete(*argv[1:])
        if len(argv) >= 2 and argv[0] == "app":
            budget[0] = SIZE_BUDGET
            return {"sizes": sizes(argv[1], [None], argv[2:])}
        if len(argv) == 2 and argv[0] == "workspaces":
            return workspaces(argv[1], json.loads(sys.stdin.readline()))
        return {"error": "invalid"}
    except Exception:
        return {"error": "unavailable"}


if __name__ == "__main__":
    sys.stdout.write(json.dumps(main(sys.argv[1:])))
