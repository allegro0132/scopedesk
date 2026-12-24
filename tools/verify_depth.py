"""Independent read-only audit of SD200D01 completed-slot recordings."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from .verify_ring import link, wave_at, ALIGN, same
    from .verify_shared import validate_manifest
    from .verify_routed import verify_joint
    from .verify_session import require, check
else:
    from verify_ring import link, wave_at, ALIGN, same
    from verify_shared import validate_manifest
    from verify_routed import verify_joint
    from verify_session import require, check

HEADER, N, FRAME, SIZE = 131072, 688, 31296, 30976
WIDTH, PRE, POST, STEP = 16, 1280000, 1359936, 30720
LABELS = ("A1","A2","B1","B2")
KEEP = 8 * (PRE + POST)
FIXED = struct.Struct("<80I")


def load_header(data, fixture):
    require(len(data)==HEADER and data[:8]==b'SD200D01','depth header')
    n,m=struct.unpack_from('<QQ',data,8)
    a,b,end=56+n,56+n+m,56+n+m+4*16640
    require(0<n<=8192 and m>0 and end<=HEADER and sha256(data[56:end]).digest()==data[24:56]
            and not any(data[end:]),'header digest')
    r=json.loads(data[56:a])
    manifest=json.loads(data[a:b])
    version=manifest['probeVersion']
    require(type(version) is int and (82 if fixture else 85)<=version<=309,'version')
    ids=[manifest['cards'][c]['registryID'] for c in "AB"]
    require(len(set(ids))==2 and all(hex(int(x,16))==x and 0<int(x,16)<1<<64 for x in ids),'IDs')
    trial=manifest['sharedReference']
    verify_joint(trial,ids,full_rate=True)
    anchors={k:data[b+i*16640:b+(i+1)*16640] for i,k in enumerate(LABELS)}
    def raw(name,suffix):
        return anchors[name+('2' if suffix=='wave2' else '1')]
    require(manifest["source"] in ("directDMA","driverCache"),"unknown capture provenance")
    _,small=validate_manifest(manifest,version,ids,trial,raw,manifest["source"])
    name,record=r['card'],r['record']
    require(name in ('A','B') and type(record) is int and record in (1,2),'card/slot')
    key=name+str(record)
    anchor=anchors[key]
    mode='source' if name=='A' else 'receiver'
    segment=trial[mode+'Events']['segments'][record-1]
    reference=(int(segment['reference'])-int(segment['start']))*8
    start=reference-PRE
    stop=int(segment['stopCount'])*64
    require(start>=0 and (start*8//128)*128+KEEP+128<=stop<=1<<28 and
            small[key]['startGroup']==reference-1024,'invalid reference')
    check(r,'geometry',probeVersion=version,origin='fixture' if fixture else 'directDMA',
          registryID=ids['AB'.index(name)],firstGroup=start,referenceGroup=reference,
          stopBytes=stop,pretriggerGroups=PRE,posttriggerGroups=POST,groups=PRE+POST,
          retainedBytes=KEEP,dmaBytes=N*SIZE,frames=N,batches=43,overlaps=N-1,anchorComparisons=1,
          commonReference=True,calibrated=False,timebaseVerified=False,skewCalibrated=False,
          physicalChannelsVerified=False,manifestSHA256=sha256(data[a:b]).hexdigest(),
          anchorSHA256=sha256(anchor).hexdigest())
    return r,anchor,small[key]['seek'],manifest,anchors


def inspect(path,fixture=False,source=None):
    complete=sha256()
    with Path(path).open('rb') as f:
        header=f.read(HEADER)
        r,anchor,short_pos,manifest,anchors=load_header(header,fixture)
        if source is not None:
            content=source.read_bytes()
            require(manifest==json.loads(content) and r["manifestSHA256"]==sha256(content).hexdigest(),
                    "wrong source session")
            for key,d in anchors.items():
                leaf=f"v{r['probeVersion']}-{key[0]}-wave{key[1] if key[1]=='2' else ''}.raw"
                require(d==(source.parent/leaf).read_bytes(),"changed short window")
        complete.update(header)
        measured=read_frames(f,r,anchor,short_pos,complete)
    check(r,r["card"]+str(r["record"]),**measured)
    return r,complete.hexdigest()


def read_frames(f,r,anchor,short_pos,complete):
    frames,payload=sha256(),sha256()
    total,peak,matches=0,0,0
    target=r['firstGroup']*8
    base=target//128*128
    last=base+KEEP+128-SIZE
    slot=r['record']-1
    entry=int(r['registryID'],16)
    key=r['card']+str(slot+1)
    current=target
    prior=None
    priorEnd=0
    for i in range(N):
        frame=f.read(FRAME)
        tag=f'{key} frame {i+1}'
        require(len(frame)==FRAME,tag+' truncated')
        words=FIXED.unpack_from(frame)
        raw=frame[320:]
        seek=min(base+STEP*i,last)
        overlap=priorEnd-seek if i else 0
        end=min(base+STEP*(i+1),last) if i+1<N else target+KEEP
        require(words[:16]==(i,seek,slot,slot*43+i//WIDTH+1,r['firstGroup'],r['referenceGroup'],
                r['stopBytes'],overlap,current-seek,end-current,short_pos,688,
                0x51600000+r['probeVersion']-5,0x5160d001,entry&0xffffffff,entry>>32),
                tag+' coordinates')
        require(seek<=current<end<=seek+SIZE<=r['stopBytes'] and not seek%128,tag+' bounds')
        if prior is not None:
            require(overlap==(256 if i<687 else 16256) and prior[-overlap:]==raw[:overlap],
                    tag+' seam')
        u=link(words[16:48],tag)
        wave_at(words[16:48],words[48:],1|(slot<<8)|((seek//128)<<9),tag)
        require(not raw[::2].translate(ALIGN).strip(b'\0') and raw!=raw[:2]*(SIZE//2),tag+' ADC')
        if seek<=short_pos<=seek+SIZE-len(anchor):
            j=short_pos-seek
            require(raw[j:j+len(anchor)]==anchor,tag+' short window')
            matches+=1
        peak=max(u,peak)
        total+=u
        complete.update(frame)
        frames.update(frame)
        payload.update(raw[current-seek:end-seek])
        current=end
        prior,priorEnd=raw,seek+SIZE
    require(matches==1 and current==target+KEEP and not f.read(1),'incomplete recording or trailer')
    return dict(maxMasterUS=peak,totalMasterUS=total,retainedSHA256=payload.hexdigest(),
                framesSHA256=frames.hexdigest())


def verify_unpublished_v85(pair,result):
    """Only the stopped A1 trial. No header, receipt or replayable record."""
    require(pair.version==85 and result['waveformsTransferred'],'unexpected partial binding')
    root=pair.logs.parent
    folder=root/'v85-depth'
    prefix=root/'v85-finite'
    require({p.name for p in folder.iterdir() if not p.name.startswith('.')}==
            {'A1-before.json','A1-failed.json','A1-INCOMPLETE.txt','A1.depth-incomplete','bindings.json'},
            'unexpected files after stopped A1')
    def load(name):
        return json.loads((folder/(name+'.json')).read_bytes())
    require(load('bindings')==[pair.log('prepared')['bindings'][n] for n in 'AB'],
            'stopped depth binding')
    before=pair.read('host-waves')
    require(load('A1-before')==before and
            (folder/'A1-INCOMPLETE.txt').read_text()=='\u957f\u8bb0\u5f55\u53ea\u8bfb\u6620\u5c04\u672a\u91ca\u653e\n',
            'unexpected stop point')
    raw=(prefix/'v85-A-wave.raw').read_bytes()
    small=result['sharedWindows']['A1']
    require(len(raw)==16640 and sha256(raw).hexdigest()==small['sha256'],'stopped A1 anchor')
    segment=result['trial']['sourceEvents']['segments'][0]
    reference=(int(segment['reference'])-int(segment['start']))*8
    start=reference-PRE
    end=int(segment['stopCount'])*64
    require(start>=0 and start*8//128*128+KEEP+128<=end<=1<<28 and
            reference-1024==small['startGroup'],'stopped A1 extent')
    fields=dict(firstGroup=start,referenceGroup=reference,stopBytes=end,
                record=1,card='A',registryID=pair.ids[0],probeVersion=85)
    complete=sha256()
    with (folder/'A1.depth-incomplete').open('rb') as f:
        header=f.read(HEADER)
        require(header==bytes(HEADER),'A1 unpublished header changed')
        complete.update(header)
        measured=read_frames(f,fields,raw,small['seek'],complete)
    require(complete.hexdigest()=='26fd07987e49573bd2da2ea6cc942ac1e9cb5c8b47efc1d211a11a778422b2d0',
            'stopped v85 partial image changed')
    fields.update(measured)
    extra=dict(DepthAnchor=1,DepthClosed=0,DepthCompleted=N,DepthFailure=0,DepthFirst=start,
               DepthMatches=N-1,DepthMaxUS=fields['maxMasterUS'],DepthReady=1,DepthRestored=1,DepthSlot=0,
               DepthStop=end,DepthTotalUS=fields['totalMasterUS'])
    require(not any(k.startswith('Depth') for k in pair.last['A']),'duplicate stopped A1')
    pair.last['A']=dict(pair.last['A'],**extra)
    expected=dict(before,cards=[dict(c,probe=pair.last[n]) for n,c in zip('AB',before['cards'])])
    require(load('A1-failed')==expected==pair.read('host-depth-a1'),'stopped A1 PCI or peer state')
    pair.snapshot('depth-a1',aligned=True)
    result['hostSnapshots']+=3
    result['independentSnapshots']+=1
    result.update(stoppedAt='A1-read-only-unmap',receiptCommitted=False,
                  allDepthSlotsComplete=False,unpublishedA1=dict(fields,frames=N,overlaps=N-1,
                  groups=PRE+POST,retainedBytes=KEEP,readableAsDepthFile=False,
                  originalFileSHA256=complete.hexdigest()))
    return result


def verify_slots(pair,result,through):
    folder=pair.logs.parent/f'v{pair.version}-depth'
    source=pair.logs.parent/f'v{pair.version}-finite'/f'v{pair.version}-session.json'
    bindings=[pair.log('prepared')['bindings'][n] for n in 'AB']
    require(same(json.loads((folder/'bindings.json').read_bytes()),bindings),'different binding for depth')
    status=pair.read('host-waves')
    recorded={}
    result.update(depth=recorded,depthBytes=0,depthDMABytes=0,depthADCWords=0)
    for key in LABELS:
        name=key[0]
        slot=int(key[1])-1
        def load(t):
            return json.loads((folder/f'{key}-{t}.json').read_bytes())
        require(same(load('before'),status) and not (folder/f'{key}-failed.json').exists() and
                not (folder/f'{key}.depth-incomplete').exists() and not (folder/f'{key}-INCOMPLETE.txt').exists(),
                key+' incomplete or stale state')
        r,file_hash=inspect(folder/(key+'.pxdepth'),source=source)
        check(r,key,card=name,record=slot+1,registryID=pair.ids['AB'.index(name)],probeVersion=pair.version)
        require(same(r,load('report')),'changed depth report')
        extra=dict(DepthAnchor=1,DepthClosed=slot,DepthCompleted=N,DepthFailure=0,DepthFirst=r['firstGroup'],
                   DepthMatches=N-1,DepthMaxUS=r['maxMasterUS'],DepthReady=1,DepthRestored=1,DepthSlot=slot,
                   DepthStop=r['stopBytes'],DepthTotalUS=r['totalMasterUS'])
        require(pair.last[name].get('DepthClosed',0)==slot,key+' unexpected prior depth')
        require(slot or not any(k.startswith('Depth') for k in pair.last[name]),key+' duplicate read')
        for phase in ('after','closed'):
            if phase=='closed':
                extra['DepthClosed']=slot+1
            pair.last[name]=dict(pair.last[name],**extra)
            status=dict(status,cards=[dict(c,probe=pair.last[n]) for n,c in zip('AB',status['cards'])])
            require(same(load(phase),status),key+' status change during '+phase)
        tag='depth-'+key.lower()
        pair.snapshot(tag,aligned=True)
        require(same(pair.read('host-'+tag),status),key+' changed after receipt')
        recorded[key]=dict(r,fileSHA256=file_hash)
        result['hostSnapshots']+=4
        result['independentSnapshots']+=1
        result['depthBytes']+=r['retainedBytes']
        result['depthDMABytes']+=r['dmaBytes']
        result['depthADCWords']+=r['groups']*4
        if through==tag:
            return
    require(result['depthBytes']==84477952 and result['depthADCWords']==42238976,'depth total')


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('path',type=Path)
    cli.add_argument('--fixture',action='store_true')
    cli.add_argument('--source',type=Path)
    opt=cli.parse_args()
    report,sha=inspect(opt.path,opt.fixture,opt.source)
    print(json.dumps(dict(report=report,fileSHA256=sha),sort_keys=True,indent=2))
