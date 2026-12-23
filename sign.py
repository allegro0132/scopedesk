"""Sign a separate development copy. Does not install or activate it."""
import argparse
import datetime
from pathlib import Path
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import tempfile

from bundle import BUILD, MATCH, CLIENT_MATCH, CLIENT_ACCESS, CLIENT_PROPERTIES
from tools.prepare_topaz import verified

PCI = 'com.apple.developer.driverkit.transport.pci'
DEVELOPMENT_PCI = [{'IOPCIPrimaryMatch': '0xFFFFFFFF&0x00000000'}]


def signing_values(profile, identifier, required):
    if profile['ExpirationDate'] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None):
        raise ValueError(f'Provisioning profile for {identifier} has expired')
    allowed = profile['Entitlements']
    team = allowed['com.apple.developer.team-identifier']
    app_id = allowed['com.apple.application-identifier']
    if app_id != profile['ApplicationIdentifierPrefix'][0] + '.' + identifier:
        raise ValueError(f'{identifier} does not match the provisioning profile')
    values = required.copy()
    for key, value in required.items():
        grant = allowed.get(key)
        # taskgated compares the dictionary literally. Narrowing the profile's
        # development entitlement in the signature prevents the dext from starting.
        # The IOKit personality and driver independently restrict device matching.
        if key == PCI and grant == DEVELOPMENT_PCI and value in ([MATCH], [CLIENT_MATCH]) and profile.get('ProvisionedDevices'):
            values[key] = grant
        elif grant != value and not (isinstance(value, list) and grant == ['*']):
            raise ValueError(f'{identifier} lacks a matching {key} entitlement. Check the provisioning profile')
    return dict(values, **{'com.apple.application-identifier': app_id,
                           'com.apple.developer.team-identifier': team})


def check_personality(info):
    personalities = info['IOKitPersonalities']
    if set(personalities) != {'PXIeProbe'}:
        raise ValueError('Sign only a single PXIeProbe personality')
    personality = personalities['PXIeProbe']
    client = 'PXIeClientProperties' in personality
    match = CLIENT_MATCH if client or info.get('PXIeChassisBound') is True else MATCH
    if (personality.get('IOProviderClass') != 'IOPCIDevice'
            or personality.get('IOClass') != 'IOUserService'
            or personality.get('IOUserClass') != 'PXIeProbe'
            or {k: v for k, v in personality.items() if k.startswith('IOPCI') and 'Match' in k} != match):
        raise ValueError('PCI matching must be restricted to PXIe-5160')
    if client and personality['PXIeClientProperties'] != CLIENT_PROPERTIES:
        raise ValueError('Client lacks host entitlement verification')
    return client


def check_linked_image(binary, client):
    # Only the opt-in arm64 driver is allowed to contain the firmware.
    if struct.unpack_from('<II', binary) != (0xfeedfacf, 0x0100000c):
        raise ValueError('A single-architecture arm64 Mach-O is required')
    pos, found = 32, 0
    for _ in range(struct.unpack_from('<I', binary, 16)[0]):
        command, size = struct.unpack_from('<II', binary, pos)
        if size < 8 or pos + size > len(binary):
            raise ValueError('Invalid Mach-O load command')
        if command == 0x19:  # LC_SEGMENT_64
            count = struct.unpack_from('<I', binary, pos + 64)[0]
            for idx in range(count):
                start = pos + 72 + idx * 80
                name, segment, _, length, offset = struct.unpack_from('<16s16sQQI', binary, start)
                if name.rstrip(b'\0') == b'__pxiecfg':
                    if (segment.rstrip(b'\0') != b'__TEXT' or
                            struct.unpack_from('<I', binary, pos + 60)[0] & 2):
                        raise ValueError('The image must be in a read-only code segment')
                    verified(binary[offset:offset + length])
                    found += 1
        pos += size
    if found != int(client) or (b'MemoryWrite32' in binary) != client:
        raise ValueError('Loader, write interface and authorization mode disagree')


def code_directory(path):
    subprocess.run(['codesign', '--verify', '--strict', str(path)], check=True)
    details = subprocess.check_output(['codesign', '-dvvv', str(path)], stderr=subprocess.STDOUT,
                                      text=True)
    digest = re.search(r'^CDHash=([a-f0-9]{40,64})$', details, re.MULTILINE)
    if not digest:
        raise ValueError(f'Could not verify code directory hash for {path}')
    return digest[1]


