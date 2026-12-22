"""Cross-check the complete paired synthetic records and signed lane exports."""
import csv
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_depth import inspect, LABELS, HEADER, FRAME, KEEP


def run(host,*items,ok=True):
    cmd=subprocess.run([host,*items],capture_output=True,timeout=180)
    if ok:
        assert cmd.returncode==0,cmd.stderr[:240]
        return json.loads(cmd.stdout)
    assert cmd.returncode==1 and not cmd.stdout and cmd.stderr


def reject(host,path):
    try:
        inspect(path,True)
    except (ValueError,AssertionError,RuntimeError,KeyError):
        pass
    else:
        raise AssertionError("Python accepted a modified slot")
    run(host,"depth-info",path,ok=False)


def check_receipts(folder,manifest):
    """Use the same fixture decoder and simulate only the registry snapshots."""
    from copy import deepcopy
    from unittest.mock import patch
    from tools import verify_depth as audit

    version=json.loads(manifest.read_bytes())["probeVersion"]
    ids=[json.loads(manifest.read_bytes())["cards"][c]["registryID"] for c in "AB"]
    bindings={"A":999001,"B":999002}
    with TemporaryDirectory(dir=folder) as cache:
        root=Path(cache)
        evidence=root/f"v{version}-depth"
        evidence.mkdir()
        (root/f"v{version}-finite").symlink_to(manifest.parent.resolve(),target_is_directory=True)
        def save(leaf,data):
            (evidence/f"{leaf}.json").write_text(json.dumps(data,sort_keys=True))
        save("bindings",list(bindings.values()))
        state={"cards":[{"name":c,"probe":{"PCICommand":0,"Recheck":2}} for c in "AB"],"test":True}
        snapshots={"host-waves":deepcopy(state)}
        for label in LABELS:
            path=folder/(label+".pxdepth")
            (evidence/path.name).symlink_to(path.resolve())
            row,_=inspect(path,True,manifest)
            save(label+"-report",row)
            save(label+"-before",state)
            p=state["cards"]["AB".index(label[0])]["probe"]
            p.update(DepthSlot=int(label[1])-1,DepthClosed=int(label[1])-1,DepthAnchor=1,DepthReady=1,
                     DepthRestored=1,DepthCompleted=688,DepthMatches=687,DepthFailure=0,
                     DepthFirst=row["firstGroup"],DepthStop=row["stopBytes"],
                     DepthTotalUS=row["totalMasterUS"],DepthMaxUS=row["maxMasterUS"])
            save(label+"-after",state)
            p["DepthClosed"]+=1
            save(label+"-closed",state)
            snapshots["host-depth-"+label.lower()]=deepcopy(state)

        class Fixture:
            def __init__(self):
                self.ids=ids
                self.version=version
                self.logs=root/"native"
                self.last={c:x["probe"] for c,x in zip("AB",self.read("host-waves")["cards"])}
            def read(self,key):
                return deepcopy(snapshots[key])
            def log(self,key):
                assert key=="prepared"
                return dict(bindings=bindings)
            def snapshot(self,key,aligned):
                assert aligned
                assert list(self.last.values())==[x["probe"] for x in snapshots["host-"+key]["cards"]]

        def run_proof(through):
            stats=dict(hostSnapshots=0,independentSnapshots=0)
            audit.verify_slots(Fixture(),stats,through)
            return stats
        def decode(path,source):
            return inspect(path,True,source)
        with patch.object(audit,"inspect",decode):
            stats=run_proof("live")
            assert stats["hostSnapshots"]==16 and stats["independentSnapshots"]==4
            assert stats["depthADCWords"]==42238976 and stats["depthBytes"]==84477952
            assert stats["depthDMABytes"]==85245952 and tuple(stats["depth"])==LABELS
            for leaf in ["A1-before","A1-after","A1-closed","A1-report","bindings"]:
                path=evidence/(leaf+".json")
                original=path.read_bytes()
                bad=json.loads(original)
                if leaf=="bindings":
                    bad.reverse()
                elif leaf.endswith("report"):
                    bad["totalMasterUS"]+=1
                else:
                    i=1 if leaf.endswith("before") else 0
                    p=bad["cards"][i]["probe"]
                    changed="Recheck" if i else "DepthClosed"
                    p[changed]+=1
                save(leaf,bad)
                try:
                    run_proof("depth-a1")
                except ValueError:
                    pass
                else:
                    raise AssertionError("changed registry proof accepted for "+leaf)
                path.write_bytes(original)
            missing=evidence/"B1-INCOMPLETE.txt"
            missing.write_text("failed")
            assert tuple(run_proof("depth-a2")["depth"])==("A1","A2")
            try:
                run_proof("depth-b1")
            except ValueError:
                pass
            else:
                raise AssertionError("reused failed slot")
    print("Depth receipts: four slots and sixteen state changes, peer drift, wrong binding and missing closure rejected")


