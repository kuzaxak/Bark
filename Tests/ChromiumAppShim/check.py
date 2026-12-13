#!/usr/bin/env python3
"""Runs the outer app's main, the public headers, publishing and staging against fake engine products."""
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
from unittest.mock import patch
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import runpy

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from chromium_sdk_layout import native_architecture

INTEL = ('-arch', 'x86_64')
SHIM = ROOT / 'ChromiumApp'
APP_RESOURCES = SHIM / 'Resources'
STAGE = ROOT / 'scripts/stage-chromium-app.sh'
PUBLISH = ROOT / 'scripts/publish-chromium-engine.sh'
RUNTIME = ROOT / 'Runtime/Chromium/bark/bridge'
PACKAGE = ROOT / 'Packages/BarkEngine'
XCFRAMEWORK = PACKAGE / 'BarkEngine.xcframework'
SLICE_NAME = 'macos-arm64_x86_64'
SLICE = XCFRAMEWORK / SLICE_NAME
PUBLIC_HEADERS = SLICE / 'Headers'
MODULE = PUBLIC_HEADERS / 'BarcChromium'
HEADER_NAMES = ['barc_bridge_api.h']
DIGEST_HEADER = 'barc_public_headers_sha256.h'
ENGINE_HEADER_DIRECTORIES = {'barc_bridge_api.h': 'bark/bridge'}
VERSION = '156.0.8078.80'
FRAMEWORK = 'Bark Framework.framework'
BUNDLE_ID = 'ee.qdo.bark'
DELEGATING_ZONE = 'DelegatingDefaultZoneForPartitionAlloc'
BRIDGE_VERSION = 13
ENTRY = f'barc_engine_main_v{BRIDGE_VERSION}'
TABLE = f'barc_bridge_v{BRIDGE_VERSION}'
# Last compatible app sources used to verify rejection before loading a shell.
OLD_APPS = {11: '606a81d47eb588589b36c18c13a0128c3744d54f',
            12: 'c581fddf0b7a9e1b7b4d560ecf4f9c95918a0f05'}
ABORT_STATUS = 134

ENGINE_PLIST = dict(CFBundleExecutable='Bark', CFBundleIdentifier=BUNDLE_ID, CFBundleName='Bark',
                    NSPrincipalClass='BrowserCrApplication', CFBundleShortVersionString=VERSION,
                    CFBundleIconFile='app.icns', CFBundleIconName='AppIcon',
                    LSEnvironment={'MallocNanoZone': '0'},
                    CFBundleURLTypes=[{'CFBundleURLSchemes': ['http', 'https']}],
                    CFBundleDocumentTypes=[{'CFBundleTypeRole': 'Viewer', 'LSItemContentTypes': ['public.html']}])
XCODE_ONLY_KEYS = dict(DTXcode='2630', DTSDKName='macosx26.2', BuildMachineOSBuild='24G',
                       CFBundleSupportedPlatforms=['MacOSX'])
ENGINE_DOCUMENT = {'CFBundleTypeRole': 'Viewer', 'LSItemContentTypes': ['public.html']}
ENGINE_ENTITLEMENTS = {'com.apple.security.device.camera': True, 'com.apple.security.device.audio-input': True}
SHIPPED_ADDITIONS = ROOT / 'ChromiumApp/Additions.plist'
CALENDAR = 'com.apple.security.personal-information.calendars'
SPACE_DOCUMENT = {'CFBundleTypeName': 'Bark Space', 'CFBundleTypeRole': 'Viewer', 'LSHandlerRank': 'Alternate',
                  'LSItemContentTypes': ['ee.qdo.nook.space']}
SPACE_TYPE = {'UTTypeConformsTo': ['public.json'], 'UTTypeDescription': 'Bark Space', 'UTTypeIdentifier': 'ee.qdo.nook.space',
              'UTTypeTagSpecification': {'public.filename-extension': ['nookspace']}}
FIXTURE_ADDITIONS = {'Info': {'NSCalendarsUsageDescription': 'Fixture calendars', 'CFBundleDocumentTypes': [SPACE_DOCUMENT],
                              'UTImportedTypeDeclarations': [SPACE_TYPE]},
                     'Entitlements': {CALENDAR: True}}
UPDATE_ADDITIONS = {'Info': {'SUFeedURL': 'https://updates.fixture.invalid/appcast.xml', 'SUPublicEDKey': 'Zml4dHVyZSBrZXk='}}

COMMON = r'''
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <stdio.h>
#include <stdlib.h>
static void record(const char* line) {
  FILE* f = fopen(getenv("SHIM_LOG"), "a");
  fprintf(f, "%s\n", line);
  fclose(f);
}
'''
FAKE_FRAMEWORK = COMMON + r'''
__attribute__((used)) static const char zone_name[] = ZONE_NAME;
__attribute__((constructor)) static void loaded(void) {
  vm_address_t* zones = NULL;
  unsigned zone_count = 0;
  malloc_get_all_zones(mach_task_self(), NULL, &zones, &zone_count);
  thread_act_array_t threads;
  mach_msg_type_number_t thread_count = 0;
  task_threads(mach_task_self(), &threads, &thread_count);
  char line[256];
  snprintf(line, sizeof line, "framework zone=%s threads=%u",
           ((malloc_zone_t*)zones[0])->zone_name, thread_count);
  record(line);
}
int ChromeMain(int argc, const char** argv) {
  record("chrome-main");
  return 23;
}
#ifdef HEADERS_SHA256
const char* barc_public_headers_sha256(void) { return HEADERS_SHA256; }
#endif
#ifdef TABLE_FUNCTION
#include <stddef.h>
struct FakeTable { size_t size; char members[TABLE_SIZE]; };
static struct FakeTable table = { TABLE_SIZE };
const struct FakeTable* TABLE_FUNCTION(void) {
  record("bridge-table");
  return &table;
}
#endif
#ifdef ENTRY_FUNCTION
int ENTRY_FUNCTION(int argc, const char** argv) {
  record("engine-main");
  return ChromeMain(argc, argv);
}
#endif
'''
FAKE_SHELL = COMMON + r'''
#include <stddef.h>
__attribute__((constructor)) static void loaded(void) { record("shell"); }
int barc_native_main(const size_t* bridge, int (*engine_main)(int, const char**), int argc, const char** argv) {
  char line[256];
  snprintf(line, sizeof line, "native-main argc=%d last=%s table=%zu", argc, argv[argc - 1], bridge ? *bridge : 0);
  record(line);
  return engine_main ? engine_main(argc, argv) : 99;
}
'''
# An unhandled abort writes a report to ~/Library/Logs/DiagnosticReports on every run.
QUIET_ABORT = r'''
#include <signal.h>
#include <unistd.h>
static void leave(int unused) { _exit(ABORT_STATUS); }
__attribute__((constructor)) static void quiet(void) { signal(SIGABRT, leave); }
'''
FAKE_SHELL_NO_ENTRY = COMMON + r'''
__attribute__((constructor)) static void loaded(void) { record("shell"); }
'''
MAIN_WITHOUT_ENTRY = r'''
__attribute__((used)) static const char a[] = "../Frameworks/Bark Framework.framework/Versions/''' + VERSION + r'''/Bark Framework";
__attribute__((used)) static const char b[] = "NookNativeShell.framework/Versions/A/NookNativeShell";
__attribute__((used)) static const char c[] = "barc_native_main";
__attribute__((used)) static const char d[] = "''' + DELEGATING_ZONE + r'''";
int main(void) { return 0; }
'''

failures = []
FAKE_SISO = None


def check(name, ok, detail=''):
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f': {detail}'), flush=True)
    if not ok:
        failures.append(name)


def compile_c(source, output, *extra):
    source_file = output.with_suffix('.c')
    source_file.write_text(source)
    subprocess.run(['xcrun', 'clang', *([] if '-arch' in extra else ['-arch', 'x86_64']),
                    str(source_file), '-o', str(output), *extra], check=True)


def headers_digest(directory=RUNTIME):
    lines = ''.join(f'{hashlib.sha256((directory / name).read_bytes()).hexdigest()}  {name}\n' for name in HEADER_NAMES)
    return hashlib.sha256(lines.encode()).hexdigest()


def digest_in(header):
    found = re.fullmatch(r'#define BARC_PUBLIC_HEADERS_SHA256 "([0-9a-f]{64})"\n', header.read_text()) if header.is_file() else None
    return found and found[1]


@lru_cache
def table_size(headers=MODULE):
    """sizeof(struct BarcBridge) as the chosen header declares it."""
    with tempfile.TemporaryDirectory() as directory:
        probe = Path(directory) / 'size'
        compile_c('#include <stdio.h>\n#include "barc_bridge_api.h"\n'
                  'int main(void) { printf("%zu", sizeof(struct BarcBridge)); return 0; }\n',
                  probe, '-arch', native_architecture(), f'-I{headers}')
        return int(subprocess.check_output([str(probe)], text=True))


def fake_framework(output, entry=ENTRY, zone=DELEGATING_ZONE, arch=INTEL, digest=headers_digest(),
                   table=TABLE, size=None, host_only=True):
    extra = ['-dynamiclib', f'-DZONE_NAME="{zone}"', *arch]
    if entry:
        extra.append(f'-DENTRY_FUNCTION={entry}')
    if digest:
        extra.append(f'-DHEADERS_SHA256="{digest}"')
    if table:
        extra += [f'-DTABLE_FUNCTION={table}', f'-DTABLE_SIZE={size if size is not None else table_size()}']
    marker = ('__attribute__((used, section("__TEXT,__barkhostonly"))) '
              'static const char host_only[] = "BARK_MAC_HOST_ONLY_FACTORY_V1";\n') if host_only else ''
    compile_c(marker + FAKE_FRAMEWORK, output, *extra)


def fake_shell(output, arch=INTEL):
    compile_c(FAKE_SHELL, output, '-dynamiclib', *arch)


def compile_shim(output, version=VERSION, headers=PUBLIC_HEADERS, extra=INTEL, libs=('-nostdlib++',)):
    sources = sorted(str(p) for p in SHIM.glob('*.cc'))
    if not sources:
        return False
    with tempfile.TemporaryDirectory(prefix='bark-fixture-headers-') as folder:
        includes = [f'-I{headers}']
        if version is not None:
            module = Path(folder) / 'BarcChromium'
            module.mkdir()
            for architecture in ('x86_64', 'arm64'):
                (module / f'barc_engine_version_{architecture}.h').write_text(
                    f'#define BARC_CHROMIUM_VERSION "{version}"\n')
            includes.insert(0, f'-I{folder}')
        run = subprocess.run(['xcrun', 'clang++', *extra, '-std=c++20', '-fno-exceptions', '-fno-rtti',
                              *libs, '-O2', *includes, *sources, '-o', str(output)],
                             capture_output=True, text=True)
    if run.returncode:
        print(run.stderr)
    return run.returncode == 0


def staging_headers(root):
    module = root / 'BarcChromium'
    module.mkdir(parents=True)
    for name in HEADER_NAMES:
        shutil.copy2(RUNTIME / name, module / name)
    (module / DIGEST_HEADER).write_text(f'#define BARC_PUBLIC_HEADERS_SHA256 "{headers_digest()}"\n')
    for architecture in ('x86_64', 'arm64'):
        (module / f'barc_engine_version_{architecture}.h').write_text(
            f'#define BARC_CHROMIUM_VERSION "{VERSION}"\n')
    return root


def compile_stale_digest(output, headers, arch=INTEL):
    with tempfile.TemporaryDirectory(prefix='bark-stale-sdk-') as folder:
        stale_headers = Path(folder) / 'include'
        shutil.copytree(headers, stale_headers)
        module = stale_headers / 'BarcChromium'
        api = module / 'barc_bridge_api.h'
        api.chmod(0o644)
        api.write_bytes(api.read_bytes() + b'\n/* Earlier v13 SDK fixture. */\n')
        digest = module / DIGEST_HEADER
        stale = headers_digest(module)
        assert digest_in(digest) != stale
        digest.chmod(0o644)
        digest.write_text(f'#define BARC_PUBLIC_HEADERS_SHA256 "{stale}"\n')
        assert compile_shim(output, headers=stale_headers, extra=arch)


def write_plist(path, **values):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(values))


def read_plist(path):
    return plistlib.loads(path.read_bytes())


def versioned_framework(root, binary=None, version=VERSION):
    framework = root / FRAMEWORK
    (framework / f'Versions/{version}').mkdir(parents=True)
    (framework / 'Versions/Current').symlink_to(version)
    (framework / 'Bark Framework').symlink_to('Versions/Current/Bark Framework')
    write_plist(framework / f'Versions/{version}/Resources/Info.plist', CFBundleShortVersionString=version)
    (framework / 'Resources').symlink_to('Versions/Current/Resources')
    (framework / f'Versions/{version}/Libraries').mkdir()
    (framework / 'Libraries').symlink_to('Versions/Current/Libraries')
    (framework / f'Versions/{version}/Helpers').mkdir()
    (framework / 'Helpers').symlink_to('Versions/Current/Helpers')
    (framework / f'Versions/{version}/Libraries/libnook_adblock.dylib').write_text('blocker library')
    if binary:
        shutil.copy2(binary, framework / f'Versions/{version}/Bark Framework')
    return framework


def add_helper(framework, binary):
    helper = framework / f'Versions/{VERSION}/Helpers/Bark Helper (Renderer).app/Contents/MacOS/Bark Helper (Renderer)'
    helper.parent.mkdir(parents=True)
    shutil.copy2(binary, helper)
    return helper


def arm_helper(work, name):
    helper = work / name
    source = helper.with_suffix('.c')
    source.write_text('int main(void) { return 0; }\n')
    subprocess.run(['xcrun', 'clang', '-arch', 'arm64', str(source), '-o', str(helper)], check=True)
    return helper


def shell_framework(root, binary):
    framework = root / 'NookNativeShell.framework'
    (framework / 'Versions/A/Resources').mkdir(parents=True)
    (framework / 'Versions/Current').symlink_to('A')
    shutil.copy2(binary, framework / 'Versions/A/NookNativeShell')
    (framework / 'NookNativeShell').symlink_to('Versions/Current/NookNativeShell')
    return framework


