"""Reconcile the native preparation log with the cold checks and final registry.

The host logs one snapshot per step. The two independent inventories at
the boundaries are read from disk, never reconstructed from each other.
"""
import argparse
import contextlib
import io
import json
from pathlib import Path
import sys

if __package__:
    from .prepare_pair import Pair
    from .verify_session import check, require
else:
    from prepare_pair import Pair
    from verify_session import check, require

SETUP=['load','checkImage','inventory','startup','align','checkPattern']
LINK=['map','link','stamp']
STEPS=([f'{n}-access' for n in 'AB']+[f'{n}-{s}' for n in 'AB' for s in SETUP]
       +[f'{n}-{s}' for s in LINK for n in 'AB'])


class NativePair(Pair):
    def __init__(self,version,root):
        super().__init__(version,Path(root))
        self.logs=Path(root)/(self.prefix+'native')
        self.internal={}

    def log(self,key):
        return json.loads((self.logs/(key+'.json')).read_bytes())

    def read(self,key):
        if key[:2] in ('A-','B-'):
            suffix=key[2:]
            aliases={'attempt':'load','recheck-first':'checkImage','recheck-aligned':'checkPattern'}
            stage=aliases.get(suffix,suffix)
            if stage in SETUP+LINK:
                return self.log(key[:2]+stage)
        return super().read(key)

    def snapshot(self,phase,changed=None,aligned=False):
        if phase not in self.internal:
            return super().snapshot(phase,changed,aligned)
        data=self.internal[phase]
        check(data,phase,identityOK=True,capabilitiesOK=True,errors=[])
        if aligned:
            check(data,phase,adcAlignmentOK=True)
        for i,n in enumerate('AB'):
            probe=data['cards'][i]['probe']
            check(probe,phase,ProbeVersion=self.version,PCICommand=0,ChipSignature=0xc0107ad0)
            if n==changed:
                check(probe,phase,ConfigStatus=32,FPGAProbe=2,TopazRestored=1,RecheckRestored=1)
            else:
                require(probe==self.last[n],phase+' peer changed')
            self.last[n]=probe
        return self.last[changed]

    def verify_log(self):
        m=self.log('prepared')
        check(m,'manifest',probeVersion=self.version,ids=dict(zip('AB',self.ids)),
              actions=STEPS,referenceSource='PXI_Clk10',verified=True)
        require(set(m['bindings'])=={'A','B'} and len(set(m['bindings'].values()))==2 and
                all(type(x) is int and x>0 for x in m['bindings'].values()),'invalid bindings')
        require(not (self.logs/'INCOMPLETE.txt').exists() and not (self.logs/'stopped.json').exists(),
                'preparation stopped')
        initial=self.read('host-before')
        require(self.log('before')==initial,'native cold snapshot mismatch')
        prior=[c['probe'] for c in initial['cards']]
        for key in STEPS:
            role,stage=key.split('-')
            k='AB'.index(role)
            rid=self.ids[k]
            r=self.log(key)
            if stage=='access':
                check(r,key,authorized=True,consumed=False,registryID=rid)
                require(self.log(key+'-denied') in [
                    f'Unprivileged {action} 0xe00002e{code}' for action in ('open','query') for code in (1,2)
                ],key+' unauthorized probe not refused')
            else:
                check(r,key,verified=True,card=role,registryID=rid)
            status=self.log(key+'-status')
            check(status,key,identityOK=True,capabilitiesOK=True,controllers=initial['controllers'],errors=[])
            require(len(status['cards'])==2,key+' device count')
            for i,item in enumerate(status['cards']):
                current=item['probe']
                require(item==dict(initial['cards'][i],probe=current),key+' board identity changed')
                require(not any(v for p,v in current.items() if p.endswith(('Failure','Retained'))),
                        key+' fault/retained mapping')
                check(current,key,PCICommand=0,ProbeVersion=self.version)
                if k!=i or stage=='access':
                    require(prior[i]==current,key+' passive board changed')
                else:
                    require(prior[i]!=current,key+' no change')
                    if stage=='load':
                        check(current,key,TopazRestored=1,ConfigStatus=32,FPGAProbe=2)
                    elif stage.startswith('check'):
                        count=1 if stage=='checkImage' else 2
                        check(current,key,Recheck=count,RecheckRestored=1)
                        require(current==dict(prior[i],**{a:b for a,b in current.items() if a.startswith('Recheck')}),
                                key+' unexpected recheck changes')
                    prior[i]=current
            if stage in ['checkImage','inventory','startup','checkPattern',*LINK]:
                label={'checkImage':'checked','checkPattern':'aligned'}.get(stage,stage)
                self.internal[label+'-'+role.lower()]=status
        require(self.log(STEPS[-1]+'-status')==self.read('host-prepared'),'post-prepare changed')

    def run(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.admit()
            self.verify_log()
            for role,rid in zip('AB',self.ids):
                self.prepare(role,rid)
            for stage in LINK:
                for role,rid in zip('AB',self.ids):
                    self.dma(role,rid,stage)
            self.snapshot('prepared',aligned=True)
        return dict(probeVersion=self.version,preparationSteps=len(STEPS),ids=self.ids,
                    independentSnapshots=2,hostSnapshots=len(STEPS)+1)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,required=True)
    args=parser.parse_args()
    try:
        print(json.dumps(NativePair(args.version,args.root).run(),indent=2))
    except (KeyError,TypeError,ValueError,RuntimeError,IndexError,OSError) as exc:
        sys.exit(f'Invalid native preparation: {exc}')

