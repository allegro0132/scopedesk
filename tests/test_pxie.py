import unittest
from pxie import pci_devices, thunderbolt
from bundle import MATCH


def card(subid, entry=1, code=0x118000):
    return f'''+-o pci1093,c4c4@0  <class IOPCIDevice, id 0x{entry:x}, registered>
    "vendor-id" = <93100000>
    "device-id" = <c4c40000>
    "subsystem-vendor-id" = <93100000>
    "subsystem-id" = <{subid.to_bytes(4, 'little').hex()}>
    "class-code" = <{code.to_bytes(4, 'little').hex()}>
    "IOPCITunnelled" = Yes
'''


class Inventory(unittest.TestCase):
    def test_dual(self):
        cards = pci_devices(card(0x76d0) + card(0x76d0, 2))
        self.assertEqual([c['registry_id'] for c in cards], ['0x1', '0x2'])
        self.assertEqual([c['pxie5160_channels'] for c in cards], [2, 2])

    def test_matches(self):
        for sub in MATCH['IOPCISecondaryMatch'].split():
            c = pci_devices(card(int(sub, 16) >> 16))[0]
            self.assertEqual(c['pxie5160_channels'], 2 if sub == '0x76d01093' else 4)
            self.assertEqual(c['pci'], '1093:c4c4')

    def test_reject(self):
        for raw in (card(0x76cc), card(0x76d1, code=0x060400),
                    card(0x76d0).replace('c4c40000', '86570000'),
                    card(0x76d0).replace('93100000', '86800000')):
            self.assertIsNone(pci_devices(raw)[0]['pxie5160_channels'])

    def test_daisy_chain(self):
        self.assertEqual(list(thunderbolt([{'_items': [
            {'_name': 'dock', '_items': [{'device_name_key': 'NI'}]}]}])), ['dock', 'NI'])


class Chassis(unittest.TestCase):
    def setUp(self):
        from pxie import check
        self.check = check

        def endpoint(bus):
            return card(0x76d0, bus) + f'''
    "IOPCITunnelRootDeviceVendorID" = <39000000>
    "IOPCITunnelRootDeviceModelID" = <05760000>
    "IOPCIResourced" = Yes
    "pcidebug" = "{bus}:0:0"
    "IODeviceMemory" = (({{"address"=1234,"length"=262144}}))
  +-o PXIeProbe  <class IOUserService, id 0x123, registered, matched, active, busy 0>
      "IOUserClass" = "PXIeProbe"
      "PXIeChannels" = 2
      "PXIeBDF" = {bus << 8}
      "PXIeBAR0Bytes" = 262144
      "device-id" = <ffffffff>
'''
        controller = (endpoint(5).split('  +-o')[0].replace('c4c40000', '7e720000')
                      .replace('d0760000', '05760000').replace('00801100', '0000ff00'))
        self.data = dict(thunderbolt=['PXIe-8379', 'dock'],
                         pci=pci_devices(endpoint(6) + endpoint(7) + controller))

    def test_complete(self):
        result = self.check(self.data)
        self.assertTrue(result['probe_ok'])
        self.assertEqual(result['channels'], 4)
        self.assertFalse(result['acquisition_supported'])

    def test_wrong_controller(self):
        self.data['pci'][0]['via_8379'] = False
        self.assertFalse(self.check(self.data)['enumeration_ok'])

    def test_duplicate(self):
        self.data['pci'][1]['registry_id'] = '0x6'
        self.assertFalse(self.check(self.data)['enumeration_ok'])

    def test_missing_resources(self):
        self.data['pci'][0]['resourced'] = False
        self.assertFalse(self.check(self.data)['enumeration_ok'])

    def test_partial_probe(self):
        for probe in (None, self.data['pci'][1]['probe']):
            self.data['pci'][0]['probe'] = probe
            result = self.check(self.data)
            self.assertTrue(result['enumeration_ok'])
            self.assertFalse(result['probe_ok'])


