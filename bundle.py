"""Build unsigned bundles. Provisioning requires Apple-approved identifiers."""
import os
from pathlib import Path
import plistlib
import shutil

BUILD = Path('build')
MATCH = dict(IOPCIClassMatch='0x11800000&0xffffff00',
             IOPCIPrimaryMatch='0xc4c41093',
             IOPCISecondaryMatch='0x76d01093 0x76d11093')
CLIENT_MATCH = dict(MATCH, IOPCISecondaryMatch='0x76d01093')
CLIENT_ACCESS = 'com.apple.developer.driverkit.allow-any-userclient-access'
CLIENT_PROPERTIES = dict(IOClass='IOUserUserClient', IOUserClass='PXIeClient',
                         IOServiceDEXTEntitlements=[['com.apple.application-identifier',
                                                    'com.apple.developer.team-identifier',
                                                    'com.apple.developer.system-extension.install']])
CLIENT = os.getenv('TOPAZ_CLIENT') == '1'
FLEET = os.getenv('TOPAZ_FLEET') == '1'
# Both halves must advertise the single-input converter protocol.
FLEET_BUILDS = {'APPL': '489', 'DEXT': '489'}
RECONNECT = os.getenv('TOPAZ_RECONNECT') == '1'
SURVEY = os.getenv('TOPAZ_SURVEY') == '1'
TARGET = os.getenv('TOPAZ_CARD')
TOMIC = os.getenv('TOPAZ_TOMIC') == '1'
FIFO = os.getenv('TOPAZ_FIFO') == '1'
RESPONSE = os.getenv('TOPAZ_RESPONSE') == '1'
DMA_MAP = os.getenv('TOPAZ_DMA_MAP') == '1'
DMA_LINK = os.getenv('TOPAZ_DMA_LINK') == '1'
DMA_WIDE = os.getenv('TOPAZ_DMA_WIDE') == '1'
DMA_STAMP = os.getenv('TOPAZ_DMA_STAMP') == '1'
VERSION = (('309', '1.308') if DMA_STAMP else ('17', '1.16') if DMA_WIDE else ('16', '1.15') if DMA_LINK else ('15', '1.14') if DMA_MAP else ('14', '1.13') if RESPONSE else ('13', '1.12') if FIFO else ('11', '1.10') if TOMIC else
           ('9', '1.8') if CLIENT and SURVEY else ('7', '1.6') if CLIENT else ('4', '1.3'))


def bundle(path, name, identifier, kind, **extra):
    contents = path / 'Contents'
    (contents / 'MacOS').mkdir(parents=True, exist_ok=True)
    shutil.copy2(BUILD / name, contents / 'MacOS' / name)
    # Host-only releases keep the original fleet extension and wire ABI.
    build = FLEET_BUILDS[kind] if FLEET else VERSION[0]
    info = dict(CFBundleIdentifier=identifier, CFBundleName=extra.get("CFBundleDisplayName", name),
                CFBundleExecutable=name, CFBundlePackageType=kind,
                CFBundleVersion=os.environ.get('BUILD_NUMBER', build),
                CFBundleShortVersionString=VERSION[1], **extra)
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))


def desk_document_types():
    """The driver host writes SD200 files. Standalone ScopeDesk imports the same types."""
    source = plistlib.loads(Path("ScopeDesk/Info.plist").read_bytes())
    types = source["UTImportedTypeDeclarations"]
    identifiers = {entry["UTTypeIdentifier"] for entry in types}
    viewers = [entry for entry in source["CFBundleDocumentTypes"] if
               set(entry.get("LSItemContentTypes", ())) == identifiers]
    if (not identifiers or len(identifiers) != len(types) or len(viewers) != 1
            or any(not i.startswith("com.allegro.scopedesk.sd200.") for i in identifiers)):
        raise ValueError("Invalid SD200 document types")
    waveform = "com.allegro.scopedesk.waveform"
    types = [*types, dict(UTTypeIdentifier=waveform, UTTypeDescription="ScopeDesk Recording",
                          UTTypeConformsTo=["public.data"],
                          UTTypeTagSpecification={"public.filename-extension": ["scope"]})]
    viewers.append(dict(CFBundleTypeName="ScopeDesk Recording", CFBundleTypeRole="Viewer",
                        LSHandlerRank="Owner", LSItemContentTypes=[waveform]))
    # The installer build number may differ from the supported driver ABI.
    return dict(CFBundleDisplayName="ScopeDesk", CFBundleIconFile="ScopeDesk.icns",
                SD200NativeDesk=True, SD200DeskLinkVersion=int(VERSION[0]),
                **(dict(PXIeFleetProtocol=1) if FLEET else {}),
                SD200RAMPreview="windows-1", SD200RAMForward="frames-1", CFBundleDocumentTypes=viewers,
                UTExportedTypeDeclarations=types)


