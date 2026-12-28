"""Offline. No scan, firmware, signed application, running driver or Xcode installation."""
import datetime
import hashlib
import json
import plistlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import binding
import project
import verify


class BindingChecks(unittest.TestCase):
    guid = bytes(range(1, 9))
    item = dict(version=1, port2=256, port3=512, port4=768, tunnelSHA256=hashlib.sha256(guid).hexdigest())
    mac = binding.headers(10, 11, 1280, 1536, guid)
    ipad = binding.headers(10, 11, 256, 512, guid)

    def test_mac_to_ipad(self):
        self.assertEqual(binding.survey(json.dumps(self.item)), self.item)
        self.assertEqual(binding.validate(self.item, *self.mac, ipad=False), self.ipad)
        self.assertEqual(binding.validate(self.item, *self.ipad, ipad=True), self.ipad)
        with self.assertRaises(ValueError):
            binding.validate(self.item, *self.mac, ipad=True)
        with self.assertRaises(ValueError):
            binding.validate(dict(self.item, tunnelSHA256='0' * 64), *self.mac, ipad=False)

    def test_ports(self):
        for update in [dict(port2=0), dict(port2=-256), dict(port2=0x10000), dict(port3=0x209),
                       dict(port4=512), dict(port3=256), dict(port3=True), dict(port2=256.0),
                       dict(version=True), dict(version=2), dict(extra=0), dict(tunnelSHA256='0')]:
            with self.subTest(update=update), self.assertRaises(ValueError):
                binding.survey(json.dumps(dict(self.item, **update)))
        with self.assertRaises(ValueError):
            binding.survey('{"port2":256,' + json.dumps(self.item)[1:])

    def test_header_identity(self):
        target, pins = self.ipad
        for changes in [(target.replace(b'0xaULL', b'0xbULL'), pins),
                        (target.replace(project.TEAM.encode(), b'OTHER00000'), pins),
                        (target, pins + b'#define ANOTHER 1\n'),
                        (target, pins.replace(b'512u', b'256u')),
                        (target.replace(b'PXIE_ALLOW_A 1', b'PXIE_ALLOW_A 0'), pins)]:
            with self.assertRaises(ValueError):
                binding.validate(self.item, *changes, ipad=True)
        for values in [(0, 11, 256, 512, self.guid), (10, 10, 256, 512, self.guid),
                       (10, 11, 256, 512, bytes(8)), (10, 11, 256, 512, self.guid[:7])]:
            with self.assertRaises(ValueError):
                binding.headers(*values)

    def test_missing_or_altered_firmware(self):
        with tempfile.TemporaryDirectory() as temp:
            private = Path(temp)
            with self.assertRaises(ValueError):
                binding.check(private)
            for name, blob in zip(['iPad.json', 'TopazTarget.h', 'TopazChassis.h', 'topaz.cfg'],
                                  [json.dumps(self.item).encode(), *self.ipad, b'wrong']):
                (private / name).write_bytes(blob)
                (private / name).chmod(0o600)
            with self.assertRaisesRegex(ValueError, 'original'):
                binding.check(private)
            (private / 'iPad.json').chmod(0o644)
            with self.assertRaisesRegex(ValueError, 'non-private'):
                binding.check(private)

    def test_driver_profiles(self):
        for mode in ('simulator', 'device', 'capture'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temp:
                out = Path(temp)
                project.resources(out, mode)
                def read(name):
                    return plistlib.loads((out / name).read_bytes())
                self.assertEqual(read('Info.plist')['SD200AcquisitionDriver'], mode == 'capture')
                self.assertEqual(read('App.entitlements'), {project.CLIENT_RIGHT: True})
                self.assertEqual(read('Probe.entitlements'), {'com.apple.developer.driverkit': True,
                                                           project.PCI_RIGHT: [project.CLIENT_MATCH]})
                probe = read('Probe.plist')['IOKitPersonalities']['PXIeProbe']
                self.assertEqual(probe['IOPCISecondaryMatch'], '0x76d01093')
                self.assertEqual('PXIeClientProperties' in probe, mode == 'capture')
                if mode == 'capture':
                    self.assertEqual(probe['PXIeHostApplicationIdentifier'], project.TEAM + '.' + project.HOST)
                    self.assertEqual(probe['PXIeClientProperties']['IOServiceDEXTEntitlements'],
                                     [['application-identifier', 'com.apple.developer.team-identifier', project.CLIENT_RIGHT]])

    def test_signed_rights(self):
        app = {'com.apple.developer.team-identifier': project.TEAM,
               'application-identifier': project.TEAM + '.' + project.HOST, project.CLIENT_RIGHT: True}
        driver = {'com.apple.developer.team-identifier': project.TEAM,
                  'com.apple.application-identifier': project.TEAM + '.' + project.DRIVER,
                  'com.apple.developer.driverkit': True, project.PCI_RIGHT: [project.CLIENT_MATCH]}
        verify.signing(app, driver)
        for key, value in [('com.apple.developer.team-identifier', 'OTHER00000'),
                           ('application-identifier', project.HOST), (project.CLIENT_RIGHT, False),
                           ('com.apple.developer.system-extension.install', True)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                verify.signing({**app, key:value}, driver)
        for key, value in [('com.apple.developer.driverkit.allow-third-party-userclients', True),
                           ('com.apple.developer.driverkit.allow-any-userclient-access', True),
                           ('com.apple.developer.driverkit', False), (project.PCI_RIGHT, [{}])]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                verify.signing(app, {**driver, key:value})

    def test_no_capture_project_without_private_inputs(self):
        with tempfile.TemporaryDirectory() as temp, self.assertRaisesRegex(ValueError, 'binding.py prepare'):
            project.project(Path(temp), 'capture', ['ScopeDesk/iPad/Main.swift'], [])

    def test_mini_project_is_playback_only(self):
        for mode in ('mini', 'mini-simulator'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temp:
                out = Path(temp)
                project.resources(out, mode)
                info = plistlib.loads((out/'Info.plist').read_bytes())
                self.assertTrue(info['SD200PlaybackOnly'])
                self.assertFalse(info['SD200NativeDesk'] or info['SD200AcquisitionDriver'])
                self.assertFalse(any(out.glob('*.entitlements')))
                self.assertFalse((out/'Probe.plist').exists())
                project.project(out,mode,['ScopeDesk/iPad/Main.swift'],[])
                contents = plistlib.loads((out/'ScopeDesk.xcodeproj/project.pbxproj').read_bytes())
                objects = contents['objects']
                targets = {o['name']:o for o in objects.values() if o['isa']=='PBXNativeTarget'}
                self.assertEqual(set(targets), {'ScopeDesk'} if mode=='mini' else {'ScopeDesk','PadUITests'})
                for name in ('IOKit', 'PXIeProbe', 'CODE_SIGN_ENTITLEMENTS', 'PXIE_NATIVE_DESK', 'topaz.cfg'):
                    self.assertNotIn(name,str(contents))
                for value in objects.values():
                    settings=value.get('buildSettings',{})
                    if settings.get('PRODUCT_BUNDLE_IDENTIFIER')==project.HOST:
                        self.assertIn('PXIE_PAD_MINI',settings['SWIFT_ACTIVE_COMPILATION_CONDITIONS'].split())
                        self.assertEqual(settings['SDKROOT'],'iphoneos' if mode=='mini' else 'iphonesimulator')
                with self.assertRaises(ValueError):
                    project.project(out,mode,['Host/TopazClient.swift'],[])
                with self.assertRaises(ValueError):
                    project.project(out,mode,['ScopeDesk/iPad/Main.swift'],['PXIE_NATIVE_DESK'])

    def test_editable_ipad_settings(self):
        settings = project.ROOT/'ScopeDesk/iPad/Settings.bundle'
        root = plistlib.loads((settings/'Root.plist').read_bytes())
        preferences = {item['Key']:item for item in root['PreferenceSpecifiers'] if 'Key' in item}
        expected = {'ScopeDesk.interfaceLanguage':['system', 'en', 'zh-Hans'],
                    'ScopeDesk.triggerUnit':['≈ mV', '≈ V', '%FS', 'FS']}
        self.assertEqual(set(preferences), set(expected))
        for key, values in expected.items():
            item = preferences[key]
            self.assertEqual(item['Type'], 'PSMultiValueSpecifier')
            self.assertEqual(item['Values'], values)
            self.assertEqual(item['DefaultValue'], values[0])
            self.assertEqual(len(item['Titles']), len(values))
        for lang in ('en', 'zh-Hans'):
            strings = (settings/(lang+'.lproj')/(root['StringsTable']+'.strings')).read_text()
            for item in root['PreferenceSpecifiers']:
                for title in [item['Title'], *item.get('Titles', [])]:
                    self.assertIn(f'"{title}" = ', strings)

    def test_mini_development_signing(self):
        rights={'application-identifier':project.TEAM+'.'+project.HOST,
                'com.apple.developer.team-identifier':project.TEAM,'get-task-allow':True}
        profile=dict(TeamIdentifier=[project.TEAM],Entitlements=rights,Platform=['iOS'],
                     ProvisionedDevices=['test'],DeveloperCertificates=[b'test'],
                     ExpirationDate=datetime.datetime(2100,1,1))
        verify.mini_signing(rights,profile,b'test')
        for key in (project.CLIENT_RIGHT,project.PCI_RIGHT,'com.apple.developer.driverkit',
                    'com.apple.developer.system-extension.install'):
            with self.assertRaises(ValueError):
                verify.mini_signing({**rights,key:True},profile,b'test')
        for change in (dict(TeamIdentifier=['OTHER']),dict(ProvisionedDevices=[]),dict(Platform=['macOS']),
                       dict(ExpirationDate=datetime.datetime(2001,1,1)),dict(DeveloperCertificates=[b'other'])):
            with self.assertRaises(ValueError):
                verify.mini_signing(rights,{**profile,**change},b'test')

    @unittest.skipUnless(sys.platform == 'darwin', 'The Xcode build phase uses BSD stat')
    def test_xcode_input_manifest(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            private = path / 'two words'
            private.write_text('test input')
            names, script = project.input_manifest(path, [private.name])
            self.assertEqual(names, ['$(SRCROOT)/private/two words'])
            def run():
                return subprocess.run(['/bin/sh', '-c', script], capture_output=True, text=True,
                                      env={'SCRIPT_INPUT_FILE_0': str(private)})
            for mode in (0o400, 0o600):
                private.chmod(mode)
                self.assertEqual(run().returncode, 0)
            private.chmod(0o644)
            self.assertIn('permissions', run().stderr)
            private.chmod(0o600)
            private.write_text('changed')
            self.assertIn('inputs changed', run().stderr)
            private.rename(path / 'backup')
            self.assertIn('regular files', run().stderr)
            private.symlink_to(path / 'backup')
            self.assertIn('regular files', run().stderr)

    def test_target_separation(self):
        for mode in ('device', 'simulator'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temp:
                out = Path(temp)
                project.project(out, mode, ['ScopeDesk/iPad/Main.swift'], ['PXIE_NATIVE_DESK'])
                contents = plistlib.loads((out / 'ScopeDesk.xcodeproj/project.pbxproj').read_bytes())
                objects = contents['objects']
                targets = {o['name']: o for o in objects.values() if o['isa'] == 'PBXNativeTarget'}
                self.assertEqual(set(targets), {'ScopeDesk', 'PXIeProbe' if mode=='device' else 'PadUITests'})
                configs = objects[targets['ScopeDesk']['buildConfigurationList']]['buildConfigurations']
                for config in configs:
                    settings = objects[config]['buildSettings']
                    self.assertEqual(settings['TARGETED_DEVICE_FAMILY'], '2')
                    self.assertEqual(settings['SUPPORTED_PLATFORMS'], 'iphoneos' if mode == 'device' else 'iphonesimulator')
                    self.assertEqual(settings['SDKROOT'], settings['SUPPORTED_PLATFORMS'])
                    self.assertIn('PXIE_PAD_' + mode.upper(), settings['SWIFT_ACTIVE_COMPILATION_CONDITIONS'].split())
                    self.assertEqual('CODE_SIGN_ENTITLEMENTS' in settings, mode=='device')
                self.assertNotIn('topaz.cfg', str(contents))
                self.assertNotIn('PXIeClient.cpp', str(contents))

if __name__ == '__main__':
    unittest.main()
