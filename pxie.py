#!/usr/bin/env python3
"""Read-only macOS PXIe inventory and exact-match driver configuration."""
import argparse
import json
import re
import subprocess
import sys
import time

MODELS = {0x76d0: 2, 0x76d1: 4}
BAR0_BYTES = 256 * 1024
MAX_PROBE_VERSION = 305


def bdf_tuple(value):
    """pcidebug prints bus, device and function in decimal."""
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]{1,3}:[0-9]{1,2}:[0-9]', value):
        return None
    bus, device, function = map(int, value.split(':'))
    if bus > 255 or device > 31 or function > 7:
        return None
    return bus, device, function


def _number(block, name):
    value = re.search(r'"' + name + r'" = (\d+)', block)
    return int(value[1]) if value else None


def _bridge(block):
    # A downstream PLX port's secondary bus, not its subordinate bus range,
    # identifies the endpoint directly below it. Never infer the port from BDF order.
    match = re.search(r'"pcidebug" = "(\d+:\d+:\d+)\((\d+):(\d+)\)"', block)
    caps = _number(block, 'IOPCIExpressLinkCapabilities')
    if not match or caps is None:
        return None
    address = bdf_tuple(match[1])
    secondary, subordinate = map(int, match.groups()[1:])
    if not address or not 0 < secondary <= subordinate <= 255:
        return None
    return dict(switch_bus=address[0], port=(caps >> 24) & 255, secondary=secondary)


def pci_devices(raw):
    result = []
    ports = {}
    for block in re.split(r'(?m)^\+-o ', raw)[1:]:
        block, *children = re.split(r'(?m)^  \+-o ', block)
        fields = {k: int.from_bytes(bytes.fromhex(v), 'little')
                  for k, v in re.findall(r'"([\w-]+)" = <([\da-fA-F]{8})>', block)}
        if not {'vendor-id', 'device-id', 'class-code'} <= fields.keys():
            continue
        vendor, device, code = map(fields.get, ('vendor-id', 'device-id', 'class-code'))
        tunnel = '"IOPCITunnelled" = Yes' in block
        ni = vendor == 0x1093 or fields.get('subsystem-vendor-id') == 0x1093
        if ni or tunnel:
            subvendor = fields.get('subsystem-vendor-id', 0)
            subdevice = fields.get('subsystem-id', 0)
            channels = None
            if (vendor, device, subvendor) == (0x1093, 0xc4c4, 0x1093) and code == 0x118000:
                channels = MODELS.get(subdevice)
            entry = re.search(r'id (0x[0-9a-f]+)', block.splitlines()[0])
            bdf = re.search(r'"pcidebug" = "(\d+:\d+:\d+)"', block)
            memory = re.search(r'"IODeviceMemory" = .*?"length"\s*=\s*(\d+)', block)
            root = (fields.get('IOPCITunnelRootDeviceVendorID'),
                    fields.get('IOPCITunnelRootDeviceModelID'))
            if tunnel and (vendor, device, code) == (0x10b5, 0x8632, 0x060400):
                bridge = _bridge(block)
                if bridge:
                    ports.setdefault(bridge['secondary'], []).append(bridge)
            link = _number(block, 'IOPCIExpressLinkStatus')
            probes = []
            for child in children:
                if '"IOUserClass" = "PXIeProbe"' in child and ', active,' in child.splitlines()[0]:
                    probes.append({k: int(v) for k, v in re.findall(r'"PXIe(\w+)" = (\d+)', child)})
            probe = probes[0] if len(probes) == 1 else None
            result.append(dict(name=block.split('  <class')[0].strip(),
                               registry_id=entry[1] if entry else None,
                               pci=f'{vendor:04x}:{device:04x}', tunnel=tunnel,
                               subsystem=f'{subvendor:04x}:{subdevice:04x}',
                               class_code=f'{code:06x}', ni=ni,
                               bdf=bdf[1] if bdf else None,
                               via_8379=tunnel and root == (0x39, 0x7605),
                               resourced='"IOPCIResourced" = Yes' in block,
                               memory_bytes=int(memory[1]) if memory else None,
                               revision=fields.get('revision-id'),
                               link_gen=link & 15 if link is not None else None,
                               link_width=(link >> 4) & 63 if link is not None else None,
                               probe=probe, pxie5160_channels=channels))
    if not result and '"vendor-id"' in raw and not raw.startswith('+-o '):
        raise ValueError('Could not parse ioreg output')
    for entry in result:
        address = bdf_tuple(entry['bdf'])
        if address and entry['via_8379']:
            matches = ports.get(address[0], [])
            if len(matches) == 1:
                entry.update(switch_bus=matches[0]['switch_bus'], port=matches[0]['port'])
    return result