def desk_resources(app):
    """Install the two offline manuals for both full and host-only builds."""
    resources = app / 'Contents/Resources'
    resources.mkdir(parents=True, exist_ok=True)
    shutil.copy2(BUILD / 'ScopeDesk.icns', resources)
    for language in ('en', 'zh-Hans'):
        root = Path('ScopeDesk') if language == 'zh-Hans' else Path('ScopeDesk/Manual/en')
        dest = app / 'Contents/Resources' / (language + '.lproj') / 'Manual'
        (dest / 'Docs').mkdir(parents=True,exist_ok=True)
        for source in (root / 'README.md', *(root / 'Docs').glob('*.md')):
            shutil.copy2(source, dest / source.relative_to(root))


def refresh_desk(app):
    desk_resources(app)
    path = app / 'Contents/Info.plist'
    info = plistlib.loads(path.read_bytes())
    # A host-only rebuild preserves the signed extension and any custom
    # build number. Advance the matching stock app independently.
    probes = list((app / "Contents/Library/SystemExtensions").glob("*.dext/Contents/Info.plist"))
    probe_build = plistlib.loads(probes[0].read_bytes()).get("CFBundleVersion") if len(probes) == 1 else None
    if info.get("PXIeFleetProtocol") == 1:
        stock = info.get("CFBundleVersion")
        if probe_build == FLEET_BUILDS["DEXT"] and stock in {str(n) for n in range(int(probe_build), int(FLEET_BUILDS["APPL"]))}:
            info["CFBundleVersion"] = FLEET_BUILDS["APPL"]
        elif probe_build == "471" and stock in {str(n) for n in range(471, 488)}:
            info["CFBundleVersion"] = "487"
        elif probe_build == "468" and stock in {"468", "469", "470"}:
            info["CFBundleVersion"] = "470"
        elif probe_build == "466" and stock in {"466", "467"}:
            info["CFBundleVersion"] = "467"
        elif probe_build == "458" and stock in {str(n) for n in range(458, 466)}:
            info["CFBundleVersion"] = "465"
        elif probe_build == "454" and stock in {str(n) for n in range(454, 458)}:
            # The last stock host before the per-timeout DMA diagnostics.
            info["CFBundleVersion"] = "457"
        elif probe_build == "436" and stock in {str(n) for n in range(436, 449)}:
            # The last stock host for the extended-rate dual-input driver.
            info["CFBundleVersion"] = "448"
        elif probe_build == "420" and stock in {str(n) for n in range(420, 434)}:
            # A desk-only refresh cannot add converter mode to v420.
            info["CFBundleVersion"] = "434"
    documents = desk_document_types()
    info.update(CFBundleName="ScopeDesk", CFBundleDisplayName="ScopeDesk", CFBundleIconFile="ScopeDesk.icns",
                CFBundleDocumentTypes=documents["CFBundleDocumentTypes"],
                UTExportedTypeDeclarations=documents["UTExportedTypeDeclarations"])
    path.write_bytes(plistlib.dumps(info))


