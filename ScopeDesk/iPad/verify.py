"""Verify the actual built product. This command never installs or opens a driver."""
import argparse
import datetime
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from project import CLIENT_MATCH, CLIENT_RIGHT, DRIVER, HOST, MODES, PCI_RIGHT, ROOT, TEAM


def require(ok, message):
    if not ok:
        raise ValueError(message)


def info(bundle, identifier, kind, executable, platform):
    value = plistlib.loads((bundle/'Info.plist').read_bytes())
    require(value['CFBundleIdentifier'] == identifier and value['CFBundlePackageType'] == kind and
            value['CFBundleExecutable'] == executable and value['CFBundleSupportedPlatforms'] == [platform],
            f'Unexpected {kind} identity or platform')
    return value


def binary(path, platform, firmware=False):
    archs = subprocess.check_output(['xcrun', 'lipo', '-archs', path], text=True).split()
    require(archs == ['arm64'], f'Expected one arm64 binary in {path.name}')
    report = subprocess.check_output(['xcrun', 'vtool', '-show-build', path], text=True)
    require(re.findall(r'^\s*platform (\w+)', report, re.M) == [platform], f'Expected one {platform} binary')
    commands = subprocess.check_output(['xcrun', 'otool', '-l', path], text=True)
    configs = re.findall(r'\bsectname __pxiecfg\b', commands)
    require(len(configs) == int(firmware), f'Unexpected firmware sections in {path.name}')
    if firmware:
        from tools.prepare_topaz import verified
        match = re.search(r'\bsectname __pxiecfg\s+segname __TEXT\s+addr \S+\s+size (0x[\da-fA-F]+)\s+offset (\d+)',
                          commands)
        require(match and int(match[1], 16) == 5926700, 'Invalid firmware section')
        with path.open('rb') as stream:
            stream.seek(int(match[2]))
            verified(stream.read(5926700))


def entitlements(bundle):
    subprocess.run(['codesign', '--verify', '--strict', bundle], check=True)
    return plistlib.loads(subprocess.check_output(['codesign', '-d', '--entitlements', '-', '--xml', bundle]))


def signing(app, driver):
    for rights, identifier in ((app, HOST), (driver, DRIVER)):
        require(rights.get('com.apple.developer.team-identifier') == TEAM, 'Unexpected signing team')
        app_id = rights.get('application-identifier')
        if identifier == DRIVER and app_id is None:
            app_id = rights.get('com.apple.application-identifier')
        require(app_id == TEAM + '.' + identifier, 'Unexpected signed application identifier')
        for name in ('allow-any-userclient-access', 'allow-third-party-userclients', 'userclient-access'):
            require('com.apple.developer.driverkit.' + name not in rights, 'Unexpected user client access')
        require('com.apple.developer.system-extension.install' not in rights, 'Unexpected Mac installer right')
    require(app.get(CLIENT_RIGHT) is True and PCI_RIGHT not in app, 'Missing or invalid iPad communication right')
    require(driver.get('com.apple.developer.driverkit') is True and driver.get(PCI_RIGHT) == [CLIENT_MATCH],
            'Unexpected DriverKit PCI transport rights')


def mini_signing(rights, profile, certificate):
    app_id = TEAM + '.' + HOST
    # The same App ID is used for the macOS host. Check the actual signed
    # rights separately from the capabilities offered by the profile.
    require(rights.get('application-identifier') == app_id and
            rights.get('com.apple.developer.team-identifier') == TEAM and
            rights.get('get-task-allow') is True, 'Expected a development signature for ScopeDesk')
    require(not any(key.startswith(('com.apple.developer.driverkit', 'com.apple.developer.system-extension'))
                    for key in rights), 'The mini app must have no driver privileges')
    allowed = profile['Entitlements']
    require(allowed['application-identifier'] == app_id and allowed.get('get-task-allow') is True and
            profile['TeamIdentifier'] == [TEAM] and 'iOS' in profile['Platform'] and
            profile.get('ProvisionedDevices') and certificate in profile['DeveloperCertificates'],
            'The embedded iOS development profile does not match the app and signer')
    require(profile['ExpirationDate'].replace(tzinfo=datetime.timezone.utc) >
            datetime.datetime.now(datetime.timezone.utc), 'The embedded profile has expired')


