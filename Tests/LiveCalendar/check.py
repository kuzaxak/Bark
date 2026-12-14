"""Exercise the Google Calendar adapter and sync lifecycle with synthetic data."""
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[2]
with TemporaryDirectory(prefix="bark-live-calendar-") as directory:
    out = Path(directory)
    cache = ["-module-cache-path", str(out / "cache")]
    swift = ["swiftc", *cache, "-swift-version", "5", "-Xfrontend", "-disable-sandbox"]
    subprocess.run([
        "swiftc", *cache, "-emit-module", "-emit-library", "-module-name", "NookWeb",
        "Packages/NookWeb/Sources/NookWeb/Meetings.swift",
        "-emit-module-path", str(out / "NookWeb.swiftmodule"), "-o", str(out / "libNookWeb.dylib"),
    ], cwd=root, check=True)
    subprocess.run([
        *swift, "-emit-module", "-emit-library", "-module-name", "NookSettings",
        *sorted((root / "Packages/NookSettings/Sources/NookSettings").glob("*.swift")),
        "-emit-module-path", str(out / "NookSettings.swiftmodule"), "-o", str(out / "libNookSettings.dylib"),
    ], cwd=root, check=True)
    subprocess.run([
        *swift, "-I", str(out), "-L", str(out), "-lNookWeb", "-lNookSettings",
        "-Xlinker", "-rpath", "-Xlinker", str(out),
        "Nook/Managers/LiveActivities/GoogleCalendarOAuth.swift",
        "Nook/Managers/LiveActivities/GoogleCalendarSource.swift",
        "Nook/Managers/LiveActivities/GoogleLiveCalendar.swift",
        "Nook/Managers/LiveActivities/LiveCalendarProjection.swift",
        "Tests/LiveCalendar/GoogleCalendarSyncCheck.swift",
        "Tests/LiveCalendar/GoogleCalendarCheck.swift", "-o", str(out / "check"),
    ], cwd=root, check=True)
    subprocess.run([out / "check"], cwd=root, check=True)
