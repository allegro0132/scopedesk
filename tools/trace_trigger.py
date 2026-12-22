"""Recover NI-SCOPE 26.8 software trigger IDs across four pinned libraries.

Reads ELF fields as data only. Uses no device, network or native code loader.
The output is the private ID sent to the routing layer, not a timing state.
"""
from hashlib import sha256
from pathlib import Path
import struct
import sys
import json


def mapping(root):
    lib = Path(root) / "files/usr/lib/x86_64-linux-gnu"

    def load(name, digest):
        data = ((lib if name != "nidmxfu" else Path(root) / "interop-libs") /
                f"lib{name}.so.26.8.0").read_bytes()
        if sha256(data).hexdigest() != digest:
            raise ValueError(f"unexpected library {name}")
        return data

    if not __debug__:
        raise ValueError("run without -O")
    dmf = load("niscopedmf2u","fcd81938858fc04c79c14a3cfb62fc00a130930b3f5a00e1ee7503b080001f1c")
    mx = load("nidmxfu","2c8d28f290eea803884d4726eb42cc1cd4286f80c2d0e6a59e7c9c8e975048b7")
    e = load("nihsdeu","7b3aedbd3e28db8169d431a758f44171cab8c9de88fbec9830f50d7904e6fa00")
    r = load("nihsdru","3947ab95d5ce6f1b5d1cfcbe021d22df6c73c115149cc30277cb7fee6aba3ccf")

    def number(data, offset):
        return struct.unpack_from("<i", data, offset)[0]

    def relative(data, offset):
        return offset + 4 + number(data,offset)

    # niScopeDMF_SendSWTrigger delegates to SendSoftwareTriggerEdge(2).
    assert number(dmf,0x1235a2)==2 and dmf[0x9238b]==3
    public = struct.unpack_from("<4I", dmf, relative(dmf,0x92393))
    assert relative(dmf,0x923a8)==0x708d0  # MAPISendSoftwareTrigger
    # MAPI constructor maps trigger constant to task attribute.
    attrs = {}
    for i in (0,1,3,4):
        p = 0x69d6a7+32*i
        assert (mx[p],mx[p+5])==(0xba,0xbe)
        attrs[number(mx,p+6)] = number(mx,p+1)
    # Match registration to command emission by attribute storage offset.
    storage = {}
    for location, attr in [(0x1bd283,0x1bd28a),(0x1bd86b,0x1bd875),
                           (0x1bdc58,0x1bdc6f),(0x1bdf13,0x1bdf1a)]:
        assert e[attr]==0xbf
        storage[number(e,attr+1)]=number(e,location+3)
    commands = {}
    for location, cmd in [(0x1cae74,0x1caeb9),(0x1caef1,0x1caf39),
                          (0x1caf6f,0x1cafb6),(0x1cafec,0x1cb033)]:
        assert e[cmd:cmd+3]==b"\xc7\x40\x04"
        commands[number(e,location+3)]=number(e,cmd+3)
    # libnihsdru task dispatcher, all four paths end at the same function.
    first = number(r,0xc088a)
    table = relative(r,0xc089a)
    mapped = []
    for i, task in enumerate(public):
        attribute = attrs[task]
        code = commands[storage[attribute]]
        assert 0<=code-first<=3
        pc = table+number(r,table+4*(code-first))+11
        if r[pc:pc+2]==b"\x31\xf6":
            value, pc = 0, pc+2
        else:
            assert r[pc]==0xbe
            value, pc = number(r,pc+1), pc+5
        assert r[pc:pc+2]==b"\x5b\xe9" and relative(r,pc+2)==0xbe040
        mapped.append(dict(name=("start","armReference","reference","advance")[i],
                           public=i, task=task, attribute=attribute, command=code, private=value))
    assert [a["private"] for a in mapped]==[2,1,3,0]
    return mapped


if __name__=="__main__":
    print(json.dumps(mapping(sys.argv[1]),indent=2))

