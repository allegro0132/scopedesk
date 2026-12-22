"""Offline checks. No device methods and no writes to the session archives."""
import copy
import hashlib
import json
from pathlib import Path
import struct
import unittest

from tools.verify_session import check_timed, check_wave, estimate_tick


DOCS=Path(__file__).resolve().parents[1] / "docs"


class Segments(unittest.TestCase):
    def setUp(self):
        self.source=json.loads((DOCS/"v31-session.json").read_bytes())["cards"]

    def test_two_independent_seek_states(self):
        # Substitute the two seek reads in a complete, real payload.
        # This deliberately leaves the archived fixture unchanged.
        boards=json.loads((DOCS/"v45-session.json").read_bytes())["cards"]
        for name,card in boards.items():
            for i,which in enumerate(("wave","secondWave"),1):
                e=card[which].copy()
                path=DOCS/f"v45-{name}-wave{2 if i==2 else ''}.raw"
                raw=path.read_bytes()
                e["rawWords16"]=list(struct.unpack("<8320H",raw))
                def checked():
                    return check_wave(e,name,name,e['registryID'],size=16640,seek=1920,record=i,
                                      stride=262144,seek_pair=True)
                with self.assertRaises(ValueError):
                    checked()
                for first in (0x13,0x93,0xd3,0x1b):
                    for second in (0x13,0x93,0xd3,0x1b):
                        for final in (0x13,0x93,0xd3):
                            e["firstSeekState"]=f"0x{first:08X}"
                            e["memoryState"]=[f"0x{second:08X}",f"0x{final:08X}"]
                            if 0x1b in (first,second) or final==0x93:
                                with self.assertRaises(ValueError):
                                    checked()
                            else:
                                self.assertEqual(checked(),raw)

    def test_two_core_response(self):
        from tools.wave_codes import responsive_positions
        for active in ([0,1],[2,3],[0,3]):
            step=[18 if i in active else -0.25 for i in range(4)]
            self.assertEqual(responsive_positions([step]*2,[step*8]*2,2),active)
            for j in range(32):
                tamper=step*8
                tamper[j]=0 if j%4 in active else 6
                self.assertEqual(responsive_positions([step]*2,[step*8,tamper],2),[])
            self.assertEqual(responsive_positions([step]*2,[step*8],2),[])
            self.assertEqual(responsive_positions([step]*2,[step*8]*2,1),[])

    def test_stream_reconstruction(self):
        from tools.verify_stream import reconstruct
        for v in (62,63,64,65):
            for name, card in json.loads((DOCS/f'v{v}-session.json').read_bytes())['cards'].items():
                report = card['streamBlocks']
                raw,tail = reconstruct(DOCS,v,name,report)
                self.assertEqual(len(raw),report['groups']*8)
                self.assertEqual(len(tail),256)
                for index in range(len(report['windows'])):
                    tamper=copy.deepcopy(report)
                    tamper['windows'][index]['wave']['sha256']='0'*64
                    with self.assertRaises(ValueError):
                        reconstruct(DOCS,v,name,tamper)
                for key in ['stablePosition','divisor','retainedBytes','matched']:
                    bad=dict(report)
                    bad[key]+=1
                    with self.assertRaises(ValueError):
                        reconstruct(DOCS,v,name,bad)

    def test_long_stream_boundary(self):
        from tools.verify_stream import reconstruct
        cards=json.loads((DOCS/'v66-session.json').read_bytes())['cards']
        active=cards['A']['streamBlocks']
        raw,tail=reconstruct(DOCS,66,'A',active)
        self.assertEqual((len(raw),len(tail),active['matched']),(8110080,256,263))
        self.assertNotIn('streamBlocks',cards['B'])
        aborted=cards['B']['streamFailure']
        self.assertFalse(aborted['verified'])
        self.assertTrue(aborted['allEnginesStopped'] and aborted['busMasterRestored'])
        self.assertEqual(aborted['firstArmedPoll']+aborted['completed'],aborted['polls'])
        self.assertEqual(aborted['retainedBytes'],0)
        self.assertFalse((DOCS/'v66-B-blocks.raw').exists())

    def test_backplane_evidence(self):
        from tools.verify_stream import reconstruct
        for v in (67,68,69):
            cards=json.loads((DOCS/f'v{v}-session.json').read_bytes())['cards']
            for role in 'AB':
                if v>=68:
                    self.assertEqual(cards[role]['startup']['control'],0x10df)
                    self.assertEqual(cards[role]['startup']['referenceSource'],'PXI_Clk10')
                    if role=='B' and v==68:
                        stopped=cards[role]['streamFailure']
                        self.assertEqual(stopped['reason'],'activeSeekRejected')
                        self.assertEqual(stopped['controller'],0x93)
                        self.assertFalse(stopped['waveBusMasterEnabled'])
                        self.assertFalse((DOCS/'v68-B-blocks.raw').exists())
                        self.assertNotIn('streamBlocks',cards[role])
                        continue
                active=cards[role]['streamBlocks']
                raw,tail=reconstruct(DOCS,v,role,active)
                self.assertEqual((len(raw),len(tail),active['matched']),(8110080,256,263))
                self.assertFalse(active['synchronized'])

    def test_stream_offset(self):
        from tools.stream_codes import analyze
        for name in 'AB':
            for v in (64,65):
                result=analyze(DOCS,v,name)
                self.assertEqual(result['biasChannel'],v-64)
                self.assertEqual(result['matched'],15)
                self.assertEqual(result['groups'],61440)
                response=result['response']
                self.assertEqual(response['consistentModulo4Paths'],[v-64,v-62])
                self.assertGreater(response['activeRange'][0],response['maximumLeakage']*4)
                self.assertEqual(response['blocks'],16)
                for key in ('channelMappingVerified','synchronized','calibrated','chronologicalOrderVerified'):
                    self.assertFalse(result[key])

    def test_interleaved_steps(self):
        from tools.wave_codes import offset_response
        for name in 'AB':
            for v, expected in ((59,[0,1]),(60,[2,3])):
                report = offset_response(DOCS,v,name)
                self.assertEqual(report['consistentModulo4Paths'],expected)
                self.assertFalse(report['chronologicalOrderVerified'])
                self.assertFalse(report['channelMappingVerified'])
                self.assertFalse(report['calibrated'])

    def test_finite_rearm(self):
        from tools.rearm import controller
        # Exercise a second-pass report with the real v58 words and artificial
        # prior evidence. No fixture claims that v58 was actually rearmed.
        for name, card in json.loads((DOCS/'v58-session.json').read_bytes())['cards'].items():
            r, e = card['record'], card['recordEvents']
            rid = r['registryID']
            d = e['dma']
            timed = dict(card=name,registryID=rid,verified=True,record=r,events=e,
                         registerReads=r['registerReads']+d['registerReads'],
                         registerWrites=r['registerWrites']+d['registerWrites'])
            check_timed(timed,name,name,rid,version=58)
            prior=int(e['segments'][0]['start'])-1
            e.update(previousReference=str(prior))
            d['streamStates'][0]='0x00000402'
            r.update(rearmed=True,counterBaseline=[0,2])
            def run(reference):
                return check_timed(timed,name,name,rid,version=61,previous_reference=reference)
            run(prior)
            self.assertEqual(len(controller(timed)),37)
            for bad in [0,prior-1,prior+1]:
                with self.assertRaises(ValueError):
                    run(bad)
            e['previousReference']=str(prior+1)
            with self.assertRaises(ValueError):
                run(prior+1)
            e['previousReference']=str(prior)
            for wrong in [[1,0],[0,3],[64,2],[0,1]]:
                r['counterBaseline']=wrong
                with self.assertRaises(ValueError):
                    run(prior)
            r['counterBaseline']=[0,0]
            run(prior)
            d['streamStates'][0]='0x00040101'
            with self.assertRaises(ValueError):
                run(prior)

    def test_dac_lanes(self):
        from tools.wave_codes import offset_response
        for name in 'AB':
            for version,position in [(38,0),(39,2)]:
                report=offset_response(DOCS,version,name)
                self.assertEqual(report['consistentModulo4Path'],position)
                self.assertFalse(report['channelMappingVerified'])
                for row in report['changesBy32']:
                    for i,delta in enumerate(row):
                        if i%4==position:
                            self.assertTrue(16<delta<19)
                        else:
                            self.assertLess(abs(delta),1)

    def test_independent_phase_shift(self):
        from tools.wave_codes import analyze
        for name in 'AB':
            candidates=set(range(1,65))
            for version,spacing,phase in [(40,577,16),(41,578,28),(42,33314,40)]:
                r=analyze(DOCS,version,name,4)
                card=json.loads((DOCS/f'v{version}-session.json').read_bytes())['cards'][name]
                bounds=estimate_tick(card['stamp'],card['recordEvents'])
                self.assertEqual(bounds,card['tickEstimate'])
                self.assertTrue(bounds['lowerHz']<156250000<bounds['upperHz'])
                self.assertEqual(r['referenceSpacing'],spacing)
                self.assertEqual(r['rotations'],[phase])
                self.assertEqual(r['divisor'],125 if version==42 else 1)
                self.assertIn(32,r['candidateWordsPerTick'])
                candidates.intersection_update(r['candidateWordsPerTick'])
            self.assertEqual(candidates,{32})

    def test_positioning_from_ni(self):
        from tools.verify_session import window_position
        expected={40:[252,249,249,254],41:[249,250,253,254],42:[2,1,2,2],43:[2,1]}
        for version,first in expected.items():
            cards=json.loads((DOCS/f'v{version}-session.json').read_bytes())['cards']
            for i,name in enumerate("A" if version==43 else "AB"):
                card=cards[name]
                d=card['record']['divisor']
                for j,s in enumerate(card['recordEvents']['segments']):
                    p=window_position(s,d)
                    self.assertEqual(p['firstGroup'],first[2*i+j])
                    self.assertEqual(p['seekBytes'],1920 if d==1 else 0)
                    self.assertEqual(p['discardBefore']+p['groups']+p['discardAfter'],2080)
                    for k in ('reference','start','tdc','sync','stopCount'):
                        with self.assertRaises(ValueError): window_position(dict(s,**{k:"1"}),d)
                    with self.assertRaises(ValueError): window_position(s,0)
                    ref=int(s["reference"])
                    for bad in [ref-1,ref+128*d]:
                        with self.assertRaises(ValueError): window_position(dict(s,tdc=str(bad<<12)),d)

    def test_progress_proof(self):
        from tools.verify_session import progress_rates
        events=[]
        for s in range(2):
            for i in range(3):
                t=1000+1000*s+i*(220+200*s)
                events.append(dict(record=s+1,completedRecords=s,beforeUS=t,afterUS=t+12,
                                   rawBytes=64+80*(t-900-1000*s)))
        for r in progress_rates(events):
            self.assertLess(r["lowerBytesPerSecond"],80000000)
            self.assertGreater(r["upperBytesPerSecond"],80000000)
        for index,bad in [(1,dict(beforeUS=1211)),(3,dict(rawBytes=63)),(2,dict(rawBytes=262145)),
                          (4,dict(completedRecords=0)),(5,dict(afterUS=14000)),(5,dict(rawBytes=8064))]:
            invalid=list(events)
            invalid[index]=dict(events[index],**bad)
            with self.assertRaises(ValueError):
                progress_rates(invalid)
        with self.assertRaises(ValueError):
            progress_rates(events[:-1])

    def test_wait_phase_uses_slot_start(self):
        from tools.wave_codes import analyze
        for name,ref,start,phase in [("A",35223,35069,36),("B",34333,34371,32)]:
            x=analyze(DOCS,49,name,4)
            self.assertEqual((x['referenceSpacing'],x['startSpacing'],x['rotations']),(ref,start,[phase]))
            self.assertEqual(x['candidateWordsPerTick'],[32])
            self.assertEqual(x['seekDeltaWords'],0)

    def test_router_without_fine_word(self):
        from tools.verify_session import check_events,window_position
        e=json.loads((DOCS/'v48-session.json').read_bytes())['cards']['A']['recordEvents']
        rid=e['registryID']
        check_events(e,"stopped","A",rid,segments=2,coarse=True,historical=True)
        with self.assertRaises(ValueError):
            check_events(e,"no decoder","A",rid,segments=2,coarse=True)
        slots=[]
        for i in range(2):
            a,b,c,d=[int(w['value61']) for w in e['events'][4*i:4*i+4]]
            slot=dict(record=i+1,start=str(a),reference=str(b),sync=str(c),stopCount=str(d),
                      referenceMinusStart=str(b-a))
            if i:slot['referenceSpacing']=str(b-int(slots[-1]['reference']))
            slots.append(slot)
            p=window_position(slot,125,wait=True)
            self.assertEqual((p["firstGroup"],p["seekBytes"]),[(191,1408),(271,2048)][i])
        updated=dict(e,verified=True,segments=slots)
        check_events(updated,"v49 replay","A",rid,segments=2,coarse=True)
        for invalid in [dict(updated,events=e['events'][1:]+e['events'][:1]),
                        dict(updated,segments=[dict(slots[0],tdc="0"),slots[1]]),
                        dict(updated,tagMask=188),dict(updated,credits=[0,88,8,8])]:
            with self.assertRaises(ValueError):
                check_events(invalid,"bad","A",rid,segments=2,coarse=True)

    def test_delayed_reference_window(self):
        from tools.verify_session import window_position, wave_seek
        def segment(ticks, stop=390):
            ref=100+ticks
            return dict(start='100',reference=str(ref),sync=str(ref),
                        tdc=str((ref+4)<<12),stopCount=str(stop))
        good=segment(30420)
        w=window_position(good,125,wait=True)
        self.assertEqual((w["firstGroup"],w["seekBytes"],w["discardBefore"]),(922,7296,10))
        self.assertEqual(wave_seek(47,good),7296)
        with self.assertRaises(ValueError):window_position(good,125)
        with self.assertRaises(ValueError):wave_seek(47,None)
        for bad in [segment(15999),segment(512001),segment(30420,373),segment(30420,4097),
                    segment(511999,4096),dict(good,sync="15")]:
            with self.assertRaises(ValueError):window_position(bad,125,wait=True)

    def test_counter_bounds(self):
        earlier=dict(dataPathTick="100",hostWindowUS=[1000000,1000200])
        later=dict(segments=[dict(start="156250100")],hostWindowUS=[1999800,2000100])
        result=estimate_tick(earlier,later)
        self.assertLess(result['lowerHz'],156250000)
        self.assertGreater(result['upperHz'],156250000)
        for dates in ([0,0],[1,10],[0,2000100],[2000010,2000000],[2000000,2050001],[1000201,1000202]):
            self.assertRaises(ValueError,estimate_tick,earlier,{**later,'hostWindowUS':dates})

    def test_v36_two_slots_and_phase(self):
        source=json.loads((DOCS/'v36-session.json').read_bytes())['cards']
        for name,card in source.items():
            rid=card['record']['registryID']
            samples=[]
            for n, key in enumerate(('wave','secondWave'),1):
                w=card[key].copy()
                data=(DOCS/f"v36-{name}-wave{'' if n==1 else '2'}.raw").read_bytes()
                self.assertEqual(w['sha256'],hashlib.sha256(data).hexdigest())
                w['rawWords16']=list(struct.unpack('<2048H',data))
                self.assertEqual(check_wave(w,key,name,rid,size=4096,record=n,stride=262144),data)
                samples.append(w['rawWords16'])
                self.assertRaises(ValueError,check_wave,w,key,name,rid,size=4096,record=n,stride=262144,normal=True)
            period=samples[0][:44]
            self.assertEqual(samples[1],[period[(i-16)%44] for i in range(2048)])
            self.assertEqual(card['recordEvents']['segments'][1]['referenceSpacing'],'2425')

    def test_normal_validation(self):
        wave=copy.deepcopy(self.source['A']['wave'])
        rid=wave['registryID']
        raw=[((i*23+i//7)%1024)<<6 for i in range(2048)]
        wave.update(record=1,slotStartBytes=0,rawWords16=raw,normalADC=True,signed10Aligned=True,
                    internalPatternVerified=False,distinctWords=len(set(raw)))
        for key in ('testEncoding','shortestPeriodWords'):
            wave.pop(key,None)
        def validate():
            return check_wave(wave,"normal","A",rid,size=4096,record=1,stride=262144,normal=True)
        self.assertEqual(validate(),struct.pack('<2048H',*raw))
        for k,bad in [('internalPatternVerified',True),('normalADC',False),('signed10Aligned',False),
                      ('distinctWords',0),('testEncoding','signed10Left'),('shortestPeriodWords',44)]:
            old=wave.get(k)
            wave[k]=bad
            self.assertRaises(ValueError,validate)
            wave[k]=old
        raw[2047]|=1
        wave['distinctWords']=len(set(raw))
        self.assertRaises(ValueError,validate)

    def test_real_waveform_and_wrong_segment(self):
        for name, card in self.source.items():
            wave=copy.deepcopy(card["wave"])
            rid=wave["registryID"]
            data=(DOCS/f"v31-{name}-wave.raw").read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(),wave["sha256"])
            wave["rawWords16"]=list(struct.unpack("<2048H",data))
            self.assertEqual(check_wave(wave,"offline",name,rid,size=4096),data)
            wave.update(record=2,slotStartBytes=262144)
            def validate():
                return check_wave(wave,"offline",name,rid,size=4096,record=2,stride=262144)
            self.assertEqual(validate(),data)
            wave["slotStartBytes"]=0
            self.assertRaises(ValueError,validate)
            wave["slotStartBytes"]=262144
            wave["rawWords16"][-1]^=1
            self.assertRaises(ValueError,validate)

    def test_two_segments_offline(self):
        # Combine two independent fixtures in memory to exercise the parser.
        # Never present this data as a two-segment hardware measurement.
        a,b=self.source["A"],self.source["B"]
        rec=copy.deepcopy(a["record"])
        rec.update(requestedRecords=2,recordCounts=[2,2],recordStrideBytes=262144)
        e=copy.deepcopy(a["recordEvents"])
        e["events"].extend(b["recordEvents"]["events"])
        e["dma"]["transferredBytes"]=80
        e.update(observedBytes=80,changedWords=10,limitBytes=88,descriptorBytes=256,
                 preArmCredit=88,credits=[0,88,8,8],segments=[])
        previous=0
        for i,card in enumerate((a,b),1):
            v={item["tag"]:item["value61"] for item in card["recordEvents"]["events"]}
            desc=dict(record=i,start=v[2],reference=v[3],sync=v[7],stopCount=v[4],tdc=v[5],
                      referenceMinusStart=str(int(v[3])-int(v[2])))
            if previous:
                desc["referenceSpacing"]=str(int(v[3])-previous)
            previous=int(v[3])
            e["segments"].append(desc)
        r=dict(card="A",registryID=rec["registryID"],record=rec,events=e,verified=True,
               registerReads=rec["registerReads"]+e["dma"]["registerReads"],
               registerWrites=rec["registerWrites"]+e["dma"]["registerWrites"])
        def validate():
            check_timed(r,"offline","A",rec["registryID"],version=34)
        check_timed(r,"offline","A",rec["registryID"],version=33)
        self.assertRaises(ValueError,validate)
        r["registerWrites"]+=2
        rec["registerWrites"]+=2
        validate()
        e["events"][4],e["events"][5]=e["events"][5],e["events"][4]
        validate()
        for obj,key,value in ((rec,"recordCounts",[1,1]),(rec,"recordStrideBytes",16384),
                              (e,"preArmCount",8),(e,"credits",[0,88,0,0]),(e,"changedWords",9),
                              (e,"events",e["events"][:-1]),(e,"segments",e["segments"][::-1]),
                              (e["dma"],"transferredBytes",72),(e["dma"],"busMasterDisabled",False)):
            saved=obj[key]
            obj[key]=value
            self.assertRaises(ValueError,validate)
            obj[key]=saved
        validate()


if __name__=="__main__":
    unittest.main()