class Signing(unittest.TestCase):
    def test_package_for_driverkit_user(self):
        import os
        from pathlib import Path
        import stat
        import tempfile
        from sign import normalize_package
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            app = base / 'PXIeHost.app'
            dext = app / 'Contents/Library/SystemExtensions/test.team.probe.dext'
            targets = [app / 'Contents/MacOS/PXIeHost', dext / 'Contents/MacOS/PXIeProbe',
                       app / 'Contents/Helpers/PXIeAccessCheck']
            data = [app / 'Contents/Info.plist', dext / 'Contents/embedded.provisionprofile',
                    dext / 'Contents/_CodeSignature/CodeResources']
            old = os.umask(0o077)
            try:
                for f in targets + data:
                    f.parent.mkdir(parents=True, exist_ok=True)
                    f.write_bytes(b'fixture')
                for f in targets:
                    f.chmod(0o700)
                outside = base / 'private'
                outside.write_bytes(b'unchanged')
                link = app / 'indirect'
                for create in (lambda: link.symlink_to(outside), lambda: os.link(outside, link)):
                    create()
                    with self.assertRaises(ValueError):
                        normalize_package(app, dext)
                    link.unlink()
                normalize_package(app, dext)
                normalize_package(app, dext)
                self.assertEqual(os.umask(0o077), 0o077)
            finally:
                os.umask(old)
            for item in (app, *app.rglob('*')):
                self.assertEqual(stat.S_IMODE(item.stat().st_mode),
                                 0o755 if item in targets or item.is_dir() else 0o644)
                if item.is_file():
                    self.assertEqual(item.read_bytes(), b'fixture')
            self.assertEqual(stat.S_IMODE(base.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(outside.stat().st_mode), 0o600)

    def test_profile(self):
        import datetime
        from sign import signing_values
        key = 'com.apple.developer.driverkit.transport.pci'
        profile = dict(ExpirationDate=datetime.datetime(2099, 1, 1),
                       ApplicationIdentifierPrefix=['TEST'],
                       Entitlements={'com.apple.application-identifier': 'TEST.local.probe',
                                     'com.apple.developer.team-identifier': 'TEST', key: [MATCH]})
        self.assertEqual(signing_values(profile, 'local.probe', {key: [MATCH]})[key], [MATCH])
        with self.assertRaises(ValueError):
            signing_values(profile, 'local.other', {key: [MATCH]})
        with self.assertRaises(ValueError):
            signing_values(profile, 'local.probe', {'com.apple.developer.driverkit': True})
        profile['Entitlements'][key] = [{'IOPCIPrimaryMatch': '0xFFFFFFFF&0x00000000'}]
        with self.assertRaises(ValueError):
            signing_values(profile, 'local.probe', {key: [MATCH]})
        profile['ProvisionedDevices'] = ['TEST']
        self.assertEqual(signing_values(profile, 'local.probe', {key: [MATCH]})[key],
                         profile['Entitlements'][key])
        profile['Entitlements'][key] = [{'IOPCIPrimaryMatch': '0xFFFFFFFF&0xFFFFFFFF'}]
        with self.assertRaises(ValueError):
            signing_values(profile, 'local.probe', {key: [MATCH]})


class Dual5160(unittest.TestCase):
    @staticmethod
    def bridge(secondary, port, switch=4):
        return f'''+-o pci-bridge@{port}  <class IOPCIDevice, id 0x{1000 + port:x}, registered>
    "vendor-id" = <b5100000>
    "device-id" = <32860000>
    "class-code" = <00040600>
    "IOPCITunnelled" = Yes
    "pcidebug" = "{switch}:{port}:0({secondary}:{secondary})"
    "IOPCIExpressLinkCapabilities" = {port << 24 | 0x41}
'''

    @staticmethod
    def endpoint(bus, with_probe=True):
        device = card(0x76d0 if with_probe else 0x7605, 0x100000000 + bus,
                      0x118000 if with_probe else 0xff0000) + f'''
    "IOPCITunnelRootDeviceVendorID" = <39000000>
    "IOPCITunnelRootDeviceModelID" = <05760000>
    "IOPCIResourced" = Yes
    "pcidebug" = "{bus}:0:0"
    "revision-id" = <00000000>
    "IOPCIExpressLinkStatus" = 4161
    "IODeviceMemory" = (({{"address"=1234,"length"=262144}}))
'''
        if not with_probe:
            return device.replace('c4c40000', '7e720000')
        fields = dict(BDF=bus << 8, Channels=2, BAR0Bytes=262144, BAR0Type=0,
                      Revision=0, Subsystem=0x76d01093, ChipSignature=0xc0107ad0,
                      PCICommand=0, DeviceControl=10271, LinkStatus=4161, IDStatus=1,
                      ChipSubsystem=0x76d01093, ProbeVersion=3, CoreDescriptor=0x50489030,
                      IOPortDescriptor=0x02090004, DMABase=0x2000)
        return device + '''  +-o PXIeProbe  <class IOUserService, id 0x123, registered, matched, active, busy 0>
      "IOUserClass" = "PXIeProbe"
''' + ''.join(f'      "PXIe{k}" = {v}\n' for k, v in fields.items())

    def setUp(self):
        self.raw = (self.endpoint(6) + self.endpoint(7) + self.endpoint(5, False)
                    + self.bridge(7, 2) + self.bridge(6, 3) + self.bridge(5, 4))

    def report(self, raw=None, **probe):
        import pxie
        devices = pci_devices(raw or self.raw)
        if probe:
            devices[0]['probe'].update(probe)
        return pxie.check(dict(thunderbolt=['PXIe-8379'], pci=devices))

    def test_port_order(self):
        import pxie
        for a, b in ((7, 6), (10, 11), (111, 5)):
            raw = (self.endpoint(b) + self.endpoint(4, False) + self.endpoint(a)
                   + self.bridge(a, 2) + self.bridge(b, 3) + self.bridge(4, 4))
            result = self.report(raw)
            self.assertTrue(result['capabilities_ok'])
            self.assertEqual(pxie.identification_ids(result), [hex(2**32 + x) for x in (a, b)])
            self.assertEqual(result['channel_map']['A0'], dict(port=2, bdf=f'{a}:0:0', channel=0))
            self.assertEqual(result['channel_map']['B1'], dict(port=3, bdf=f'{b}:0:0', channel=1))
            self.assertFalse(result['acquisition_supported'])

    def test_no_guess(self):
        from pxie import identification_ids
        for raw in (self.raw + self.bridge(7, 8), self.raw.replace('4:2:0', '8:2:0'),
                    self.raw.replace(self.bridge(6, 3), self.bridge(6, 2)),
                    self.raw.replace(self.bridge(6, 3), '')):
            result = self.report(raw)
            self.assertFalse(result['routing_ok'])
            self.assertEqual(result['channel_map'], {})
            with self.assertRaises(ValueError):
                identification_ids(result)

    def test_stale_or_duplicate_service(self):
        duplicate = self.raw.replace(self.endpoint(6), self.endpoint(6) + '  +-o ' +
                                     self.endpoint(6).split('  +-o ')[1])
        for raw in (duplicate, self.raw.replace('matched, active,', 'matched, inactive,'),
                    self.raw.replace('"PXIePCICommand"', '"Unused"'),
                    self.raw.replace('"PXIeProbeVersion"', '"Unused"')):
            self.assertFalse(self.report(raw)['probe_ok'])

    def test_chassis_binding(self):
        import pxie
        report = self.report()
        for card in report['cards']:
            slot = card['port']
            card['probe']['ChassisPort'] = slot
            self.assertTrue(pxie.probe_matches(card))
            for wrong in (0, 5-slot, 4):
                card['probe']['ChassisPort'] = wrong
                self.assertFalse(pxie.probe_matches(card))

    def test_bad_probe(self):
        for field, value in dict(Subsystem=0x76d11093, Revision=1, BDF=0, LinkStatus=0x1042,
                                 BAR0Type=1, DeviceControl=0xffff, PCICommand=0xffff,
                                 IDStatus=8, ProbeVersion=0xffffffff).items():
            self.assertFalse(self.report(**{field: value})['probe_ok'], field)
        self.assertFalse(self.report(LinkStatus=0x1841)['probe_ok'])

    def test_probe_protocol_boundary(self):
        # More versions are added as the native protocol evolves.
        current = 291
        self.assertTrue(self.report(ProbeVersion=current)['probe_ok'])
        for invalid in (0, 1, current + 1):
            self.assertFalse(self.report(ProbeVersion=invalid)['probe_ok'])

    def test_no_identity(self):
        for field, value in dict(ChipSubsystem=0x76d11093, ChipSignature=0, PCICommand=4,
                                 IDStatus=2, BAR0Type=4).items():
            result = self.report(**{field: value})
            self.assertTrue(result['probe_ok'])
            self.assertFalse(result['identity_ok'])
            self.assertFalse(result['capabilities_ok'])

    def test_caps(self):
        caps = self.report()['cards'][0]['transport']
        self.assertEqual(caps, dict(address_bits=64, dma_channels=16, channel_stride=256,
                                    register_offset=0x2000, max_link_bytes=512,
                                    io_max_payload_bytes=512, configured_payload_bytes=128,
                                    configured_read_request_bytes=512, descriptors_per_link=31))
        for field, value in [('DMABase', 0x2002), ('DMABase', 0x3f100),
                             ('CoreDescriptor', 0xffffffff), ('CoreDescriptor', 0x50f89030),
                             ('CoreDescriptor', 0x5048a030), ('IOPortDescriptor', 1),
                             ('DeviceControl', 0x6000), ('DeviceControl', 0x60), ('ProbeVersion', 2)]:
            self.assertFalse(self.report(**{field: value})['capabilities_ok'], field)

    def test_refuse_non_target(self):
        from pxie import identification_ids
        for raw in (self.raw.replace('d0760000', 'd1760000', 1),
                    self.raw.replace('<00000000>', '<01000000>', 1),
                    self.raw.replace('= 4161', '= 4129', 1),
                    self.raw.replace('0x100000006', '0x0')):
            with self.assertRaises(ValueError):
                identification_ids(self.report(raw))

    def test_single_target_loader(self):
        from copy import deepcopy
        from pxie import fpga_matches
        from tools.prepare_topaz import validate_target
        report = self.report()
        a, b = report['cards']
        for device in (a, b):
            device['probe'].update(ProbeVersion=5, ConfigStatus=1, FPGAProbe=1, FPGASignature=0)
        self.assertEqual(validate_target(report, 'A')[1], [0x700, 0x600])
        self.assertEqual(validate_target(report, 'AB')[1], [0x700, 0x600])
        for name in ('BA', '', 'a', None):
            with self.assertRaises(ValueError):
                validate_target(report, name)
        a['probe'].update(TopazStage=8, ConfigStatus=0x20, FPGAProbe=2, FPGASignature=0x4f68696f,
                          TopazRestored=1, TopazFailure=0, TopazWords=1481666, TopazDrains=185209,
                          Info14=0, Info18=0)
        self.assertTrue(fpga_matches(a))
        self.assertFalse(fpga_matches(b))
        with self.assertRaises(ValueError):
            validate_target(report, 'A')
        self.assertEqual(validate_target(report, 'B')[1], [0x700, 0x600])
        for index, changes in enumerate((
            dict(ConfigStatus=0xffffffff, FPGASignature=0, FPGAProbe=1, PCICommand=2),
            dict(ConfigStatus=4, FPGASignature=0x4f68696f, FPGAProbe=2, TopazStage=0, PCICommand=4)
        )):
            for field, bad in changes.items():
                altered = deepcopy(report)
                altered['cards'][index]['probe'][field] = bad
                with self.assertRaises(ValueError, msg=(index, field)):
                    validate_target(altered, 'B')
        b['probe'].update(ProbeVersion=6, ConfigStatus=0x20, FPGAProbe=2, FPGASignature=0x4f68696f)
        self.assertTrue(fpga_matches(b))
        with self.assertRaises(ValueError):
            validate_target(report, 'B')

    def test_recheck_is_distinct_from_load(self):
        from pxie import fpga_matches, transfer_verified
        c = self.report()['cards'][0]
        p = c['probe']
        p.update(ProbeVersion=7, TopazStage=8, TopazDoneStatus=0x20, TopazFinalStatus=0x20,
                 TopazSignature=0x4f68696f, TopazRestored=1, TopazFailure=0, TopazWords=1481666,
                 TopazDrains=185209, Info14=0, Info18=0, Recheck=1, RecheckRestored=1,
                 ConfigStatus=1, FPGAProbe=1, FPGASignature=0)
        self.assertTrue(transfer_verified(c))
        self.assertFalse(fpga_matches(c))
        p.update(ConfigStatus=0x20, FPGAProbe=2, FPGASignature=0x4f68696f)
        self.assertTrue(fpga_matches(c))
        for field, value in dict(TopazWords=0, TopazFailure=4, TopazRestored=0, Info14=0xffffffff,
                                 RecheckRestored=0, TopazSignature=0, TopazDoneStatus=1).items():
            self.assertFalse(fpga_matches(dict(c, probe=dict(p, **{field: value}))), field)

    def test_survey_transition_needs_two_verified_v7_cards(self):
        from tools.prepare_topaz import validate_target
        from copy import deepcopy
        saved = self.report()
        for c in saved['cards']:
            c['probe'].update(ProbeVersion=7, TopazStage=8, TopazDoneStatus=32, TopazFinalStatus=32,
                              TopazSignature=0x4f68696f, TopazRestored=1, TopazFailure=0,
                              TopazWords=1481666, TopazDrains=185209, Info14=0, Info18=0,
                              Recheck=1, RecheckRestored=1, ConfigStatus=32, FPGAProbe=2,
                              FPGASignature=0x4f68696f)
        self.assertEqual(validate_target(saved, 'AB', survey=True)[1], [0x700, 0x600])
        with self.assertRaises(ValueError):
            validate_target(saved, 'AB')
        for i in (0, 1):
            for key, val in [('ProbeVersion', 8), ('ConfigStatus', 1), ('TopazFailure', 2),
                             ('RecheckRestored', 0), ('Recheck', 0), ('FPGASignature', 0)]:
                bad = deepcopy(saved)
                bad['cards'][i]['probe'][key] = val
                with self.assertRaises(ValueError):
                    validate_target(bad, 'AB', survey=True)

    def test_tomic_pair(self):
        import pxie
        from tools.prepare_topaz import validate_target
        from copy import deepcopy
        saved = self.report()
        for c in saved['cards']:
            c['probe'].update(ProbeVersion=9, TopazStage=8, TopazDoneStatus=32, TopazFinalStatus=32,
                              TopazSignature=0x4f68696f, TopazRestored=1, TopazFailure=0,
                              TopazWords=1481666, TopazDrains=185209, Info14=0, Info18=0,
                              Recheck=1, RecheckRestored=1, ConfigStatus=32, FPGAProbe=2,
                              FPGASignature=0x4f68696f, SurveyFailure=0, TableFailure=0,
                              SurveyRestored=1, TableCRC=0x625f, HardwareWord=257, OldestHW=1,
                              TableRevision=1, TableNodes=4, TableReads=148, BankTypes=0x1212,
                              Bank0MiB=1024, Bank1MiB=1024, FPGAOptions=0x728, ADCStatus=0x10805,
                              ClockStatus=0x800004c0, PLLStatus=13)
        kwargs = dict(survey=True, tomic=True)
        self.assertEqual(validate_target(saved, "AB", **kwargs)[1], [0x700, 0x600])
        with self.assertRaises(ValueError):
            validate_target(saved, 'AB', tomic=True)
        for i in (0, 1):
            for key in ('ProbeVersion','TableCRC','HardwareWord','BankTypes','StartStage','AlignStage',
                        'RecheckRestored','Recheck','ConfigStatus','FPGAOptions','ADCStatus','PLLStatus'):
                bad = deepcopy(saved)
                bad['cards'][i]['probe'][key] = 0
                with self.assertRaises(ValueError, msg=key):
                    validate_target(bad, 'AB', **kwargs)
        cold = self.report()
        for card in cold['cards']:
            p = card['probe']
            p.update(ProbeVersion=4, ConfigStatus=1, FPGAProbe=1, FPGASignature=0)
        self.assertEqual(validate_target(cold, 'AB', **kwargs)[1], [0x700, 0x600])
        cold['cards'][0] = deepcopy(saved['cards'][0])
        cold['cards'][0]['probe'].update(ProbeVersion=10, StartStage=2, StartFailure=8,
                StartWrites=0, StartFrames=0, StartRestored=1, StartClock=0x800004c0,
                StartPLL=13, StartADC=0x10805)
        cold['cards'][1]['probe']['ProbeVersion'] = 10
        self.assertEqual(validate_target(cold, 'AB', **kwargs)[1], [0x700, 0x600])
        for i, key in [(0, 'StartStage'), (0, 'StartFailure'), (0, 'StartWrites'), (0, 'StartFrames'),
                       (0, 'StartRestored'), (1, 'TopazStage'), (1, 'ProbeVersion'), (1, 'ConfigStatus')]:
            bad = deepcopy(cold)
            bad['cards'][i]['probe'][key] = 4
            with self.assertRaises(ValueError, msg=key):
                validate_target(bad, 'AB', **kwargs)
        c = saved['cards'][0]
        c['probe'].update(ProbeVersion=11, StartRestored=1, StartFailure=0, StartStage=14, StartFrames=27,
                          StartWrites=75, StartFirst=13, StartSecond=9, StartControl=255, StartRouting=0x10211,
                          StartMemory=3, StartPLL=9, StartClock=0x800004c0, StartADC=0x10805)
        self.assertFalse(pxie.board_startup(c)['adcAligned'])
        c['probe'].update(AlignStage=22, AlignRestored=1, AlignFailure=0, AlignFrames=7, AlignWrites=223,
                          AlignCycles=100, ADCIdentifier=0x41c, AlignFirst=1, AlignSecond=1,
                          AlignMemory=3, AlignPLL=1, AlignClock=0x800004c0, AlignADC=0x860)
        self.assertTrue(pxie.board_startup(c)['adcAligned'])
        for ident, cycles in ((0x41c, 100), (0x418, 1000)):
            for extra in (21, 22, 23, 24, 25, 31, 32):
                sample = deepcopy(c)
                sample['probe'].update(ADCIdentifier=ident, AlignCycles=cycles,
                                       AlignWrites=cycles * 2 + extra)
                self.assertEqual(pxie.board_startup(sample) is not None, extra in (22, 23))
        for key, value in dict(AlignWrites=2222, AlignPLL=9, AlignADC=0x10000, AlignCycles=1000,
                               StartMemory=2, ADCIdentifier=0x418, AlignFirst=13, StartRestored=0).items():
            altered = deepcopy(c)
            altered['probe'][key] = value
            self.assertIsNone(pxie.board_startup(altered), key)
        with self.assertRaises(ValueError):
            validate_target(saved, 'AB', **kwargs)

    def test_dext_client_policy(self):
        from sign import check_personality
        from bundle import CLIENT_PROPERTIES, CLIENT_MATCH
        personality = dict(IOProviderClass='IOPCIDevice', IOUserClass='PXIeProbe',
                           IOClass='IOUserService', PXIeClientProperties=CLIENT_PROPERTIES, **CLIENT_MATCH)
        def inspect(p):
            return check_personality(dict(IOKitPersonalities=dict(PXIeProbe=p)))
        self.assertTrue(inspect(personality))
        for rights in ([], [[]], [['com.apple.developer.team-identifier']], True):
            with self.assertRaises(ValueError):
                inspect(dict(personality, PXIeClientProperties=dict(CLIENT_PROPERTIES,
                                                                    IOServiceDEXTEntitlements=rights)))
        with self.assertRaises(ValueError):
            inspect(dict(personality, **MATCH))

    def test_addresses(self):
        from pxie import bdf_tuple
        self.assertEqual(bdf_tuple('255:31:7'), (255, 31, 7))
        for bad in ('01:-1:0', '0:32:1', '256:0:0', '1:0:8', '1:0', None, '💻:2:0'):
            self.assertIsNone(bdf_tuple(bad))

    def test_signing_scope(self):
        from sign import check_personality
        personality = dict(IOProviderClass='IOPCIDevice', IOUserClass='PXIeProbe',
                           IOClass='IOUserService', **MATCH)
        info = dict(IOKitPersonalities=dict(PXIeProbe=personality))
        check_personality(info)
        with self.assertRaises(ValueError):
            check_personality(dict(info, PXIeChassisBound=True))
        pinned = dict(personality, IOPCISecondaryMatch='0x76d01093')
        self.assertFalse(check_personality(dict(PXIeChassisBound=True, IOKitPersonalities=dict(PXIeProbe=pinned))))
        for change in (dict(IOPCIMatch='0xffff'), dict(IOPCISecondaryMatch=None),
                       dict(IOPCIPrimaryMatch='0xFFFFFFFF&0x00000000'), dict(IOClass='wrong')):
            updated = dict(personality, **change)
            with self.assertRaises(ValueError):
                check_personality(dict(IOKitPersonalities=dict(PXIeProbe=updated)))
        with self.assertRaises(ValueError):
            check_personality(dict(IOKitPersonalities=dict(PXIeProbe=personality, Second=personality)))
