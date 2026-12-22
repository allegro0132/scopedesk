"""Compare calibration-source settings in NI 26.8 virtual kernel memory only."""
import json
from pathlib import Path
import sys

from trace_frontend_commit import verify


def check(directory):
    catalog=Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json'
    rows=json.loads(catalog.read_bytes())['rows']
    fixed=[row for row in rows if row[0]==1000000 and row[1]==1 and row[3:5]==[0,0]]
    assert len(fixed)==1
    tests=steps=0
    for route in (0,1,2,7,8,10,20,21):
        for flag in (0,1):
            for source in (0,1):
                for rising in (False,True):
                    steps+=verify(directory,fixed*2,source,rising,route=route,flag=flag)
                    tests+=1
    print('Tomic virtual selectors:',tests,'cases,',steps,'checks on two sources and both edges')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_cal_routes.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))
