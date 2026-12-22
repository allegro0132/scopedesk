#!/usr/bin/env python3
"""Validate a specific NI-SCOPE MX release locally without installing it.

Only reads the regular members listed below, after checking the whole .deb.
No package scripts, ELF binaries or kernel modules are ever run.
"""
import argparse
import hashlib
import io
import json
from pathlib import Path
import struct
import tarfile


MIRROR = 'https://download.ni.com/ni-linux-desktop/2026/Q4/deb/ni/jammy/'
RELEASE = '26.8.0.49388-0+f236'
FPGA = 'usr/share/ni-scope/fpgaFiles/'
LIB = 'usr/lib/x86_64-linux-gnu/'
PACKAGES = {
    f'ni-scope-daqmx_{RELEASE}_all.deb': (
        8958286, 'dfae89bb547497ddcfd06f6c9cab53b2d608a8fdb6a90aa6cb527c1772ffafe2',
        {'mir': 'usr/local/natinst/share/ni-modinst/niScopeRegistration.mir',
         'cfg': FPGA + 'ni5162/5162.cfg', 'other': FPGA + 'ni5155/5155.cfg'}),
    f'ni-scope-daqmx-libs_{RELEASE}_amd64.deb': (
        2570482, '2577f0dc1a29b07516681b96f166bdd9f6923d8f61e14f29f5d47adc38a2fdb9',
        {'inf': 'etc/nipal/devinit.d/niscope_mx.inf',
         'dict': LIB + 'ni-mxs/DataDictionaries/libnihsddd.so',
         'runtime': LIB + 'libnihsdru.so.26.8.0',
         'engine': LIB + 'libnihsdeu.so.26.8.0'}),
    f'ni-scope-daqmx-dkms_{RELEASE}_amd64.deb': (
        1301476, 'bca6601c6e61bac0e9573ff69cb4e8514508ff92cdb72963b7e6aa05ffd8b8fd',
        {'driver': 'usr/src/nihsdrk-26.8.0f236/nihsdrk-bin.o_shipped'}),
    'ni-pal-dkms_26.8.0.49360-0+f208_amd64.deb': (
        232790, 'e67a49772de67751a7ab22b6505041d9bfab61b16fedde5cb0107043f87bdaf9',
        {'pal': 'usr/src/nipalk-26.8.0f208/nipalk-bin.o_shipped'}),
}
FILE_SHA256 = 'e9fabe7927df70d8e16fb13f7592c16a4cebbb4d6b7a232227e05a1f5bf87eff'
PAYLOAD_SHA256 = '4036dac43f09ddb00cf57e23d8ac3c83b5249456ac6332a037e637060c4b87e3'


def require(ok, why):
    if not ok:
        raise ValueError(why)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def deb_data(blob):
    """Read the one standard short-name ar member this pinned release uses."""
    require(blob.startswith(b'!<arch>\n'), 'Not an ar archive')
    pos = 8
    while pos + 60 <= len(blob):
        hdr = blob[pos:pos + 60]
        size = int(hdr[48:58])
        pos += 60
        require(hdr[58:] == b'\x60\n' and 0 <= size <= len(blob) - pos, 'Bad ar member')
        if hdr[:16].rstrip(b' /') == b'data.tar.xz':
            return blob[pos:pos + size]
        pos += size + size % 2
    raise ValueError('Missing data.tar.xz')


def inspect_packages(directory):
    return read_pinned_members(directory, PACKAGES)


def read_pinned_members(directory, packages):
    """Read only requested regular members after validating each whole package."""
    result = {}
    for name, (size, digest, members) in packages.items():
        path = directory / name
        with path.open('rb') as stream:
            blob = stream.read(size + 1)
        require(len(blob) == size and sha(blob) == digest, f'{name}: size or SHA-256 mismatch')
        selected = {v: k for k, v in members.items()}
        with tarfile.open(mode='r:xz', fileobj=io.BytesIO(deb_data(blob))) as package:
            for item in package:
                key = selected.get(str(Path(item.name)))
                if key is None:
                    continue
                require(item.isfile() and key not in result, f'{name}: invalid member {item.name}')
                data = package.extractfile(item).read()
                require(len(data) == item.size, f'{name}: truncated {item.name}')
                result[key] = data
        require(members.keys() <= result.keys(), f'{name}: missing member')
    return result


def check_at(data, pos, expected):
    require(data[pos:pos + len(expected)] == expected, f'Unexpected bytes at file offset {pos:#x}')


