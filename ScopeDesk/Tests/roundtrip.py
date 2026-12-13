"""Check the desktop export path against an independent stdio server process."""
import csv
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import BUILD, Client


def verify(client, root):
    def capture(name):
        return client.call('open', source='file', file=name)

    report = json.loads((root / 'report.json').read_text())
    page = capture('capture.scope')
    fid = page['frameId']
    assert page['sourceFirst'] == report['sourceFirst'] == 900 and page['count'] == report['count'] == 2048
    assert page['startS'] == report['startS']
    details = page['metadata']['details']
    assert details['triggerSample'] == '1000' and details['cursorASample'] == '900'
    assert details['cursorBSample'] == '2947' and details['gate'] == 'cursors'
    metrics = client.call('measure', frameId=fid)['measurements']
    for channel in page['channels']:
        assert metrics[channel] == report['measurements'][channel]
    search = client.call('events', frameId=fid, channel='A0', level=0, hysteresis=.01, length=16)
    assert search['matches'][0]['index'] + page['sourceFirst'] == report['trigger']['sample']
    comparison = client.call('compare', frameId=fid, channel='A0', other='A1', maxLag=250)['comparison']
    assert all(v == report['comparison'][k] for k, v in comparison.items())
    fft = client.call('spectrum', frameId=fid, channel='A0', lowHz=0, highHz=2500, binCount=2048)
    assert fft['band'] == report['spectrum']['band'] and fft['peaks'] == report['spectrum']['peaks']
    with (root / 'spectrum.csv').open() as f:
        rows = list(csv.reader(f))[1:]
        assert len(rows) == len(fft['amplitudes'])
        assert all(float(row[0]) == i * fft['binHz'] and float(row[1]) == fft['amplitudes'][i]
                   for i, row in enumerate(rows))
    derived = client.call('math', frameId=fid, op='subtract', channel='A0', other='A1')
    saved = capture('math.scope')
    delta = client.call('compare', frameId=derived['frameId'], channel='M', other='M', otherFrameId=saved['frameId'])
    assert delta['comparison']['rmsDifference'] == 0
    assert client.call('measure', frameId=saved['frameId'])['measurements']['M'] == report['measurements']['M']
    for filename in ['capture.csv', 'trigger.csv']:
        item = capture(filename)
        assert item['count'] == 2048
        if filename == 'trigger.csv':
            assert math.isclose(item['startS'] + 100 * item['intervalS'], 0, abs_tol=1e-18)
        else:
            assert math.isclose(item['startS'], report['startS'])
        for channel in item['channels']:
            result = client.call('compare', frameId=fid, channel=channel, other=channel, otherFrameId=item['frameId'])
            assert result['comparison']['rmsDifference'] == 0


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as folder:
        subprocess.run([BUILD / 'test-Desk', '--export-session', folder], check=True)
        client = Client('--root', folder)
        try:
            verify(client, Path(folder))
        finally:
            client.close()
    print('Workbench to MCP passed: trigger origin, cursor gate, metrics, comparison, FFT, math and exact CSV samples')
