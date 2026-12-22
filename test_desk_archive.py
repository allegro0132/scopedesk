"""The archive reader must not open a path from a remote receipt on replay."""
import json
from pathlib import Path
import tempfile
import unittest

from tools.verify_full_analog import round_count
from tools.collect_desk import checked_receipt, check_trigger, check_short_trigger, checked_path, decode, evidence, NativePair, read_record


class DeskArchive(unittest.TestCase):
    def setUp(self):
        self.dir=tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.pair=NativePair(95,Path(self.dir.name).resolve())
        self.parent=Path('/Users/absent/Library/Application Support/ScopeDesk/SD200')
        self.digest='0123456789abcdef'*4
        self.session='EAC59912-B1F5-4D7A-BAE4-97423D1D7821'
        self.receipt=dict(applicationVersion=95,transport='inProcess',action='edge-a',
                          card='A',sessionID=self.session,file=str(self.parent/self.session/'A.pxedge'),
                          sections=['A1','A2'],pagesPerSection=1,referencePage=1,groupsPerSection=2048,
                          tableSHA256=self.digest)
        self.write('A-desk',self.receipt)
        self.write('A-front',dict(tableSHA256=self.digest))

    def write(self,name,data,suffix='.json'):
        self.pair.path(name,suffix).write_text(json.dumps(data))

    def test_receipt(self):
        def check(receipt):
            return checked_path(receipt,'A',95,False,self.digest,self.parent)
        self.assertEqual(check(self.receipt),self.parent/self.session/'A.pxedge')
        for field,bad in dict(applicationVersion=94,transport='external',action='full-a',card='B',
                              sessionID=self.session.lower(),file='/tmp/A.pxedge',sections=['A2','A1'],
                              pagesPerSection=True,referencePage=0,groupsPerSection=2048.0,
                              tableSHA256='1'*64,surprise='new').items():
            with self.subTest(field=field),self.assertRaises(ValueError):
                check({**self.receipt,field:bad})
        path=str(self.parent/'..'/'SD200'/self.session/'A.pxedge')
        with self.assertRaises(ValueError):
            check(dict(self.receipt,file=path))
        with self.assertRaises(ValueError):
            checked_path(self.receipt,'A',95,False,self.digest,Path('/Users/somebodyElse'))
        fast=dict(self.receipt,action='full-a',file=str(self.parent/self.session/'A.pxfast'),
                  pagesPerSection=22,referencePage=11,groupsPerSection=2639936)
        self.assertEqual(checked_path(fast,'A',95,True,self.digest),Path(fast['file']))
        newer=dict(fast,applicationVersion=99)
        for k in range(1,69):
            self.assertEqual(checked_path(dict(newer,triggerChoice=k),'A',99,True,self.digest),Path(fast['file']))
        for k in (None, True, '13', 0, 69, 1.0):
            with self.assertRaises(ValueError):
                checked_path(dict(newer,triggerChoice=k),'A',99,True,self.digest)

    def test_full_trigger_receipt(self):
        pair=NativePair(99,Path(self.dir.name))
        for key in range(1,69):
            pair.path('A-desk').write_text(json.dumps(dict(triggerChoice=key)))
            packed=key<<16 | ((key-1)&1) | (int((key-1)&2==0)<<32)
            def document(code,meta):
                return dict(summary=dict(triggerChoice=code), source=dict(edge=dict(meta=[0]*4+[meta])))
            check_trigger(pair,'A',document(key,packed))
            for code,word in [(key+1,packed),(key,packed^1),(key,packed^2),(key,packed^(1<<32)),
                              (key,packed^(1<<16)),(key,packed|(1<<44)),(float(key),packed)]:
                with self.assertRaises(ValueError):
                    check_trigger(pair,'A',document(code,word))

    def test_rounds(self):
        pair=NativePair(101,Path(self.dir.name))
        from uuid import uuid4
        def receipt(name,token,tag):
            return dict(self.receipt,applicationVersion=101,card=name,triggerChoice=33,
                        action='full-'+name.lower()+tag,sessionID=token,sections=[name+'1',name+'2'],
                        file=str(self.parent/token/(name+'.pxfast')),pagesPerSection=22,
                        referencePage=11,groupsPerSection=2639936)
        pair.path('fast-3','').mkdir()
        with self.assertRaises(ValueError):
            round_count(pair,'live')
        pair.path('fast-3','').rmdir()
        for number in [1,2,3,4]:
            tag='' if number==1 else f'-{number}'
            session=self.session if number==1 else str(uuid4()).upper()
            self.assertEqual(round_count(pair,'full-a'+tag),number)
            pair.path('fast'+tag,'').mkdir()
            for name in 'AB':
                pair.path(name+'-front').write_text(json.dumps(dict(tableSHA256=self.digest)))
                file=pair.path(name+'-desk'+tag)
                good=receipt(name,session,tag)
                for bad in [dict(good,action='full-b'+tag if name=='A' else 'full-a'+tag),
                            dict(good,action=good['action']+'-1')]:
                    file.write_text(json.dumps(bad))
                    with self.assertRaises(ValueError):
                        checked_receipt(pair,name,True,round_no=number)
                if number>1 or name=='B':
                    file.write_text(json.dumps(receipt(name,self.session if number>1 else str(uuid4()).upper(),tag)))
                    with self.assertRaises(ValueError):
                        checked_receipt(pair,name,True,round_no=number)
                file.write_text(json.dumps(good))
                self.assertEqual(checked_receipt(pair,name,True,round_no=number),Path(good['file']))
                def doc(n,first,second):
                    return dict(summary=dict(triggerChoice=33),source=dict(
                        round=dict(number=n),front=dict(meta=[0]*5+[first<<48]),
                        edge=dict(meta=[0]*4+[(33<<16)|(1<<32),0,second<<48])))
                for span in (1000,10000):
                    check_trigger(pair,name,doc(number,span,span),number)
                # Intermediate spans were absent from 101 and 102.
                for span in (2000,5000):
                    with self.assertRaises(ValueError):
                        check_trigger(pair,name,doc(number,span,span),number)
                for data in (doc(True,1000,1000),doc(number+1,1000,1000),
                             doc(number,1000,10000),doc(number,20,20)):
                    with self.assertRaises(ValueError):
                        check_trigger(pair,name,data,number)
            self.assertEqual(round_count(pair,'live'),number)
        for n in (False,True,None,0,1.0,2.0,5):
            with self.assertRaises(ValueError):
                checked_receipt(pair,'A',True,round_no=n)
        with self.assertRaises(ValueError):
            checked_receipt(pair,'A',False,round_no=2)
        with self.assertRaises(ValueError):
            round_count(self.pair,'full-a-2')

    def test_short_trigger_receipt(self):
        pair=NativePair(249,Path(self.dir.name).resolve())
        for key in range(1,69):
            receipt=dict(self.receipt,applicationVersion=249,triggerChoice=key)
            pair.path('A-desk').write_text(json.dumps(receipt))
            checked_path(receipt,'A',249,False,self.digest)
            packed=((key-1)%2)|(key<<16)|(int((key-1)%4<2)<<32)
            words=[0]*16
            words[4]=packed
            words[15]=1250<<32
            check_short_trigger(pair,'A',dict(edge=dict(meta=words)))
            for i,changed in [(4,packed^1),(4,packed^(1<<32)),(4,packed^(1<<16)),(4,float(packed)),
                              (4,packed|(1<<57)),(15,1<<32),(15,words[15]+1)]:
                stale=list(words)
                stale[i]=changed
                with self.assertRaises(ValueError):
                    check_short_trigger(pair,'A',dict(edge=dict(meta=stale)))
        for key in (None,True,0,69,65569,1.0,'33'):
            with self.assertRaises(ValueError):
                checked_path(dict(self.receipt,applicationVersion=249,triggerChoice=key),'A',249,False,self.digest)
        with self.assertRaises(ValueError):
            checked_path(dict(self.receipt,applicationVersion=248,triggerChoice=33),'A',248,False,self.digest)

    def test_replay(self):
        item={'format':'SD200E01','number':1}
        self.write('A',item,'.pxedge')
        self.write('A-capture',item)
        self.write('A-capture-cache',dict(reversed(list(item.items()))))
        summary=evidence(self.pair,'A',False)
        self.assertEqual(summary['transport'],'inProcess')
        self.assertEqual(summary['sections'],2)
        self.write('A-capture-cache',dict(item,number=True))
        with self.assertRaises(ValueError):
            evidence(self.pair,'A',False)
        with self.assertRaises(ValueError):
            decode(b'{"number":1,"number":2}')

    def test_file_boundaries(self):
        path=self.pair.path('A','.pxedge')
        path.write_bytes(b'{}')
        alias=path.with_suffix('.link')
        alias.symlink_to(path)
        with self.assertRaises(ValueError):
            read_record(alias,False)
        with self.assertRaises(ValueError):
            read_record(path,True)
        path.write_bytes(bytes((1<<20)+1))
        with self.assertRaises(ValueError):
            read_record(path,False)


if __name__=='__main__':
    unittest.main()
