"""Reject swapped slots and timing or DMA metadata changed in transit."""
import copy
import json
import sys
from pathlib import Path

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_routed import verify_events

def validate(value):
    return verify_events(value['burst'],value['events'],value['windows'],full_rate=True)

def main():
    tested=0
    trials=json.load(sys.stdin)
    assert [item['burst']['card'] for item in trials]==['B','A']
    for trial in trials:
        assert validate(trial)['CrossEventsBytes']==64
        for path in [('burst','times',11),('burst','times',12),('burst','path',7),
                     ('events','statusAtCompletion'),('events','zeroCreditChecks'),
                     ('events','hostWindowUS',0),('events','hostWindowUS',1),('events','preArmCount'),
                     ('events','dma','afterStopMask'),('events','dma','completed'),
                     ('events','dma','busMasterDisabled'), ('events','dma','buffersRetained'),
                     ('events','credits',2),('events','tagMask'),('events','observedBytes'),
                     ('windows',0,'seekBytes'),('windows',1,'discardBefore'),
                     ('windows',1,'discardAfter'),('windows',0,'record'),('windows',1,'firstGroup')]:
            modified=copy.deepcopy(trial)
            obj=modified
            for k in path[:-1]:
                obj=obj[k]
            key=path[-1]
            if type(obj[key]) is bool:
                obj[key]=not obj[key]
            elif path[1] in ('times','hostWindowUS'):
                obj[key]=0
            else:
                obj[key]^=1
            try:
                validate(modified)
            except (KeyError,TypeError,ValueError,RuntimeError):
                tested+=1
            else:
                raise AssertionError(path)
    print(f'Routed events: {tested} altered timing, DMA and window reports rejected')

if __name__=='__main__':
    main()
