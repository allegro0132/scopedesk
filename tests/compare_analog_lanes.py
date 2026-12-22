"""Compare completed, independently triggered internal steps at two divisors."""
import argparse
import json
import statistics
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

from verify_analog_lanes import decode, verify


def export(host, build, folder, version, card, short):
    archive = build/f'verified-v{version}'
    source = archive/(f'v{version}-{card}.pxedge' if short else f'v{version}-fast/{card}.pxfast')
    session = decode((archive/f'v{version}-session.json').read_bytes())
    assert session['probeVersion'] == version and not session.get('stoppedAt')
    command = [host, 'lanes-export', source, folder]
    result = subprocess.run(command, check=True, capture_output=True, timeout=240)
    index = decode(result.stdout)
    assert index == decode((folder/'index.json').read_bytes())
    n = verify(source, folder, measurements=True)
    key = ('capture-' if short else 'full-') + card.lower()
    assert index['sourceSHA256'] == session['analog'][key]['scopeDesk']['fileSHA256']
    assert index['version'] == version
    values = index['internalSteps']
    assert all(row['label'][0] == card for row in values)
    trigger = dict(index['analogTrigger'])
    # Older versions had only the unity preset.
    if version>=100 and trigger.get('requestedRangeMV')==1000:
        del trigger['requestedRangeMV']
    divisor = trigger.pop('divisor')
    assert divisor == (1250 if short else 1)
    return trigger, dict(version=version, divisor=divisor, totalGroups=n,
                         sourceSHA256=index['sourceSHA256'], steps=values)


def compare(short, full):
    if short[0] != full[0]:
        raise ValueError("incompatible front end, edge or threshold")
    result = dict(analogTrigger=short[0], short=short[1], full=full[1])
    widths = [[item.get('transitionGroups') for item in row['steps']]
              for row in (short[1], full[1])]
    # Don't silently average over only the unambiguous records.
    if all(x is not None and x > 0 for pair in widths for x in pair):
        result['meanWidthRatio'] = statistics.mean(widths[1])/statistics.mean(widths[0])
    return result


def main():
    if not __debug__:
        sys.exit('enable assertions')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('host', type=Path)
    parser.add_argument('build', type=Path)
    parser.add_argument('--short', type=int, default=98)
    parser.add_argument('--full', type=int, default=99)
    a = parser.parse_args()
    data = dict(externalSource=False, timebaseVerified=False, calibrated=False, cards={})
    for card in 'AB':
        with TemporaryDirectory() as tmp:
            short = export(a.host, a.build, Path(tmp)/'short', a.short, card, True)
            full = export(a.host, a.build, Path(tmp)/'full', a.full, card, False)
            data['cards'][card] = compare(short, full)
    print(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False))


if __name__ == '__main__':
    main()