def header_cases(work):
    missing = [name for name in HEADER_NAMES if not (MODULE / name).is_file()]
    check('package publishes the public headers', not missing, missing)
    if missing:
        return
    def code(text):
        return re.sub(r'//.*', '', text)
    for name in HEADER_NAMES:
        public = (MODULE / name).read_text()
        run = subprocess.run(['xcrun', 'clang', '-arch', 'x86_64', '-x', 'c', '-std=c11', '-Werror', '-fsyntax-only', str(MODULE / name)],
                             capture_output=True, text=True)
        check(f'{name} compiles as plain C', run.returncode == 0, run.stderr)
        found = re.findall(r'\bnamespace\b|\bclass\b|\btemplate\b|#\s*include\s*["<](?!stddef\.h|stdint\.h)', code(public))
        check(f'{name} holds no C++ and includes only C headers', not found, found)
    for name, marker in [('barc_bridge.h', 'bool CanRequestPeek'), ('barc_runtime_startup.h', 'bool IsNativeApplicationMode')]:
        private = (RUNTIME / name).read_text()
        check(f'{name} keeps the private C++ and includes the engine\'s declarations of the table\'s functions',
              marker in private and 'namespace barc' in private and '#include "bark/bridge/barc_bridge_functions.h"' in private)
    functions = (RUNTIME / 'barc_bridge_functions.h').read_text()
    check('barc_bridge_functions.h builds on the public header', '#include "bark/bridge/barc_bridge_api.h"' in functions)

    header = (MODULE / 'barc_bridge_api.h').read_text()
    version = re.search(r'#define BARC_BRIDGE_VERSION (\d+)', header)
    symbol = re.search(r'#define BARC_ENGINE_MAIN_SYMBOL "(\w+)"', header)
    check('entry symbol names the bridge version', bool(version and symbol) and int(version[1]) == BRIDGE_VERSION and symbol[1] == ENTRY,
          (version, symbol))
    check('entry is declared with the bridge\'s visibility', f'BARC_API int {ENTRY}(int argc, const char** argv);' in header)
    check('the bridge declares the digest of its public headers', 'BARC_API const char* barc_public_headers_sha256(void);' in header)
    table_symbol = re.search(r'#define BARC_BRIDGE_SYMBOL "(\w+)"', header)
    check('the table symbol names the bridge version', bool(table_symbol) and table_symbol[1] == TABLE, table_symbol)
    check('the table is declared with the bridge\'s visibility', f'BARC_API const struct BarcBridge* {TABLE}(void);' in header)
    outside_table = re.sub(r'struct BarcBridge \{.*?\n\};', '', code(header), flags=re.S)
    declared = set(re.findall(r'\b(barc_\w+)\s*\(', re.sub(r'typedef[^;]*;', '', outside_table)))
    check('outside the table the header declares only the entry, the digest and the table',
          declared == {ENTRY, TABLE, 'barc_public_headers_sha256'}, declared)
    table_body = re.search(r'struct BarcBridge \{(.*?)\n\};', header, re.S)[1]
    members = re.findall(r'\(\* _(?:Nonnull|Nullable) (\w+)\)', table_body)
    check('after its size every table member is a function pointer the engine fills',
          re.match(r'\s*size_t size;', table_body) is not None and len(members) == len(set(members)) > 0 and
          table_body.count('(*') == len(members), (len(members), table_body.count('(*')))
    # Consumer pins may lag the producer recipe. Check the packaged bytes here;
    # publish_cases checks the recipe against the headers emitted by the publisher.
    check('the package holds the digest of exactly these public headers', digest_in(MODULE / DIGEST_HEADER) == headers_digest(MODULE),
          (digest_in(MODULE / DIGEST_HEADER), headers_digest(MODULE)))

    source = work / 'linkage.cc'
    source.write_text(f'#include "BarcChromium/barc_bridge_api.h"\nint {ENTRY}(int argc, const char** argv) {{ return argc; }}\n'
                      f'const struct BarcBridge* {TABLE}(void) {{ return nullptr; }}\n')
    subprocess.run(['xcrun', 'clang++', '-arch', 'x86_64', '-std=c++20', f'-I{PUBLIC_HEADERS}', '-c', str(source), '-o', str(work / 'linkage.o')], check=True)
    symbols = subprocess.check_output(['nm', '-gjU', str(work / 'linkage.o')], text=True).split()
    check('from C++ the entry and the table keep C linkage', sorted(symbols) == sorted([f'_{ENTRY}', f'_{TABLE}']), symbols)

    c = work / 'import.c'
    c.write_text('#include "BarcChromium/barc_bridge_api.h"\n'
                 'static void complete(const BarcSpaceSwitchResult* result, void* context) {}\n'
                 'int select_space(const struct BarcBridge* bridge) {\n'
                 '  const BarcSpaceSwitchRequest request = {sizeof(request), 1, 1, 2, 3};\n'
                 '  return bridge->window_switch_space(&request, complete, (void*)0);\n'
                 '}\n')
    run = subprocess.run(['xcrun', 'clang', '-arch', 'x86_64', '-std=c11',
                          f'-I{PUBLIC_HEADERS}', '-fsyntax-only', str(c)],
                         capture_output=True, text=True)
    check('C imports the size-checked space request and callback', run.returncode == 0, run.stderr[-600:])

    recipe_headers = work / 'recipe-headers'
    recipe_headers.mkdir()
    (recipe_headers / 'BarcChromium').symlink_to(RUNTIME, target_is_directory=True)
    for label, headers in [('packaged', PUBLIC_HEADERS), ('recipe', recipe_headers)]:
        for fixture in ('password_provider', 'renderer_state', 'tab_favicon'):
            binary = work / f'{fixture}-{label}'
            subprocess.run(['xcrun', 'clang', '-arch', native_architecture(), '-std=c11', '-Werror',
                            f'-I{headers}', f'-I{ROOT / "ChromiumApp/SDKCompatibility"}',
                            str(ROOT / f'Tests/ChromiumAppShim/{fixture}.c'), '-o', binary], check=True)
            check(f'{fixture} adapter honors the {label} SDK capabilities',
                  subprocess.run([binary]).returncode == 0)

    swift = work / 'import.swift'
    swift.write_text('import BarcChromium\n'
                     'let entry: String = BARC_ENGINE_MAIN_SYMBOL\n'
                     'let symbol: String = BARC_BRIDGE_SYMBOL\n'
                     'let loader: BarcBridgeEntry? = nil\n'
                     'var split = BarcSplitLayout()\n'
                     'split.size = MemoryLayout<BarcSplitLayout>.size\n'
                     'let target = BarcApplicationTarget()\n'
                     'var request = BarcSpaceSwitchRequest()\n'
                     'request.size = UInt32(MemoryLayout<BarcSpaceSwitchRequest>.size)\n'
                     'let callback: BarcSpaceSwitchCallback = { result, _ in _ = result?.pointee.active_tab }\n'
                     'func switchSpace(_ bridge: BarcBridge) -> Int32 { bridge.window_switch_space(&request, callback, nil) }\n'
                     'func publish(_ bridge: BarcBridge) -> Int32 { bridge.page_tweaks_publish(nil, 0) }\n')
    run = subprocess.run(['xcrun', 'swiftc', '-target', 'x86_64-apple-macosx15.5', '-typecheck', '-I', str(PUBLIC_HEADERS), str(swift)],
                         capture_output=True, text=True)
    check('Swift imports the module and its string entry name', run.returncode == 0, run.stderr[-600:])


APP_SOURCE_ROOTS = ['App', 'ChromiumApp', 'CommandPalette', 'Navigation', 'Nook', 'Onboarding', 'UI', 'Packages']
SOURCE_SUFFIXES = ('.swift', '.m', '.mm', '.c', '.cc', '.h')
# Objective-C method implementations cast for AppKit swizzles; they never reach the engine.
APPKIT_SWIZZLES = {'App/Window/EscapeKey.swift', 'App/Window/TitlebarDragRegion.swift'}


def app_sources():
    for root in APP_SOURCE_ROOTS:
        for path in sorted((ROOT / root).rglob('*')):
            if path.suffix in SOURCE_SUFFIXES and path.is_file() and not {'.build', 'build'} & set(path.relative_to(ROOT).parts):
                if 'BarkEngine.xcframework' not in path.parts:
                    yield path


def source_cases():
    """The app reaches the engine only through the table main resolves."""
    header = (MODULE / 'barc_bridge_api.h').read_text()
    table_body = re.search(r'struct BarcBridge \{(.*?)\n\};', header, re.S)[1]
    engine_functions = {'barc_' + m for m in re.findall(r'\(\* _Nonnull (\w+)\)', table_body)} | {'barc_bridge_version'}
    main_cc = SHIM / 'main.cc'
    resolved = re.findall(r'dlsym\(\w+, ([^)]+)\)', main_cc.read_text())
    check('main resolves only the engine entry, the header digest, the table and the shell entry',
          sorted(resolved) == sorted(['BARC_ENGINE_MAIN_SYMBOL', '"barc_public_headers_sha256"', 'BARC_BRIDGE_SYMBOL', '"barc_native_main"']),
          resolved)
    elsewhere, engine_named, typealiases = [], [], []
    for path in app_sources():
        if path == main_cc:
            continue
        text = path.read_text(errors='replace')
        for number, line in enumerate(text.splitlines(), 1):
            where = f'{path.relative_to(ROOT)}:{number}'
            if 'dlsym' in line and (path.is_relative_to(ROOT / 'App') or re.search(r'barc|BARC|Bark', line)):
                elsewhere.append(where)
            if ('@convention(c)' in line and path.relative_to(ROOT).as_posix() not in APPKIT_SWIZZLES
                    and (path.is_relative_to(ROOT / 'App') or re.search(r'barc|Barc|BARC', line))):
                typealiases.append(where)
            named = set(re.findall(r'\bbarc_\w+', line)) & engine_functions
            if named:
                engine_named.append(f'{where} {sorted(named)}')
    check('no app source but main calls dlsym on the engine, and App/ calls it for nothing', not elsewhere, elsewhere)
    check('no hand-written C function type reaches the engine', not typealiases, typealiases)
    check('no app source names a function the engine exports through the table', not engine_named, engine_named[:10])


def package_cases(work):
    run = subprocess.run(['swift', 'package', 'dump-package', '--package-path', str(PACKAGE)], capture_output=True, text=True)
    check('the package manifest parses', run.returncode == 0, run.stderr[-400:])
    if run.returncode:
        return
    targets = json.loads(run.stdout)['targets']
    check('the package is one binary target', [(t['name'], t['type'], t['path']) for t in targets] ==
          [('BarkEngine', 'binary', 'BarkEngine.xcframework')], targets)
    info = read_plist(XCFRAMEWORK / 'Info.plist')
    libraries = info['AvailableLibraries']
    check('the XCFramework defines one universal macOS library',
          [(l['LibraryIdentifier'], l['SupportedPlatform'], l['SupportedArchitectures'], l.get('HeadersPath')) for l in libraries] ==
          [(SLICE_NAME, 'macos', ['arm64', 'x86_64'], 'Headers')], libraries)
    stub = SLICE / libraries[0]['LibraryPath']
    for arch in ('x86_64', 'arm64'):
        defined = subprocess.run(['nm', '-arch', arch, '-gjU', str(stub)], capture_output=True, text=True)
        check(f'the {arch} archive defines no symbols', defined.returncode == 0 and all(line.endswith(':') for line in defined.stdout.strip().splitlines()),
              (defined.stdout, defined.stderr))
        probe = work / f'probe-{arch}.swift'
        binary = work / f'probe-{arch}'
        probe.write_text('import BarcChromium\nprecondition(BARC_BRIDGE_VERSION > 0)\n')
        subprocess.run(['xcrun', 'swiftc', '-target', f'{arch}-apple-macosx15.5', '-I', str(PUBLIC_HEADERS),
                        str(probe), '-Xlinker', '-force_load', '-Xlinker', str(stub), '-o', str(binary)], check=True)
        architectures = subprocess.check_output(['/usr/bin/lipo', '-archs', binary], text=True).strip()
        linked = subprocess.check_output(['/usr/bin/otool', '-L', binary], text=True)
        check(f'the {arch} stub imports and links without the engine',
              architectures == arch and 'Bark Framework' not in linked, linked)

    legacy = work / 'legacy-sdk'
    legacy_slice = legacy / 'BarkEngine.xcframework/macos-x86_64'
    legacy_headers = legacy_slice / 'Headers/BarcChromium'
    legacy_headers.mkdir(parents=True)
    expected = (MODULE / 'engine-artifact-x86_64.sha256').read_text().strip()
    (legacy_headers / 'engine-artifact.sha256').write_text(expected + '\n')
    (legacy_slice / 'Engine').mkdir()
    layout = ['python3', '-B', str(ROOT / 'scripts/chromium_sdk_layout.py')]
    digest = subprocess.check_output([*layout, 'digest', legacy, 'x86_64'], text=True).strip()
    local = subprocess.check_output([*layout, 'local-engine', legacy, 'x86_64'], text=True).strip()
    check('the layout still accepts the legacy Intel pin and local runtime',
          digest == expected and local == str(legacy_slice / 'Engine'), (digest, local))
    absent = subprocess.run([*layout, 'digest', legacy, 'arm64'], capture_output=True, text=True)
    check('ARM64 cannot borrow a legacy Intel pin',
          absent.returncode != 0 and 'No pinned Bark engine for arm64' in absent.stderr, absent.stderr)


def historical_shim(output, version, revision, arch):
    """Build an older app entry with its own public headers."""
    tree = output.parent / f'v{version}-tree'
    module = tree / 'headers/BarcChromium'
    module.mkdir(parents=True)
    def show(path):
        return subprocess.run(['git', '-C', str(ROOT), 'show', f'{revision}:{path}'], capture_output=True, check=True).stdout
    for name in ['main.cc', 'early_zone_registration_apple.cc', 'early_zone_registration_apple.h', 'early_zone_registration_utils_apple.h']:
        (tree / name).write_bytes(show(f'ChromiumApp/{name}'))
    headers = 'Packages/BarkEngine/BarkEngine.xcframework/macos-x86_64/Headers/BarcChromium'
    for name in ['barc_bridge_api.h', 'barc_public_headers_sha256.h']:
        (module / name).write_bytes(show(f'{headers}/{name}'))
    subprocess.run(['xcrun', 'clang++', *arch, '-std=c++20', '-fno-exceptions', '-fno-rtti', '-nostdlib++', '-O2',
                    f'-DENGINE_VERSION_STRING="{VERSION}"', f'-I{tree / "headers"}', f'-I{tree}',
                    str(tree / 'main.cc'), str(tree / 'early_zone_registration_apple.cc'), '-o', str(output)], check=True)
    return output


def launch_fixtures(work, arch):
    shim = work / 'shim'
    framework = work / 'framework.dylib'
    shell = work / 'shell.dylib'
    no_entry = work / 'shell-no-entry.dylib'
    quiet = work / 'quiet-abort.dylib'
    assert compile_shim(shim, extra=arch)
    fake_framework(framework, arch=arch, digest=headers_digest(MODULE))
    fake_shell(shell, arch=arch)
    compile_c(FAKE_SHELL_NO_ENTRY, no_entry, '-dynamiclib', *arch)
    compile_c(QUIET_ABORT, quiet, '-dynamiclib', f'-DABORT_STATUS={ABORT_STATUS}', *arch)
    return shim, framework, shell, no_entry, quiet