def imm32(data, pos, opcode):
    """Immediately following operands at known x86-64 instruction boundaries."""
    prefix = bytes.fromhex(opcode)
    check_at(data, pos, prefix)
    return struct.unpack_from('<I', data, pos + len(prefix))[0]


def rip_target(data, pos, opcode):
    displacement = imm32(data, pos, opcode)
    if displacement >= 2**31:
        displacement -= 2**32
    return pos + len(bytes.fromhex(opcode)) + 4 + displacement


def main_path(files):
    check_at(files['dict'], 0, b'\x7fELF\x02\x01')
    d, r = files['dict'], files['runtime']
    require(b'PXIe-5160__2CH_.Cfg,PCI\\VEN_1093&DEV_C4C4&SUBSYS_76D01093' in files['inf'],
            'Missing PCI identity')
    require(b'0x76D0C4C4 // PXIe-5160 2CH' in files['mir'], 'Registration mismatch')
    require(imm32(d, 0x3e4c3, '49c7842450010000') == 0x76d0c4c4, 'Wrong instance')
    name = rip_target(d, 0x3e52b, '488d35')
    check_at(d, name, 'NI PXIe-5160 (2CH)\0'.encode('utf-32le'))
    member = imm32(d, 0x3e597, '498dbc24')
    size = imm32(d, 0x3e5a1, 'ba')
    path = rip_target(d, 0x3e5a6, '488d35')
    require(rip_target(d, 0x3e5ad, 'e8') == 0x2b0f0, 'Unexpected blob constructor')
    require(member == imm32(d, 0x6c6cd, 'be') == 0x480, 'Wrong dictionary member')
    check_at(d, rip_target(d, 0x6c6d2, '488d0d'), b'Main FPGA Path\0')
    attribute = imm32(d, 0x6c6c8, 'ba')
    require(attribute == imm32(r, 0x11ae87, 'be') == 0xb8c00101, 'Wrong attribute')
    directory_end = rip_target(r, 0x11b295, '488d15')
    check_at(r, directory_end - 10, b'fpgaFiles/\0')
    end = rip_target(r, 0x11b2c9, '488d15')
    check_at(r, end - 4, b'.cfg\0')
    stem = d[path:path + size].decode('utf-32le')
    require(stem == 'ni5162/5162\0', 'Unexpected FPGA path')
    check_at(r, 0x155ce2, bytes.fromhex('0fc8c3'))  # bswap eax, ret
    require(imm32(r, 0x155e10, '3d') == 0xdfc00000, 'Unexpected header family')
    return stem[:-1] + r[end-4:end].decode('ascii')


def version_fields(files):
    """Correlate the two transfer results with NI's version interval test."""
    d, r = files['dict'], files['runtime']
    k = memoryview(files['driver'])[0x70:]
    # 5160 2CH -> DHVBase -> HSDBase, with zero-initialized FW versions.
    require(rip_target(d, 0x3e4b4, 'e8') == 0x2b320 and rip_target(d, 0x2b320, 'ff25') == 0x8b978
            and rip_target(d, 0x30cb8, 'e8') == 0x2b260 and rip_target(d, 0x2b260, 'ff25') == 0x8b918,
            'Unexpected base class initialization')
    check_at(d, 0x2fcb4, bytes.fromhex('660fefc00f1183f00300000f118300040000'))
    fields = {}
    for name, attr, offset, label, param, arg, store, cached, load, register in (
        ('Current FW Version', 0x58c00109, 0x400, 0x6c1d2, 0x6c1dc, 0x11bbb5,
         0xd81ee, 0x314, 0xd81d2, 0x20014),
        ('Oldest Compatible FW Version', 0x58c0010a, 0x408, 0x6c264, 0x6c26e, 0x11bc06,
         0xd8253, 0x318, 0xd823b, 0x20018)
    ):
        check_at(d, rip_target(d, label, '488d0d'), name.encode() + b'\0')
        require(imm32(d, param, 'ba') == imm32(r, arg, 'be') == attr
                and imm32(d, param+5, 'be') == offset, 'Unexpected FW attribute')
        require(imm32(k, store, '8983') == cached and imm32(k, load, 'ba') == register,
                'Unexpected FW version read')
        fields[name] = dict(attribute=hex(attr), register=hex(register), dictionaryDefault=0)
    require(imm32(r, 0x11bc33, 'be') == 0x6e, 'Unexpected version check request')
    check_at(k, 0xd5841, bytes.fromhex('418b8c2414030000418b94241803000039d1'))
    return fields


