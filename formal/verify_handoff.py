"""Independent contracts, not an implementation proof. Run with the project's Z3 Python."""
from itertools import product
from z3 import And, Bool, If, Implies, Int, Not, Or, Solver, sat, unsat


def check(name, formula, expected):
    s = Solver()
    s.add(formula)
    result = s.check()
    if result != expected:
        raise AssertionError((name, result, s.model() if result == sat else ""))
    print(name, result, s.model() if result == sat else "")


def journal():
    # Per window. persisted = recovery record on disk; dirty = desktop still needs undo.
    dirty, persisted, stored, restored = map(Bool, ["dirty", "persisted", "saveOK", "restoreOK"])
    latest, expected = Int("latest"), Int("expected")
    same = Bool("sameWindow")
    safe = Implies(dirty, persisted)
    current = And(same, latest <= expected)
    action = Int("action")  # 0 borrow, 1 return, 2 no-op
    valid = And(latest >= 0, expected >= 0, action >= 0, action <= 2)
    before_move = Or(persisted, stored)
    after_move = And(action == 0, before_move)
    ack = And(action == 1, current, restored, persisted)
    next_dirty = If(after_move, True, If(ack, False, dirty))
    next_disk = If(after_move, True, If(And(ack, stored), False, persisted))
    check("J1 base", And(Not(dirty), Not(persisted), Not(safe)), unsat)
    check("J1 induction: every dirty window has an undo record",
          And(valid, safe, next_dirty, Not(next_disk)), unsat)
    check("J2 stale return changes neither debt nor disk",
          And(valid, action == 1, latest > expected, Or(next_dirty != dirty, next_disk != persisted)), unsat)
    check("J3 unrelated generation does not prevent a current return",
          And(valid, action == 1, dirty, persisted, same, latest <= expected, restored, next_dirty), unsat)
    # Two windows and a real choice of failure order. Compare per-item retention with bulk drain.
    for old in (True, False):
        traces = []
        for ok_a, ok_b, commit in product((False, True), repeat=3):
            debt = {i for i, ok in enumerate((ok_a, ok_b)) if not ok}
            disk = set() if old else (debt if commit else {0, 1})
            if not debt.issubset(disk):
                traces.append((ok_a, ok_b, commit))
        if len(traces) != (6 if old else 0):
            raise AssertionError(traces)
        print("J4 bulk", "old" if old else "ack", "unsafe", len(traces), "/ 8")
    # One fresh ticket per request. Completing an earlier request must preserve a newer ticket.
    active, completing = Int("active"), Int("completing")
    left = If(active == completing, 0, active)
    check("J5 old ticket cannot cancel a newer ticket", And(active > completing, completing > 0, left != active), unsat)
    seen = Int("distinctOtherIDs")
    reset = If(seen + 1 >= 512, 1, 2)
    check("CE3 old epoch dictionary: 1 becomes 1 after global eviction",
          And(seen >= 0, seen <= 511, reset == 1), sat)


def delivery():
    write, front, cancel = map(Bool, ("write", "front", "cancel"))
    expected, observed = Int("expectedCC"), Int("observedCC")
    bad = Or(Not(write), Not(front), cancel, expected != observed)
    old_post = front
    new_post = And(write, front, Not(cancel), observed == expected)
    check("CE4 copy between activation and paste", And(write, old_post, Not(cancel), expected == 1, observed == 2, bad), sat)
    check("D1 guarded post rejects observed conflict", And(new_post, bad), unsat)
    # An OS change can still happen between the last read and handling Cmd+V.
    at_paste = Int("CCatPaste")
    check("CE5 residual: clipboard changes after guard", And(new_post, expected == 1, at_paste == 2), sat)