def launch_cases(work, shim, framework_lib, shell_lib, no_entry_lib, quiet_lib, arch):
    app_digest = headers_digest(MODULE)
    # All files used by this process must be thin native images, even under Rosetta.
    def launch(name, framework=framework_lib, shell=shell_lib, main=shim, *, use_alias=False, receipt="regular"):
        contents = work / name / 'Bark.app/Contents'
        (contents / 'MacOS').mkdir(parents=True)
        (contents / 'Frameworks').mkdir()
        resources = contents / 'Resources'
        resources.mkdir()
        receipt_path = resources / 'BarkEngineSDK.sha256'
        if receipt == "regular":
            receipt_path.write_bytes(b"0123456789abcdef" * 4 + b"\n")
        elif receipt == "directory":
            receipt_path.mkdir()
        elif receipt == "fifo":
            os.mkfifo(receipt_path)
        elif receipt == "symlink":
            target = resources / 'regular-receipt'
            target.write_bytes(b"a" * 64 + b"\n")
            receipt_path.symlink_to(target.name)
        elif isinstance(receipt, bytes):
            receipt_path.write_bytes(receipt)
        shutil.copy2(main, contents / 'MacOS/Bark')
        if framework:
            versioned_framework(contents / 'Frameworks', framework)
        if shell:
            shell_framework(contents / 'Frameworks', shell)
        for image in filter(None, (main, framework, shell, quiet_lib)):
            actual = subprocess.check_output(['/usr/bin/lipo', '-archs', image], text=True).strip()
            assert actual == arch[1], f'{image}: expected thin {arch[1]}, got {actual}'
        log = work / name / 'log.txt'
        log.touch()
        executable = contents / 'MacOS/Bark'
        if use_alias:
            alias = work / name / 'bin/bark'
            alias.parent.mkdir()
            alias.symlink_to('../Bark.app/Contents/MacOS/Bark')
            executable = alias
        run = subprocess.run([str(executable), '--barc-app-data-dir=/synthetic', 'last-argument'],
                             env={**os.environ, 'SHIM_LOG': str(log), 'DYLD_INSERT_LIBRARIES': str(quiet_lib)}, capture_output=True, text=True, timeout=30)
        return run, log.read_text().splitlines()

    for name, options in (
        ('unstaged-with-libraries', {'receipt': None}),
        ('unstaged-without-libraries', {'receipt': None, 'framework': None, 'shell': None}),
        ('unusable-receipt-directory', {'receipt': 'directory'}),
        ('unusable-receipt-fifo', {'receipt': 'fifo'}),
        ('unusable-receipt-symlink', {'receipt': 'symlink'}),
        ('unusable-receipt-empty', {'receipt': b''}),
        ('unusable-receipt-truncated', {'receipt': b'a' * 63 + b'\n'}),
        ('unusable-receipt-invalid-hex', {'receipt': b'a' * 63 + b'g\n'}),
        ('unusable-receipt-uppercase', {'receipt': b'a' * 63 + b'F\n'}),
        ('unusable-receipt-missing-newline', {'receipt': b'a' * 65}),
        ('unusable-receipt-extra-byte', {'receipt': b'a' * 64 + b'\nx'}),
    ):
        run, lines = launch(name, **options)
        check(f'{name} exits before loading either library',
              run.returncode == os.EX_CONFIG and lines == []
              and 'Bark requires staging: missing or unusable BarkEngineSDK.sha256' in run.stderr,
              (run.returncode, lines, run.stderr))

    run, lines = launch('normal')
    check('zone is the delegating one when the framework loads, with one thread',
          lines[:1] == [f'framework zone={DELEGATING_ZONE} threads=1'], lines)
    check('main reads the table, then loads the shell, which enters the engine through the entry main resolved',
          lines[1:] == ['bridge-table', 'shell', f'native-main argc=3 last=last-argument table={table_size()}', 'engine-main', 'chrome-main'],
          lines)
    check('exit status is what the shell returned', run.returncode == 23, run.returncode)

    aliased, alias_lines = launch('terminal-alias', use_alias=True)
    check('a terminal symlink loads both frameworks from the real app bundle',
          aliased.returncode == run.returncode and alias_lines == lines,
          (aliased.returncode, alias_lines, aliased.stderr))

    run, lines = launch('no-shell', shell=None)
    check('missing shell aborts before ChromeMain', run.returncode == ABORT_STATUS and 'chrome-main' not in lines, (run.returncode, lines))
    check('missing shell names the shell in its error', 'NookNativeShell' in run.stderr, run.stderr)

    run, lines = launch('no-framework', framework=None)
    check('missing framework aborts before the shell loads', run.returncode == ABORT_STATUS and lines == [], (run.returncode, lines))
    check('missing framework names it in its error', 'Bark Framework' in run.stderr, run.stderr)

    run, lines = launch('no-entry', shell=no_entry_lib)
    check('shell without its entry aborts before ChromeMain', run.returncode == ABORT_STATUS and 'chrome-main' not in lines, (run.returncode, lines))

    old_engine = work / 'framework-without-entry.dylib'
    fake_framework(old_engine, arch=arch, entry=None, digest=app_digest)
    run, lines = launch('engine-without-entry', framework=old_engine)
    check('an engine without the versioned entry aborts before the shell loads',
          run.returncode == ABORT_STATUS and 'shell' not in lines, (run.returncode, lines))
    check('that error names the missing entry', ENTRY in run.stderr, run.stderr)

    for previous, revision in OLD_APPS.items():
        old_entry = f'barc_engine_main_v{previous}'
        old_engine = work / f'framework-v{previous}.dylib'
        fake_framework(old_engine, arch=arch, entry=old_entry, table=f'barc_bridge_v{previous}', digest='a' * 64)
        run, lines = launch(f'current-app-v{previous}-engine', framework=old_engine)
        check(f'the current app rejects the v{previous} engine before loading its shell',
              run.returncode == ABORT_STATUS and 'shell' not in lines and 'bridge-table' not in lines
              and ENTRY in run.stderr and f'needs version {BRIDGE_VERSION}' in run.stderr, (run.stderr, lines))

        old_app = historical_shim(work / f'v{previous}-app', previous, revision, arch)
        run, lines = launch(f'v{previous}-app-current-engine', main=old_app)
        check(f'the v{previous} app rejects the current engine before entering Chromium',
              run.returncode == ABORT_STATUS and 'shell' not in lines and 'chrome-main' not in lines
              and old_entry in run.stderr and f'needs version {previous}' in run.stderr, (run.stderr, lines))

    no_table = work / 'framework-without-table.dylib'
    fake_framework(no_table, arch=arch, table=None, digest=app_digest)
    run, lines = launch('engine-without-table', framework=no_table)
    check('an engine without the table aborts before the shell loads', run.returncode == ABORT_STATUS and 'shell' not in lines,
          (run.returncode, lines))
    check('that error names the missing table', TABLE in run.stderr and 'no bridge table' in run.stderr, run.stderr)

    short = table_size() - 8
    small_table = work / 'framework-small-table.dylib'
    fake_framework(small_table, arch=arch, size=short, digest=app_digest)
    run, lines = launch('engine-small-table', framework=small_table)
    check('a table smaller than the app expects aborts before the shell loads',
          run.returncode == ABORT_STATUS and lines[1:] == ['bridge-table'], (run.returncode, lines))
    check('that error names both sizes', f'is {short} bytes' in run.stderr and f'needs at least {table_size()}' in run.stderr, run.stderr)

    large_table = work / 'framework-large-table.dylib'
    fake_framework(large_table, arch=arch, size=table_size() + 64, digest=app_digest)
    run, lines = launch('engine-large-table', framework=large_table)
    check('a larger table from a newer engine is accepted', run.returncode == 23 and 'chrome-main' in lines, (run.returncode, lines))

    for name, digest, why in [('engine-without-digest', None, 'an engine that exports no header digest'),
                              ('engine-other-digest', '0' * 64, 'an engine built from other public headers')]:
        engine = work / f'{name}.dylib'
        fake_framework(engine, arch=arch, digest=digest)
        run, lines = launch(name, framework=engine)
        check(f'{why} aborts before the shell loads', run.returncode == ABORT_STATUS and 'shell' not in lines, (run.returncode, lines))
        check(f'that error names both digests', 'other public headers' in run.stderr and app_digest in run.stderr and
              (digest or 'none') in run.stderr, run.stderr)

    other_headers = work / 'other-headers/BarcChromium'
    shutil.copytree(MODULE, other_headers)
    header = other_headers / 'barc_bridge_api.h'
    header.write_text(header.read_text().replace(ENTRY, 'barc_engine_main_v5').replace(f'BARC_BRIDGE_VERSION {BRIDGE_VERSION}', 'BARC_BRIDGE_VERSION 5'))
    wrong = work / 'wrong-version-shim'
    assert compile_shim(wrong, headers=work / 'other-headers', extra=arch)
    run, lines = launch('wrong-version', main=wrong)
    check('an app built against another bridge version aborts before the shell loads',
          run.returncode == ABORT_STATUS and 'shell' not in lines and 'chrome-main' not in lines, (run.returncode, lines))
    check('that error names the version the app wants and says the engine differs',
          'barc_engine_main_v5' in run.stderr and 'another bridge version' in run.stderr, run.stderr)

    libraries = subprocess.check_output(['otool', '-L', str(shim)], text=True).splitlines()[1:]
    linked = [line.split()[0] for line in libraries]
    check('main links only libSystem', linked == ['/usr/lib/libSystem.B.dylib'], linked)


def point_upgrade_case(work, fixtures, arch):
    shim, _, shell, _, quiet = fixtures
    architecture = arch[1]
    version = '156.0.8078.105'
    revision = 'a' * 40 + '-refs/branch-heads/8078@{#1735}'
    from bark_outer_info import materialize_info

    component_template = read_plist(SHIM / 'Build-Info.plist')
    component = {**component_template, 'CFBundleExecutable': 'Bark',
                 'CFBundleIdentifier': 'ee.qdo.bark.build', 'CFBundleShortVersionString': '1.5.4',
                 'CFBundleVersion': '120'}
    sdk_info = {'CFBundleShortVersionString': version, 'SCMRevision': revision}
    engine_info = materialize_info(component, read_plist(SHIM / 'Info.plist'), sdk_info)
    del engine_info['BarkEngineSDKResource'], engine_info['BarkChromiumVersion']
    engine_info.update(sdk_info)
    framework = work / 'point-upgrade-engine.dylib'
    fake_framework(framework, arch=arch, size=table_size(RUNTIME))
    app, artifact, products = make_inputs(work / 'point-upgrade', shim, framework, shell,
                                          architecture=architecture, engine_info=engine_info)
    write_plist(app / 'Contents/Info.plist', **component, **XCODE_ONLY_KEYS)
    headers = products / 'include'
    sdk_version = headers / 'BarcChromium' / f'barc_engine_version_{architecture}.h'
    check('publishing the point upgrade generates the matching architecture SDK header',
          f'#define BARC_CHROMIUM_VERSION "{version}"' in sdk_version.read_text())
    executable = app / 'Contents/MacOS/Bark'
    assert compile_shim(executable, version=None, headers=headers, extra=arch)
    output = work / 'point-output/Bark.app'
    output.parent.mkdir()
    staged = stage(app, artifact, products, output, architecture=architecture)
    check('the publisher-derived point version stages without any launcher setting override',
          staged.returncode == 0, staged.stderr)
    if staged.returncode != 0:
        return
    info = read_plist(output / 'Contents/Info.plist')
    check('point upgrade preserves exact engine revision and version',
          info.get('SCMRevision') == revision and info.get('BarkChromiumVersion') == version and
          info.get('CFBundleShortVersionString') == '1.5.4', info)
    check('the shipping plist points to the generated application icon',
          info.get('CFBundleIconFile') == 'app.icns' and 'CFBundleIconName' not in info and
          (output / 'Contents/Resources/app.icns').read_bytes().startswith(b'icns'))

    log = work / 'point-launch.log'
    log.touch()
    env = {**os.environ, 'SHIM_LOG': str(log), 'DYLD_INSERT_LIBRARIES': str(quiet)}
    installed = output / 'Contents/MacOS/Bark'
    run = subprocess.run([installed], env=env, capture_output=True, text=True, timeout=30)
    check('point-upgraded native launcher enters the matching staged SDK and shell',
          run.returncode == 23 and 'chrome-main' in log.read_text().splitlines(),
          (run.returncode, run.stderr, log.read_text()))

    assert compile_shim(executable, version=VERSION, headers=headers, extra=arch)
    rejected = stage(app, artifact, products, work / 'stale-output/Bark.app', architecture=architecture)
    check('point-upgraded SDK staging refuses the stale compiled bootstrap',
          rejected.returncode != 0 and 'built for another engine version' in rejected.stderr, rejected.stderr)
    shutil.copy2(executable, installed)
    log.write_text('')
    run = subprocess.run([installed], env=env, capture_output=True, text=True, timeout=30)
    check('an older launcher cannot follow Current into the upgraded SDK',
          run.returncode == ABORT_STATUS and not log.read_text() and
          f'Versions/{VERSION}/Bark Framework' in run.stderr,
          (run.returncode, run.stderr, log.read_text()))


def artifact_of(package, architecture='x86_64'):
    return package / 'RuntimeArtifacts' / architecture / 'Engine'


def seal(artifact, products):
    """Refreshes the artifact's checksums so a mutation reaches the gate under test, not the checksum gate."""
    files = sorted(p for p in artifact.rglob('*') if p.is_file() and not p.is_symlink() and p.name != 'SHA256SUMS')
    run = subprocess.run(['shasum', '-a', '256', *['./' + str(p.relative_to(artifact)) for p in files]], cwd=artifact, capture_output=True, text=True, check=True)
    (artifact / 'SHA256SUMS').write_text(run.stdout)
    pin = subprocess.check_output(['shasum', '-a', '256', 'SHA256SUMS'], cwd=artifact, text=True).split()[0]
    (products / 'include/BarcChromium/engine-artifact-x86_64.sha256').write_text(pin + '\n')


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def engine_binary(build, version=VERSION):
    return build / f'Bark.app/Contents/Frameworks/{FRAMEWORK}/Versions/{version}/Bark Framework'


def write_build_record(build, version=VERSION, **headers):
    """What `siso fs export` reports: each input's digest and modification time as of the last build."""
    source = build.parents[1]
    binary = engine_binary(build, version)
    linked = binary.stat().st_mtime_ns if binary.exists() else 0
    entries = [{'name': str(build / 'obj/unrelated.o'), 'id': {'mod_time': linked}}]
    for name, directory in ENGINE_HEADER_DIRECTORIES.items():
        entry = {'name': str(source / directory / name), 'id': {'mod_time': linked - 1_000_000_000},
                 'digest': {'hash': sha256(RUNTIME / name), 'size_bytes': (RUNTIME / name).stat().st_size}}
        changes = headers.get(name.replace('.', '_'))
        if changes is None and name.replace('.', '_') in headers:
            continue
        entry.update(changes or {})
        entries.append(entry)
    (build / 'fake-siso-state.json').write_text(json.dumps({'entries': entries}))


def fake_engine_build(root, framework_lib, engine_info=ENGINE_PLIST):
    """What the engine's build directory holds: its SDK-only bundle, integrated app metadata and signing recipe."""
    build = root / 'source/out/Barc-x64'
    engine = build / 'Bark.app/Contents'
    (engine / 'MacOS').mkdir(parents=True)
    (engine / 'MacOS/Bark').write_text('SDK-only launcher')
    write_plist(engine / 'Info.plist', CFBundleIdentifier='ee.qdo.bark.sdk', LSBackgroundOnly=True)
    write_plist(build / 'gen/chrome/chrome_integrated_app_info_plist.plist', **engine_info)
    (engine / 'Frameworks').mkdir()
    version = engine_info['CFBundleShortVersionString']
    versioned_framework(engine / 'Frameworks', framework_lib, version)
    shutil.copytree(APP_RESOURCES, engine / 'Resources')
    (engine / 'Resources/app.icns').write_bytes(b'fixture engine icon')
    (build / 'Bark Packaging/signing').mkdir(parents=True)
    (build / 'Bark Packaging/sign_chrome.py').write_text('import signing\n')
    (build / 'Bark Packaging/signing/__init__.py').write_text('')
    write_plist(build / 'Bark Packaging/app-entitlements.plist', **ENGINE_ENTITLEMENTS)
    write_build_record(build, version=version)
    return build


