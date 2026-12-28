#!/usr/bin/env python3
"""Validate an unsigned M3U8Grab IPA without requiring Apple tooling."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import struct
import zipfile


ARM64 = 0x0100000C


def contains_arm64(data: bytes) -> bool:
    if len(data) < 28:
        return False
    magic = data[:4]
    if magic == b"\xcf\xfa\xed\xfe":
        cpu_type = struct.unpack_from("<I", data, 4)[0]
        return cpu_type == ARM64
    if magic == b"\xca\xfe\xba\xbe":
        count = struct.unpack_from(">I", data, 4)[0]
        if count > 32 or len(data) < 8 + count * 20:
            return False
        return any(
            struct.unpack_from(">I", data, 8 + index * 20)[0] == ARM64
            for index in range(count)
        )
    return False


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--sha256-file", type=Path)
    parser.add_argument("--expected-version")
    parser.add_argument("--expected-build")
    parser.add_argument("--require-live-activity", action="store_true")
    parser.add_argument("--require-ffmpeg", action="store_true")
    args = parser.parse_args()

    ipa = args.ipa.resolve()
    digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
    if args.sha256_file:
        recorded = args.sha256_file.read_text(encoding="utf-8").split()[0].lower()
        assert recorded == digest, (recorded, digest)

    with zipfile.ZipFile(ipa) as archive:
        names = archive.namelist()
        assert archive.testzip() is None, "Corrupt ZIP member"
        for name in names:
            path = PurePosixPath(name)
            assert not path.is_absolute() and ".." not in path.parts, name

        apps = sorted({PurePosixPath(name).parts[1] for name in names
                       if len(PurePosixPath(name).parts) > 2
                       and PurePosixPath(name).parts[0] == "Payload"
                       and PurePosixPath(name).parts[1].endswith(".app")})
        assert len(apps) == 1, apps
        app_root = f"Payload/{apps[0]}/"

        def read(relative: str) -> bytes:
            return archive.read(app_root + relative)

        app_info = plistlib.loads(read("Info.plist"))
        version = app_info["CFBundleShortVersionString"]
        build = str(app_info["CFBundleVersion"])
        if args.expected_version:
            assert version == args.expected_version, (version, args.expected_version)
        if args.expected_build:
            assert build == args.expected_build, (build, args.expected_build)
        if args.require_live_activity:
            assert app_info.get("NSSupportsLiveActivities") is True

        executable = app_info["CFBundleExecutable"]
        assert contains_arm64(read(executable)), "Main executable is not arm64 Mach-O"

        if args.require_ffmpeg:
            frameworks = set()
            for name in names:
                prefix = app_root + "Frameworks/"
                if name.startswith(prefix) and ".framework/Info.plist" in name:
                    frameworks.add(name[len(prefix):].split("/", 1)[0])
            required = {"ffmpegkit.framework", "libavformat.framework", "libavcodec.framework"}
            missing = required - frameworks
            assert not missing, f"Missing embedded ffmpeg frameworks: {missing} (present: {sorted(frameworks)})"
            for fw in sorted(required):
                fw_dir = app_root + f"Frameworks/{fw}/"
                fw_name = fw[:-len(".framework")]
                info = plistlib.loads(archive.read(fw_dir + "Info.plist"))
                binary_name = info.get("CFBundleExecutable", fw_name)
                assert contains_arm64(archive.read(fw_dir + binary_name)), f"{fw} binary is not arm64"
            print(f"PASS: embedded ffmpeg frameworks present and arm64 ({len(frameworks)} total)")

        extensions = {}
        extension_infos = [name for name in names
                           if name.startswith(app_root + "PlugIns/")
                           and name.endswith(".appex/Info.plist")]
        for info_name in extension_infos:
            info = plistlib.loads(archive.read(info_name))
            point = info.get("NSExtension", {}).get("NSExtensionPointIdentifier")
            assert info["CFBundleShortVersionString"] == version, info_name
            assert str(info["CFBundleVersion"]) == build, info_name
            assert contains_arm64(archive.read(str(PurePosixPath(info_name).parent / info["CFBundleExecutable"]))), info_name
            extensions.setdefault(point, []).append((info_name, info))

        safari = extensions.get("com.apple.Safari.web-extension", [])
        assert len(safari) == 1, list(extensions)
        safari_root = str(PurePosixPath(safari[0][0]).parent)
        manifest = json.loads(archive.read(safari_root + "/manifest.json"))
        assert manifest["version"] == version

        if args.require_live_activity:
            widgets = extensions.get("com.apple.widgetkit-extension", [])
            assert len(widgets) == 1, list(extensions)

        print(f"PASS: {apps[0]} {version} ({build}); arm64 app + {len(extension_infos)} extensions")
        print(f"PASS: Safari manifest {manifest['version']}; extensions: {', '.join(str(key) for key in extensions)}")
        print(f"SHA256: {digest}")


if __name__ == "__main__":
    main()