def board_capabilities(files):
    """Cross-check the 26.8 directory format, named fields and SPI read path."""
    k = memoryview(files['driver'])[0x70:]
    d, r = files['dict'], files['runtime']
    versions = {}
    check_at(d, 0x3e586, bytes.fromhex('49c78424f003000001000000'))
    require(imm32(d, 0x6c0f9, 'be') == 0x3f0 and imm32(d, 0x6c159, 'be') == 0x3f8,
            'Unexpected hardware version members')
    for name, attr, label, param, arg, tag in (
        ('Current HW Version', 0x58c00106, 0x6c0fe, 0x6c10e, 0x11bb13, 0x100),
        ('Oldest Compatible HW Version', 0x58c00107, 0x6c170, 0x6c166, 0x11bb64, 0x101),
    ):
        check_at(d, rip_target(d, label, '488d0d'), name.encode() + b'\0')
        require(imm32(d, param, 'ba') == imm32(r, arg, 'be') == attr, 'Unexpected HW attribute')
        versions[name] = dict(attribute=hex(attr), tag=hex(tag), mask=0xff if tag == 0x100 else 0xffff,
                              dictionaryDefault=int(tag == 0x100))
    for off, code in (
        (0xd345b, '0fb647186689068b471c'),         # version pair, low byte then low word
        (0xd3934, '418b55344883c001c1e214'),       # first number of MiB -> bytes
        (0xd3960, '418b5530c1e214'),               # second number of MiB -> bytes
        (0xd64d6, '488d9330030000'), (0xd90f2, '498bb4f430030000'),
        (0xd401d, '0fb750020fb708'),                # tag at +2, value at +0
        (0xd3e2c, '4183ee04b904000000'),            # length -= 4, read trailer as U32
        (0xd3e38, '438d3434'), (0xd3f9f, '4489f24c89fe4889dfe8'),
        (0xd3b6f, '4181e5fc00000025fc000000'),      # directory link mask
        (0xd3bd0, '89c1d1e883e101f7d981e101a00000'),  # reflected CRC
        (0xd25ba, '83e1e083c908'), (0xd2627, '81e2ffffc0ffc1e614'),
        (0xd266b, '81e2ffffff80'), (0xd26a6, '80e6c080ce08'),
        (0xd26e1, 'c1e21089ce81e20000ff0081e6ffff00ff'),
        (0x1be683, '8d5604'), (0x1be783, '8d560c'),
    ):
        check_at(k, off, bytes.fromhex(code))
    registers = [imm32(k, p, '48b9') for p in (0x1b727a, 0x1b7446, 0x1b75ca)]
    base = imm32(k, 0xd6135, '8d88')
    registers.extend([base + 4, base + 12])
    registers.extend(imm32(k, p, 'ba') for p in (0xca4b0, 0xf5401, 0x26a941, 0xdc9b1))
    require(registers == [0xc0, 0xe0, 0x100, 0x584, 0x58c, 0x20010, 0x20100, 0x20e08, 0x20e14],
            'Unexpected inventory register locations')
    require(imm32(k, 0xd31ab, 'be') == 3 and imm32(r, 0x839e0, 'be') == 0x271a,
            'EEPROM read or bank query changed')
    return dict(registers=[hex(p) for p in registers], readOpcode=3, crcReflected='0xa001',
                lengthIncludesTrailer=True, crcTrailerBytes=4,
                hardwareVersions=versions, bankMiBTags=['0x106', '0x107'])