def normalize_package(app, dext):
    """Make just the signed app runnable as the system's DriverKit user.

    An app assembled under umask 077 works for its builder. macOS copies
    the DEXT as root and launches the driver under a different account.
    Do not relax the umask on the signing directory or its input files.
    """
    binaries = {'Contents/MacOS/PXIeHost',
                'Contents/Helpers/PXIeAccessCheck',
                (dext / 'Contents/MacOS/PXIeProbe').relative_to(app).as_posix()}
    modes = {}
    for path in (app, *app.rglob('*')):
        info = path.lstat()
        if stat.S_ISDIR(info.st_mode):
            mode = 0o755
        elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
            mode = 0o755 if path.relative_to(app).as_posix() in binaries else 0o644
        else:
            raise ValueError(f'Links and special files are unsupported in app bundles: {path}')
        modes[path] = mode
    for path, mode in modes.items():
        if stat.S_IMODE(path.lstat().st_mode) != mode:
            path.chmod(mode)
        if stat.S_IMODE(path.lstat().st_mode) != mode:
            raise ValueError(f'App bundle permission verification failed for {path}')


def keep_probe(old, new, backup):
    # Preserve the installed DEXT's exact CMS signature on host-only updates.
    # Compare the code directory (including entitlements) and both resources.
    if (not old.is_dir() or old.name != new.name or code_directory(old) != code_directory(new)
            or any((old / p).read_bytes() != (new / p).read_bytes()
                   for p in ['Contents/Info.plist', 'Contents/embedded.provisionprofile'])):
        raise ValueError('Installed extension differs from this build. A host-only update is unavailable')
    new.rename(backup)
    shutil.copytree(old, new)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('identity')
    parser.add_argument('host_profile', type=Path)
    parser.add_argument('probe_profile', type=Path)
    parser.add_argument('--keep-probe-from', type=Path, metavar='PXIeHost.app',
                        help='A host-only update requires the existing signed driver and new build to share the code directory, identifier and provisioning profile')
    args = parser.parse_args()
    source = BUILD / 'PXIeHost.app'
    dext, = (source / 'Contents/Library/SystemExtensions').glob('*.dext')
    jobs = []
    teams = set()
    for name, path, profile_path in [('Probe', dext, args.probe_profile),
                                     ('Host', source, args.host_profile)]:
        info = plistlib.loads((path / 'Contents/Info.plist').read_bytes())
        profile = plistlib.loads(subprocess.check_output(
            ['security', 'cms', '-D', '-i', str(profile_path)]))
        required = plistlib.loads((BUILD / (name + '.entitlements')).read_bytes())
        values = signing_values(profile, info['CFBundleIdentifier'], required)
        if name == 'Probe':
            client = check_personality(info)
            if (CLIENT_ACCESS in values) != client:
                raise ValueError('Client entitlements do not match extension mode')
            binary = (path / 'Contents/MacOS/PXIeProbe').read_bytes()
            check_linked_image(binary, client)
            if client:
                if not profile.get('ProvisionedDevices'):
                    raise ValueError('The loader requires a development provisioning profile')
                host_id = info['IOKitPersonalities']['PXIeProbe']['PXIeHostApplicationIdentifier']
                if (host_id + '.probe' != values['com.apple.application-identifier']
                        or host_id.encode() + b'\0' not in binary):
                    raise ValueError('Host binding in the driver does not match the signing team')
        elif client and host_id != values['com.apple.application-identifier']:
            raise ValueError('Host application identifier does not match the binding embedded in the driver')
        teams.add(values['com.apple.developer.team-identifier'])
        jobs.append((name, path.relative_to(source), profile_path, values))
    if len(teams) != 1:
        raise ValueError('Host and driver must belong to the same team')
    product = 'ScopeDesk.app' if info.get('SD200NativeDesk') else source.name
    dest = Path(tempfile.mkdtemp(prefix='signed-', dir=BUILD)) / product
    shutil.copytree(source, dest)
    helper = dest / 'Contents/Helpers/PXIeAccessCheck'
    if helper.is_file():
        # It must remain a separate process without the host entitlements.
        subprocess.run(['codesign', '--force', '--options', 'runtime', '--identifier',
                        'com.allegro.pxiehost.accesscheck', '--sign', args.identity, str(helper)], check=True)
        subprocess.run(['codesign', '--verify', '--strict', str(helper)], check=True)
    for name, relative, profile_path, values in jobs:
        path = dest / relative
        shutil.copyfile(profile_path, path / 'Contents/embedded.provisionprofile')
        entitlements = dest.parent / (name + '.plist')
        entitlements.write_bytes(plistlib.dumps(values))
        subprocess.run(['codesign', '--force', '--options', 'runtime', '--sign',
                        args.identity, '--entitlements', str(entitlements), str(path)], check=True)
        if name == 'Probe' and args.keep_probe_from:
            keep_probe(args.keep_probe_from / relative, path, dest.parent / 'rebuilt.dext')
    normalize_package(dest, dest / dext.relative_to(source))
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(dest)], check=True)
    print(dest)


if __name__ == '__main__':
    main()