def identity():
    a, b = Int("widA"), Int("widB")
    # First by window number gets the unsuffixed ID. Removing A promotes B.
    id_before = If(b < a, 0, b)
    id_after = 0
    check("CE6 live B loses display identity", And(a > 0, b > a, id_before != id_after), sat)


    # One observed process group, positive native IDs, no reuse. Zero denotes the
    # bare process key. The owner may disappear while B remains continuously live.
    owner = Int("primary")
    owner_survives = Bool("stillPresent")
    pre = If(owner == b, 0, b)
    post_owner = If(owner_survives, owner, 0)
    post = If(post_owner == b, 0, b)
    check("W1 surviving window retains key through one observation",
          And(b > 0, owner >= 0, Implies(owner == b, owner_survives), post != pre), unsat)
    check("W2 two living siblings cannot receive the same key",
          And(a > 0, b > 0, a != b, owner >= 0, If(owner == a, 0, a) == pre), unsat)
    # Lost observations are real boundaries. A cold snapshot assigns the bare
    # key again. Recording the previous primary in memory cannot prove otherwise.
    check("CE7 missing observation permits a cold promotion",
          And(owner == 1, b == 2, pre != id_after), sat)
    # Finite multi-process test of the naming policy with per-frame retention.
    # Fixed IDs only, no unknown windows. Include lower-numbered new arrivals.
    windows = [(p, w) for p in (1, 2, 3) for w in (1, 2)]
    frames = [set(x for x, alive in zip(windows, mask) if alive)
              for mask in product((False, True), repeat=len(windows))]
    def project(frame, previous):
        shared = {p for p, _ in frame} & {p for p, _ in previous}
        result = {}
        for p, w in sorted(frame):
            existing = [key for (pid, _), key in previous.items() if pid == p]
            if existing:
                group = existing[0][0]
                primary = next((wid for (pid, wid), key in previous.items() if pid == p and key[1] == 0), None)
            else:
                group = 0 if not shared and p == min(pid for pid, _ in frame) else p
                primary = min(wid for pid, wid in frame if pid == p)
            result[p,w] = (group, 0 if primary == w else w)
        return result
    queue = [{}]
    seen = {()}
    edges = 0
    for old in queue:
        for frame in frames:
            new = project(frame, old)
            edges += 1
            if (len(set(new.values())) != len(frame)
                or any(old[k] != new[k] for k in frame & old.keys())):
                raise AssertionError((old, frame, new))
            signature = tuple(sorted(new.items()))
            if signature not in seen:
                seen.add(signature)
                queue.append(new)
    print("W3 six windows, three processes:", len(seen), "reachable projections,", edges, "edges, no violations")


def crash_cuts():
    """Explicit state graph. Filesystem replacement succeeds atomically or preserves the old file.
    One live window, two physical positions, user may retry. Crash loses volatile state.
    A durable record is sufficient for a retry. No liveness claim about the OS.
    """
    from collections import deque
    # desktop differs, disk contains original, pending operation (0 idle, 1 borrow, 2 return)
    start = (False, False, 0)
    for variant in ("write-behind", "early-delete", "ack-after-restore"):
        seen = {start}
        q = deque([(start, [])])
        witness = None
        edges = 0
        while q:
            (moved, disk, pending), trace = q.popleft()
            if moved and not disk and witness is None:
                witness = trace + ["crash"]
            choices = [("crash/restart", (moved, disk, 0))]
            if pending == 0:
                if not moved:
                    if variant == "write-behind":
                        choices.append(("move", (True, disk, 1)))
                    else:
                        choices.extend([("save", (False, True, 1)), ("save failed", (False, disk, 0))])
                if disk:
                    choices.append(("request return", (moved, variant != "early-delete", 2)))
            elif pending == 1:
                choices.append(("finish borrow", (True, True, 0)))
                choices.append(("abort", (moved, disk, 0)))
            else:
                choices += [("restore failed", (moved, disk, 0)),
                            ("restore succeeded; ack failed", (False, disk, 0)),
                            ("restore and ack", (False, False, 0))]
            for op, nxt in choices:
                edges += 1
                if nxt not in seen:
                    seen.add(nxt)
                    q.append((nxt, trace + [op]))
        print(variant, len(seen), "states", edges, "edges", "counterexample", witness)
        if (witness is None) != (variant == "ack-after-restore"):
            raise AssertionError(variant)


def observation_gaps():
    # Two live process groups. Every subset can disappear and reappear, with no termination.
    for keep_missing in (False, True):
        count = 0
        first = None
        for polls in product(range(4), repeat=6):
            owners = {}
            for mask in polls:
                live = [p for p in (0, 1) if mask & (1 << p)]
                continuing = bool(owners) if keep_missing else any(p in owners for p in live)
                for idx, pid in enumerate(live):
                    owners.setdefault(pid, pid if continuing or idx else -1)
                if len(set(owners.values())) != len(owners):
                    count += 1
                    first = first or polls
                    break
        print("W4 retained owners", keep_missing, "conflicts", count, "of 4096, first", first)
        if (count == 0) != keep_missing:
            raise AssertionError(keep_missing)