def publisher_environment(build, siso=None):
    fake = FAKE_SISO if siso is None else siso
    return {**os.environ, 'PATH': f'{fake}:{os.environ["PATH"]}', 'FAKE_SISO_STATE': str(build / 'fake-siso-state.json')}


def publish(build, package, siso=None, architecture='x86_64', replace=False, publisher=PUBLISH):
    flags = ['--arch', architecture]
    if replace:
        flags.append('--replace')
    return subprocess.run(['bash', str(publisher), *flags, str(build), str(package)],
                          capture_output=True, text=True, env=publisher_environment(build, siso))


def same_text(a, b):
    return a.is_file() and b.is_file() and a.read_text() == b.read_text()


def make_writable(path):
    subprocess.run(['chmod', '-R', 'u+w', str(path)], check=True)


def make_inputs(root, shim, framework_lib, shell_lib, writable=True, architecture='x86_64',
                engine_info=ENGINE_PLIST):
    root.mkdir()
    build = fake_engine_build(root, framework_lib, engine_info)
    package = root / 'package'
    run = publish(build, package, architecture=architecture)
    assert run.returncode == 0, run.stderr
    artifact = artifact_of(package, architecture)
    if writable:
        make_writable(artifact)

    app = root / 'app/Bark.app/Contents'
    (app / 'MacOS').mkdir(parents=True)
    shutil.copy2(shim, app / 'MacOS/Bark')
    write_plist(app / 'Info.plist', **engine_info, **XCODE_ONLY_KEYS, BarkEngineSDKResource='BarkEngineSDK.sha256')
    shutil.copytree(APP_RESOURCES, app / 'Resources')
    (app / 'Resources/app.icns').write_bytes(b'legacy app icon')

    products = root / 'products'
    framework = shell_framework(products, shell_lib)
    resources = framework / 'Versions/A/Resources'
    (resources / 'Assets.car').write_text('assets')
    (resources / 'default.metallib').write_text('metal')
    write_plist(resources / 'Info.plist', CFBundlePackageType='FMWK', CFBundleExecutable='NookNativeShell',
                CFBundleIdentifier='ee.qdo.nook.NativeShell')
    (products / 'PackageFrameworks/Packaged.framework').mkdir(parents=True)
    (products / 'Sparkle.framework').mkdir()
    (products / 'NookBlocker_NookBlocker.bundle').mkdir()
    (products / 'include').mkdir()
    shutil.copytree(package / f'BarkEngine.xcframework/{SLICE_NAME}/Headers/BarcChromium', products / 'include/BarcChromium')
    return root / 'app/Bark.app', artifact, products


def stage(app, artifact, products, output, additions=None, architecture='x86_64'):
    return subprocess.run(['bash', str(STAGE), '--arch', architecture, str(app), str(artifact), str(products), str(output),
                           *([str(additions)] if additions else [])], capture_output=True, text=True)


def additions_file(path, values):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(values))
    return path