if __name__ == '__main__':
    host = os.getenv('HOST_ID', 'local.pxie.PXIeHost')
    driver = host + '.probe'
    app = BUILD / 'PXIeHost.app'
    extensions = app / 'Contents/Library/SystemExtensions'
    for previous in extensions.glob('*.dext'):
        if previous.name != driver + '.dext':
            raise SystemExit('Another extension is present. Move build/PXIeHost.app to a backup directory first')
    match = CLIENT_MATCH if CLIENT or RECONNECT else MATCH
    if CLIENT and TARGET not in ('A', 'B', 'AB'):
        raise SystemExit('Explicitly set TOPAZ_CARD')
    description = (f'Identify NI PXIe-5160 digitizers. Allow one explicit volatile FPGA load per selected card ({TARGET}).'
                   if CLIENT else 'Identify connected NI PXIe-5160 digitizers.')
    if FLEET:
        if not (RECONNECT and CLIENT and DMA_STAMP and TARGET == 'AB'):
            raise SystemExit('Acquisition groups require the complete chassis-bound driver')
        description = 'Identify selected PXIe-5160 modules and initialize them individually on request.'
    if SURVEY:
        if not CLIENT:
            raise SystemExit('The capability-table build requires a signed host binding')
        description += ' Inspect status and read the board capability table once on request.'
    if TOMIC:
        if not SURVEY:
            raise SystemExit('Board startup requires capability checks')
        description += ' Initialize the two-input 5160 and align its ADC once per card on explicit request.'
    if FIFO:
        if not TOMIC:
            raise SystemExit('FIFO checks require board startup support')
        description += ' Verify a 96-word test pattern and allow up to 64 separate manually requested raw previews per card.'
    if RESPONSE:
        if not FIFO or TARGET != 'AB':
            raise SystemExit('Offset response tests require dual-board FIFO')
        description += ' One fixed seven-record offset response check per card on request with inputs disconnected.'
    if DMA_MAP:
        if not RESPONSE or TARGET != 'AB':
            raise SystemExit('Mapping tests require the dual-board offset response build')
        description += ' Inspect idle DMA registers and test DriverKit buffer mappings on request, without bus mastering.'
    if DMA_LINK:
        if not DMA_MAP:
            raise SystemExit('Descriptor checks require the mapping self-test')
        description += ' Separately, allow one DMA link fetch with bus mastering and both data streams disabled on explicit request.'
    if DMA_WIDE:
        if not DMA_LINK:
            raise SystemExit('Dual-chain checks require the descriptor fetch self-test build')
        description += ' Uses two bounded links and temporarily sets the NI 64-bit DMA address modes.'
    if DMA_STAMP:
        if not DMA_WIDE:
            raise ValueError('timestamp diagnostic requires both link pages')
        description += (' Prepare with all cables disconnected. Signed requests can acquire full-rate records, '
                        'stream to RAM with finite DMA grants and adjust the sampling clock. Only an explicit '
                        'probe or PFI 1 calibration request enables timed or continuous square-wave output.')
    if FLEET:
        description = ('Automatically initialize supported PXIe-5160 modules for high-impedance Live acquisition. '
                       'Only run the optional full self-test with all external cables disconnected. '
                       'PFI 1 output requires an explicit request.')
    desk = os.getenv('TOPAZ_DESK') == '1'
    if desk:
        if not CLIENT or not DMA_STAMP or TARGET != 'AB':
            raise SystemExit('Bundled ScopeDesk requires the dual-board DMA host')
        desk_resources(app)
    bundle(app, 'PXIeHost', host, 'APPL', LSMinimumSystemVersion='13.0',
           NSSystemExtensionUsageDescription=description, **(desk_document_types() if desk else {}))
    if DMA_STAMP and TARGET == 'AB':
        helpers = app / 'Contents/Helpers'
        helpers.mkdir(exist_ok=True)
        shutil.copy2(BUILD / 'PXIeAccessCheck', helpers / 'PXIeAccessCheck')
    personality = dict(CFBundleIdentifier=driver, IOClass='IOUserService',
                       IOProviderClass='IOPCIDevice', IOUserClass='PXIeProbe',
                       IOUserServerName=driver, IOPCITunnelCompatible=True, **match)
    probe = {'com.apple.developer.driverkit': True,
             'com.apple.developer.driverkit.transport.pci': [match]}
    if CLIENT:
        personality['PXIeClientProperties'] = CLIENT_PROPERTIES
        personality['PXIeHostApplicationIdentifier'] = os.environ['TEAM_ID'] + '.' + host
        probe[CLIENT_ACCESS] = True
    bundle(app / 'Contents/Library/SystemExtensions' / (driver + '.dext'),
           'PXIeProbe', driver, 'DEXT', IOKitPersonalities=dict(PXIeProbe=personality),
           OSBundleUsageDescription=description, **(dict(PXIeTargets=TARGET) if CLIENT else {}),
           **(dict(PXIeChassisBound=True) if RECONNECT else {}),
           **(dict(PXIeFleetProtocol=1) if FLEET else {}))
    for name, values in [
        ('Host', {'com.apple.developer.system-extension.install': True}),
        ('Probe', probe)
    ]:
        (BUILD / (name + '.entitlements')).write_bytes(plistlib.dumps(values))