def window_lifecycle():
    # Independent model of one detection pass. A CG row can survive close.
    visible, minimized, invalid, missing, retained, current, selected = map(
        Bool, ["visible", "minimized", "invalidAX", "missingFromAX", "retainedByCG", "current", "userSelected"])
    close = And(current, Not(visible), Not(minimized), invalid, missing)
    pause = And(current, Not(visible), minimized)
    wake = And(current, minimized, selected)
    check("WL1 retained offscreen CG entry counterexample", And(close, retained), sat)
    check("WL2 hiding or minimizing cannot alone retire a journal",
          And(close, Or(visible, minimized, Not(invalid), Not(missing), Not(current))), unsat)
    check("WL3 passive relayout never wakes a paused document", And(pause, Not(selected), wake), unsat)
    pid, wid, other_pid, other_wid = map(Int, ["pid", "wid", "otherPID", "otherWID"])
    sibling = And(pid == other_pid, wid != other_wid)
    check("WL4 PID-only retirement counterexample", And(close, sibling), sat)
    check("WL5 matched document retirement cannot affect a sibling",
          And(close, sibling, pid == other_pid, wid == other_wid), unsat)


def stage_handoff():
    # A is a released document, B a sibling of the same process. Project every
    # possible ordering of release, activation, a delayed completion and entry.
    # Each window has (manual exclusion, outstanding move). A superseding
    # selection cancels the old ticket. Completion is allowed only while current.
    from collections import deque
    actions = ("detach", "systemDock", "stageDock", "dragInside", "partial",
               "autoLayout", "step", "success", "refusal", "closed")
    start = ((False, False), (False, False))
    work = deque([start])
    seen = {start}
    checked = 0
    while work:
        pair = work.popleft()
        for i, action in product(range(2), actions):
            detached, pending = pair[i]
            if action == "detach":
                state = (True, True)
            elif action in ("stageDock", "dragInside", "closed"):
                state = (False, False)
            elif action in ("success", "refusal") and pending:
                state = (detached, False)
            else:
                state = pair[i]
            after = (state, pair[1]) if i == 0 else (pair[0], state)
            assert after[1-i] == pair[1-i]
            assert not state[1] or state[0]
            if action in ("stageDock", "dragInside"):
                assert not state[0]
            if detached and action not in ("stageDock", "dragInside", "closed"):
                assert state[0], (pair, action, after)
            if action in ("systemDock", "autoLayout", "partial", "step"):
                assert pair == after
            if after not in seen:
                work.append(after)
                seen.add(after)
            checked += 1
    assert len(seen) == 9 and checked == 180
    print("Stage handoff", len(seen), "states", checked, "edges")
    # Before the fix, a relabelled physical window escaped the id-keyed list.
    pid, wid, label, old, candidate_pid, candidate_wid = map(
        Int, ["pid", "wid", "label", "old", "otherPID", "otherWID"])
    same = And(pid == candidate_pid, wid == candidate_wid)
    check("CE8 label-based exclusion lost", And(pid > 0, wid > 0, same, old != label), sat)
    # A late move must not be accepted after reselection replaced the ticket.
    ticket, latest = Int("movingTicket"), Int("latestRequest")
    eligible = And(pid == candidate_pid, wid == candidate_wid, ticket == latest)
    check("H1 no sibling or cancelled move", And(eligible, Or(Not(same), latest != ticket)), unsat)
    # All origins are signed (screens can extend left/above the primary).
    x, width, requested = Int("screenX"), Int("screenWidth"), Int("requestedWidth")
    actual = If(requested > width, width, requested)
    left = x + (width - actual) / 2
    check("H2 centered release is inside a usable screen", And(width > 0, requested > 0,
          Or(left < x, left + actual > x + width, actual <= 0)), unsat)


if __name__ == "__main__":
    stage_handoff()
    window_lifecycle()
    observation_gaps()
    crash_cuts()
    journal()
    delivery()
    identity()
