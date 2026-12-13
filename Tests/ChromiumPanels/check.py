from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
import sys

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / 'Tests/Shared'))
from swift_check import build_package, swift_target

with TemporaryDirectory(prefix='bark-chromium-panel-check-') as directory:
    out = Path(directory)
    target = swift_target()
    design = build_package(root / 'Packages/NookDesign', out / 'NookDesign', target)
    modules = design / 'Modules'
    if modules.is_dir():
        objects = sorted(str(obj) for obj in (design / 'NookDesign.build').glob('*.o'))
    else:
        modules = design
        objects = [str(design / 'libNookDesign.a')]
    # Compile the shipped host against real AppKit/SwiftUI; no browser or real profiles.
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    command = ['xcrun', 'swiftc', '-sdk', sdk,
        '-target', target, '-swift-version', '5', '-parse-as-library', '-I', str(modules),
        str(root / 'App/Chromium/ChromiumPagePanel.swift'), str(root / 'App/Chromium/ChromiumPageMessagePanel.swift'),
        str(root / 'Tests/ChromiumPanels/Main.swift'), *objects, '-o', str(out / 'check')]
    for label, args in [('compile', command), ('run', [str(out / 'check')])]:
        result = subprocess.run(args, cwd=root, capture_output=True, text=True)
        (out / (label + '.log')).write_text(result.stdout + result.stderr)
        print(result.stdout + result.stderr, end='')
        if result.returncode:
            raise SystemExit(result.returncode)
