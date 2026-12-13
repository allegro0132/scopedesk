"""Optional offline Codex client configuration check. No real Codex settings are changed."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import BUILD, Client, SERVER


def main():
    codex = shutil.which("codex")
    if not codex:
        sys.exit("The optional client configuration check needs a local codex executable.")
    with tempfile.TemporaryDirectory() as temp:
        home = Path(temp).resolve()
        server = home / 'Scope Ω "lab" 1' / 'scopedesk-mcp'
        server.parent.mkdir()
        server.symlink_to(SERVER.resolve(strict=True))
        for language in [None, "system", "en", "zh-Hans"]:
            option = [language] if language else []
            expected = ["--language", language] if language in {"en", "zh-Hans"} else []
            config = subprocess.check_output([BUILD / 'test-Desk', '--codex-config', server, *option])
            (home / 'config.toml').write_bytes(config)
            env = dict(os.environ, CODEX_HOME=str(home), HOME=str(home))
            parsed = json.loads(subprocess.check_output([codex, 'mcp', 'get', 'scopedesk', '--json'], cwd=home, env=env))
            launch = parsed['transport']
            assert parsed['enabled'] and launch['type'] == 'stdio'
            assert launch['command'] == str(server) and launch['args'] == ['--shared', *expected]
            client = Client(*launch['args'], executable=launch['command'])
            try:
                tools = client.rpc('tools/list')['tools']
                schema = next(t['inputSchema'] for t in tools if t['name'] == 'scope_open')
                assert schema['properties']['source']['enum'] == ['demo', 'shared']
                frame = client.call('open', source='demo', frequencyHz=15_625)
                result = client.call('measure', frameId=frame['frameId'], channels=['A0'], fields=['frequencyHz'])
                assert abs(result['measurements']['A0']['frequencyHz'] - 15_625) < 1e-7
            finally:
                client.close()
    print('Codex CLI parsed system, English and Chinese TOML. The parsed launch command returned a 15625 Hz measurement.')


if __name__ == '__main__':
    main()
