"""Check additional decimation choices on the original virtual NI bus."""
from trace_windows import live_readout


def verify():
    step=30720
    selected={*range(10),63,64,65,651,652,1041,1042,1302,1303,2604,2605,7811,7812}
    for bit in range(22,28):
        crossing=(1<<bit)//step
        selected.update([crossing-1,crossing,crossing+1])
    selected=sorted(selected)
    baseline=None
    for ratio in (500,750,1250,2500,5000,6250,12500):
        records=live_readout(ratio,7813,3840,1<<28,True,selected)
        for i,ops in zip(selected,records):
            assert [(reg,value) for op,reg,value in ops if op=='W' and 0x21018<=reg<=0x21020]==[
                (0x2101c,0),(0x21020,1<<28),(0x21018,i*step)]
        if baseline is None:
            baseline=records
        assert records==baseline
        print(f"NI offline, divide by {ratio}, {len(selected)} active seeks, {len(records[0])} ops each, "
              f"last offset {selected[-1]*step}, pre/post {128*ratio}/{136*ratio+1}",flush=True)


if __name__=='__main__':
    verify()
