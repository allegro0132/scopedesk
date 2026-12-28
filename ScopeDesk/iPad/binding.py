"""Turn a read-only iPad survey and a verified Mac AB pair into private DEXT inputs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from project import ROOT, HOST, TEAM
import pxie
from tools.prepare_topaz import prepare, verified

DEST = ROOT / 'build/ScopeDesk-iPad/capture/private'


def distinct(pairs):
    values = dict(pairs)
    if len(values) != len(pairs):
        raise ValueError('Duplicate binding field')
    return values


def survey(data):
    if len(data) > 1024:
        raise ValueError('Invalid iPad survey length')
    item = json.loads(data, object_pairs_hook=distinct)
    if (type(item) is not dict or set(item) != {'version', 'tunnelSHA256', 'port2', 'port3', 'port4'}
            or type(item['version']) is not int or item['version'] != 1
            or type(item['tunnelSHA256']) is not str or not re.fullmatch('[0-9a-f]{64}', item['tunnelSHA256'])):
        raise ValueError('Expected a ScopeDesk iPad survey v1')
    ports = [item[name] for name in ('port2', 'port3', 'port4')]
    if any(type(n) is not int or not 0 < n <= 0xff00 or n & 255 for n in ports) or len(set(ports)) != 3:
        raise ValueError('Invalid or duplicate iPad PCI address')
    return item


def headers(a, b, first, second, guid):
    if not (0 < a < 2**64 and 0 < b < 2**64 and a != b and len(guid) == 8 and len(set(guid)) > 1
            and 0 < first <= 0xff00 and 0 < second <= 0xff00 and first != second and not (first | second) & 255):
        raise ValueError('Invalid chassis pins')
    # Compare whole headers. Never accept injected preprocessor directives
    # or interpolate arbitrary strings from the user-supplied JSON.
    target = (f'#define PXIE_ENTRY_A {a:#x}ULL\n#define PXIE_ENTRY_B {b:#x}ULL\n'
              f'#define PXIE_BDF_A {first:#x}u\n#define PXIE_BDF_B {second:#x}u\n'
              f'#define PXIE_ALLOW_A 1\n#define PXIE_ALLOW_B 1\n'
              f'#define PXIE_HOST_APP "{TEAM}.{HOST}"\n#define PXIE_TEAM "{TEAM}"\n')
    chassis = ('#pragma once\n'
               f'#define PXIE_PIN_A {a}ULL\n#define PXIE_PIN_B {b}ULL\n'
               f'#define PXIE_PIN_BDF_A {first}u\n#define PXIE_PIN_BDF_B {second}u\n'
               'static constexpr unsigned char pxieChassisGUID[8]={' + ','.join(map(str, guid)) + '};\n')
    return target.encode(), chassis.encode()


def validate(item, target, chassis, *, ipad):
    if len(chassis) > 512 or len(target) > 512:
        raise ValueError('Invalid identity header length')
    match = re.search(rb'PXIE_PIN_A ([0-9]+)ULL\n#define PXIE_PIN_B ([0-9]+)ULL\n'
                      rb'#define PXIE_PIN_BDF_A ([0-9]+)u\n#define PXIE_PIN_BDF_B ([0-9]+)u\n'
                      rb'static constexpr unsigned char pxieChassisGUID\[8\]=\{([0-9,]+)\};', chassis)
    if not match:
        raise ValueError('Invalid private chassis header')
    a, b, first, second = map(int, match.groups()[:4])
    guid = bytes(int(x) for x in match[5].split(b','))
    if (target, chassis) != headers(a, b, first, second, guid):
        raise ValueError('The two private identities or signing settings do not match')
    if hashlib.sha256(guid).hexdigest() != item['tunnelSHA256']:
        raise ValueError('The iPad and Mac must identify the same Thunderbolt endpoint')
    bound = headers(a, b, item['port2'], item['port3'], guid)
    if ipad and (target, chassis) != bound:
        raise ValueError('The iPad PCI addresses do not match the survey')
    return bound


def check(path):
    files = ['iPad.json', 'TopazTarget.h', 'TopazChassis.h', 'topaz.cfg']
    if not path.is_dir() or path.is_symlink():
        raise ValueError('First run python3 -B ScopeDesk/iPad/binding.py prepare <iPad survey.json> with TOPAZ_IMAGE set')
    for name in files:
        file = path / name
        if not file.is_file() or file.is_symlink() or file.stat().st_mode & 0o077:
            raise ValueError(f'Missing or non-private capture input: {name}')
    item = survey((path / files[0]).read_bytes())
    validate(item, (path / files[1]).read_bytes(), (path / files[2]).read_bytes(), ipad=True)
    with (path / files[3]).open('rb') as stream:
        verified(stream.read(5926701))


def stage(source, survey_path):
    with survey_path.open('rb') as stream:
        item = survey(stream.read(1025))
    DEST.parent.mkdir(parents=True, exist_ok=True)
    if DEST.exists() or DEST.is_symlink():
        raise ValueError(f'Move the previous private binding out of {DEST} before rebinding')
    # Keep the original verification tools in control of all Mac-side
    # hardware, session evidence and NI firmware checks. No device writes.
    with tempfile.TemporaryDirectory(dir=DEST.parent) as tmp:
        work = Path(tmp)
        helper = work / 'inspect'
        subprocess.run(['xcrun', '--sdk', 'macosx', 'swiftc', '-target', 'arm64-apple-macosx13.0',
                        '-module-cache-path', work / 'modules', ROOT / 'tools/identify_chassis.swift',
                        '-o', helper], check=True)
        mac = pxie.check(pxie.scan())
        ids = pxie.identification_ids(mac)
        cold = work / 'verified'
        cold.mkdir(mode=0o700)
        subprocess.run([helper, *ids, cold / 'TopazChassis.h'], check=True)
        prepare(source, cold, HOST, TEAM, mac, 'AB', survey=True, tomic=True)
        target, chassis = cold / 'TopazTarget.h', cold / 'TopazChassis.h'
        pair = validate(item, target.read_bytes(), chassis.read_bytes(), ipad=False)
        target.write_bytes(pair[0])
        chassis.write_bytes(pair[1])
        (cold / 'iPad.json').write_text(json.dumps(item))
        check(cold)
        cold.rename(DEST)
    print('Private chassis and firmware inputs verified. Run bash ScopeDesk/iPad/build.sh --capture --project')


if __name__ == '__main__':
    os.umask(0o077)
    os.environ.setdefault('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer')
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('prepare').add_argument('survey', type=Path)
    sub.add_parser('check').add_argument('private', type=Path)
    args = parser.parse_args()
    try:
        if args.command == 'check':
            check(args.private)
        elif os.environ.get('TOPAZ_IMAGE'):
            stage(Path(os.environ['TOPAZ_IMAGE']), args.survey)
        else:
            parser.error('Set TOPAZ_IMAGE to the verified NI dual-channel 5160 main image')
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f'ScopeDesk iPad: {error}')