def thunderbolt(items):
    for item in items:
        for child in item.get('_items', []):
            yield child.get('device_name_key', child.get('_name', '?')).strip()
        yield from thunderbolt(item.get('_items', []))


def scan():
    raw = subprocess.check_output(['/usr/sbin/ioreg', '-r', '-c', 'IOPCIDevice',
                                   '-l', '-d', '2', '-w', '0'], text=True)
    if '"vendor-id"' not in raw:
        raise ValueError('No PCI device information was returned')
    profile = json.loads(subprocess.check_output(
        ['/usr/sbin/system_profiler', 'SPThunderboltDataType', '-json']))
    devices = pci_devices(raw)
    return dict(thunderbolt=list(thunderbolt(profile['SPThunderboltDataType'])),
                pxie5160_count=sum(bool(d['pxie5160_channels']) for d in devices),
                pci=devices)


def probe_matches(card):
    address = bdf_tuple(card['bdf'])
    if not address or not card['probe']:
        return False
    bus, device, function = address
    probe = card['probe']
    if 'ChassisPort' in probe and (card.get('port') not in (2, 3) or probe['ChassisPort'] != card['port']):
        return False
    if 'ProbeVersion' in probe or 'IDStatus' in probe or 'Subsystem' in probe:
        vendor, product = (int(s, 16) for s in card['subsystem'].split(':'))
        link = probe.get('LinkStatus', 0)
        if (probe.get('ProbeVersion') not in range(2, MAX_PROBE_VERSION + 1)
                or probe.get('Subsystem') != vendor | (product << 16)
                or probe.get('BAR0Type') not in (0, 4, 8, 12)
                or not 0 <= probe.get('PCICommand', -1) < 0xffff
                or not 0 <= probe.get('DeviceControl', -1) < 0xffff
                or card.get('revision') is None
                or not 0 < link < 0xffff or link & 0x800
                or not 0 < (link & 15) <= 6 or (link >> 4) & 63 not in (1, 2, 4, 8, 12, 16, 32)
                or card['link_gen'] != link & 15 or card['link_width'] != (link >> 4) & 63
                or probe.get('IDStatus') not in range(8)):
            return False
    return (probe.get('BDF') == (bus << 8 | device << 3 | function)
            and probe.get('BAR0Bytes') == card['memory_bytes']
            and (card.get('revision') is None or probe.get('Revision') == card['revision'])
            and probe.get('Channels') == card['pxie5160_channels'])


def identity_matches(card):
    p = card.get('probe') or {}
    return (probe_matches(card) and p.get('IDStatus') == 1 and p['BAR0Type'] == 0
            and card['revision'] == 0 and not p['PCICommand'] & 4
            and (card['link_gen'], card['link_width']) == (1, 4)
            and p.get('ChipSignature') == 0xc0107ad0
            and p.get('ChipSubsystem') == p.get('Subsystem') == 0x76d01093)