def paired_publication_case(work, accepted):
    # Keep the accepted pair in its original package. Each native builder
    # takes the next source revision and publishes into an empty package.
    receiver = work / 'paired-receiver'
    scripts = receiver / 'scripts'
    scripts.mkdir(parents=True)
    for name in (PUBLISH.name, STAGE.name, 'publish_chromium_sdk.py', 'bark-check.py',
                 'bark_release.py', 'bark_icloud_signing.py', 'bark_shell_boundary.py', 'bark_shell_source.py',
                 'bark_macos_console.py', 'chromium_sdk_layout.py', 'check-chromium-architectures.py'):
        shutil.copy2(ROOT / 'scripts' / name, scripts / name)
    chromium = receiver / 'Runtime/Chromium'
    bridge = chromium / 'bark/bridge'
    bridge.mkdir(parents=True)
    (chromium / 'bark/app').mkdir()
    shutil.copy2(ROOT / 'Runtime/Chromium/bark/app/barc_public_headers_sha256.py', chromium / 'bark/app')
    shutil.copytree(SHIM, receiver / 'ChromiumApp')
    header_name, = HEADER_NAMES
    next_header = bridge / header_name
    next_header.write_bytes((RUNTIME / header_name).read_bytes() + b'\n#define BARC_PAIRED_UPGRADE_FIXTURE 1\n')
    next_digest = hashlib.sha256(f'{sha256(next_header)}  {header_name}\n'.encode()).hexdigest()

    def metadata(package):
        return package / XCFRAMEWORK.name / SLICE_NAME / 'Headers/BarcChromium'

    arches = ('x86_64', 'arm64')
    pins = [f'engine-artifact-{arch}.sha256' for arch in arches]
    shared = [header_name, DIGEST_HEADER]
    baseline = {name: (metadata(accepted) / name).read_bytes() for name in [*shared, *pins]}
    next_packages = {}
    for arch in arches:
        framework = work / f'paired-next-{arch}.dylib'
        fake_framework(framework, arch=('-arch', arch), digest=next_digest)
        build = fake_engine_build(work / f'paired-next-{arch}', framework)
        write_build_record(build, barc_bridge_api_h={
            'digest': {'hash': sha256(next_header), 'size_bytes': next_header.stat().st_size},
        })
        publisher = scripts / PUBLISH.name
        blocked = publish(build, accepted, architecture=arch, replace=True, publisher=publisher)
        check('a one-architecture publication cannot replace an accepted ABI pair',
              blocked.returncode != 0 and 'Public headers differ from the pinned' in blocked.stderr
              and all((metadata(accepted) / name).read_bytes() == value for name, value in baseline.items()),
              blocked.stderr)
        package = work / f'paired-handoff-{arch}'
        published = publish(build, package, architecture=arch, publisher=publisher)
        check(f'the next {arch} SDK can publish to an empty package',
              published.returncode == 0 and (metadata(package) / f'engine-artifact-{arch}.sha256').is_file(),
              published.stderr)
        if published.returncode:
            return
        next_packages[arch] = package

    intel, arm = (metadata(next_packages[arch]) for arch in arches)
    check('independent publishers agree on both generated shared headers',
          all((intel / name).read_bytes() == (arm / name).read_bytes() != baseline[name] for name in shared)
          and digest_in(intel / DIGEST_HEADER) == next_digest)

    staged = metadata(receiver / 'Packages/BarkEngine')
    staged.mkdir(parents=True)
    for name in shared:
        shutil.copy2(intel / name, staged)
    for arch, pin in zip(arches, pins):
        shutil.copy2(metadata(next_packages[arch]) / pin, staged)

    # Verify with the four files from a committed receiver snapshot. The
    # publisher's runtime directories and build records never enter it.
    snapshots = work / 'paired-metadata.git'
    subprocess.run(['git', 'init', '--bare', '-q', '--template=', snapshots], check=True)

    def git(*args, **kwargs):
        return subprocess.check_output(['git', '--git-dir', snapshots,
                                        '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                                        '-c', 'commit.gpgsign=false', *args], **kwargs)

    names = [*shared, *pins]
    blobs = [git('hash-object', '-w', staged / name).decode().strip() for name in names]
    entries = ''.join(f'100644 blob {blob}\t{name}\n' for name, blob in zip(names, blobs))
    tree = git('mktree', input=entries.encode()).decode().strip()
    revision = git('commit-tree', tree, '-m', 'Paired SDK fixture').decode().strip()
    shutil.rmtree(staged)
    archive = git('archive', f'--prefix={staged.relative_to(receiver)}/', revision)
    subprocess.run(['tar', '-x', '-C', receiver], input=archive, check=True)

    # A shell-only receiver gets the public package and app tools. The
    # publisher above has finished producing both transfer archives' inputs.
    shutil.rmtree(chromium)
    for producer in (PUBLISH.name, 'publish_chromium_sdk.py'):
        (scripts / producer).unlink()

    def verify(arch, artifact, *flags):
        return subprocess.run([sys.executable, '-B', scripts / 'bark-check.py', 'engine',
                               '--arch', arch, '--engine', artifact, *flags],
                              capture_output=True, text=True)

    for arch in arches:
        archive = work / f'paired-handoff-{arch}.tar.gz'
        packed = verify(arch, artifact_of(next_packages[arch], arch), '--archive', archive)
        received = verify(arch, archive) if packed.returncode == 0 else packed
        check(f'the shell-only receiver verifies the coordinated {arch} SDK archive',
              received.returncode == 0, received.stderr)

    official = verify('x86_64', artifact_of(next_packages['x86_64'], 'x86_64'), '--require-official')
    check('the app-only receiver refuses official qualification of a developer SDK',
          official.returncode != 0 and 'published x86_64 SDK seal' in official.stderr
          and 'Traceback' not in official.stderr, official.stderr)

    # An old pin cannot remain next to shared metadata from the second epoch.
    (staged / pins[1]).write_bytes(baseline[pins[1]])
    mixed = verify('arm64', artifact_of(accepted, 'arm64'))
    check('a receiver rejects an old matching pin beside the new shared headers',
          mixed.returncode != 0 and 'compiled against another barc_bridge_api.h' in mixed.stderr,
          mixed.stderr)


def publish_cases(work, framework_lib):
    def attempt(name, mutate=None, framework=framework_lib):
        root = work / name
        root.mkdir()
        build = fake_engine_build(root, framework)
        if mutate:
            mutate(build)
        package = root / 'package'
        return publish(build, package), package

    unmarked = work / 'unmarked.dylib'
    fake_framework(unmarked, host_only=False)
    result, _ = attempt('publish-unmarked', framework=unmarked)
    check('publishing rejects matching ABI exports from an engine without a host-only factory',
          result.returncode != 0 and 'host-only factory capability' in result.stderr, result.stderr)

    run, package = attempt('publish-ok')
    check('publishing a valid engine succeeds', run.returncode == 0, run.stderr)
    if run.returncode:
        return
    artifact = artifact_of(package)
    check('the artifact holds the framework, packaging, the engine plist, public headers and checksums, nothing else',
          sorted(p.name for p in artifact.iterdir()) == sorted([FRAMEWORK, 'Bark Packaging', 'engine-Info.plist', 'Headers', 'SHA256SUMS']),
          sorted(p.name for p in artifact.iterdir()))
    check('the artifact holds the public headers', all(same_text(artifact / 'Headers' / n, RUNTIME / n) for n in HEADER_NAMES))
    published = package / f'BarkEngine.xcframework/{SLICE_NAME}/Headers/BarcChromium'
    check('publishing copies the public headers', all((published / n).read_text() == (RUNTIME / n).read_text() for n in HEADER_NAMES))
    pin = subprocess.check_output(['shasum', '-a', '256', 'SHA256SUMS'], cwd=artifact, text=True).split()[0]
    check('the pin is the checksum list\'s SHA', (published / 'engine-artifact-x86_64.sha256').read_text().strip() == pin)
    listed = (artifact / 'SHA256SUMS').read_text()
    check('checksums cover the versioned framework executable', f'{FRAMEWORK}/Versions/{VERSION}/Bark Framework' in listed, listed)
    check('checksums cover the public headers', all(f'./Headers/{n}' in listed for n in HEADER_NAMES), listed)
    check('publishing writes the digest of the headers it publishes beside them',
          digest_in(artifact / 'Headers' / DIGEST_HEADER) == headers_digest() and digest_in(published / DIGEST_HEADER) == headers_digest() and
          f'./Headers/{DIGEST_HEADER}' in listed)
    check('a published artifact cannot be written to', not os.access(artifact, os.W_OK) and not os.access(artifact / 'Bark Packaging/signing', os.W_OK) and
          not os.access(artifact / 'engine-Info.plist', os.W_OK))
    executable = artifact / FRAMEWORK / f'Versions/{VERSION}/Bark Framework'
    check('a published artifact keeps its executable bits', os.access(executable, os.X_OK))

    again = publish(work / 'publish-ok/source/out/Barc-x64', package)
    check('publishing identical inputs verifies the existing SDK', again.returncode == 0, (again.returncode, again.stderr))

    build = work / 'publish-ok/source/out/Barc-x64'
    engine_root = artifact / FRAMEWORK
    alias = engine_root / 'Resources'
    old_mode = engine_root.stat().st_mode
    engine_root.chmod(old_mode | 0o200)
    alias.unlink()
    engine_root.chmod(old_mode)
    missing_alias = publish(build, package)
    check('identical checksums cannot hide a missing framework alias',
          missing_alias.returncode != 0 and '--replace' in missing_alias.stderr and not alias.exists(),
          missing_alias.stderr)
    finder = artifact.parent / '.DS_Store'
    finder.write_bytes(b'Finder metadata')
    finder_inode = finder.stat().st_ino
    replacement = publish(build, package, replace=True)
    check('explicit repair restores the sealed alias with the same digest',
          replacement.returncode == 0 and alias.readlink() == Path('Versions/Current/Resources')
          and pin == (published / 'engine-artifact-x86_64.sha256').read_text().strip(),
          replacement.stderr)
    check('replacement preserves Finder metadata outside the sealed engine',
          finder.read_bytes() == b'Finder metadata' and finder.stat().st_ino == finder_inode)
    unrelated = artifact.parent / 'keep-me'
    unrelated.write_text('User data')
    wrong_layout = publish(build, package, replace=True)
    check('replacement still refuses unrelated architecture directory entries',
          wrong_layout.returncode != 0 and str(unrelated) in wrong_layout.stderr
          and unrelated.read_text() == 'User data', wrong_layout.stderr)
    unrelated.unlink()
    executable.chmod(0o444)
    no_execute = publish(build, package)
    check('matching checksums cannot hide a lost executable bit',
          no_execute.returncode != 0 and '--replace' in no_execute.stderr, no_execute.stderr)
    repair_mode = publish(build, package, replace=True)
    check('explicit repair restores native executability',
          repair_mode.returncode == 0 and os.access(executable, os.X_OK), repair_mode.stderr)

    interrupted = work / 'publish-obstructed'
    blocked_build = fake_engine_build(interrupted, framework_lib)
    blocked_package = interrupted / 'package'
    blocked_package.mkdir()
    obstacle = blocked_package / 'BarkEngine.xcframework'
    obstacle.write_text('Keep this unrelated file intact')
    blocked = publish(blocked_build, blocked_package)
    check('publication failure leaves no incomplete final Engine',
          blocked.returncode != 0 and not artifact_of(blocked_package).exists()
          and obstacle.read_text() == 'Keep this unrelated file intact', blocked.stderr)
    obstacle.unlink()
    retry = publish(blocked_build, blocked_package)
    check('publication can retry after correcting an obstructed destination', retry.returncode == 0, retry.stderr)

    pin_file = published / 'engine-artifact-x86_64.sha256'
    (build / 'Bark Packaging/signing/__init__.py').write_text('# New signing recipe\n')
    refused_upgrade = publish(build, package)
    check('a different artifact needs explicit replacement',
          refused_upgrade.returncode != 0 and '--replace' in refused_upgrade.stderr
          and pin_file.read_text().strip() == pin, refused_upgrade.stderr)

    # Kill a real publisher after the atomic Engine swap and before it writes the pin.
    kill_before_pin = """
import os, signal, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[3]).parent))
import publish_chromium_sdk as publication
write_atomic = publication.write_atomic
def interrupted(work, target, content):
    if target.name == "engine-artifact-x86_64.sha256":
        os.kill(os.getpid(), signal.SIGKILL)
    write_atomic(work, target, content)
publication.write_atomic = interrupted
publication.publish(Path(sys.argv[1]), "x86_64", True, sys.argv[2], sys.argv[3])
"""
    interrupted = subprocess.run([sys.executable, '-B', '-c', kill_before_pin, package, build, PUBLISH],
                                 env=publisher_environment(build), capture_output=True, text=True)
    check('an interrupted upgrade retains both sealed engines and the old pin',
          interrupted.returncode == -9 and pin_file.read_text().strip() == pin
          and (artifact / 'Bark Packaging/signing/__init__.py').read_text() == '# New signing recipe\n'
          and len(list(artifact.parent.parent.glob('.publication-*'))) == 1
          and not os.access(artifact, os.W_OK), interrupted.stderr)
    repaired = publish(build, package)
    check('retry recovers and verifies an interrupted SDK upgrade',
          repaired.returncode == 0 and 'Recovered SDK publication' in repaired.stdout
          and pin_file.read_text().strip() != pin
          and not list(artifact.parent.parent.glob('.publication-*')), repaired.stderr)

    arm = work / 'publish-race-arm.dylib'
    fake_framework(arm, arch=('-arch', 'arm64'))
    arm_build = fake_engine_build(work / 'publish-race-arm', arm)
    concurrent = work / 'publish-race-package'
    with ThreadPoolExecutor(max_workers=2) as workers:
        intel = workers.submit(publish, build, concurrent)
        silicon = workers.submit(publish, arm_build, concurrent, architecture='arm64')
        results = [intel.result(), silicon.result()]
    check('independent Intel and ARM publishers serialize shared package changes',
          all(result.returncode == 0 for result in results)
          and all((artifact_of(concurrent, arch) / 'SHA256SUMS').is_file()
                  for arch in ['x86_64', 'arm64']), [result.stderr for result in results])
    if all(result.returncode == 0 for result in results):
        paired_publication_case(work, concurrent)

    legacy = work / 'publish-legacy'
    legacy_slice = legacy / 'BarkEngine.xcframework/macos-x86_64'
    legacy_headers = legacy_slice / 'Headers/BarcChromium'
    legacy_headers.mkdir(parents=True)
    legacy_engine = legacy_slice / 'Engine'
    legacy_engine.mkdir()
    marker = legacy_engine / 'keep-me'
    marker.write_text('legacy Intel SDK')
    (legacy_headers / 'engine-artifact.sha256').write_text(pin + '\n')
    shutil.copyfile(published / DIGEST_HEADER, legacy_headers / DIGEST_HEADER)
    legacy_api = legacy_headers / HEADER_NAMES[0]
    legacy_api.write_text('different ABI')
    cross_drift = publish(arm_build, legacy, architecture='arm64')
    check('publication preserves the other architecture ABI guard for legacy pins',
          cross_drift.returncode != 0 and 'Public headers differ from the pinned x86_64 SDK' in cross_drift.stderr
          and not artifact_of(legacy, 'arm64').exists(), cross_drift.stderr)
    shutil.copyfile(published / HEADER_NAMES[0], legacy_api)
    legacy_ok = publish(arm_build, legacy, architecture='arm64')
    check('ARM publication preserves the existing legacy Intel SDK',
          legacy_ok.returncode == 0 and marker.read_text() == 'legacy Intel SDK', legacy_ok.stderr)

    def refused(name, why, reason, mutate=None, framework=framework_lib):
        run, _ = attempt(name, mutate, framework)
        check(f'publishing refuses {why}', run.returncode != 0 and reason in run.stderr, (run.returncode, run.stderr))

    refused('publish-no-framework', 'an engine without its framework', 'Missing Bark framework',
            lambda b: shutil.rmtree(b / 'Bark.app/Contents/Frameworks' / FRAMEWORK))
    refused('publish-no-packaging', 'an engine without its signing tools', 'Missing Bark Packaging',
            lambda b: shutil.rmtree(b / 'Bark Packaging'))
    def edit_localization(build, locale='en', **changes):
        localized = build / f'Bark.app/Contents/Resources/{locale}.lproj/InfoPlist.strings'
        xml = subprocess.check_output(['/usr/bin/plutil', '-convert', 'xml1', '-o', '-', localized])
        values = plistlib.loads(xml)
        write_plist(localized, **{**values, **changes})

    def different_artwork(build):
        outer = build / 'Bark.app/Contents/Resources'
        (outer / 'app.icns').write_bytes(b'engine icon')
        (outer / 'Assets.car').write_bytes(b'engine asset catalog')
        edit_localization(build, CFBundleDisplayName='Fixture Brand', CFBundleGetInfoString='Fixture Brand 1.2.3.4')

    result, branded_package = attempt('publish-outer-artwork', different_artwork)
    check('publishing accepts differing outer artwork and localized names with the same SDK',
          result.returncode == 0 and (artifact_of(branded_package) / 'SHA256SUMS').read_text() == listed,
          result.stderr)

    def original_product_labels(build):
        outer = build / 'Bark.app/Contents/Resources'
        dictionary = outer / 'scripting.sdef'
        original = dictionary.read_bytes()
        description = b'Common classes and commands for Bark.'
        assert original.count(description) == 1
        dictionary.write_bytes(original.replace(description, b'Common classes and commands for Chrome.'))
        edit_localization(build, 'hr', **{'Chromium Shortcut': 'Prečac za Chrome'})

    result, labels_package = attempt('publish-outer-product-labels', original_product_labels)
    check('publishing accepts the Bark scripting description and Chromium shortcut localization',
          result.returncode == 0 and (artifact_of(labels_package) / 'SHA256SUMS').read_text() == listed,
          result.stderr)

    policy_resource = Path(
        'ee.qdo.bark.manifest/Contents/Resources/en.lproj/Localizable.strings')

    def original_policy_labels(build):
        localized = build / 'Bark.app/Contents/Resources' / policy_resource
        content = localized.read_text()
        for branded, original in (
            ('Google_Chrome.pfm_title = "Bark";', 'Google_Chrome.pfm_title = "Google Chrome";'),
            ('Google_Chrome.pfm_description = "Bark preferences. Individual policy descriptions come from Chromium.";',
             'Google_Chrome.pfm_description = "Google Chrome preferences";'),
        ):
            assert content.count(branded) == 1, branded
            content = content.replace(branded, original)
        localized.write_text(content)

    result, policy_package = attempt('publish-outer-policy-labels', original_policy_labels)
    check('publishing accepts Bark manifest labels and retains upstream policy documentation',
          result.returncode == 0 and (artifact_of(policy_package) / 'SHA256SUMS').read_text() == listed,
          result.stderr)

    def changed_policy_history(build):
        original_policy_labels(build)
        localized = build / 'Bark.app/Contents/Resources' / policy_resource
        localized.write_text(localized.read_text().replace(
            'As of Google Chrome version 99, this setting', 'As of Bark version 99, this setting'))

    refused('publish-policy-history', 'unapproved changes to the policy descriptions',
            'Upstream policy documentation differs', changed_policy_history)

    def changed_current_policy_prose(build):
        original_policy_labels(build)
        localized = build / 'Bark.app/Contents/Resources' / policy_resource
        localized.write_text(localized.read_text().replace(
            'Google Chrome can use native messaging hosts', 'Bark can use native messaging hosts'))

    refused('publish-policy-prose', 'locally rewritten policy help',
            'Upstream policy documentation differs', changed_current_policy_prose)

    def changed_policy_schema(build):
        schema = build / 'Bark.app/Contents/Resources' / policy_resource.parent.parent / 'ee.qdo.bark.manifest'
        schema.write_text(schema.read_text().replace('ee.qdo.bark', 'ee.qdo.other'))

    refused('publish-policy-schema', 'drift in the policy schema', 'differ from ChromiumApp/Resources',
            changed_policy_schema)

    def changed_scripting_code(build):
        original_product_labels(build)
        dictionary = build / 'Bark.app/Contents/Resources/scripting.sdef'
        dictionary.write_bytes(dictionary.read_bytes().replace(b'code="CrSu"', b'code="BAD!"'))

    refused('publish-scripting-code', 'a changed Apple event suite code',
            'Outer scripting dictionary differs beyond the Chromium Suite description', changed_scripting_code)
    refused('publish-hr-document-drift', 'an unrelated change to the Croatian Chromium Shortcut name',
            'Localized Info.plist value differs for Chromium Shortcut',
            lambda b: edit_localization(b, 'hr', **{'Chromium Shortcut': 'Some other document format'}))
    refused('publish-shortcut-wrong-locale', 'a Chromium Shortcut exception in another locale',
            'Localized Info.plist value differs for Chromium Shortcut',
            lambda b: edit_localization(b, 'en', **{'Chromium Shortcut': 'Prečac za Chrome'}))

    refused('publish-resource-drift', 'outer scripting resources that differ from the app\'s', 'differ from ChromiumApp/Resources',
            lambda b: (b / 'Bark.app/Contents/Resources/scripting.sdef').write_text('other'))
    refused('publish-missing-localization', 'a missing outer localization', 'differ from ChromiumApp/Resources',
            lambda b: (b / 'Bark.app/Contents/Resources/en.lproj/InfoPlist.strings').unlink())
    refused('publish-extra-nested-asset', 'an unrelated nested resource named like artwork', 'differ from ChromiumApp/Resources',
            lambda b: (b / 'Bark.app/Contents/Resources/en.lproj/Assets.car').write_text('unexpected'))
    refused('publish-localized-permission', 'drift in a localized permission purpose', 'NSAudioCaptureUsageDescription',
            lambda b: edit_localization(b, NSAudioCaptureUsageDescription='An unrelated explanation.'))
    refused('publish-localized-copyright', 'drift in a localized copyright field', 'NSHumanReadableCopyright',
            lambda b: edit_localization(b, NSHumanReadableCopyright='Other'))

    def renamed_artwork(build):
        metadata = build / 'gen/chrome/chrome_integrated_app_info_plist.plist'
        values = read_plist(metadata)
        values['CFBundleIconFile'] = 'Engine Icon'
        values.pop('CFBundleIconName')
        values['CFBundleDocumentTypes'][0]['CFBundleTypeIconFile'] = 'Engine Document.icns'
        write_plist(metadata, **values)
        outer = build / 'Bark.app/Contents/Resources'
        (outer / 'app.icns').rename(outer / 'Engine Icon.icns')
        (outer / 'Assets.car').unlink()
        (outer / 'Engine Document.icns').write_bytes(b'engine document artwork')

    result, _ = attempt('publish-renamed-outer-artwork', renamed_artwork)
    check('publishing accepts distinct declared application and document artwork names',
          result.returncode == 0, result.stderr)
    refused('publish-unreferenced-outer-icon', 'an unreferenced root icon resource', 'differ from ChromiumApp/Resources',
            lambda b: (b / 'Bark.app/Contents/Resources/Unreferenced.icns').write_bytes(b'unknown'))
    no_entry = work / 'publish-no-entry.dylib'
    fake_framework(no_entry, entry=None)
    refused('publish-no-entry', 'an engine that does not export the header\'s entry', f'does not export {ENTRY}', framework=no_entry)
    no_table = work / 'publish-no-table.dylib'
    fake_framework(no_table, table=None)
    refused('publish-no-table', 'an engine that does not export the header\'s table', f'does not export {TABLE}', framework=no_table)
    no_digest = work / 'publish-no-digest-export.dylib'
    fake_framework(no_digest, digest=None)
    refused('publish-no-digest-export', 'an engine that does not export its header digest', 'does not export barc_public_headers_sha256',
            framework=no_digest)
    fat = work / 'publish-fat.dylib'
    fake_framework(fat, arch=('-arch', 'x86_64', '-arch', 'arm64'))
    refused('publish-fat', 'an engine that is not exactly x86_64', 'must be exactly x86_64', framework=fat)
    wrong_helper = arm_helper(work, 'publish-arm-helper')
    refused('publish-helper-arch', 'an ARM64 helper within an Intel engine', 'must be exactly x86_64 and thin:',
            lambda b: add_helper(b / 'Bark.app/Contents/Frameworks' / FRAMEWORK, wrong_helper))

    for name in HEADER_NAMES:
        key = name.replace('.', '_')
        refused('publish-other-' + name, f'an engine built from another {name}', f'Engine was built from another {name} than Runtime/Chromium',
                lambda b, k=key: write_build_record(b, **{k: {'digest': {'hash': '0' * 64, 'size_bytes': 1}}}))
        refused('publish-late-' + name, f'{name} changed after the engine was linked', f'{name} changed after the engine was linked',
                lambda b, k=key: write_build_record(b, **{k: {'id': {'mod_time': engine_binary(b).stat().st_mtime_ns + 1_000_000_000}}}))
        refused('publish-unrecorded-' + name, f'a build record without {name}', f'No build record of {name}',
                lambda b, k=key: write_build_record(b, **{k: None}))
    refused('publish-no-digest', 'a header the build record has no digest for', 'No build record of barc_bridge_api.h',
            lambda b: write_build_record(b, barc_bridge_api_h={'digest': {}}))
    refused('publish-no-record', 'a build directory with no build record', 'Cannot read the build record',
            lambda b: (b / 'fake-siso-state.json').unlink())

    def later_source_changes(b):
        source = b.parents[1]
        for name, directory in ENGINE_HEADER_DIRECTORIES.items():
            changed = source / directory / name
            changed.parent.mkdir(parents=True, exist_ok=True)
            changed.write_text('// hunks the engine was not built with\n')
    run, package = attempt('publish-tree-moved-on', later_source_changes)
    check('a source tree changed after the build does not refuse an engine built from Runtime/Chromium', run.returncode == 0, run.stderr)
    published = package / f'BarkEngine.xcframework/{SLICE_NAME}'
    check('it publishes the headers the engine was built from, not the changed tree\'s',
          run.returncode == 0 and all(same_text(artifact_of(package) / 'Headers' / n, RUNTIME / n) and
                                      same_text(published / 'Headers/BarcChromium' / n, RUNTIME / n) for n in HEADER_NAMES))


def stage_cases(work, shim, framework_lib, shell_lib, headers):
    def inputs(name):
        return make_inputs(work / name, shim, framework_lib, shell_lib)

    app, artifact, products = make_inputs(work / 'flip', shim, framework_lib, shell_lib, writable=False)
    output = work / 'flip/out/Bark.app'
    output.parent.mkdir()
    run = stage(app, artifact, products, output)
    check('valid inputs stage from a read-only artifact', run.returncode == 0, run.stderr)
    contents = output / 'Contents'
    check('the staged Intel diagnostic identifies the verified engine manifest',
          (contents / 'Resources/BarkEngineSDK.sha256').read_text().strip() == sha256(artifact / 'SHA256SUMS'))
    staged_binary = contents / 'Frameworks' / FRAMEWORK / f'Versions/{VERSION}/Bark Framework'
    check('what signing rewrites is writable after staging',
          os.access(staged_binary, os.W_OK) and os.access(staged_binary, os.X_OK) and os.access(staged_binary.parent, os.W_OK))
    env = {k: v for k, v in os.environ.items() if k != 'PYTHONDONTWRITEBYTECODE'}
    signer = subprocess.run([sys.executable, str(artifact / 'Bark Packaging/sign_chrome.py')], capture_output=True, text=True, env=env)
    check('the signing tools run from the artifact', signer.returncode == 0, signer.stderr)
    check('running them leaves no bytecode in the artifact', not list(artifact.rglob('__pycache__')))
    again = work / 'flip/again/Bark.app'
    again.parent.mkdir()
    run = stage(app, artifact, products, again)
    check('the next staging against the same artifact succeeds', run.returncode == 0, run.stderr)
    executable = contents / 'MacOS/Bark'
    check('outer executable is the app target\'s main',
          executable.is_file() and executable.read_bytes() == shim.read_bytes())
    check('Contents/MacOS holds nothing else', [p.name for p in (contents / 'MacOS').iterdir()] == ['Bark'] if executable.exists() else False)
    info = contents / 'Info.plist'
    check('outer Info.plist is the app target\'s', info.is_file() and read_plist(info).get('DTXcode') == XCODE_ONLY_KEYS['DTXcode'])
    engine_framework = contents / 'Frameworks' / FRAMEWORK
    check('engine framework is inside, with its version symlinks',
          (engine_framework / 'Versions/Current').is_symlink() and (engine_framework / f'Versions/{VERSION}/Bark Framework').is_file())
    check('shell and package frameworks are inside',
          all((contents / 'Frameworks' / n).is_dir() for n in ['NookNativeShell.framework', 'Sparkle.framework', 'Packaged.framework']))
    check('the app\'s own resources and native bundles are inside',
          all((contents / 'Resources' / n).exists() for n in ['app.icns', 'en.lproj/InfoPlist.strings', 'NookBlocker_NookBlocker.bundle']))
    shipped = read_plist(SHIPPED_ADDITIONS) if SHIPPED_ADDITIONS.is_file() else {}
    staged_info = read_plist(info)
    check('the staged app identifies legacy .nookspace files as Bark Space',
          SPACE_DOCUMENT in staged_info.get('CFBundleDocumentTypes', []) and
          SPACE_TYPE in staged_info.get('UTImportedTypeDeclarations', []))
    check('the shipped additions land in the staged Info.plist',
          bool(shipped.get('Info')) and all(staged_info.get(k) == (ENGINE_PLIST.get(k, []) + v if isinstance(v, list) else v)
                                            for k, v in shipped.get('Info', {}).items()), staged_info)
    check('row 22 is plumbing only: the shipped additions carry no update feed or key',
          bool(shipped) and not {'SUFeedURL', 'SUPublicEDKey'} & set(shipped.get('Info', {})) and 'SUFeedURL' not in staged_info)

    app, artifact, products = inputs('listed')
    listed = work / 'listed/out/Bark.app'
    listed.parent.mkdir()
    run = stage(app, artifact, products, listed, additions_file(work / 'listed/Additions.plist', FIXTURE_ADDITIONS))
    check('a listed addition stages', run.returncode == 0, run.stderr)
    staged = read_plist(listed / 'Contents/Info.plist') if run.returncode == 0 else {}
    check('a listed key lands in the staged Info.plist', staged.get('NSCalendarsUsageDescription') == 'Fixture calendars', staged)
    check('a listed entry joins the engine\'s list after its own entries',
          staged.get('CFBundleDocumentTypes') == [ENGINE_DOCUMENT, SPACE_DOCUMENT] and staged.get('UTImportedTypeDeclarations') == [SPACE_TYPE],
          staged.get('CFBundleDocumentTypes'))
    unlisted = {k: v for k, v in staged.items() if k not in FIXTURE_ADDITIONS['Info']}
    check('every other key is the app target\'s',
          unlisted == {k: v for k, v in read_plist(app / 'Contents/Info.plist').items() if k not in FIXTURE_ADDITIONS['Info']}, unlisted)
    packaging = listed.parent / 'Bark Packaging'
    entitlements = read_plist(packaging / 'app-entitlements.plist') if (packaging / 'app-entitlements.plist').is_file() else None
    check('a listed entitlement lands in the staged packaging beside the app, after the engine\'s',
          entitlements == {**ENGINE_ENTITLEMENTS, CALENDAR: True}, entitlements)
    check('the staged packaging is the engine\'s otherwise, and writable for signing',
          (packaging / 'sign_chrome.py').is_file() and (packaging / 'signing/__init__.py').is_file() and os.access(packaging / 'app-entitlements.plist', os.W_OK)
          and read_plist(artifact / 'Bark Packaging/app-entitlements.plist') == ENGINE_ENTITLEMENTS)

    app, artifact, products = inputs('updates')
    updates = work / 'updates/out/Bark.app'
    updates.parent.mkdir()
    run = stage(app, artifact, products, updates, additions_file(work / 'updates/Additions.plist', UPDATE_ADDITIONS))
    staged = read_plist(updates / 'Contents/Info.plist') if run.returncode == 0 else {}
    check('row 22: a list with an update feed and key stages both', run.returncode == 0
          and staged.get('SUFeedURL') == UPDATE_ADDITIONS['Info']['SUFeedURL'] and staged.get('SUPublicEDKey') == UPDATE_ADDITIONS['Info']['SUPublicEDKey'],
          (run.stderr, staged))

    def refused(name, why, reason, mutate, sealed=True, additions=None):
        app, artifact, products = inputs(name)
        mutate(app, artifact, products)
        if sealed:
            seal(artifact, products)
        out = work / name / 'out/Bark.app'
        out.parent.mkdir(exist_ok=True)
        listed = (work / name / 'Missing.plist' if additions is False
                  else additions_file(work / name / 'Additions.plist', additions) if additions is not None else None)
        run = stage(app, artifact, products, out, listed)
        check(f'refuses {why}', run.returncode != 0 and reason in run.stderr and not out.exists()
              and (name == 'packaging-exists' or not (out.parent / 'Bark Packaging').exists()), (run.returncode, run.stderr))

    versioned = lambda a: a / FRAMEWORK / f'Versions/{VERSION}'

    def edit_plist(path, **changes):
        values = read_plist(path)
        for key, value in changes.items():
            if value is None:
                values.pop(key, None)
            else:
                values[key] = value
        path.write_bytes(plistlib.dumps(values))

    refused('no-engine-framework', 'an engine without its framework', 'Missing Bark framework',
            lambda a, e, p: shutil.rmtree(e / FRAMEWORK))
    refused('preloaded-sdk-identity', 'an app-supplied SDK identity', 'supplied by engine staging',
            lambda a, e, p: (a / 'Contents/Resources/BarkEngineSDK.sha256').write_text('0' * 64))
    def wrong_dependency(app, engine, products):
        destination = products / 'Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater'
        destination.parent.mkdir(parents=True)
        shutil.copy2(arm_helper(work, 'unsigned-arm-updater'), destination)

    refused('wrong-updater', 'an updater built only for the other architecture', 'must include x86_64',
            wrong_dependency)

    refused('stock-app', 'an app executable that does not load the shell', 'lacks the required native bootstrap',
            lambda a, e, p: shutil.copy2(framework_lib, a / 'Contents/MacOS/Bark'))

    refused('changed-artifact', 'an artifact whose files no longer match its checksums', 'does not match its SHA256SUMS',
            lambda a, e, p: (versioned(e) / 'Bark Framework').write_text('other'), sealed=False)
    refused('unlisted-file', 'an artifact holding a file its checksums do not list', 'does not match its SHA256SUMS',
            lambda a, e, p: (e / 'extra').write_text('extra'), sealed=False)
    refused('no-checksums', 'an artifact without its checksums', 'Missing engine artifact manifest:',
            lambda a, e, p: (e / 'SHA256SUMS').unlink(), sealed=False)
    def other_pin(a, e, p):
        (p / 'include/BarcChromium/engine-artifact-x86_64.sha256').write_text('0' * 64 + '\n')
    refused('other-pin', 'an app built against another engine artifact', 'built against another engine artifact', other_pin, sealed=False)
    refused('no-pin', 'app products without an engine pin', 'built against another engine artifact',
            lambda a, e, p: (p / 'include/BarcChromium/engine-artifact-x86_64.sha256').unlink(), sealed=False)
    for name in HEADER_NAMES + [DIGEST_HEADER]:
        reason = f'App was compiled against another {name} than the engine\'s'
        refused('app-header-' + name, f'an app compiled against another {name}', reason,
                lambda a, e, p, n=name: (p / 'include/BarcChromium' / n).write_text('// another layout\n'))
        refused('engine-header-' + name, f'an engine holding another {name}', reason,
                lambda a, e, p, n=name: (e / 'Headers' / n).write_text('// another layout\n'))
        refused('no-app-header-' + name, f'app products without {name}', reason,
                lambda a, e, p, n=name: (p / 'include/BarcChromium' / n).unlink())
        refused('no-engine-header-' + name, f'an engine without {name}', reason,
                lambda a, e, p, n=name: (e / 'Headers' / n).unlink())

    def other_version(a, e, p):
        other = work / 'other-version-shim'
        assert compile_shim(other, version='1.2.3.4', headers=headers)
        shutil.copy2(other, a / 'Contents/MacOS/Bark')
    refused('other-version', 'a main built for another engine version', 'another engine version', other_version)

    def stale_digest(app, engine, products):
        compile_stale_digest(app / 'Contents/MacOS/Bark', products / 'include')
    refused('stale-launcher-sdk-headers', 'a same-v13 main compiled against different SDK headers',
            'launcher was compiled against different SDK headers', stale_digest, sealed=False)

    def extra_library(a, e, p):
        library = work / 'linked-shim'
        assert compile_shim(library, headers=headers, libs=('-framework', 'AppKit', '-Wl,-needed_framework,AppKit'))
        shutil.copy2(library, a / 'Contents/MacOS/Bark')
    refused('extra-library', 'a main that links more than libSystem', 'must link only libSystem', extra_library)

    def both_identity(identifier):
        def change(a, e, p):
            edit_plist(a / 'Contents/Info.plist', CFBundleIdentifier=identifier)
            edit_plist(e / 'engine-Info.plist', CFBundleIdentifier=identifier)
        return change
    refused('other-identity', 'an identifier other than ee.qdo.bark even when app and engine agree', 'must be exactly ee.qdo.bark',
            both_identity('ee.qdo.other'))
    refused('near-identity', 'an identifier that merely starts with the shipping one', 'must be exactly ee.qdo.bark',
            both_identity('ee.qdo.nook.x'))
    refused('shipping-identity', 'the shipping app\'s bundle identifier', 'must be exactly ee.qdo.bark',
            both_identity('ee.qdo.nook'))
    refused('no-identity', 'an app with no identifier', 'must be exactly ee.qdo.bark',
            lambda a, e, p: (edit_plist(a / 'Contents/Info.plist', CFBundleIdentifier=None), edit_plist(e / 'engine-Info.plist', CFBundleIdentifier=None)))

    refused('no-principal-class', 'an app that does not let Chromium own NSApplication', 'BrowserCrApplication',
            lambda a, e, p: (edit_plist(a / 'Contents/Info.plist', NSPrincipalClass=None), edit_plist(e / 'engine-Info.plist', NSPrincipalClass=None)))
    refused('framework-collision', 'a product named like the engine framework', 'Framework collision',
            lambda a, e, p: (p / FRAMEWORK).mkdir())
    refused('resource-collision', 'a product bundle named like an app resource', 'Resource collision',
            lambda a, e, p: (a / 'Contents/Resources/NookBlocker_NookBlocker.bundle').mkdir())

    def declare_icons(app, named=False):
        edit_plist(app / 'Contents/Info.plist',
                   CFBundleIconFile='app.icns', CFBundleIconName='AppIcon' if named else None)

    refused('no-resources', 'an app with no Resources directory', 'Missing outer resource',
            lambda a, e, p: shutil.rmtree(a / 'Contents/Resources'))
    for name, key in [('app.icns', 'CFBundleIconFile'), ('Assets.car', 'CFBundleIconName')]:
        refused('no-' + name, f'an app without its declared {name}', f'Missing outer resource declared by {key}',
                lambda a, e, p, n=name: (declare_icons(a, named=n == 'Assets.car'), (a / 'Contents/Resources' / n).unlink()))
    refused('no-scripting', 'an app without its scripting definition', 'Missing outer resource declared by OSAScriptingDefinition',
            lambda a, e, p: (
                edit_plist(a / 'Contents/Info.plist', OSAScriptingDefinition='scripting.sdef'),
                edit_plist(e / 'engine-Info.plist', OSAScriptingDefinition='scripting.sdef'),
                (a / 'Contents/Resources/scripting.sdef').unlink()))
    refused('no-info-strings', 'an app without English InfoPlist.strings', 'Missing outer resource: en.lproj/InfoPlist.strings',
            lambda a, e, p: (a / 'Contents/Resources/en.lproj/InfoPlist.strings').unlink())
    refused('wrong-outer-engine-version', 'an app declaring the wrong pinned version', 'must match the pinned engine',
            lambda a, e, p: edit_plist(a / 'Contents/Info.plist', BarkChromiumVersion='1.2.3.4'))

    app, artifact, products = inputs('outer-identity')
    resources = app / 'Contents/Resources'
    (resources / 'app.icns').rename(resources / 'NativeIcon.icns')
    shutil.copyfile(resources / 'NativeIcon.icns', resources / 'DocumentIcon.icns')
    (resources / 'Assets.car').unlink()
    document = {**ENGINE_DOCUMENT, 'CFBundleTypeIconFile': 'DocumentIcon.icns'}
    identity = dict(CFBundleDisplayName='Native fixture', CFBundleIconFile='NativeIcon', CFBundleIconName=None,
                    CFBundleShortVersionString='1.5.4', CFBundleVersion='120', BarkChromiumVersion=VERSION,
                    CFBundleURLTypes=[], CFBundleDocumentTypes=[document])
    edit_plist(app / 'Contents/Info.plist', **identity)
    output = work / 'outer-identity/out/Bark.app'
    output.parent.mkdir()
    run = stage(app, artifact, products, output)
    check('staging accepts product metadata and plist-declared outer icons alongside the pinned engine',
          run.returncode == 0, run.stderr)
    if run.returncode == 0:
        identity['CFBundleDocumentTypes'] += read_plist(SHIPPED_ADDITIONS)['Info']['CFBundleDocumentTypes']
        staged = read_plist(output / 'Contents/Info.plist')
        check('staging preserves outer identity, icon bytes and product version after additions',
              all(staged.get(key) == value for key, value in identity.items()) and
              all((resources / name).read_bytes() == (output / 'Contents/Resources' / name).read_bytes()
                  for name in ['NativeIcon.icns', 'DocumentIcon.icns']), staged)

    refused('no-versioned-binary', 'a framework without the file main loads', 'Missing versioned engine executable',
            lambda a, e, p: (versioned(e) / 'Bark Framework').unlink())
    def other_current(a, e, p):
        (e / FRAMEWORK / 'Versions/9.9.9.9').mkdir()
        (e / FRAMEWORK / 'Versions/Current').unlink()
        (e / FRAMEWORK / 'Versions/Current').symlink_to('9.9.9.9')
    refused('other-current', 'Versions/Current pointing at another version', f'Versions/Current must point to {VERSION}', other_current)
    refused('other-framework-version', 'a framework whose version differs from the app\'s', 'CFBundleShortVersionString',
            lambda a, e, p: edit_plist(versioned(e) / 'Resources/Info.plist', CFBundleShortVersionString='1.2.3.4'))

    refused('plist-lost-key', 'an app plist missing a key the engine has', 'differs from the engine runtime metadata: LSEnvironment',
            lambda a, e, p: edit_plist(a / 'Contents/Info.plist', LSEnvironment=None))
    refused('plist-new-engine-key', 'a new key only the engine has', 'differs from the engine runtime metadata: NewUpstreamKey',
            lambda a, e, p: edit_plist(e / 'engine-Info.plist', NewUpstreamKey='value'))
    refused('plist-extra-app-key', 'a key only the app has', 'differs from the engine runtime metadata: AppOnlyKey',
            lambda a, e, p: edit_plist(a / 'Contents/Info.plist', AppOnlyKey='value'))
    refused('plist-key-outside-list', 'an app Info.plist key outside the declared additions', 'differs from the engine runtime metadata: AppOnlyKey',
            lambda a, e, p: edit_plist(a / 'Contents/Info.plist', AppOnlyKey='value'), additions=FIXTURE_ADDITIONS)
    refused('plist-listed-key-in-app', 'a listed key written into the app\'s Info.plist instead of the list',
            'differs from the engine runtime metadata: NSCalendarsUsageDescription',
            lambda a, e, p: edit_plist(a / 'Contents/Info.plist', NSCalendarsUsageDescription='Fixture calendars'), additions=FIXTURE_ADDITIONS)
    refused('additions-replace-key', 'an addition that would replace an engine key', 'would replace the app\'s Info.plist key: CFBundleName',
            lambda a, e, p: None, additions={'Info': {'CFBundleName': 'Other'}})
    refused('additions-repeat-entry', 'an addition the engine\'s list already holds', 'already in the app\'s CFBundleDocumentTypes',
            lambda a, e, p: None, additions={'Info': {'CFBundleDocumentTypes': [ENGINE_DOCUMENT]}})
    refused('additions-replace-entitlement', 'an entitlement the engine already grants', 'would replace the engine\'s entitlement: com.apple.security.device.camera',
            lambda a, e, p: None, additions={'Entitlements': {'com.apple.security.device.camera': False}})
    refused('additions-other-part', 'an additions list with a part other than Info and Entitlements', 'holds other than Info and Entitlements: Helpers',
            lambda a, e, p: None, additions={'Helpers': {}})
    refused('additions-missing', 'staging without the app\'s additions', 'Missing the app\'s additions',
            lambda a, e, p: None, additions=False)
    refused('no-engine-entitlements', 'an engine without its app entitlements', 'Missing the engine\'s app entitlements',
            lambda a, e, p: (e / 'Bark Packaging/app-entitlements.plist').unlink())
    refused('packaging-exists', 'a packaging output that already exists', 'Packaging output already exists',
            lambda a, e, p: (a.parent.parent / 'out/Bark Packaging').mkdir(parents=True))
    refused('additions-replace-xcode-key', 'an addition replacing an Xcode-provided scalar',
            "would replace the app's Info.plist key: DTXcode", lambda a, e, p: None,
            additions={'Info': {'DTXcode': ['merged into a string']}})
    refused('missing-supplemental-icon', 'a supplemental document icon without an outer file, leaving neither output',
            'Missing outer resource declared by CFBundleTypeIconFile', lambda a, e, p: None,
            additions={'Info': {'CFBundleDocumentTypes': [{**SPACE_DOCUMENT, 'CFBundleTypeIconFile': 'Missing.icns'}]}})

    fat_main = work / 'fat-main-binary'
    assert compile_shim(fat_main, headers=headers, extra=('-arch', 'x86_64', '-arch', 'arm64'))
    refused('fat-main', 'a main that is not exactly x86_64', 'must be exactly x86_64',
            lambda a, e, p: shutil.copy2(fat_main, a / 'Contents/MacOS/Bark'))
    fat_shell = work / 'fat-shell.dylib'
    fake_shell(fat_shell, arch=('-arch', 'x86_64', '-arch', 'arm64'))
    refused('fat-shell', 'a shell that is not exactly x86_64', 'must be exactly x86_64',
            lambda a, e, p: shutil.copy2(fat_shell, p / 'NookNativeShell.framework/Versions/A/NookNativeShell'))
    fat_framework = work / 'fat-framework.dylib'
    fake_framework(fat_framework, arch=('-arch', 'x86_64', '-arch', 'arm64'))
    refused('fat-framework', 'an engine that is not exactly x86_64', 'must be exactly x86_64',
            lambda a, e, p: shutil.copy2(fat_framework, versioned(e) / 'Bark Framework'))
    wrong_helper = arm_helper(work, 'stage-arm-helper')
    refused('stage-helper-arch', 'an ARM64 helper within an Intel engine with a matching manifest',
            'must be exactly x86_64 and thin:', lambda a, e, p: add_helper(e / FRAMEWORK, wrong_helper))
    refused('stage-helper-mode', 'a renderer with intact bytes but no execute permission',
            'missing owner execute permission:', lambda a, e, p: add_helper(e / FRAMEWORK, shim).chmod(0o444))

    def external_helper(a, e, p):
        helper = add_helper(e / FRAMEWORK, wrong_helper)
        helper.unlink()
        helper.symlink_to(wrong_helper)

    refused('stage-external-helper', 'a helper alias outside the framework',
            'alias must remain inside the framework:', external_helper)

    other_zone = work / 'other-zone.dylib'
    fake_framework(other_zone, zone='DelegatingDefaultZoneForSomethingElse')
    refused('other-zone', 'a framework with another malloc zone name', 'same malloc zone name',
            lambda a, e, p: shutil.copy2(other_zone, versioned(e) / 'Bark Framework'))

    refused('signed-app', 'an app that already has a signature', 'already has a code signature',
            lambda a, e, p: (a / 'Contents/_CodeSignature').mkdir())

    no_entry = work / 'stage-no-entry.dylib'
    fake_framework(no_entry, entry=None)
    refused('engine-no-entry', 'an engine that does not export main\'s entry', f'does not export {ENTRY}',
            lambda a, e, p: shutil.copy2(no_entry, versioned(e) / 'Bark Framework'))
    no_table = work / 'stage-no-table.dylib'
    fake_framework(no_table, table=None)
    refused('engine-no-table', 'an engine that does not export main\'s table', f'does not export {TABLE}',
            lambda a, e, p: shutil.copy2(no_table, versioned(e) / 'Bark Framework'))
    main_no_entry = work / 'main-no-entry-binary'
    compile_c(MAIN_WITHOUT_ENTRY + f'__attribute__((used)) static const char t[] = "{TABLE}";\n', main_no_entry)
    refused('main-no-entry', 'a main that names no versioned entry', 'must name exactly one versioned barc_engine_main',
            lambda a, e, p: shutil.copy2(main_no_entry, a / 'Contents/MacOS/Bark'))
    main_no_table = work / 'main-no-table-binary'
    compile_c(MAIN_WITHOUT_ENTRY + f'__attribute__((used)) static const char t[] = "{ENTRY}";\n', main_no_table)
    refused('main-no-table', 'a main that names no versioned table', 'must name exactly one versioned barc_bridge',
            lambda a, e, p: shutil.copy2(main_no_table, a / 'Contents/MacOS/Bark'))
    main_two_tables = work / 'main-two-tables-binary'
    compile_c(MAIN_WITHOUT_ENTRY + f'__attribute__((used)) static const char t[] = "{ENTRY}";\n'
              f'__attribute__((used)) static const char u[] = "{TABLE}";\n'
              '__attribute__((used)) static const char v[] = "barc_bridge_v5";\n', main_two_tables)
    refused('main-two-tables', 'a main naming two tables', 'must name exactly one versioned barc_bridge',
            lambda a, e, p: shutil.copy2(main_two_tables, a / 'Contents/MacOS/Bark'))
    entry_shell = work / 'entry-shell.dylib'
    compile_c(FAKE_SHELL + f'__attribute__((used)) static const char entry[] = "{ENTRY}";\n', entry_shell, '-dynamiclib', '-arch', 'x86_64')
    refused('shell-names-entry', 'a shell that resolves the engine itself', 'Native shell names an engine symbol',
            lambda a, e, p: shutil.copy2(entry_shell, p / 'NookNativeShell.framework/Versions/A/NookNativeShell'))
    library = lambda e: versioned(e) / 'Libraries/libnook_adblock.dylib'
    refused('blocker-none', 'an engine without the blocker library', 'holds 0 copies of libnook_adblock.dylib',
            lambda a, e, p: library(e).unlink())

    def second_library(app, artifact, products):
        helper = versioned(artifact) / 'Helpers/Bark Helper.app/Contents/Libraries'
        helper.mkdir(parents=True)
        shutil.copy2(library(artifact), helper / 'libnook_adblock.dylib')
    refused('blocker-two', 'an engine with a second blocker library', 'holds 2 copies of libnook_adblock.dylib', second_library)


def archive_transport_cases(fixture, artifact, contributor):
    receiver = fixture / 'receiver'
    scripts = receiver / 'scripts'
    scripts.mkdir(parents=True)
    for name in (STAGE.name, 'bark_icloud_signing.py', 'chromium_sdk_layout.py', 'check-chromium-architectures.py'):
        shutil.copy2(ROOT / 'scripts' / name, scripts / name)
    # Give the receiving checkout only its matching headers and pin.
    package = receiver / 'Packages/BarkEngine'
    shutil.copytree(fixture / 'candidate/package' / XCFRAMEWORK.name, package / XCFRAMEWORK.name)
    cache = receiver / 'cache/pin/Engine'
    first, second = fixture / 'sdk.tar.gz', fixture / 'repacked.tar.gz'
    executable = Path(FRAMEWORK) / 'Bark Framework'
    (artifact / executable).chmod(0o744)
    export = contributor['archive_engine']
    with patch.dict(export.__globals__, STAGE=scripts / STAGE.name, cached_engine=lambda arch: cache):
        current = artifact / FRAMEWORK / 'Versions/Current'
        version = current.readlink()
        current.unlink()
        current.symlink_to('missing')
        try:
            with contributor['pinned_engine'](str(artifact), receiver, 'arm64'):
                check('SDK intake refuses an invalid Current alias despite matching file hashes', False)
        except subprocess.CalledProcessError:
            check('SDK intake refuses an invalid Current alias despite matching file hashes',
                  not (current / 'Bark Framework').exists())
        finally:
            current.unlink()
            current.symlink_to(version)
        export(artifact, first, 'arm64')
        with contributor['pinned_engine'](str(first), receiver, 'arm64') as restored:
            contributor['install_engine'](restored, 'arm64')
        check('archive installation seals the SDK, including files made writable during extraction',
              all(not p.stat().st_mode & 0o222 for p in [cache, *cache.rglob('*')] if not p.is_symlink()))
        check('archive installation retains framework aliases and executable bits',
              (cache / FRAMEWORK / 'Resources').readlink() == (artifact / FRAMEWORK / 'Resources').readlink()
              and (cache / executable).stat().st_mode & 0o777 == 0o544)
        old_inode = cache.stat().st_ino
        install = contributor['install_engine']
        install(artifact, 'arm64')
        check('installing over an intact pin reuses the sealed cache', cache.stat().st_ino == old_inode)
        cached_current = cache / FRAMEWORK / 'Versions/Current'
        cached_current.parent.chmod(0o755)
        cached_current.unlink()
        interrupted = cache.parent / '.bark-installing'
        current.unlink()
        try:
            try:
                install(artifact, 'arm64')
            except subprocess.CalledProcessError:
                check('a failed repair preserves the prior cache and removes the rejected copy',
                      cache.stat().st_ino == old_inode and not interrupted.exists())
            else:
                check('a failed repair preserves the prior cache and removes the rejected copy', False)
        finally:
            current.symlink_to(version)
        interrupted.mkdir()
        (interrupted / 'partial').touch()
        with ThreadPoolExecutor(max_workers=2) as pool:
            repairs = [pool.submit(install, artifact, 'arm64') for _ in range(2)]
            for repair in repairs:
                repair.result()
        check('concurrent installs replace a damaged cache and retire interrupted staging',
              cache.stat().st_ino != old_inode and cached_current.readlink() == version
              and not interrupted.exists() and not cache.stat().st_mode & 0o222)
        export(cache, second, 'arm64')
        check('a transferred SDK reproduces the same archive', first.read_bytes() == second.read_bytes())
        try:
            export(cache, first, 'arm64')
        except FileExistsError:
            check('export preserves an existing archive', first.read_bytes() == second.read_bytes())
        else:
            check('export preserves an existing archive', False)


def arm_artifact_cases(work, headers):
    fixture = work / 'arm64-fixtures'
    fixture.mkdir()
    arch = ('-arch', 'arm64')
    framework = fixture / 'arm-framework.dylib'
    shell = fixture / 'arm-shell.dylib'
    shim = fixture / 'arm-main'
    assert compile_shim(shim, headers=headers, extra=arch)
    fake_shell(shell, arch=arch)
    fake_framework(framework, arch=arch)
    app, artifact, products = make_inputs(fixture / 'candidate', shim, framework, shell, architecture='arm64')
    out = fixture / 'staged/Bark.app'
    out.parent.mkdir()
    result = stage(app, artifact, products, out, architecture='arm64')
    check('a real thin ARM64 shell, main and engine stage with the ARM64 pin',
          result.returncode == 0, result.stderr)
    if result.returncode:
        return
    check('the staged ARM64 diagnostic identifies its own verified engine manifest',
          (out / 'Contents/Resources/BarkEngineSDK.sha256').read_text().strip() == sha256(artifact / 'SHA256SUMS'))
    unnamed = fixture / 'arm-unnamed-allocator.dylib'
    fake_framework(unnamed, arch=arch, zone='UnrecognizedAllocator')
    inputs = make_inputs(fixture / 'unknown-allocator', shim, unnamed, shell, architecture='arm64')
    result = stage(*inputs, fixture / 'rejected-zone/Bark.app', architecture='arm64')
    check('a pinned ARM64 framework with no verifiable malloc zone is refused',
          result.returncode != 0 and 'same malloc zone name' in result.stderr, result.stderr)
    result = stage(app, artifact, products, fixture / 'mislabelled/Bark.app')
    check('the ARM64 SDK cannot stage as Intel',
          result.returncode != 0 and 'another engine artifact' in result.stderr, result.stderr)

    for relative in (
        'MacOS/Bark',
        'Frameworks/NookNativeShell.framework/Versions/A/NookNativeShell',
        f'Frameworks/{FRAMEWORK}/Versions/{VERSION}/Bark Framework',
    ):
        image = out / 'Contents' / relative
        command = ['codesign', '--force', '--sign', '-']
        if relative == 'MacOS/Bark':
            command += ['--entitlements', out.parent / 'Bark Packaging/app-entitlements.plist']
        signed_image = fixture / image.name
        shutil.copy2(image, signed_image)
        subprocess.run([*command, signed_image], capture_output=True, check=True)
        shutil.copy2(signed_image, image)
    command = ['bash', str(STAGE), '--arch', 'arm64', '--check-signed', str(out), str(SHIPPED_ADDITIONS), str(artifact)]
    result = subprocess.run(command, capture_output=True, text=True)
    check('the signed ARM64 fixture passes the selected-architecture gate', result.returncode == 0, result.stderr)
    intel_image = fixture / 'IntelOnly.dylib'
    compile_c('int fixture(void) { return 0; }\n', intel_image, '-dynamiclib', '-arch', 'x86_64')
    subprocess.run(['codesign', '--force', '--sign', '-', intel_image], capture_output=True, check=True)
    intel_dependency = out / 'Contents/Frameworks' / intel_image.name
    shutil.copy2(intel_image, intel_dependency)
    result = subprocess.run(command, capture_output=True, text=True)
    check('signed ARM64 candidates reject an Intel-only app dependency',
          result.returncode != 0 and 'must include arm64' in result.stderr and 'IntelOnly.dylib' in result.stderr,
          (result.returncode, result.stderr))
    intel_dependency.unlink()
    command[3] = 'x86_64'
    result = subprocess.run(command, capture_output=True, text=True)
    check('signed ARM64 binaries cannot satisfy Intel verification',
          result.returncode != 0 and 'must be exactly x86_64 and thin:' in result.stderr, result.stderr)

    contributor = runpy.run_path(str(ROOT / 'scripts/bark-check.py'))
    archive_transport_cases(fixture, artifact, contributor)
    signed = fixture / 'arm-resigned.dylib'
    shutil.copyfile(shell, signed)
    subprocess.run(['codesign', '--force', '--sign', '-', signed], capture_output=True, check=True)
    check('real ARM64 signing preserves the SDK payload even with an ad-hoc source signature',
          contributor['signed_mach_matches'](shell, signed, fixture, 'arm64'))


def signed_cases(work, mach_o, headers):
    """`--check-signed` on a signed candidate: one blocker library, no Mach-O left unsigned, and the engine's
    entitlements and the declared additions, nothing else."""
    libraries = f'Contents/Frameworks/{FRAMEWORK}/Versions/{VERSION}/Libraries'
    artifact = work / 'signed-engine'
    write_plist(artifact / 'Bark Packaging/app-entitlements.plist', **ENGINE_ENTITLEMENTS)
    write_plist(artifact / 'engine-Info.plist', **ENGINE_PLIST)
    (artifact / 'Headers').mkdir()
    for name in (*HEADER_NAMES, DIGEST_HEADER):
        shutil.copy2(headers / 'BarcChromium' / name, artifact / 'Headers' / name)
    additions = additions_file(work / 'signed-additions.plist', FIXTURE_ADDITIONS)
    listed_info = {'NSCalendarsUsageDescription': 'Fixture calendars', 'CFBundleDocumentTypes': [ENGINE_DOCUMENT, SPACE_DOCUMENT],
                   'UTImportedTypeDeclarations': [SPACE_TYPE]}
    listed_entitlements = {**ENGINE_ENTITLEMENTS, CALENDAR: True}
    main_binary = work / 'signed-main'
    assert compile_shim(main_binary, headers=headers)
    engine_binary = work / 'signed-framework.dylib'
    fake_framework(engine_binary)
    native_binary = work / 'signed-native.dylib'
    fake_shell(native_binary)

    def check_signed(name, mutate=None, info=listed_info, entitlements=listed_entitlements, *,
                     main=main_binary, sdk_digest=None):
        app = work / name / 'Bark.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        shutil.copy2(main, app / 'Contents/MacOS/Bark')
        write_plist(app / 'Contents/Info.plist', CFBundleExecutable='Bark', CFBundleIdentifier=BUNDLE_ID,
                    CFBundlePackageType='APPL', CFBundleShortVersionString='1.5.4', BarkChromiumVersion=VERSION, **info)
        localized = app / 'Contents/Resources/en.lproj'
        localized.mkdir(parents=True)
        shutil.copyfile(APP_RESOURCES / 'en.lproj/InfoPlist.strings', localized / 'InfoPlist.strings')
        if sdk_digest is not None:
            (localized.parent / 'BarkEngineSDK.sha256').write_text(sdk_digest + '\n')
        write_plist(work / name / 'entitlements.plist', **entitlements)
        # codesign refuses a bundle whose fake framework is not a framework, so the app is signed before it is added.
        subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements', str(work / name / 'entitlements.plist'), str(app)],
                       capture_output=True, check=True)
        engine = versioned_framework(app / 'Contents/Frameworks', engine_binary)
        shell = shell_framework(app / 'Contents/Frameworks', native_binary)
        versioned = engine / f'Versions/{VERSION}/Bark Framework'
        native = shell / 'Versions/A/NookNativeShell'
        shutil.copy2(mach_o, app / libraries / 'libnook_adblock.dylib')
        shutil.copy2(mach_o, app / 'Contents/Frameworks/signed.dylib')
        for path in [versioned, native, app / libraries / 'libnook_adblock.dylib', app / 'Contents/Frameworks/signed.dylib']:
            subprocess.run(['codesign', '--force', '--sign', '-', str(path)], capture_output=True, check=True)
        if mutate:
            mutate(app)
        return subprocess.run(['bash', str(STAGE), '--arch', 'x86_64', '--check-signed', str(app), str(additions), str(artifact)], capture_output=True, text=True)

    (artifact / 'SHA256SUMS').write_text('signed fixture manifest\n')
    identity_info = {**listed_info, 'BarkEngineSDKResource': 'BarkEngineSDK.sha256'}
    sdk_digest = sha256(artifact / 'SHA256SUMS')
    for name, digest in [('missing', None), ('wrong', '0' * 64), ('matching', sdk_digest)]:
        run = check_signed('signed-sdk-' + name, info=identity_info, sdk_digest=digest)
        check('signed SDK identity ' + name,
              run.returncode == 0 if name == 'matching' else
              run.returncode != 0 and 'differs from the engine manifest' in run.stderr, run.stderr)

    stale = work / 'signed-stale-digest'
    compile_stale_digest(stale, headers)
    other_version = work / 'signed-other-version'
    assert compile_shim(other_version, version='156.0.8078.79', headers=headers)
    for name, launcher, error in [
        ('signed-compiled-other-headers', stale, 'launcher was compiled against different SDK headers'),
        ('signed-compiled-other-version', other_version, 'launcher was built for another engine version'),
    ]:
        run = check_signed(name, info=identity_info, main=launcher, sdk_digest=sdk_digest)
        check(f'--check-signed refuses {name}', run.returncode != 0 and error in run.stderr, run.stderr)

    revision = 'a' * 40 + '-refs/branch-heads/8078@{#1735}'
    write_plist(artifact / 'engine-Info.plist', **ENGINE_PLIST, SCMRevision=revision)
    run = check_signed('signed-other-engine-revision', info={**listed_info, 'SCMRevision': 'b' * 40})
    check('--check-signed refuses a different Chromium revision with the same version',
          run.returncode != 0 and 'SCMRevision differs from the pinned engine' in run.stderr, run.stderr)
    write_plist(artifact / 'engine-Info.plist', **ENGINE_PLIST)

    universal = work / 'sparkle-universal.dylib'
    compile_c('int fixture(void) { return 0; }\n', universal, '-dynamiclib', '-arch', 'x86_64', '-arch', 'arm64')

    def add_signed_sparkle(app):
        sparkle = app / 'Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle'
        sparkle.parent.mkdir(parents=True)
        shutil.copy2(universal, sparkle)
        subprocess.run(['codesign', '--force', '--sign', '-', str(sparkle)], capture_output=True, check=True)

    run = check_signed('signed-sparkle', add_signed_sparkle)
    check('--check-signed allows a universal Sparkle dependency outside the engine',
          run.returncode == 0, run.stderr)

    wrong_helper = arm_helper(work, 'signed-arm-helper')

    def add_wrong_updater(app):
        updater = app / 'Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater'
        updater.parent.mkdir(parents=True)
        shutil.copy2(wrong_helper, updater)
        subprocess.run(['codesign', '--force', '--sign', '-', str(updater)], capture_output=True, check=True)

    run = check_signed('signed-wrong-updater', add_wrong_updater)
    check('--check-signed refuses an ARM64-only updater in an Intel app',
          run.returncode != 0 and 'must include x86_64' in run.stderr and 'Updater.app' in run.stderr,
          (run.returncode, run.stderr))

    def add_wrong_helper(app):
        helper = add_helper(app / 'Contents/Frameworks' / FRAMEWORK, wrong_helper)
        subprocess.run(['codesign', '--force', '--sign', '-', str(helper)], capture_output=True, check=True)

    run = check_signed('signed-helper-arch', add_wrong_helper)
    check('--check-signed refuses a genuinely signed ARM64 engine helper',
          run.returncode != 0 and 'must be exactly x86_64 and thin:' in run.stderr
          and 'Bark Helper (Renderer)' in run.stderr, (run.returncode, run.stderr))

    run = check_signed('signed-one')
    check('a signed bundle with one blocker library and the listed additions passes --check-signed', run.returncode == 0, run.stderr)
    run = check_signed('signed-none', lambda app: (app / libraries / 'libnook_adblock.dylib').unlink())
    check('--check-signed refuses a bundle without the blocker library',
          run.returncode != 0 and 'holds 0 copies of libnook_adblock.dylib' in run.stderr, (run.returncode, run.stderr))

    def second_library(app):
        helper = app / f'Contents/Frameworks/{FRAMEWORK}/Versions/{VERSION}/Helpers/Bark Helper.app/Contents/Libraries'
        helper.mkdir(parents=True)
        shutil.copy2(app / libraries / 'libnook_adblock.dylib', helper / 'libnook_adblock.dylib')
    run = check_signed('signed-two', second_library)
    check('--check-signed refuses a second, signed blocker library',
          run.returncode != 0 and 'holds 2 copies of libnook_adblock.dylib' in run.stderr, (run.returncode, run.stderr))

    def unsigned(app):
        shutil.copy2(mach_o, app / 'Contents/Frameworks/extra.dylib')
        subprocess.run(['codesign', '--remove-signature', str(app / 'Contents/Frameworks/extra.dylib')], capture_output=True)
    run = check_signed('signed-unsigned', unsigned)
    check('--check-signed refuses an unsigned Mach-O',
          run.returncode != 0 and 'Unsigned Mach-O: Contents/Frameworks/extra.dylib' in run.stderr, (run.returncode, run.stderr))

    unsigned_slices = []
    for architecture in ('x86_64', 'arm64'):
        image = work / f'unsigned-{architecture}.dylib'
        compile_c('int fixture(void) { return 0; }\n', image, '-dynamiclib',
                  '-arch', architecture, '-Wl,-no_adhoc_codesign')
        unsigned_slices.append(image)
    fat64 = work / 'unsigned-fat64.dylib'
    subprocess.run(['/usr/bin/lipo', '-create', '-fat64', *unsigned_slices, '-output', fat64], check=True)
    run = check_signed('signed-unsigned-fat64', lambda app: shutil.copy2(fat64, app / 'Contents/Frameworks/extra.dylib'))
    check('--check-signed recognizes and refuses an unsigned FAT64 Mach-O',
          run.returncode != 0 and 'Unsigned Mach-O: Contents/Frameworks/extra.dylib' in run.stderr, (run.returncode, run.stderr))

    run = check_signed('signed-extra-entitlement', entitlements={**listed_entitlements, 'com.apple.security.cs.disable-library-validation': True})
    check('--check-signed refuses an entitlement outside the engine\'s and the list',
          run.returncode != 0 and 'outside the engine\'s and the declared additions: com.apple.security.cs.disable-library-validation' in run.stderr,
          (run.returncode, run.stderr))
    run = check_signed('signed-unprovisioned-cloudkit', entitlements={
        **listed_entitlements, 'com.apple.developer.icloud-container-identifiers': ['iCloud.ee.qdo.bark'],
    })
    check('--check-signed refuses a CloudKit claim without an embedded profile',
          run.returncode != 0 and 'com.apple.developer.icloud-container-identifiers' in run.stderr,
          (run.returncode, run.stderr))

    def invalid_profile(app):
        (app / 'Contents/embedded.provisionprofile').write_bytes(b'not an Apple profile')

    run = check_signed('signed-untrusted-profile', invalid_profile)
    check('--check-signed refuses an invalid embedded profile',
          run.returncode != 0 and 'Cannot verify Bark iCloud signing' in run.stderr,
          (run.returncode, run.stderr))
    run = check_signed('signed-no-listed-entitlement', entitlements=ENGINE_ENTITLEMENTS)
    check('--check-signed refuses a bundle without a listed entitlement',
          run.returncode != 0 and f'lacks the listed entitlement: {CALENDAR}' in run.stderr, (run.returncode, run.stderr))
    run = check_signed('signed-no-listed-key', info={k: v for k, v in listed_info.items() if k != 'NSCalendarsUsageDescription'})
    check('--check-signed refuses an Info.plist without a listed key',
          run.returncode != 0 and 'lacks the listed Info.plist addition: NSCalendarsUsageDescription' in run.stderr, (run.returncode, run.stderr))
    run = check_signed('signed-no-listed-entry', info={**listed_info, 'CFBundleDocumentTypes': [ENGINE_DOCUMENT]})
    check('--check-signed refuses an Info.plist without a listed entry',
          run.returncode != 0 and 'lacks the listed Info.plist addition: CFBundleDocumentTypes' in run.stderr, (run.returncode, run.stderr))


def main():
    with tempfile.TemporaryDirectory(prefix='nook-app-shim-') as directory:
        work = Path(directory).resolve()
        global FAKE_SISO
        FAKE_SISO = work / 'fake-siso-bin'
        FAKE_SISO.mkdir()
        (FAKE_SISO / 'siso').write_text('#!/bin/bash\nexec /bin/cat "$FAKE_SISO_STATE"\n')
        (FAKE_SISO / 'siso').chmod(0o755)
        header_cases(work)
        source_cases()
        package_cases(work)
        native = ('-arch', native_architecture())
        runtime = work / 'native-launch'
        runtime.mkdir()
        fixtures = launch_fixtures(runtime, native)
        launch_cases(runtime, *fixtures, native)
        point_upgrade_case(runtime, fixtures, native)

        # Keep static SDK fixture and rejection cases on their stated architecture.
        shim, framework_lib, shell_lib, *_ = fixtures
        if native != INTEL:
            static = work / 'intel-layout'
            static.mkdir()
            shim = static / 'shim'
            framework_lib = static / 'framework.dylib'
            shell_lib = static / 'shell.dylib'
            assert compile_shim(shim)
            fake_framework(framework_lib)
            fake_shell(shell_lib)
        elif headers_digest(MODULE) != headers_digest():
            framework_lib = work / 'recipe-framework.dylib'
            fake_framework(framework_lib)
        publish_cases(work, framework_lib)
        headers = staging_headers(work / 'staging-sdk-headers')
        staging_shim = work / 'staging-main'
        assert compile_shim(staging_shim, headers=headers)
        stage_cases(work, staging_shim, framework_lib, shell_lib, headers)
        arm_artifact_cases(work, headers)
        signed_cases(work, shell_lib, headers)
        make_writable(work)
    print(f'{len(failures)} failed')
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