def verify(app, mode, signed=False):
    simulator, capture, mini = mode.endswith('simulator'), mode == 'capture', mode.startswith('mini')
    host = info(app, HOST, 'APPL', 'PXIeHost', 'iPhoneSimulator' if simulator else 'iPhoneOS')
    version = int(plistlib.loads((ROOT/'ScopeDesk/Info.plist').read_bytes())['CFBundleVersion'])
    require(host['UIDeviceFamily'] == [2] and host['SD200DeskLinkVersion'] == version and
            host['SD200NativeDesk'] is (not mini) and host['SD200AcquisitionDriver'] is capture and
            host.get('SD200PlaybackOnly', False) is mini, 'Wrong iPad app mode')
    require((app/'Assets.car').is_file(), 'Missing app artwork')
    settings = app/'Settings.bundle'
    source = ROOT/'ScopeDesk/iPad/Settings.bundle'
    require(plistlib.loads((settings/'Root.plist').read_bytes()) ==
            plistlib.loads((source/'Root.plist').read_bytes()), 'Unexpected iPad Settings preferences')
    for locale in ('en', 'zh-Hans'):
        require((settings/(locale+'.lproj')/'Root.strings').is_file(), f'Missing {locale} iPad Settings')
    platform = 'IOSSIMULATOR' if simulator else 'IOS'
    binary(app/'PXIeHost', platform)
    if (app/'PXIeHost.debug.dylib').is_file():
        binary(app/'PXIeHost.debug.dylib', platform)
    require(not any(app.rglob('*.cfg')) and not any(app.rglob('Topaz*.h')), 'Loose private inputs in app')
    extensions = list(app.rglob('*.dext'))
    if mini:
        require(not extensions and not (app/'SystemExtensions').exists(), 'Unexpected driver on iPad mini')
        for exe in [app/'PXIeHost', app/'PXIeHost.debug.dylib']:
            if exe.is_file():
                linked = subprocess.check_output(['xcrun','otool','-L',exe],text=True)
                require(not re.search(r'/(IOKit|DriverKit|PCIDriverKit|SystemExtensions)\.framework/',linked),
                        'A hardware framework is linked to the mini app')
        if signed:
            require(not simulator, 'A development signature requires a physical device target')
            rights = entitlements(app)
            profile = plistlib.loads(subprocess.check_output(
                ['security','cms','-D','-i',app/'embedded.mobileprovision']))
            with tempfile.TemporaryDirectory() as temp:
                prefix = Path(temp)/'signer'
                subprocess.run(['codesign','-d','--extract-certificates='+str(prefix),app],check=True)
                mini_signing(rights, profile, (Path(temp)/'signer0').read_bytes())
        return
    if simulator:
        require(not extensions and not signed, 'The simulator must be offline')
        return
    probe = app/'SystemExtensions/PXIeProbe.dext'
    require(extensions == [probe], 'Expected one embedded iPad driver')
    driver = info(probe, DRIVER, 'DEXT', 'PXIeProbe', 'DriverKit')
    require(driver['CFBundleVersion'] == host['CFBundleVersion'] and driver['PXIeChassisBound'] is capture,
            'Driver and host are inconsistent')
    personalities = driver['IOKitPersonalities']
    require(list(personalities) == ['PXIeProbe'], 'Unexpected driver personalities')
    personality = personalities['PXIeProbe']
    matches = {k: v for k, v in personality.items() if k.startswith('IOPCI') and k.endswith('Match')}
    require(matches == CLIENT_MATCH and personality['IOProviderClass'] == 'IOPCIDevice' and
            personality['IOUserClass'] == 'PXIeProbe' and personality['IOUserServerName'] == DRIVER and
            personality['IOPCITunnelCompatible'] is True, 'Unexpected Thunderbolt matching rules')
    require(('PXIeClientProperties' in personality) == capture, 'Unexpected user client configuration')
    if capture:
        rights = personality['PXIeClientProperties']['IOServiceDEXTEntitlements']
        require(personality['PXIeHostApplicationIdentifier'] == TEAM + '.' + HOST and
                rights == [['application-identifier', 'com.apple.developer.team-identifier', CLIENT_RIGHT]],
                'Unexpected iPad user client policy')
    binary(probe/'PXIeProbe', 'DRIVERKIT', capture)
    if signed:
        signing(entitlements(app), entitlements(probe))


if __name__ == '__main__':
    os.environ.setdefault('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=MODES)
    parser.add_argument('app', type=Path)
    parser.add_argument('--signed', action='store_true', help='Also verify signatures and actual entitlements')
    args = parser.parse_args()
    try:
        verify(args.app, args.mode, args.signed)
        print('Verified ScopeDesk iPad', args.mode, 'bundle and signatures' if args.signed else 'bundle (structure only)')
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        sys.exit(f'ScopeDesk iPad: {error}')
