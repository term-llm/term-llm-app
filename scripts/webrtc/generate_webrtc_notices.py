#!/usr/bin/env python3
"""Regenerate Licenses/WebRTC-THIRD-PARTY-LICENSES.txt from a WebRTC checkout.

The stasel/WebRTC binary only carries WebRTC's own LICENSE. The components
statically linked into it are found the way upstream's
tools_webrtc/libs/generate_licenses.py does for its own prebuilt frameworks:
``gn desc --all`` on the shipped framework target, configured with the release's
build arguments (stasel/WebRTC scripts/build.sh at the pinned package revision).
That generator's library → license-file mapping is reused unchanged; the texts
are written verbatim (upstream HTML-escapes them for its Markdown output).

Needs a gclient checkout of webrtc_ios at COMMIT with depot_tools on PATH:

  python3 scripts/webrtc/generate_webrtc_notices.py ~/Source/webrtc-m155/src

then update the component's sha256 in Licenses/SOURCES.json (printed), run
``python3 scripts/check-license-notices.py --write`` and review the diff.
"""

import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / "Licenses/WebRTC-THIRD-PARTY-LICENSES.txt"
COMMIT = "5bd86a2f17a35dfc986b87d058f511e45805bd1d"  # M155, branch-heads/8059
# stasel/WebRTC 44f3678 scripts/build.sh COMMON_GN_ARGS (is_debug=false).
COMMON_ARGS = ('is_debug=false rtc_libvpx_build_vp9=true is_component_build=false rtc_include_tests=false '
               'rtc_enable_objc_symbol_export=true enable_stripping=true enable_dsyms=true use_lld=true '
               'rtc_ios_use_opengl_rendering=true rtc_system_openh264=true rtc_use_h265=true')
# Only slices that ship: the iOS device slice and the universal macOS slice.
PRODUCTS = {
    "term-llm for iOS": ("//sdk:framework_objc", {
        "ios-arm64-device": 'target_cpu="arm64" target_os="ios" target_environment="device" '
                            'ios_deployment_target="12.0" ios_enable_code_signing=false',
    }),
    "term-llm for macOS": ("//sdk:mac_framework_objc", {
        "macos-arm64": 'target_cpu="arm64" target_os="mac"',
        "macos-x64": 'target_cpu="x64" target_os="mac"',
    }),
}
# WebRTC's own LICENSE is already shipped as Licenses/WebRTC-LICENSE.txt.
ALREADY_SHIPPED = {"webrtc"}
SEPARATOR = "-" * 80
PREAMBLE = """\
Components statically linked into the WebRTC framework (M155) that term-llm
embeds. The list is what WebRTC's tools_webrtc/libs/generate_licenses.py
derives from `gn desc --all` on each shipped framework target, built with the
release's arguments; each text below is that generator's license file, verbatim.
Regenerate with scripts/webrtc/generate_webrtc_notices.py."""


def configure(src, out_dir, args):
    subprocess.run(["gn", "gen", str(out_dir), f"--args={COMMON_ARGS} {args}"],
                   cwd=src, check=True, stdout=subprocess.DEVNULL)


def inventory(src):
    """{library: {"files": [...], "products": [...]}} from the shipped targets."""
    sys.path.insert(0, str(src / "tools_webrtc/libs"))
    import generate_licenses as upstream  # the pinned checkout's own generator
    builder = upstream.LicenseBuilder([], [])
    libraries = {}
    for product, (target, slices) in PRODUCTS.items():
        found = set()
        for name, args in slices.items():
            out_dir = src / "out/term-llm-notices" / name
            configure(src, out_dir, args)
            found |= builder._get_third_party_libraries(str(out_dir), target)
        missing = found - set(builder.common_licenses_dict)
        if missing:
            raise SystemExit(f"generate_licenses.py has no license mapping for {sorted(missing)}")
        for library in found - ALREADY_SHIPPED:
            files = builder.common_licenses_dict[library]
            if files:  # empty mapping = upstream's compile-time-only dependency
                entry = libraries.setdefault(library, {"files": files, "products": []})
                entry["products"].append(product)
    return libraries


def render(src, libraries):
    blocks = [PREAMBLE]
    for library in sorted(libraries, key=str.lower):
        entry = libraries[library]
        header = [SEPARATOR, library, "Included in: " + ", ".join(entry["products"]),
                  "Text: " + ", ".join(entry["files"]), SEPARATOR]
        texts = [(src / path).read_text(encoding="utf-8").rstrip("\n") for path in entry["files"]]
        blocks.append("\n".join(header) + "\n" + "\n\n".join(texts))
    return "\n\n".join(blocks) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("src", type=Path, help="WebRTC checkout (the gclient src/ directory)")
    arguments = parser.parse_args(argv)
    src = arguments.src.resolve()
    head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=src, capture_output=True, text=True,
                          check=True).stdout.strip()
    if head != COMMIT:
        raise SystemExit(f"{src} is at {head}, expected {COMMIT}")
    libraries = inventory(src)
    OUTPUT.write_text(render(src, libraries), encoding="utf-8")
    print(json.dumps({name: entry["products"] for name, entry in sorted(libraries.items())}, indent=1))
    print(f"wrote {OUTPUT.relative_to(ROOT)} sha256 {hashlib.sha256(OUTPUT.read_bytes()).hexdigest()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