def transport(card):
    """Decode read-only InCh fields. These describe the bus, not ADC streams."""
    p = card.get('probe') or {}
    if not identity_matches(card) or p.get('ProbeVersion', 0) < 3:
        return None
    core, base, port = (p.get(k, 0) for k in ('CoreDescriptor', 'DMABase', 'IOPortDescriptor'))
    if not all(0 < value < 0xffffffff for value in (core, base, port)):
        return None
    channels = 1 << ((core >> 20) & 15)
    stride = 1 << ((core >> 16) & 15)
    link = 1 << ((core >> 12) & 15)
    payload = 1 << ((port >> 16) & 15)
    configured = 128 << ((p['DeviceControl'] >> 5) & 7)
    read_request = 128 << ((p['DeviceControl'] >> 12) & 7)
    if (channels > 64 or stride < 256 or base % stride
            or base + channels * stride > card['memory_bytes']
            or not 32 <= link <= 512 or not 128 <= payload <= 4096
            or configured > payload or read_request > 4096):
        return None
    return dict(address_bits=64 if core & 0x20 else 32, dma_channels=channels,
                channel_stride=stride, register_offset=base, max_link_bytes=link,
                io_max_payload_bytes=payload, configured_payload_bytes=configured,
                configured_read_request_bytes=read_request, descriptors_per_link=(link - 16) // 16)


def transfer_verified(card):
    p = card.get('probe') or {}
    version = p.get('ProbeVersion', 0)
    done = p.get('TopazDoneStatus' if version >= 7 else 'ConfigStatus', -1)
    signature = p.get('TopazSignature' if version >= 7 else 'FPGASignature')
    return (identity_matches(card) and 5 <= version <= MAX_PROBE_VERSION
            and p.get('TopazStage') == 8 and p.get('TopazFailure') == 0
            and p.get('TopazRestored') == 1 and p.get('TopazWords') == 1_481_666
            and p.get('TopazDrains') == 185_209 and 0 <= done < 0xffffffff and done & 0x20 != 0
            and signature == 0x4f68696f
            and all(0 <= p.get(k, -1) < 0xffffffff for k in ('Info14', 'Info18')))


def fpga_matches(card):
    probe = card.get('probe') or {}
    status = probe.get('ConfigStatus', -1)
    return (identity_matches(card) and probe.get('ProbeVersion') in range(4, MAX_PROBE_VERSION + 1)
            and probe.get('CoreDescriptor') == 0x50489030
            and probe.get('IOPortDescriptor') == 0x02090004 and probe.get('DMABase') == 0x2000
            and probe.get('FPGAProbe') == 2 and 0 <= status < 0xffffffff and status & 0x20 != 0
            and probe.get('FPGASignature') == 0x4f68696f
            and ('TopazStage' not in probe or transfer_verified(card))
            and ('Recheck' not in probe or probe.get('RecheckRestored') == 1))


def board_inventory(card):
    """Decode only a CRC-checked capability node on a still-verified service."""
    p = card.get('probe') or {}
    if not fpga_matches(card) or p.get('ProbeVersion') not in range(9, MAX_PROBE_VERSION + 1) or any(p.get(k) != v for k, v in dict(
            SurveyFailure=0, TableFailure=0, SurveyRestored=1).items()):
        return None
    count, nodes = p.get('TableReads', 0), p.get('TableNodes', 0)
    if not (1 <= nodes <= 16 and 52 <= count <= 216 and count % 4 == 0
            and 28 <= count - 20 - 4 * nodes <= 132):
        return None
    half = ('HardwareWord', 'OldestHW', 'TableRevision', 'TableCRC', 'BankTypes', 'Bank0MiB', 'Bank1MiB')
    full = ('ADCStatus', 'ClockStatus', 'PLLStatus', 'FPGAOptions')
    if any(not 0 <= p.get(k, -1) < 0x10000 for k in half) or any(
            not 0 <= p.get(k, -1) < 0xffffffff for k in full):
        return None
    banks = [p['Bank0MiB'], p['Bank1MiB']]
    types = [p['BankTypes'] >> 8, p['BankTypes'] & 255]
    physical = {0: 0, 1: 512, 2: 512, 0x12: 1024}
    if not sum(banks) or any(n > physical.get(t, -1) for n, t in zip(banks, types)):
        return None
    hw, oldest = p['HardwareWord'] & 255, p['OldestHW']
    info = dict(hardwareVersion=hw, oldestCompatibleHWVersion=oldest, bankMiB=banks,
                declaredBytes=sum(banks) << 20, crc16=p['TableCRC'], tableRevision=p['TableRevision'],
                bytesRead=count, adcStatus=p['ADCStatus'], adcClockFlag=bool(p['ADCStatus'] & 0x10000),
                clockStatus=p['ClockStatus'], pllStatus=p['PLLStatus'])
    if transfer_verified(card):
        info['versionRangesOverlap'] = oldest <= min(hw, 1) and p['Info18'] == 0
    return info


def board_startup(card):
    """Prefer only complete, internally consistent observations from this service."""
    p = card.get('probe') or {}
    if (p.get('ProbeVersion') not in range(11, MAX_PROBE_VERSION + 1) or not transfer_verified(card) or not board_inventory(card)
            or any(p.get(k) != v for k, v in dict(
                TableCRC=0x625f, StartStage=14, StartFailure=0, StartRestored=1,
                StartWrites=76 if p['ProbeVersion']>=68 else 75, StartFrames=27,
                StartControl=0x10df if p['ProbeVersion']>=68 else 255, StartRouting=0x10211).items())):
        return None

    def fields(prefix):
        values = [p.get(prefix + k, -1) for k in ('Memory','ADC','Clock','PLL','First','Second')]
        if any(not 0 <= v < 0xffffffff for v in values):
            return None
        memory, adc, clock, pll, first, second = values
        if memory & 3 != 3 or pll & 4:
            return None
        if prefix == 'Start':
            if not first & 4 or second & 4:
                return None
        elif (first | second | pll) & 12 or not clock & 0x80000000 or adc & 0x10018:
            return None
        return dict(memoryStatus=memory, adcStatus=adc, clockStatus=clock, pllStatus=pll,
                    adcAligned=prefix == 'Align',**({'referenceSource':'PXI_Clk10'} if p['ProbeVersion']>=68 else {}))

    info = fields('Start')
    if info is None or 'AlignStage' not in p:
        return info
    paired = p['ProbeVersion'] >= 56
    adc_id, cycles = p.get('ADCIdentifier'), p.get('AlignCycles')
    if ((adc_id, cycles) not in ((0x418, 1000), (0x41c, 100))
            or p.get('AlignWrites', -1) - cycles * 2 not in ((26, 27) if paired else (22, 23))
            or any(p.get(k) != v for k, v in dict(
                AlignStage=22, AlignFailure=0, AlignRestored=1, AlignFrames=9 if paired else 7).items())):
        return None
    final = fields('Align')
    return dict(final, adcIdentifier=adc_id, cycles=cycles) if final else None


def check(data):
    devices = [d for d in data['pci'] if d['via_8379']]
    controllers = [d for d in devices if d['pci'] == '1093:727e' and d['class_code'] == 'ff0000'
                   and d['subsystem'] == '1093:7605']
    cards = sorted((d for d in devices if d['pxie5160_channels']),
                   key=lambda d: (d.get('port', 256), bdf_tuple(d['bdf']) or ()))
    errors = []
    if data['thunderbolt'].count('PXIe-8379') != 1 or len(controllers) != 1:
        errors.append('Could not identify exactly one PXIe-8379 Thunderbolt device and PCI controller function')
    if len(cards) != 2 or any(d['pxie5160_channels'] != 2 for d in cards):
        errors.append('The 8379 must have two dual-channel PXIe-5160 boards')
    for key in ('registry_id', 'bdf'):
        values = {bdf_tuple(d[key]) if key == 'bdf' else d[key] for d in cards + controllers}
        if None in values or len(values) != len(cards + controllers):
            errors.append(f'Device {key} is missing or duplicated')
    for card in cards:
        if not card['resourced'] or card['memory_bytes'] != BAR0_BYTES:
            errors.append(f"Could not verify the 256 KiB PCI memory resource for {card['registry_id']}")
        if card.get('link_width') == 0 or card.get('link_gen') == 0:
            errors.append(f"PCIe link is not ready for {card['registry_id']}")
    # Older macOS releases may omit the port. Inventory still works, but
    # clients requiring repeatable channel names must check routing_ok.
    routing = (not errors and all('port' in d for d in cards + controllers)
               and len({d['switch_bus'] for d in cards + controllers}) == 1
               and len({d['port'] for d in cards + controllers}) == 3)
    mapping = {}
    if routing:
        for name, card in zip('AB', cards):
            for channel in range(card['pxie5160_channels']):
                mapping[f'{name}{channel}'] = dict(port=card['port'], bdf=card['bdf'],
                                                   channel=channel)
    probe_ok = not errors and all(map(probe_matches, cards))
    identity_ok = probe_ok and all(map(identity_matches, cards))
    descriptors = [transport(c) for c in cards]
    inventory = {name: info for name, card in zip('AB', cards)
                 if routing and (info := board_inventory(card)) is not None}
    startup = {name: info for name, card in zip('AB', cards)
               if routing and (info := board_startup(card)) is not None}
    return dict(enumeration_ok=not errors, errors=errors,
                startup_by_card=startup,
                adc_alignment_ok=identity_ok and all(descriptors) and len(startup) == 2
                and all(board['adcAligned'] for board in startup.values()),
                probe_ok=probe_ok, identity_ok=identity_ok,
                capabilities_ok=identity_ok and all(descriptors),
                inventory_by_card=inventory,
                inventory_ok=identity_ok and all(descriptors) and len(inventory) == 2,
                fpga_signatures_ok=identity_ok and all(descriptors) and all(map(fpga_matches, cards)),
                routing_ok=routing, channel_map=mapping,
                acquisition_supported=False,
                channels=sum(d['pxie5160_channels'] for d in cards),
                cards=[dict(c, transport=t, fpga_signature_ok=fpga_matches(c),
                            verified_at_load=transfer_verified(c))
                       for c, t in zip(cards, descriptors)])


def identification_ids(data):
    if (not data['routing_ok'] or len(data['cards']) != 2
            or any(c['subsystem'] != '1093:76d0' or c['revision'] != 0
                   or (c['link_gen'], c['link_width']) != (1, 4)
                   for c in data['cards'])):
        raise ValueError('Restricted identification requires two Gen1 ×4 dual-channel 5160 rev 0 boards under the current 8379')
    ids = [int(c['registry_id'], 16) for c in data['cards']]
    if any(i <= 0 or i >= 2**64 for i in ids) or ids[0] == ids[1]:
        raise ValueError('Invalid or duplicate device registry ID')
    return list(map(hex, ids))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--watch', action='store_true')
    mode = p.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true', help='Verify both boards and PCI resources under one 8379')
    mode.add_argument('--require-probe', action='store_true', help='Require both boards to pass DriverKit probing')
    mode.add_argument('--require-capabilities', action='store_true',
                      help='Verify board ports, CHInCh signatures and capability descriptors using only published data')
    mode.add_argument('--require-alignment', action='store_true', help='Require both boards to complete internal ADC alignment')
    mode.add_argument('--require-inventory', action='store_true', help='Require verified onboard capability tables on both boards')
    args = p.parse_args()
    last = None
    while True:
        data = scan()
        capabilities = args.require_capabilities or args.require_inventory or args.require_alignment
        if args.check or args.require_probe or capabilities:
            data = check(data)
        if data != last:
            print(json.dumps(data, indent=2, ensure_ascii=False), flush=True)
            if 'pci' in data and not any(d['ni'] for d in data['pci']):
                print('No NI PCI functions were enumerated. Check the Thunderbolt link and chassis power.', file=sys.stderr)
        if not args.watch:
            if data.get('enumeration_ok') is False:
                return 2
            if (args.require_probe or capabilities) and not data['probe_ok']:
                return 3
            if capabilities and not (data['routing_ok'] and data['capabilities_ok']):
                return 4
            if args.require_alignment and not data['adc_alignment_ok']:
                return 8
            if args.require_inventory and not data['inventory_ok']:
                return 7
            return 0
        last = data
        time.sleep(2)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        pass
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
