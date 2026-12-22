"""Exercise active 256 MiB slot addressing in the offline NI simulators."""
from trace_windows import live_readout


def verify():
    step=30720
    selected={*range(10),63,64,65,1041,1042,2604,2605,7811,7812}
    for bit in range(22,28):
        crossing=(1<<bit)//step
        selected.update([crossing-1,crossing,crossing+1])
    selected=sorted(selected)
    records=live_readout(1250,7813,3840,1<<28,True,selected)
    for i,ops in zip(selected,records):
        assert [(reg,value) for op,reg,value in ops if op=='W' and 0x21018<=reg<=0x21020]==[
            (0x2101c,0),(0x21020,1<<28),(0x21018,i*step)]
    print(f"NI offline, {len(selected)} active seeks across the slot, {len(records[0])} ops each, "
          f"last offset {selected[-1]*step}, overlap 256")


if __name__=='__main__':
    verify()
