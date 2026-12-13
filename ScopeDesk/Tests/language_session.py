"""Verify localization and data stability from a copied, standalone stdio server."""
from pathlib import Path
import json
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import Client, SERVER
from rf_session import suggested


def verify_text(text, language):
    assert text.strip()
    assert bool(re.search(r"[\u3400-\u9fff]", text)) == (language == "zh-Hans"), text


def run(server, language):
    flags = ["--language", language]
    help_text = subprocess.check_output([server, "--help", *flags], cwd=server.parent, text=True)
    assert "system|en|zh-Hans" in help_text
    verify_text(help_text, language)
    requests = '{\n{"jsonrpc":"2.0","id":17,"method":"tools/list"}\n'
    output = subprocess.check_output([server, *flags], cwd=server.parent, input=requests, text=True)
    replies = [json.loads(line) for line in output.splitlines()]
    assert [reply.get("id") for reply in replies] == [None, 17]
    assert [reply["error"]["code"] for reply in replies] == [-32700, -32002]
    for reply in replies:
        verify_text(reply["error"]["message"], language)
    fixture = server.parent / "broken.csv"
    fixture.write_text("time_s,A0\n0,1\n0.1,invalid\n", encoding="utf-8")
    waveform = server.parent / "{0} 50% \u6d4b\u8bd5.csv"
    waveform.write_text("time_s,A0\n0,1\n0.1,2\n", encoding="utf-8")
    client = Client(*flags, "--root", str(server.parent), executable=server)
    schemas, data = {}, {}
    try:
        tools = client.rpc("tools/list")["tools"]
        for tool in tools:
            verify_text(tool.pop("description"), language)
            schemas[tool["name"]] = tool
        assert len(schemas) == len(tools) == 24
        for name, args in [("open", {"source": "demo", "count": False}), ("measure", {"frameId": "missing"})]:
            reply = client.rpc("tools/call", name="scope_" + name, arguments=args)
            assert reply["isError"]
            verify_text(reply["content"][0]["text"], language)
        reply = client.rpc("tools/call", name="scope_open", arguments={"source": "file", "file": fixture.name})
        text = reply["content"][0]["text"]
        assert reply["isError"] and "CSV" in text and "3" in text, text
        verify_text(text, language)
        data["file"] = client.call("open", source="file", file=waveform.name)
        assert data["file"]["source"] == waveform.name
        data["source"] = client.call("open", source="demo", rf="qamIF")
        data["ddc"] = suggested(client, data["source"], "ddc")
        data["vsa"] = suggested(client, data["ddc"], "vsa")
        data["short"] = suggested(client, data["ddc"], "vsa", count=100)
        warnings = data["short"]["vsa"].pop("warnings")
        assert warnings
        for text in warnings:
            verify_text(text, language)
        protocols = schemas["scope_open"]["inputSchema"]["properties"]["protocol"]["enum"]
        assert len(protocols) == 29
        for bus in protocols:
            frame = client.call("open", source="demo", protocol=bus)
            decoded = client.call("decode", **frame["decode"], limit=2)
            assert decoded["events"]
            data[bus] = frame, decoded
            client.call("close", frameId=frame["frameId"])
    finally:
        client.close()
    return schemas, data


def main():
    with tempfile.TemporaryDirectory() as temp:
        server = Path(temp) / "standalone"
        shutil.copy2(SERVER, server)
        for args in [["--language"], ["--language", "invalid"], ["--language", "en", "--language", "zh-Hans"]]:
            bad = subprocess.run([server, *args], cwd=temp, capture_output=True)
            assert bad.returncode == 1 and not bad.stdout and b"--language" in bad.stderr
        subprocess.run([server, "--language", "system", "--help"], cwd=temp, check=True, capture_output=True)
        en, a = run(server, "en")
        zh, b = run(server, "zh-Hans")
        assert en == zh
        assert a.keys() == b.keys()
        for name, result in a.items():
            assert result == b[name], name
    print("Standalone MCP: localized help, errors and warnings, identical schemas, 29 decoders and RF data")


if __name__ == "__main__":
    main()
