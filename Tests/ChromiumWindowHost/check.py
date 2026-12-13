from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
import sys

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "Tests/Shared"))
from bridge_fixture import write_bridge_fixture
from swift_check import build_package, swift_target

headers = root / "Packages/BarkEngine/BarkEngine.xcframework/macos-arm64_x86_64/Headers"

with TemporaryDirectory(prefix='bark-window-host-check-') as directory:
    out = Path(directory)
    target = swift_target()
    design = build_package(root / "Packages/NookDesign", out / "NookDesign", target)
    modules = design / "Modules"
    if modules.is_dir():
        objects = sorted(str(obj) for obj in (design / "NookDesign.build").glob("*.o"))
    else:
        modules = design
        objects = [str(design / "libNookDesign.a")]
    binary = out / 'chromium-window-host-check'
    table = write_bridge_fixture(headers / 'BarcChromium/barc_bridge_api.h', out / 'BridgeTable.swift')
    c = ['swiftc', '-swift-version', '5', '-target', target, '-parse-as-library',
         '-I', str(headers), '-I', str(modules),
         str(root / 'App/Chromium/ChromiumProblemReport.swift'),
         str(root / 'App/Chromium/ChromiumWindowRoot.swift'), str(root / 'App/Chromium/ChromiumWindowHostLink.swift'), str(root / 'App/Chromium/ChromiumCompactRoot.swift'), str(root / 'App/Window/WindowFrameInteraction.swift'),
         str(root / 'App/Chromium/ChromiumPagePanel.swift'), str(root / 'App/Chromium/ChromiumPageMessagePanel.swift'),
         str(root / 'Nook/Components/Sidebar/Menu/LibrarySwipeDecision.swift'),
         str(root / 'Nook/Components/Browser/Window/SplitDrop.swift'), str(root / 'Nook/Components/WebsiteView/SplitDividerView.swift'),
         str(table),
         str(root / 'Tests/ChromiumWindowHost/Main.swift'), *objects, '-framework', 'AppKit', '-o', str(binary)]
    p = subprocess.run(c, capture_output=True, text=True)
    print(p.stdout + p.stderr)
    if p.returncode:
        raise SystemExit(p.returncode)
    p = subprocess.run([str(binary)], capture_output=True, text=True)
    print(p.stdout + p.stderr)
    raise SystemExit(p.returncode)
