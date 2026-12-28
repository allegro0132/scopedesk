"""Generate a local Xcode project from the same source lists as the signed Mac client."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from bundle import CLIENT_MATCH

HOST = 'com.allegro.pxiehost'
DRIVER = HOST + '.probe'
TEAM = 'XMK4M33WP7'
CLIENT_RIGHT = 'com.apple.developer.driverkit.communicates-with-drivers'
PCI_RIGHT = 'com.apple.developer.driverkit.transport.pci'
MODES = ('device', 'simulator', 'capture', 'mini', 'mini-simulator')


def write(path, data):
    path.parent.mkdir(exist_ok=True, parents=True)
    if not path.is_file() or path.read_bytes() != data:
        path.write_bytes(data)


def plist(path, value):
    write(path, plistlib.dumps(value, sort_keys=False))


def resources(out, mode):
    capture = mode == 'capture'
    mini = mode.startswith('mini')
    mac = plistlib.loads((ROOT / 'ScopeDesk/Info.plist').read_bytes())
    version = int(mac['CFBundleVersion'])
    build = str(int(os.getenv('IPAD_BUILD_NUMBER', version * 10 + int(capture))))
    if not 0 < int(build) <= 999999999:
        raise ValueError('Invalid IPAD_BUILD_NUMBER')
    common = dict(CFBundleIdentifier='$(PRODUCT_BUNDLE_IDENTIFIER)', CFBundleName='$(PRODUCT_NAME)',
                  CFBundleExecutable='$(EXECUTABLE_NAME)', CFBundleDevelopmentRegion='en',
                  CFBundleInfoDictionaryVersion='6.0', CFBundleVersion=build,
                  CFBundleShortVersionString=f'1.0.{version}')
    declarations = [item for item in mac['UTImportedTypeDeclarations']
                    if not item['UTTypeIdentifier'].endswith('.pxgroup')]
    for ext in ('scope', 'pxcap', 'sigmf-meta'):
        declarations.append(dict(UTTypeIdentifier='com.allegro.scopedesk.' + ('waveform' if ext == 'scope' else ext),
                                 UTTypeDescription='ScopeDesk ' + ext, UTTypeConformsTo=['public.data'],
                                 UTTypeTagSpecification={'public.filename-extension': [ext]}))
    kinds = [item['UTTypeIdentifier'] for item in declarations] + ['public.comma-separated-values-text', 'com.microsoft.waveform-audio']
    plist(out/'Info.plist', dict(**common, CFBundlePackageType='APPL', CFBundleDisplayName='ScopeDesk',
          CFBundleLocalizations=['en', 'zh-Hans'], UILaunchScreen={}, UIFileSharingEnabled=True,
          LSSupportsOpeningDocumentsInPlace=True, UIUserInterfaceStyle='Dark',
          UISupportedInterfaceOrientations=['UIInterfaceOrientation' + value for value in
            ['Portrait', 'PortraitUpsideDown', 'LandscapeLeft', 'LandscapeRight']],
          UIApplicationSceneManifest=dict(UIApplicationSupportsMultipleScenes=False),
          CFBundleDocumentTypes=[dict(CFBundleTypeName='ScopeDesk', CFBundleTypeRole='Viewer',
                                      LSHandlerRank='Alternate', LSItemContentTypes=kinds)],
          UTExportedTypeDeclarations=declarations, SD200NativeDesk=not mini, SD200AcquisitionDriver=capture,
          SD200PlaybackOnly=mini,
          SD200DeskLinkVersion=version))
    assets = out/'Assets.xcassets'
    info = dict(version=1, author='xcode')
    write(assets/'Contents.json', json.dumps(dict(info=info)).encode())
    write(assets/'AppIcon.appiconset/Contents.json', json.dumps(dict(info=info,
          images=[dict(idiom='universal', platform='ios', size='1024x1024', filename='ScopeDesk.png')])).encode())
    if mini:
        return
    plist(out/'App.entitlements', {CLIENT_RIGHT: True})
    plist(out/'Probe.entitlements', {'com.apple.developer.driverkit': True, PCI_RIGHT: [CLIENT_MATCH]})
    personality = dict(CFBundleIdentifier=DRIVER, IOClass='IOUserService', IOProviderClass='IOPCIDevice',
                       IOUserClass='PXIeProbe', IOUserServerName=DRIVER, IOPCITunnelCompatible=True,
                       **CLIENT_MATCH)
    if capture:
        personality.update(PXIeHostApplicationIdentifier=TEAM + '.' + HOST,
                           PXIeClientProperties=dict(IOClass='IOUserUserClient', IOUserClass='PXIeClient',
                             IOServiceDEXTEntitlements=[['application-identifier',
                               'com.apple.developer.team-identifier', CLIENT_RIGHT]]))
    plist(out/'Probe.plist', dict(**common, CFBundlePackageType='DEXT',
          OSBundleUsageDescription='Connect to two PXIe-5160 digitizers over Thunderbolt for ' +
            ('initialization and waveform acquisition.' if capture else 'read-only PCI identification.'),
          IOKitPersonalities=dict(PXIeProbe=personality), PXIeChassisBound=capture,
          **({'PXIeTargets': 'AB'} if capture else {})))


def capture_inputs(out):
    # The capture project may be compiled repeatedly from Xcode. Verify the
    # original firmware and both pins when generating it, and pin those exact
    # four files for every subsequent Xcode build, including a re-link.
    from binding import check
    path = out/'private'
    check(path)
    return input_manifest(path, ['iPad.json', 'TopazTarget.h', 'TopazChassis.h', 'topaz.cfg'])


def input_manifest(path, names):
    inputs = ['$(SRCROOT)/private/' + name for name in names]
    commands = ['set -eu', '''check_input() {
    if [ ! -f "$1" ] || [ -L "$1" ]; then
        echo "error: Capture inputs must be private regular files" >&2
        exit 1
    fi
    case "$(/usr/bin/stat -f %Lp "$1")" in
        400|600) ;;
        *) echo "error: Unexpected permissions on private capture input" >&2; exit 1 ;;
    esac
    sum=$(/usr/bin/shasum -a 256 < "$1")
    if [ "${sum%% *}" != "$2" ]; then
        echo "error: Private inputs changed. Verify the binding and regenerate the capture project." >&2
        exit 1
    fi
}''']
    for i, name in enumerate(names):
        digest = hashlib.sha256((path/name).read_bytes()).hexdigest()
        commands.append(f'check_input "$SCRIPT_INPUT_FILE_{i}" "{digest}"')
    return inputs, '\n'.join(commands) + '\n'


def project(out, mode, files, flags):
    simulator = mode.endswith('simulator')
    mini = mode.startswith('mini')
    embed_driver = not simulator and not mini
    if mini and (flags or any(Path(p).name in ('TopazClient.swift','SD200Native.swift',
                     'PadHardware.swift', 'PadAcquisition.swift', 'PadDriverAccess.swift') for p in files)):
        raise ValueError('The iPad mini target cannot include a hardware client')
    # The project is disposable. Stable IDs keep Xcode breakpoints and user
    # choices intact when regenerating after adding a file to swift.sh.
    objects = {}

    def obj(kind, key, **fields):
        uid = hashlib.sha256((kind + ':' + key).encode()).hexdigest()[:24].upper()
        if uid in objects:
            raise ValueError(f'Duplicate project object {key}')
        objects[uid] = dict(isa=kind, **fields)
        return uid

    def configs(name, settings):
        choices = []
        for configuration in ['Debug', 'Release']:
            values = dict(settings)
            if name == 'ScopeDesk':
                values['SWIFT_OPTIMIZATION_LEVEL'] = '-Onone' if configuration == 'Debug' else '-O'
                if configuration == 'Debug':
                    values['SWIFT_ACTIVE_COMPILATION_CONDITIONS'] += ' DEBUG'
            choices.append(obj('XCBuildConfiguration', name+configuration, name=configuration, buildSettings=values))
        return obj('XCConfigurationList', name, defaultConfigurationName='Release',
                   defaultConfigurationIsVisible='0', buildConfigurations=choices)

    groups = {}

    def file(path, kind):
        path = Path(path).resolve()
        relative = os.path.relpath(path, out)
        ref = obj('PBXFileReference', relative, path=relative, sourceTree='SOURCE_ROOT', lastKnownFileType=kind)
        group = str(path.parent.relative_to(ROOT)) if path.is_relative_to(ROOT) else 'Generated'
        groups.setdefault(group, []).append(ref)
        return obj('PBXBuildFile', relative, fileRef=ref)

    def product(name, kind):
        return obj('PBXFileReference', name, explicitFileType=kind, includeInIndex='0',
                   path=name, sourceTree='BUILT_PRODUCTS_DIR')

    targets, dependencies, products = [], [], []
    settings_bundle = file(ROOT/'ScopeDesk/iPad/Settings.bundle', 'wrapper.plug-in')
    phases = [obj('PBXSourcesBuildPhase', 'App', files=[file(path, 'sourcecode.swift') for path in files]),
              obj('PBXResourcesBuildPhase', 'App', files=[
                  file(out/'Assets.xcassets', 'folder.assetcatalog'), settings_bundle])]
    if embed_driver:
        capture = mode == 'capture'
        driver = product('PXIeProbe.dext', 'wrapper.driver-extension')
        products.append(driver)
        sources = []
        for name in (['PXIeProbe', 'PXIeClient'] if capture else ['PXIeProbe']):
            sources += [file(ROOT/f'Driver/{name}.cpp', 'sourcecode.cpp.cpp'),
                        file(out/f'iig/{name}.iig.cpp', 'sourcecode.cpp.cpp')]
        definitions = ['PXIE_IPAD=1']
        linker = ['-framework', 'DriverKit', '-framework', 'PCIDriverKit']
        includes = ['$(SRCROOT)/iig']
        driver_phases = []
        if capture:
            paths, script = capture_inputs(out)
            driver_phases.append(obj('PBXShellScriptBuildPhase', 'Verify', name='Verify private capture inputs',
                                     files=[], inputPaths=paths, outputPaths=[], alwaysOutOfDate='1',
                                     shellPath='/bin/sh', shellScript=script, showEnvVarsInLog='0'))
            includes.append('$(SRCROOT)/private')
            definitions += [flag + '=1' for flag in flags if flag not in ('PXIE_NATIVE_DESK', 'PXIE_TOPAZ_A', 'PXIE_TOPAZ_B')]
            definitions += ['PXIE_PIN_CHASSIS=1', 'PXIE_CHECK_FPGA=1']
            linker += ['-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__pxiecfg',
                       '-Xlinker', '$(SRCROOT)/private/topaz.cfg']
        probe = obj('PBXNativeTarget', 'Probe', name='PXIeProbe', productName='PXIeProbe',
                    productType='com.apple.product-type.driver-extension', productReference=driver,
                    buildPhases=driver_phases+[obj('PBXSourcesBuildPhase', 'Probe', files=sources)], dependencies=[],
                    buildConfigurationList=configs('Probe', dict(
                        SDKROOT='driverkit', SUPPORTED_PLATFORMS='driverkit', DRIVERKIT_DEPLOYMENT_TARGET='23.0',
                        SKIP_INSTALL='YES', PRODUCT_NAME='PXIeProbe', PRODUCT_BUNDLE_IDENTIFIER=DRIVER,
                        CODE_SIGN_ENTITLEMENTS='Probe.entitlements', INFOPLIST_FILE='Probe.plist',
                        CLANG_CXX_LANGUAGE_STANDARD='c++17', GCC_ENABLE_CPP_EXCEPTIONS='NO', GCC_ENABLE_CPP_RTTI='NO',
                        GCC_PREPROCESSOR_DEFINITIONS=definitions, GCC_OPTIMIZATION_LEVEL='2',
                        HEADER_SEARCH_PATHS=includes, OTHER_LDFLAGS=linker)))
        targets.append(probe)
        dependencies.append(obj('PBXTargetDependency', 'Probe', target=probe))
        phases.append(obj('PBXCopyFilesBuildPhase', 'Embed', name='Embed Driver Extensions',
                          dstPath='$(SYSTEM_EXTENSIONS_FOLDER_PATH)', dstSubfolderSpec='16',
                          files=[obj('PBXBuildFile', 'Embed', fileRef=driver,
                                     settings=dict(ATTRIBUTES=['RemoveHeadersOnCopy']))]))
    app = product('ScopeDesk.app', 'wrapper.application')
    products.append(app)
    platform = 'iphonesimulator' if simulator else 'iphoneos'
    app_flags = [*flags, 'PXIE_PAD_SIMULATOR' if simulator else 'PXIE_PAD_DEVICE']
    if mini:
        app_flags.append('PXIE_PAD_MINI')
    settings = dict(SDKROOT=platform, SUPPORTED_PLATFORMS=platform,
                    IPHONEOS_DEPLOYMENT_TARGET='17.0', TARGETED_DEVICE_FAMILY='2', SUPPORTS_MACCATALYST='NO',
                    SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD='NO', PRODUCT_NAME='ScopeDesk', EXECUTABLE_NAME='PXIeHost',
                    PRODUCT_BUNDLE_IDENTIFIER=HOST, INFOPLIST_FILE='Info.plist',
                    ASSETCATALOG_COMPILER_APPICON_NAME='AppIcon', SWIFT_VERSION='5.0',
                    SWIFT_ACTIVE_COMPILATION_CONDITIONS=' '.join(app_flags), SWIFT_COMPILATION_MODE='wholemodule',
                    SWIFT_OBJC_BRIDGING_HEADER='$(SRCROOT)/../../../ScopeDesk/iPad/Bridge.h')
    if not mini:
        settings.update(SWIFT_INCLUDE_PATHS=['$(SRCROOT)/../../../ScopeDesk/iPad/IOKit'],
                        OTHER_LDFLAGS=['-framework', 'IOKit'])
    if embed_driver:
        settings['CODE_SIGN_ENTITLEMENTS'] = 'App.entitlements'
    targets.insert(0, obj('PBXNativeTarget', 'App', name='ScopeDesk', productName='ScopeDesk',
                          productType='com.apple.product-type.application', productReference=app,
                          buildPhases=phases, dependencies=dependencies, buildConfigurationList=configs('ScopeDesk', settings)))
    if simulator:
        ui = product('PadUITests.xctest', 'wrapper.cfbundle')
        products.append(ui)
        test_file = file(ROOT / 'ScopeDesk/iPad/Tests/PadUITests.swift', 'sourcecode.swift')
        test_phases = [obj('PBXSourcesBuildPhase', 'UITests', files=[test_file])]
        if mini:
            # Let UI tests find the same localized labels as the system Settings app.
            labels = obj('PBXBuildFile', 'SettingsLabels', fileRef=objects[settings_bundle]['fileRef'])
            test_phases.append(obj('PBXResourcesBuildPhase', 'UITests', files=[labels]))
        tests = obj('PBXNativeTarget', 'UITests', name='PadUITests', productName='PadUITests',
                    productType='com.apple.product-type.bundle.ui-testing', productReference=ui,
                    dependencies=[obj('PBXTargetDependency', 'App', target=targets[0])],
                    buildPhases=test_phases,
                    buildConfigurationList=configs('UITests', dict(
                        SDKROOT='iphonesimulator', SUPPORTED_PLATFORMS='iphonesimulator',
                        IPHONEOS_DEPLOYMENT_TARGET='17.0', TARGETED_DEVICE_FAMILY='2',
                        SWIFT_ACTIVE_COMPILATION_CONDITIONS='PXIE_PAD_MINI' if mini else '',
                        GENERATE_INFOPLIST_FILE='YES', SWIFT_VERSION='5.0', PRODUCT_NAME='PadUITests',
                        PRODUCT_BUNDLE_IDENTIFIER=HOST + '.uitests', TEST_TARGET_NAME='ScopeDesk')))
        targets.append(tests)
        test_scheme(out, targets[0], tests)
    pg = obj('PBXGroup', 'Products', name='Products', sourceTree='<group>', children=products)
    folders = [obj('PBXGroup', key, name=key, sourceTree='<group>', children=children)
               for key, children in sorted(groups.items())]
    main = obj('PBXGroup', 'Main', sourceTree='<group>', children=folders + [pg])
    root = obj('PBXProject', 'project', mainGroup=main, targets=targets, productRefGroup=pg,
               projectDirPath='', projectRoot='', knownRegions=['en', 'zh-Hans'], developmentRegion='en',
               compatibilityVersion='Xcode 14.0', buildConfigurationList=configs('Project',
               dict(DEVELOPMENT_TEAM=TEAM, CODE_SIGN_STYLE='Automatic', CLANG_ENABLE_MODULES='YES',
                    ENABLE_USER_SCRIPT_SANDBOXING='YES', ARCHS='arm64')))
    plist(out/'ScopeDesk.xcodeproj/project.pbxproj', dict(archiveVersion='1', objectVersion='56',
          classes={}, objects=objects, rootObject=root))


def test_scheme(out, app, tests):
    def ref(uid, name, ext):
        return (f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid}" '
                f'BuildableName="{name}.{ext}" BlueprintName="{name}" '
                'ReferencedContainer="container:ScopeDesk.xcodeproj"/>')
    executable = ref(app, 'ScopeDesk', 'app')
    target = ref(tests, 'PadUITests', 'xctest')
    scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES"
          buildForArchiving="YES" buildForAnalyzing="YES">{executable}</BuildActionEntry>
      <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO"
          buildForArchiving="NO" buildForAnalyzing="NO">{target}</BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" shouldUseLaunchSchemeArgsEnv="YES">
    <Testables><TestableReference skipped="NO">{target}</TestableReference></Testables>
  </TestAction>
  <LaunchAction buildConfiguration="Debug" launchStyle="0" useCustomWorkingDirectory="NO">
    <BuildableProductRunnable runnableDebuggingMode="0">{executable}</BuildableProductRunnable>
  </LaunchAction>
  <ProfileAction buildConfiguration="Release"/>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release"/>
</Scheme>
'''
    write(out/'ScopeDesk.xcodeproj/xcshareddata/xcschemes/ScopeDesk.xcscheme', scheme.encode())


if __name__ == '__main__':
    args = argparse.ArgumentParser()
    args.add_argument('mode', choices=MODES)
    args.add_argument('files', nargs='+')
    options = args.parse_args()
    out = ROOT/'build'/'ScopeDesk-iPad'/options.mode
    sources = [p for p in options.files if p.endswith('.swift')]
    conditions = [arg for arg in options.files if arg.startswith('PXIE_')]
    resources(out, options.mode)
    project(out, options.mode, sources, conditions)
