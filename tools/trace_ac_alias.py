"""Verify NI runtime alias records for high-impedance AC calibration."""
from pathlib import Path
import sys
from calibration_map import AC, DC, HIGH_Z, Entry, layout
from trace_calibration import Expert, Runtime, TOPAZ, regid


class Alias(Runtime):
    def resolved(self,u,addr,*args):
        node=u.reg_read(regid('r12'))
        if self.get(node+0x340,4):
            # tEEPromID::operator< matched an alias. The runtime does a
            # second tree lookup via vtable +0x1d0 and node +0x348.
            assert self.pending and self.redirect is None
            assert self.get(node+0x340,4)==1
            assert self.get(node+0x258,4)==0
            key=node+0x348
            source=self.pending.key
            assert source.coupling==AC and source.ohm==HIGH_Z
            assert self.get(key+8,4)==source.field
            assert self.get(key+0x50,4)==DC
            assert self.get(key+0x38,4)==source.channel
            assert self.get(key+0xa8,4)==source.mode
            self.redirect=self.pending
            self.found+=1
            return
        assert self.pending is not None and self.pending==self.redirect
        self.redirect=None
        # Validate the real target address, section, type and factory
        # default before supplying a unique value on the emulated bus.
        return super().resolved(u,addr,*args)


def verify(directory,mode=4):
    assert type(mode) is int and mode in (0,4)
    base=Path(directory)/'files/usr/lib/x86_64-linux-gnu'
    spec=Expert((base/'libnihsdeu.so.26.8.0').read_bytes()).make(TOPAZ,True)
    model=Alias((base/'libnihsdru.so.26.8.0').read_bytes())
    model.generate(spec)
    model.found=0
    model.redirect=None
    requests=[Entry(e.key._replace(coupling=AC),e.offset,e.tag) for e in layout()
              if e.key.ohm==HIGH_Z and e.key.mode==mode and e.key.channel in (0,1) and e.key.field in (11,12,13)]
    assert len(requests)==198 and model.lookup(requests)==198
    assert model.redirect is None and model.found==198
    return model.found


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 tools/trace_ac_alias.py NI_LINUX_DIRECTORY")
    for mode in (4,0):
        print(f"NI-SCOPE mode {mode}: verified",verify(sys.argv[1],mode),"AC to DC aliases at 1 MΩ")
