"""Independent, offline verification of full-rate record count and pre-trigger settings."""
import json
from pathlib import Path
from shutil import copyfile
from subprocess import run, PIPE
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_input import centered_header, decode, event_payload, target
from tools.verify_levels import read, same, audit_export


def check(root,n,cli,code=0,held=False,deadline=40000):
    stem=f'{n}-{code}' if code else str(n)
    if held:
        stem+='-h'
    delayed=deadline!=40000
    if delayed:
        assert not code and (n,deadline,held) in ((1,100000,False),(2,200000,False),(16,200000,True))
        stem=f'wait{deadline//1000}'
    i=(n==8)
    card='B' if i else 'A'
    spans=[50000,2000] if i else [50,20000]
    filters=[300,175] if i else [300,20]
    rejected=0

    def reject(f,*args,**kwargs):
        nonlocal rejected
        try:
            f(*args,**kwargs)
        except ValueError:
            rejected+=1
        else:
            raise AssertionError(f'{card} invalid data accepted at {rejected}')

    with TemporaryDirectory(dir=root) as tmp:
        path=Path(tmp)/f'{card}.pxinput'
        copyfile(root/f'segments-{stem}.fixture',path)
        with path.open('rb') as file:
            _,summary,_,name,rid,version,data,_,front,v=centered_header(file,b'SD200I01')
        assert version>=(157 if n==1 else 155) and (name,rid)==(card,hex(456+int(i))) and target(v[0],version)==n
        assert front['rangesMV']==spans and front['filtersMHz']==filters
        assert len(v)==54+5*n
        a,b=zip(spans,filters)

        def parse(values,transfers=0):
            return decode(values,data,card,rid,version,a[0],transfers,band=a[1],other=b)

        expiries=json.loads((root/f'expired-{stem}.json').read_bytes())
        assert len(expiries)==n
        for k,report in enumerate(expiries):
            words=report['words']
            assert report['fields'].get('InputHoldoffTicks',0)==(1562500 if held else 0)
            assert report==parse(words) and report['records']==k
            assert report['levelMV']=={'1-1':.125,'4-3':-4.875,'16':-9.675,'16-1':-9.675}.get(stem,-9.675 if n==16 else 381 if i else 1)
            fields=report['fields']
            attempt=code+1 if code else 0
            assert fields.get('InputArm',0)==attempt
            if delayed:
                assert fields['InputDeadlineUS']==deadline and fields['InputPolls']==81
                assert deadline<=report['waitUS']<deadline+10000
                assert words[9]&0xffffffff==deadline*10000 and words[9]>>32==deadline*10000+64
                maximum=(5 if deadline==100000 else 9)*268435456
                for idx,val in [(0,words[0]^1<<57),(0,words[0]|1<<36),(0,words[0]|1<<59),
                                (6,(deadline-1)<<32),(6,(deadline+10000)<<32),(8,words[8]^1<<48),
                                (9,maximum),(9,64+(maximum<<32))]:
                    damaged=words.copy()
                    damaged[idx]=val
                    reject(parse,damaged)
            assert fields.get('InputCanWait',0)==int(not k and 0<attempt<4)
            if fields.get('InputCanWait'):
                for field,value in [(9,words[9]&0xffffffff),(11,3+(1<<32)),(12,words[12]^(64<<32))]:
                    bad=words.copy()
                    bad[field]=value
                    reject(parse,bad)
            elif attempt in (0,4):
                reject(target,words[0]|(128<<32),version)
            else:
                reject(parse,[words[0]|(128<<32)]+words[1:])
            assert fields.get('InputTarget',2)==n and fields.get('InputOrigin',0)==code and fields['InputMaster']==0 and fields['InputPhase']==5
            assert all(not fields['Input'+key] for key in ('Frames','Pages','Transfers','EventBytes'))
            reject(parse,words,689*n)
            for idx,mask in [(0,1),(2,1<<24),(3,1<<32),(5,1),(10,1),(15,1)]:
                bad=words.copy()
                bad[idx]^=mask
                reject(parse,bad)
            for count in (n,n+1,0xffffffff):
                bad=words.copy()
                bad[10]=count|(count<<32)
                reject(parse,bad)

        result=json.loads((root/f'receipt-{stem}.json').read_bytes())
        report=parse(v[:16],summary['physicalReads'])
        assert result==dict(report=report,recording=summary) and report['records']==n
        fields=report['fields']
        assert fields.get('InputTarget',2)==n and fields.get('InputOrigin',0)==code and fields['InputEventBytes']==40*n and fields['InputMaster']==1
        assert fields.get('InputArm',0)==attempt and not fields.get('InputCanWait')
        assert fields.get('InputHoldoffTicks',0)==(1562500 if held else 0)
        if held:
            reject(target,v[0],166)
            reject(target,v[0]|(8<<48),version)
            reject(target,(v[0]&~(15<<48)) | (3<<48),version,False)
        reject(target,v[0]|(128<<32),version)
        if attempt:
            reject(target,v[0],160)
            bad=v[:16]
            bad[13]=(bad[13]&~0xffffffff)|2
            reject(parse,bad,summary['physicalReads'])
        if delayed:
            assert fields['InputDeadlineUS']==deadline and 40000<report['waitUS']<deadline
            assert (v[8]>>48)==deadline//80 and not fields.get('InputArm')
            reject(target,(v[0]&~0xffffffff)|0x51600107,268)
            reject(target,v[0]|1<<36,version)
            reject(target,v[0]|1<<59,version)
            for idx,val in [(0,v[0]^1<<57),(8,v[8]^1<<48),(6,deadline<<32),(8,v[8]+(81<<32))]:
                bad=v[:16]
                bad[idx]=val
                reject(parse,bad,summary['physicalReads'])
        assert fields['InputFrames']==689*n and fields['InputPages']==53*n==summary['pages']
        assert summary['retainedBytes']==21119488*n and summary['seams']==687*n
        for wrong in (0,2,689*n-1,692*n+1):
            reject(parse,v[:16],wrong)
        if n==16:
            extra=(2<<25)|(3<<16) if delayed else 0
            assert v[0]>>32==0x5160e101+(code<<8)+(attempt<<4)+extra and version>=196
            if delayed:
                reject(target,(v[0]&~0xffffffff)|0x51600108,269)
                reject(target,v[0]^(3<<57),version)
                reject(target,v[0]^(7<<48),version)
                fast=v[:16]
                fast[6]=(148000<<32)|2
                fast[8]=(fast[8]&0xffffffff)|((56|(2500<<16))<<32)
                reject(parse,fast,summary['physicalReads'])
            early=v[:16]
            early[6]=(early[6]&0xffffffff) | (32213<<32)
            early[8]=(early[8]&0xffffffff) | (64<<32)
            reject(parse,early,summary['physicalReads'])
            reject(target,v[0],195)
            reject(target,(v[0]&~0xffffffff)|0x516000be,195)
            reject(target,(v[0]&~0xffffffff)|0x516000be,version)
            for record in [v[0]]+[row['words'][0] for row in expiries]:
                legacy=(record&~0xffffffff)|0x516000df
                if attempt or delayed:
                    reject(target,legacy,228)
                else:
                    assert target(legacy,228)==16
                for bits in [7<<36,8<<48 if delayed else 1<<48]:
                    reject(target,record|bits,version)
                # v267 added completed series at every supported depth.
                # A numbered arm with no renew bit can carry the series
                # flag in its header. Its full receipt still needs a valid
                # history. Preserve the negative test at the old API.
                series=record | (1<<59)
                if attempt and not record&(1<<39) and not delayed and version>=267:
                    assert target(series,version)==16
                    reject(target,(series&~0xffffffff)|0x51600105,266)
                else:
                    reject(target,series,version)
                if not attempt:
                    reject(target,record|(1<<39),version)
        reject(target,v[0],154)
        if code:
            reject(target,v[0],157)
        reject(target,v[0]+(4<<40),version)
        reject(target,v[0],version,False)
        event=v[16:]

        def timing(words,count=n):
            return event_payload(words,centered_us=report['waitUS'],centered_limit=deadline,records=count,ordered=bool(code or delayed or held),
                                 load_mask=report['key']>>26)

        assert report['key']>>26==1<<report['input']
        _,slots=timing(event)
        if delayed:
            assert slots[3][0]-slots[2][0]==(5625000 if held else 7031250 if deadline==100000 else 18906250)
        wrong_load=event.copy()
        wrong_load[-1]^=report['key']>>26
        reject(timing,wrong_load)
        assert sorted(slots)==[2,3,4,5,7] and all(len(g)==n for g in slots.values())
        if held:
            assert [b-a for a,b in zip(slots[3],slots[3][1:])]==[1562500]*(n-1)
        reject(timing,event,1 if n==2 else 2)
        reject(timing,event,8 if n==4 else 4)
        reject(timing,event[:-1])
        reject(timing,event+[0])
        for j in range(5*n):
            for mask in [1<<61,1<<62,1<<63,7<<61]:
                bad=event.copy()
                bad[32+j]^=mask
                reject(timing,bad)
        for j in (22,31,-6,-5,-1):
            bad=event.copy()
            bad[j]^=1
            reject(timing,bad)
        for k in range(n):
            x,y=[next(z for z,w in enumerate(event[32:32+5*n],32)
                  if w==(tag<<61)|slots[tag][k]) for tag in (2,3)]
            bad=event.copy()
            bad[x],bad[y]=bad[y],bad[x]
            reject(timing,bad)
        expected,raw=read(path)
        assert same(json.loads((root/f'levels-{stem}.json').read_bytes()),expected)
        assert len(expected['slots'])==len(raw)==n
        before=(1280000,659984,1319968,1979952)[code]
        assert all(s['referenceGroup']-s['firstGroup']==before for s in expected['slots'])
        assert [slot['dataSHA256'] for slot in expected['slots']]==summary['dataSHA256']
        assert [slot['referenceTicks'] for slot in expected['slots']]==list(map(str,slots[3]))
        if cli:
            from verify_reference import audits
            audits(cli,path,False)
            def invoke(*a):
                return run([cli,*a],stdout=PIPE,stderr=PIPE)
            reply=invoke('lanes-levels',path)
            assert reply.returncode==0 and same(json.loads(reply.stdout),expected)
            export=Path(tmp)/'raw'
            run([cli,'lanes-export',path,export],stdout=PIPE,check=True)
            audit_export(export,path,expected,raw)
            assert invoke('lanes-export',path,export).returncode!=0
            # Verify source mutation after a correct export. The damaged
            # area belongs to the last slot, beyond any legacy pair.
            with path.open('r+b') as file:
                file.seek(65536+53*(n-1)*500864+128+5*8)
                x=file.read(1)
                file.seek(-1,1)
                file.write(bytes([x[0]^1]))
            reject(read,path)
            assert invoke('lanes-levels',path).returncode!=0
            with path.open('r+b') as file:
                file.truncate(65536+106*500864)
            reject(read,path)
            assert invoke('lanes-levels',path).returncode!=0
        print(card,n,'records',before,'pre-trigger groups',n*10559744,'signed codes',rejected,'rejections',
              f'{n*3} CSV parts' if cli else 'replay only')


if __name__=='__main__':
    if sys.argv[2:]==['--long-sixteen']:
        check(Path(sys.argv[1]),16,None,held=True,deadline=200000)
        sys.exit(0)
    if sys.argv[2:]==['--wait']:
        check(Path(sys.argv[1]),1,None,deadline=100000)
        check(Path(sys.argv[1]),2,None,deadline=200000)
        sys.exit(0)
    if sys.argv[2:]==['--renew16']:
        check(Path(sys.argv[1]),16,None,1)
        sys.exit(0)
    check(Path(sys.argv[1]),2,None,2,True)
    for records,code in ((1,0),(4,0),(8,0),(16,0),(1,1),(2,2),(4,3)):
        check(Path(sys.argv[1]),records,sys.argv[2] if len(sys.argv)==3 else None,code)
