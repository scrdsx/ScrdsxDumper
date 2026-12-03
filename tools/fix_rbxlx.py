"""Repairs a place.rbxlx written by an older ScrdsxDumper so Studio opens it, without dumping again.

Removes objects sitting where Studio refuses to load them (the same rules as Ser.parentOk in
src/09_rbxlx_serializer.lua), together with everything under them:
  WrapLayer / WrapTarget / WrapDeformer not in a MeshPart, Bone not in a part or Bone, Animator not in a Humanoid or
  AnimationController, AdPortal not in a Part, Terrain not in Workspace, services below the top level, Dragger, and
  objects with an empty class name.

    python tools/fix_rbxlx.py "<dump folder>/place.rbxlx"      -> writes place.fixed.rbxlx next to it

Works on the text: the dumper escapes every < inside values, so a raw <Item class="..."> or </Item> is always markup.
"""
import re
import sys
from collections import Counter
from pathlib import Path

BASEWRAP = {"WrapLayer", "WrapTarget", "WrapDeformer"}
PART = {"Part", "Seat", "SpawnLocation", "SkateboardPlatform"}
BASEPART = PART | {"MeshPart", "TrussPart", "WedgePart", "CornerWedgePart", "VehicleSeat", "PartOperation",
                   "UnionOperation", "NegateOperation", "IntersectOperation", "Platform"}
SERVICES = {
    "Workspace", "Lighting", "MaterialService", "ReplicatedFirst", "ReplicatedStorage", "StarterGui", "StarterPack",
    "StarterPlayer", "Teams", "SoundService", "Chat", "TextChatService", "LocalizationService", "ServerScriptService",
    "ServerStorage", "HttpService", "InsertService", "DataStoreService", "GamePassService", "MemoryStoreService",
    "ProximityPromptService", "TestService", "VirtualInputManager", "VRService", "VoiceChatService", "VoiceChatInternal",
    "VideoService", "VideoCaptureService", "VideoScreenCaptureService", "TimerService", "ServiceVisibilityService",
    "PlayerDataService", "Packages", "Preloaded", "OpenCloudService", "ExperienceNotificationService",
    "AnimationFromVideoCreatorService",
}


def parent_ok(cls: str, parent: str | None) -> bool:
    if cls == "" or cls in ("Dragger", "AdvancedDragger", "DataModel"):  # DataModel: a second copy of the whole game
        return False  # nameless engine objects load as nothing anyway
    if cls in SERVICES or cls.endswith("Service"):
        return parent is None
    if cls in BASEWRAP:
        return parent == "MeshPart"
    if cls == "Bone":
        return parent is None or parent in BASEPART or parent == "Bone"
    if cls == "Animator":
        return parent in ("Humanoid", "AnimationController")
    if cls == "AdPortal":
        return parent in PART
    if cls == "Terrain":
        return parent == "Workspace"
    return True


TOKEN = re.compile(r'<Item class="([^"]*)"|</Item>')  # class can be empty: nameless engine objects


def fix(text: str) -> tuple[str, Counter]:
    out, removed = [], Counter()
    stack: list[str] = []  # class of every open Item
    skip_depth = None  # stack depth at which a removed Item started
    pos = 0
    for m in TOKEN.finditer(text):
        if skip_depth is None:
            out.append(text[pos:m.start()])
        if m.group(1) is not None:  # opening tag
            cls = m.group(1)
            if skip_depth is None and not parent_ok(cls, stack[-1] if stack else None):
                skip_depth = len(stack)
                removed[cls] += 1
            stack.append(cls)
            if skip_depth is None:
                out.append(m.group(0))
        else:  # closing tag
            if not stack:
                sys.exit("unbalanced </Item>: the file is cut off or not from ScrdsxDumper")
            stack.pop()
            if skip_depth is None:
                out.append(m.group(0))
            elif len(stack) == skip_depth:
                skip_depth = None
        pos = m.end()
    if stack:
        sys.exit(f"{len(stack)} <Item> never closed: the file is cut off (dump interrupted?)")
    out.append(text[pos:])
    return "".join(out), removed


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    src = Path(sys.argv[1])
    text = src.read_text(encoding="utf-8")
    fixed, removed = fix(text)
    dst = src.with_name(src.stem + ".fixed" + src.suffix)
    dst.write_text(fixed, encoding="utf-8", newline="")
    if removed:
        print("removed: " + ", ".join(f"{c} x{n}" for c, n in removed.most_common()))
    else:
        print("nothing to remove")
    print(f"wrote {dst}")


if __name__ == "__main__":
    main()
