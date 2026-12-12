"""Negative controls. Mutate only an in-memory source string, never files."""
from pathlib import Path
from unittest.mock import patch
import verify_source_conformance as gates

root = Path(__file__).resolve().parents[1]
read = gates._read
controls = [
    ("INV-027b", "WindowTilingEngine", "try recovery.prepare("),
    ("INV-027b", "WindowTilingEngine", "Self.matchesRestoredFrame("),
    ("INV-027b", "WindowRecoveryJournal", "guard current(), records[entry.entityId] == entry"),
    ("INV-027b", "WindowRecoveryJournal", "options: .atomic"),
    ("INV-057c", "MissionStore+Stage", "if target.isTerminated {"),
    ("INV-072b", "MissionStore", "windowOwners.observe(result)"),
    ("INV-018", "EntityMerger", "if isActive { lastActive[eid] = nowSec }"),
    ("INV-018", "EntityMerger", "let active = isActive && isFront && (!multipleProcesses || p == pid)"),
    ("INV-018", "EntityMerger", "if active { lastActive[eid] = nowSec }"),
    ("INV-072b", "EntityMerger", "cache.owners == input.windowOwners"),
    ("INV-072b", "MissionStore", "windowOwners: windowOwners"),
    ("INV-021b", "FileTailReader", "firstByte == 0x0A"),
    ("INV-054c", "MissionStore+Spatial", "guard viewMode == .spatial, !isPerimeterStageActive, let e ="),
    ("INV-057a", "SystemService", "!Self.isPathContainedInResolvedRoot(u.path, resolvedRoot: resolvedRoot)"),
    ("INV-057c", "MissionStore+Stage", "guard canSafelyQuit(pid: targetPid, ownPid: ownPid)"),
    ("INV-057c", "StageViews", "onRequestQuitApp(target, winCount)"),
    ("INV-071", "PerimeterStageController", "if let fittedQ { winFittedQ[wid] = fittedQ }"),
    ("INV-072a", "AXWindowGateway", "invalidateSnapshotCache()\n    return err"),
]
base = gates.check_all_fixes(root)
for inv, module, marker in controls:
    path = "macos-app/Sources/" + module + ".swift"
    source = read(root, path)
    if marker not in source or not base[inv].passed:
        raise AssertionError((inv, marker, base[inv]))
    def mutate(repo, name):
        return source.replace(marker, "REMOVED") if name == path else read(repo, name)
    with patch.object(gates, "_read", mutate):
        if gates.check_all_fixes(root)[inv].passed:
            raise AssertionError((inv, "mutation survived"))
    print(inv, module, "mutation detected")
print("Unresolved structural checks:", [x for x in base if not base[x].passed])
