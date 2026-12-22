"""Assemble and re-read full-rate dual-card archives from local evidence only."""
import argparse
from hashlib import sha256
from io import BytesIO
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile, ZIP_DEFLATED

from verify_analog_lanes import verify as verify_csv
from tools.collect_desk import canonical, decode, read_record, round_suffix
from tools.verify_full_analog import verify, verify_binding


def package(root, version, host, destination):
    """Validate both boards, packet sequences and all exported sample words."""
    root = root.resolve(strict=True)
    key = f'v{version}-'
    original = (root / (key+'session.json')).read_bytes()
    report = decode(original)
    assert canonical(verify_binding(root,version)) == canonical(report)
    steps = report['analog']
    count = sum(name.startswith('full-a') for name in steps)
    assert count in range(1,5)
    assert not destination.exists() and not destination.is_symlink()
    hashes = {}
    inventory = [f'NI SD200 · v{version} · ScopeDesk', '',
                 '每轮一个目录。打开 A.pxfast 或 B.pxfast，在设备栏切换第一段和第二段。',
                 '两卡先后采集，各用机内偏置阶跃，线缆全部断开。两卡没有同时触发。',
                 'CSV 的四列为有符号 10 位原始码。等效毫伏仅用于比较机内阶跃。',
                 '外部电压、时钟和 BNC 映射尚未验证。原生文件含本卡数值表及临时设备 ID，请保留在本机。',
                 '每个索引含原生文件和分片摘要。SHA256SUMS 覆盖其余所有文件。']
    if report.get('stoppedAt'):
        inventory.append(f"本次绑定在 {report['stoppedAt']} 停机。仅包含此前通过验证的完整轮次。")
    # A temporary file next to the destination permits no-replace publication.
    with TemporaryDirectory(dir=destination.parent) as tmp:
        stage = Path(tmp) / 'series.zip'
        with ZipFile(stage,'x',compression=ZIP_DEFLATED,compresslevel=4) as archive:
            def add(path, data):
                assert path not in hashes
                archive.writestr(path,data)
                hashes[path] = sha256(data).hexdigest()
            add(key+'session.json',original)
            for number in range(1,count+1):
                suffix = round_suffix(version,True,number)
                prefix = f'round-{number}/'
                inventory.extend(['', f'第 {number} 轮'])
                for card in 'AB':
                    row = steps['full-'+card.lower()+suffix]
                    source = root / (key+'fast'+suffix) / (card+'.pxfast')
                    data = read_record(source,True)
                    assert sha256(data).hexdigest()==row['scopeDesk']['fileSHA256']
                    assert verify(BytesIO(data))=={k:v for k,v in row.items() if k!='scopeDesk'}
                    add(prefix+source.name,data)
                    del data
                    with TemporaryDirectory(dir=tmp) as work:
                        folder=Path(work)/'csv'
                        call=subprocess.run([host,'lanes-export',source,folder],check=True,
                                            capture_output=True,timeout=180)
                        index=(folder/'index.json').read_bytes()
                        info=decode(index)
                        assert info==decode(call.stdout)
                        assert info['sourceSHA256']==row['scopeDesk']['fileSHA256']
                        assert info.get('captureRound')==row.get('round')
                        groups=verify_csv(source,folder,measurements=True)
                        assert groups==2*2639936 and info['sourceKind']=='fast'
                        add(prefix+card+'/index.json',index)
                        for part in info['parts']:
                            raw=(folder/part['file']).read_bytes()
                            assert sha256(raw).hexdigest()==part['csvSHA256']
                            add(prefix+card+'/'+part['file'],raw)
                    assert sha256(read_record(source,True)).hexdigest()==hashes[prefix+source.name]
                    edge='上升沿' if row['rising'] else '下降沿'
                    mv=row.get('rangeMV',1000)
                    inventory.append(f"{card}{row['triggerInput']} · {mv//1000} Vpp · {edge} {row['levelMV']} mV · {groups:,} 组")
                    print(number,card,groups,row['physicalReads'],flush=True)
            add('README.txt', ('\n'.join(inventory)+'\n').encode())
            digest=''.join(f'{value}  {name}\n' for name,value in hashes.items()).encode()
            archive.writestr('SHA256SUMS',digest)
        with ZipFile(stage) as archive:
            assert archive.namelist()==list(hashes)+['SHA256SUMS']
            assert archive.read('SHA256SUMS')==digest
            for name,value in hashes.items():
                assert sha256(archive.read(name)).hexdigest()==value
        os.link(stage,destination)
    print(destination,destination.stat().st_size)


if __name__=='__main__':
    if not __debug__:
        sys.exit('enable assertions')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('root',type=Path)
    p.add_argument('version',type=int)
    p.add_argument('destination',type=Path)
    p.add_argument('--host',type=Path,default=Path('build/PXIeHost'))
    a=p.parse_args()
    os.umask(0o077)
    package(a.root,a.version,a.host.resolve(strict=True),a.destination)