def main(host,folder,manifest):
    check_receipts(folder,manifest)
    for label in LABELS:
        path=folder/(label+".pxdepth")
        report,digest=inspect(path,True,manifest)
        assert digest==sha256(path.read_bytes()).hexdigest()
        assert report["record"]==int(label[1]) and report["card"]==label[0]
        if label!="A1":
            continue
        assert report==run(host,"depth-info",path)
        with TemporaryDirectory(dir=folder) as tmp:
            base=Path(tmp)
            output=base/"record.raw"
            assert report==run(host,"depth-raw",path,output)
            run(host,"depth-raw",path,output,ok=False)
            data=output.read_bytes()
            assert len(data)==KEEP and sha256(data).hexdigest()==report["retainedSHA256"]
            lanes=base/"lanes"
            index=run(host,"lanes-export",path,lanes)
            run(host,"lanes-export",path,lanes,ok=False)
            assert index["sourceKind"]=="depthFixture" and index["sourceSHA256"]==report["retainedSHA256"]
            assert len(index['parts'])==3 and index==json.loads((lanes/'index.json').read_bytes())
            origin=report['firstGroup']
            count=0
            for part in index['parts']:
                csv_file=lanes/part['file']
                assert part["csvSHA256"]==sha256(csv_file.read_bytes()).hexdigest()
                assert part['firstGroup']==origin+count and part['label']==label
                assert part["referenceGroup"]==origin+1280000
                with csv_file.open() as stream:
                    rows=csv.reader(stream)
                    assert next(rows)==["sample"]+["L%d_signed10" % k for k in range(4)]
                    for j in range(part["groups"]):
                        actual=list(map(int,next(rows)))
                        assert actual==[origin+count]+[n>>6 for n in struct.unpack_from('<4h',data,count*8)]
                        count+=1
                    assert next(rows,None) is None
            assert count==report['groups']
            other=folder/"B1.pxdepth"
            paired=base/"AB1.csv"
            run(host,"depth-pair",path,path,paired,ok=False)
            run(host,"depth-pair",path,folder/"B2.pxdepth",paired,ok=False)
            run(host,"depth-pair",other,path,paired,ok=False)
            assert not paired.exists()
            partner=base/"b.raw"
            second=run(host,"depth-raw",other,partner)
            other_data=partner.read_bytes()
            assert run(host,"depth-pair",path,other,paired)==[report,second]
            run(host,"depth-pair",path,other,paired,ok=False)
            with paired.open() as stream:
                rows=csv.reader(stream)
                assert next(rows)==["record","relative_group","A_group","B_group"]+[
                    f"{card}_word_{j}" for card in "AB" for j in range(4)]
                for j in range(count):
                    target=[1,j-1280000,origin+j,second["firstGroup"]+j]
                    target.extend(v>>6 for v in struct.unpack_from("<4h",data,j*8))
                    target.extend(v>>6 for v in struct.unpack_from("<4h",other_data,j*8))
                    assert list(map(int,next(rows)))==target,j
                assert next(rows,None) is None
            original=path.read_bytes()
            for i,bit in [(0,1),(24,4),(40,1),(63,1),(64,1),(192,1),(320,1),
                          (FRAME+320+1,1),(333*FRAME+320+2048+7,1),(687*FRAME+320+1,1)]:
                bad=bytearray(original)
                bad[HEADER+i]^=bit
                # Recompute the whole-frame hash and header digest to isolate
                # geometry, gate, continuity and anchor validation.
                n,m=struct.unpack_from('<QQ',bad,8)
                end=56+n+m+4*16640
                new=sha256(bad[HEADER:]).hexdigest().encode()
                bad[56:56+n]=bad[56:56+n].replace(report['framesSHA256'].encode(),new)
                bad[24:56]=sha256(bad[56:end]).digest()
                modified=base/"changed.pxdepth"
                modified.write_bytes(bad)
                reject(host,modified)
    print("Depth archives: four paired slots, rehashed corruptions, three untimed CSV parts, 2639936 paired rows and raw samples match")


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=4:
        raise SystemExit("usage: python3 tests/verify_depth.py HOST FOLDER SHARED_MANIFEST")
    main(*map(Path,sys.argv[1:]))