def protocol(files):
    # File offsets of .text and .export in the pinned ET_REL driver. No rebasing
    # or code execution. Confirm selected instructions against the documentation.
    obj = memoryview(files['driver'])
    k, ex = obj[0x70:0x35c400], obj[0x35c400:]
    require(imm32(k, 0xcef86, '3d') == 0x76d0c4c4, 'Wrong driver family')
    require(imm32(k, 0xcefa2, '3d') == 0x76ccc4c4, 'Missing shared board family')
    require(rip_target(k, 0xcef8b, '0f84') == rip_target(k, 0xcefa7, '0f84') == 0xcf660,
            'Board dispatch changed')
    check_at(k, 0xd7c41, bytes.fromhex('833801'))
    check_at(k, 0x1ba15f, bytes.fromhex('c6827801000001'))  # dirty on first use
    check_at(k, 0x159f9b, bytes.fromhex('418b0c24'))       # load one LE32
    check_at(k, 0x159fb8, bytes.fromhex('41f6c51f'))       # offset & 31
    check_at(k, 0xd765c, bytes.fromhex('c1e80283e001'))
    factors = struct.unpack_from('<14Q', files['pal'], 0x620c0 + 0x7e0)
    require(factors[:4] == (10**3, 10**6, 10**9, 10**12)
            and factors[-4:] == (60000, 3600000, 60, 3600), 'Timer conversion table mismatch')
    require(imm32(k, 0xd75a6, 'ba') == imm32(k, 0xd762c, 'ba') == 4
            and imm32(k, 0x1599b7, 'be') == 3, 'Timer units changed')
    regs = {
        'bimData': imm32(k, 0xd7546, '8d91'), 'bimCommand': imm32(k, 0xd7585, '8d96'),
        'control': imm32(k, 0x1b9ac6, '8d96'), 'length': imm32(k, 0x1b9be6, '8d96'),
        'start': imm32(k, 0x1b9a36, '8d96'), 'status': imm32(k, 0x1598cd, '8d91'),
        'data': imm32(k, 0x159fa7, 'ba'), 'window': imm32(ex, 0x1a356, '8d96'),
        'signature': imm32(k, 0xc075b, 'ba'),
    }
    require(list(regs.values()) == [0x68c, 0x688, 0x444, 0x458, 0x440, 0x448, 0x460,
                                    0x680, 0x20000], 'Unexpected register layout')
    return dict(registerOffsets={k: hex(v) for k, v in regs.items()},
                commandWrite=hex(imm32(k, 0xd7567, '418d8e')),
                commandRead=hex(imm32(k, 0xd75bf, '418d86')),
                before=dict(data=imm32(k, 0xd7ca8, 'ba'), mask=hex(imm32(k, 0xd7c9b, '41b8')),
                            expected=hex(imm32(k, 0xd7ca1, 'b9'))),
                after=dict(data=imm32(k, 0xd7d08, 'ba'), mask=hex(imm32(k, 0xd7d02, '41b8')),
                           expected=hex(imm32(k, 0xd7cf5, 'b9'))),
                handshakeSeconds=imm32(k, 0xd75ab, 'be'), replySeconds=imm32(k, 0xd7631, 'be'),
                readyTimeoutMs=imm32(k, 0x159f34, 'ba'), doneTimeoutMs=imm32(k, 0x15a161, 'ba'),
                readyMask=hex(imm32(k, 0x159f39, 'be')), doneMask=hex(imm32(k, 0x15a166, 'be')),
                windowValue=hex(imm32(k, 0xd82b0, 'b8')),
                signature=hex(imm32(k, 0xc0781, '3d')))


def report(files):
    path, access = main_path(files), protocol(files)
    cfg = files['cfg']
    header = struct.unpack_from('>9I', cfg)
    require(header[1] == 36 and header[1] + header[2] == len(cfg) and not header[2] % 4,
            'Inconsistent FPGA payload size')
    require(hex(header[3]) == access['signature'], 'Driver and image disagree')
    payload = memoryview(cfg)[header[1]:]
    require(sha(cfg) == FILE_SHA256 and sha(payload) == PAYLOAD_SHA256, 'FPGA hash mismatch')
    other = files['other']
    require(len(other) == len(cfg) and other[12:16] == cfg[12:16] and sha(other) != sha(cfg),
            'Control image changed')
    return dict(release=RELEASE, model='PXIe-5160 (2CH)', deviceKey='0x76d0c4c4',
                mainFPGAPath=path, header=[f'0x{x:08x}' for x in header],
                payloadSHA256=sha(payload), words=len(payload)//4,
                statusReadsDuringTransfer=(len(payload)+31)//32,
                protocol=access, firmwareVersions=version_fields(files),
                boardCapabilities=board_capabilities(files),
                fileSHA256={k: sha(v) for k, v in files.items()})


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument('directory', type=Path, nargs='?', default=Path('build/ni-linux'))
    args.add_argument('--urls', action='store_true', help='print the four package URLs, no download')
    args.add_argument('--firmware-out', type=Path, help='local use only, refuses to overwrite')
    options = args.parse_args()
    if options.urls:
        for name in PACKAGES:
            print(MIRROR + 'pool/ni/n/' + name.split('_')[0] + '/' + name)
        return
    try:
        files = inspect_packages(options.directory)
        result = report(files)
        if options.firmware_out:
            with options.firmware_out.open('xb') as output:
                output.write(files['cfg'])
    except (OSError, ValueError, tarfile.TarError, struct.error) as error:
        args.error(str(error))
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
