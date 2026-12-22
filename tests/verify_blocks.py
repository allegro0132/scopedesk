"""Consume the simulated C++ → Swift stream. Never touch the live host."""
import json
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_stream import validate, require, VERSIONS, OVERLAP, BIAS, validate_window


def main():
    source=json.load(sys.stdin)
    candidates=[k for k,(count,normal,span,_,step) in VERSIONS.items()
                if step==source['summary'][4]&0xffffffff and count==source['entered'] and normal==source['normalADC'] and span==source['summary'][5]&0xffffffff
                and BIAS.get(k,0)==source.get('biasChannel',-1)+1
                and (k>=67)==('startupPolls' in source)]
    version=max(candidates)
    def checked():
        return validate(source,'A','0x123',version)
    report, data, tail=checked()
    require(len(data)==VERSIONS[version][-1]*source['completed'] and len(tail)==OVERLAP, 'length')
    failures=0
    index=None
    def reject(obj,key,wrong):
        nonlocal failures
        saved=obj[key]
        obj[key]=wrong
        try:
            if index is None:
                checked()
            else:
                validate_window(block,'A','0x123',version,index,previous,overlap)
        except ValueError:
            failures+=1
        else:
            raise AssertionError('accepted modified '+str(key))
        finally:
            obj[key]=saved
    for index,block in enumerate(source['windows']):
        previous=source['fresh'] if not index else source['windows'][index-1]['after']
        step=VERSIONS[version][-1]
        overlap=data[index*step:index*step+OVERLAP] if index else b''
        reject(block['wave'],'slotOffsetBytes',1)
        reject(block['wave'],'firstSeekState','0x00000053')
        reject(block['wave']['memoryState'],0,'0x00000193')
        reject(block['wave']['memoryState'],1,'0x00000093')
        reject(block['wave']['dma'],'buffersRetained',True)
        reject(block['wave']['dma'],'pciRestored',False)
        reject(block['before'],'completedRecords',1)
        reject(block['before'],'rawBytes',63)
        reject(block['after'],'state',10)
        reject(block,'endUS',block['beginUS'])
        reject(block['wave']['rawWords16'],100,1)
        # Rotate each 11-group diagnostic period without damaging it.
        # This must still be detected at the adjacent window seam.
        words=block['wave']['rawWords16']
        if not source['normalADC']:
            reject(block['wave'],'rawWords16',words[4:]+words[-44:-40])
    index=None
    if version>=70:
        reject(source,'priorFiniteRounds',1)
        reject(source['trace'],15,2)
        reject(source['summary'],10,2)
        reject(source['summary'],11,1)
    if version>=67:
        reject(source,'startupPolls',0)
        reject(source,'cursorPolls',source['completed'])
        reject(source['summary'],9,(source['completed']<<32)|3)
        reject(source['trace'],10,0)
    reject(source,'matched',0)
    reject(source,'retainedBytes',0)
    reject(source,'stablePosition',1)
    require(checked()==(report,data,tail), 'source changed')
    print('C++ to Swift to Python:',len(data),'bytes,',report['matched'],'matching seams,',failures,'rejections')


if __name__=='__main__':
    main()
