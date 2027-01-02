"""Finder and the two in-app record pickers should recognize exactly the same files."""

import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
DESK = ROOT / "ScopeDesk"
FORMATS = set("pxdepth pxstream pxedge pxfast pxjoint pxduo pxpassive pxinput pxmanual pxburst pxreturn".split())


PACKAGES = {"pxlive", "pxphase", "pxgroup"}


class RecordingTypes(unittest.TestCase):
    @staticmethod
    def plist():
        return plistlib.loads((DESK / "Info.plist").read_bytes())

    def test_open_paths(self):
        decoder = (DESK / "App/SD200Recording.swift").read_text()
        model = (DESK / "App/DeskModel.swift").read_text()
        formats = set(re.findall(r'case "(px\w+)":', decoder.split('switch url.pathExtension.lowercased() {', 1)[1].split('default:', 1)[0]))
        self.assertEqual(formats, FORMATS)
        def method(marker):
            return model.split(marker, 1)[1].split("\n    }", 1)[0]

        def types(marker):
            return set(re.findall(r'"(px\w+)"', method(marker)))

        self.assertEqual(types("func open(_ url: URL)"), formats)
        self.assertIn("liveFolder(url)", method("func open(_ url: URL)"))
        self.assertEqual(types("func groupFolder("), {"pxgroup"})
        self.assertEqual(types("func liveFolder("), {"pxlive"})
        phase = (DESK / "App/DeskPhaseArchive.swift").read_text()
        self.assertIn('root.pathExtension.lowercased()=="pxphase"', phase)
        for marker in ("func open(_ url: URL)", "func openAcquisitionRecordings("):
            self.assertIn("DeskPhaseArchive.folder(for:url)", method(marker))
            self.assertIn("openPhase(folder)", method(marker))
            self.assertIn("groupFolder(url)", method(marker))
            self.assertIn("openGroup(folder)", method(marker))
            self.assertIn("liveFolder(url)", method(marker))
        extensions = model.split("static let recordingExtensions=", 1)[1].splitlines()[0]
        self.assertEqual(set(re.findall(r'"(px\w+)"', extensions)), formats | PACKAGES)
        for marker in ("func choose()", "func chooseAcquisitionRecording()"):
            self.assertIn("Self.recordingExtensions", method(marker))
        self.assertIn("openAcquisitionRecordings(panel.urls)", method("func chooseAcquisitionRecording()"))
        ui = (DESK / "App/Workspace.swift").read_text()
        self.assertIn("if url.isFileURL { desk.open(url) }", ui)
        self.assertIn(".dropDestination(for:URL.self)", ui)

    def test_acquisition_menu(self):
        app = DESK / "App"
        commands = (app / "GuideView.swift").read_text()
        self.assertIn('Button(L("Open acquisition recording…"))', commands)
        self.assertRegex(commands, r'DeskOpenAcquisitionButton\(desk:desk\)\s*\.keyboardShortcut\("o",modifiers:\[\.command,\.shift\]\)')
        self.assertNotRegex(commands, r'keyboardShortcut\("o",\s*modifiers:\s*\[\.command,\s*\.option\]')
        imports = commands.split("struct DeskImportMenu:", 1)[1].split("struct DeskCommands:", 1)[0]
        self.assertIn('Label(L("Import")', imports)
        self.assertIn("DeskOpenAcquisitionButton(", imports)
        self.assertIn('L("View recordings…")', imports)
        for name in ("DeskLivePanel", "DeskLiveReference"):
            menu = (app / f"{name}.swift").read_text().split("private var recordMenu:", 1)[1].split("\n    }", 1)[0]
            self.assertIn("DeskImportMenu(", (app / f"{name}.swift").read_text())
            for moved in ("DeskOpenAcquisitionButton(", "DeskImportMenu(", 'L("View recordings…")'):
                self.assertNotIn(moved, menu, name)
        devices = (app / "DeskDevicesView.swift").read_text()
        self.assertIn("desk.choose()", devices)
        self.assertNotIn("DeskOpenAcquisitionButton", devices)
        text = "\n".join(path.read_text() for path in app.glob("*.swift"))
        for old in ("DeskLocalPair", "DeskRecordLibrary", "showingPairLibrary",
                    "Dual-card recordings", "SD200 · native DMA", "Open SD200…"):
            self.assertNotIn(old, text, old)

    def test_record_types(self):
        info = self.plist()
        legacy, records = info["CFBundleDocumentTypes"]
        self.assertEqual(set(legacy["CFBundleTypeExtensions"]), {"scope", "pxcap", "sigmf-meta"})
        self.assertEqual(records["CFBundleTypeRole"], "Viewer")
        self.assertEqual(records["LSHandlerRank"], "Alternate")
        declarations = info["UTImportedTypeDeclarations"]
        self.assertEqual(len(declarations), len(FORMATS | PACKAGES))
        ids = []
        for item in declarations:
            tags = item["UTTypeTagSpecification"]
            self.assertEqual(list(tags), ["public.filename-extension"])
            extension, = tags["public.filename-extension"]
            self.assertIn(extension, FORMATS | PACKAGES)
            self.assertEqual(item["UTTypeIdentifier"], "com.allegro.scopedesk.sd200." + extension)
            kind = "com.apple.package" if extension in PACKAGES else "public.data"
            self.assertEqual(set(item["UTTypeConformsTo"]), {kind, "public.content"})
            ids.append(item["UTTypeIdentifier"])
        self.assertEqual(len(set(ids)), len(FORMATS | PACKAGES))
        self.assertCountEqual(records["LSItemContentTypes"], ids)

    def test_only_integrated_host_exports_types(self):
        flags = "CLIENT SURVEY TOMIC FIFO RESPONSE DMA_MAP DMA_LINK DMA_WIDE DMA_STAMP"
        env = {k: v for k, v in os.environ.items() if not k.startswith("TOPAZ_")}
        env.update({"TOPAZ_" + k: "1" for k in flags.split()})
        env.update(TEAM_ID="TEST", HOST_ID="test.host", TOPAZ_CARD="AB")
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            out = base / "build"
            out.mkdir()
            for name in ("PXIeHost", "PXIeAccessCheck", "PXIeProbe", "ScopeDesk.icns"):
                (out / name).write_bytes(b"placeholder")
            for native in (False, True):
                if native:
                    env["TOPAZ_DESK"] = "1"
                    for folder in ("", "Manual/en"):
                        dest = base / "ScopeDesk" / folder
                        dest.mkdir(parents=True, exist_ok=True)
                        (dest / "README.md").write_text("test")
                    shutil.copy2(DESK / "Info.plist", base / "ScopeDesk")
                subprocess.run([sys.executable, "-B", ROOT / "bundle.py"],
                               cwd=base, env=env, check=True)
                app = out / "PXIeHost.app/Contents"
                info = plistlib.loads((app / "Info.plist").read_bytes())
                probe, = (app / "Library/SystemExtensions").glob("*.dext/Contents/Info.plist")
                extension = plistlib.loads(probe.read_bytes())
                for key in ("CFBundleDocumentTypes", "UTExportedTypeDeclarations", "SD200NativeDesk", "SD200DeskLinkVersion",
                            "SD200RAMPreview", "SD200RAMForward"):
                    self.assertNotIn(key, extension)
                    self.assertEqual(key in info, native)
                self.assertNotIn("UTImportedTypeDeclarations", info)
                if native:
                    self.assertEqual(info["CFBundleName"], "ScopeDesk")
                    self.assertEqual(info["CFBundleDisplayName"], "ScopeDesk")
                    self.assertTrue((app / "Resources" / info["CFBundleIconFile"]).is_file())
                    self.assertIs(info["SD200NativeDesk"], True)
                    self.assertEqual(info["SD200RAMPreview"], "windows-1")
                    self.assertEqual(info["SD200RAMForward"], "frames-1")
                    self.assertEqual(info["SD200DeskLinkVersion"], int(extension["CFBundleShortVersionString"].split(".")[1])+1)
                    waveform = info["UTExportedTypeDeclarations"][-1]
                    viewer = info["CFBundleDocumentTypes"][-1]
                    self.assertEqual(viewer["LSItemContentTypes"], [waveform["UTTypeIdentifier"]])
                    self.assertEqual(viewer["LSHandlerRank"], "Owner")
                    self.assertEqual(waveform["UTTypeTagSpecification"]["public.filename-extension"], ["scope"])
                    self.assertEqual(info["CFBundleDocumentTypes"][:-1], self.plist()["CFBundleDocumentTypes"][1:])
                    self.assertEqual(info["UTExportedTypeDeclarations"][:-1], self.plist()["UTImportedTypeDeclarations"])

            # The multi-record driver retains its build number across desk refreshes.
            env.update(TOPAZ_FLEET="1", TOPAZ_RECONNECT="1")
            for override in (None, "421", "422", "500"):
                if override is None:
                    env.pop("BUILD_NUMBER", None)
                else:
                    env["BUILD_NUMBER"] = override
                subprocess.run([sys.executable, "-B", ROOT / "bundle.py"],
                               cwd=base, env=env, check=True)
                desk = plistlib.loads((app / "Info.plist").read_bytes())
                driver = plistlib.loads(probe.read_bytes())
                self.assertEqual(desk["CFBundleVersion"], override or "493")
                self.assertEqual(driver["CFBundleVersion"], override or "491")
                self.assertEqual(desk["SD200DeskLinkVersion"], 309)
                self.assertEqual(desk["CFBundleShortVersionString"], driver["CFBundleShortVersionString"])

                # A host-only refresh must not imply converter support
                # on a legacy driver or clobber a local build.
                pairs = [(driver["CFBundleVersion"], desk["CFBundleVersion"], override or "493")]
                if not override:
                    pairs.extend(("491", str(n), "493") for n in (491,492))
                    pairs.append(("471", "472", "487"))
                    pairs.append(("471", "473", "487"))
                    pairs.append(("471", "474", "487"))
                    pairs.append(("471", "475", "487"))
                    pairs.append(("471", "476", "487"))
                    pairs.append(("471", "477", "487"))
                    pairs.append(("471", "478", "487"))
                    pairs.append(("471", "479", "487"))
                    pairs.append(("471", "480", "487"))
                    pairs.append(("471", "481", "487"))
                    pairs.append(("471", "482", "487"))
                    pairs.append(("471", "483", "487"))
                    pairs.append(("471", "484", "487"))
                    pairs.append(("471", "485", "487"))
                    pairs.append(("471", "486", "487"))
                    pairs.extend(("468", str(n), "470") for n in (468,469))
                    pairs.extend(("420", str(n), "434") for n in range(420, 435))
                    pairs.extend(("436", str(n), "448") for n in range(436, 449))
                    pairs.extend(("454", str(stock), "457") for stock in range(454, 458))
                    pairs.append(("454", "501", "501"))
                    pairs.extend([("466", "466", "467"), ("466", "467", "467")])
                    pairs.extend([("458", "458", "465"), ("458", "459", "465"), ("458", "460", "465"), ("458", "501", "501")])
                    pairs.extend([("420", "435", "435"), ("435", "501", "501"), ("449", "449", "449"), ("450", "501", "501")])
                for probe_version, old, expected in pairs:
                    driver["CFBundleVersion"] = probe_version
                    probe.write_bytes(plistlib.dumps(driver))
                    prior = probe.read_bytes()
                    desk["CFBundleVersion"] = old
                    (app / "Info.plist").write_bytes(plistlib.dumps(desk))
                    subprocess.run([sys.executable, "-B", "-c",
                                    "import sys, pathlib; sys.path.insert(0, sys.argv[1]); "
                                    "import bundle; bundle.refresh_desk(pathlib.Path(sys.argv[2]))",
                                    str(ROOT), str(app.parent)], cwd=base, env=env, check=True)
                    updated = plistlib.loads((app / "Info.plist").read_bytes())
                    self.assertEqual(updated["CFBundleVersion"], expected)
                    self.assertEqual(prior, probe.read_bytes())


if __name__ == "__main__":
    unittest.main()
