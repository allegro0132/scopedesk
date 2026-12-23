#!/usr/bin/env python3
"""Pin a private development build to specific, individually addressed 5160s."""
import argparse
import json
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pxie
from tools.inspect_niscope import FILE_SHA256, PAYLOAD_SHA256, sha


def verified(data):
    if len(data) != 5926700 or sha(data) != FILE_SHA256 or sha(data[36:]) != PAYLOAD_SHA256:
        raise ValueError('仅允许指定版本的原始 5160 双通道主映像')
    return data


DESK_BUILDS = (274, 275, 276, 277, 278, 279, 280, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304)


def completed_desk(cards, version):
    """Verify a finished ScopeDesk binding for build-time identity only.

    Never generate any probe data from the archive. The new driver must
    independently discover a cold pair, check both BDFs and verify the host.
    """
    from tools.verify_desk_setup import identical, verify
    from tools.verify_paired import receipt_path
    if type(version) is not int or version not in DESK_BUILDS:
        raise ValueError("未识别的双卡采集版本")
    project = Path(__file__).resolve().parents[1]
    root = Path(os.environ.get("TOPAZ_DESK_ARCHIVE") or project / "build" / f"verified-v{version}")
    if not root.is_dir() or root.resolve(strict=True) != root.absolute():
        raise ValueError("缺少同一双卡会话的完整实录归档")
    def load(name):
        path = root / (name + ".json")
        if path.is_symlink() or not path.is_file():
            raise ValueError("缺少原始会话回执")
        return json.loads(path.read_bytes())
    if version == 302 and (root / "phase-1-after.json").exists() and not (root / "clock-close.json").exists():
        from tools.verify_clock_session import stopped_open
        stopped_open(root, cards)
        return
    if version in (294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304) and (root / "clock-close.json").exists():
        from tools.verify_clock_session import audit
        library = Path(os.environ.get("TOPAZ_PROBE_LIBRARY") or
                       Path.home() / "Library/Application Support/ScopeDesk/SD200")
        audit(root, library, cards, version=version)
        return
    if version in (293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304):
        from tools.verify_rolling import audit
        audit(root, cards, version=version)
        return
    if version == 292 and (root / "paired-close.json").exists():
        from tools.verify_probe_series import audit
        library = Path(os.environ.get("TOPAZ_PROBE_LIBRARY") or
                       Path.home() / "Library/Application Support/ScopeDesk/SD200")
        audit(root, library, cards)
        return
    if version == 292:
        from tools.verify_pfi_session import audit
        library = Path(os.environ.get("TOPAZ_PFI_LIBRARY") or
                       Path.home() / "Library/Application Support/ScopeDesk/SD200")
        expected = json.loads((project / "docs/v292-p6139b.json").read_bytes())
        if not identical(load("2-end").get("cards"), cards) or not identical(
                audit(root, library, version=292, p6139b=True), expected):
            raise ValueError("v292 探头回环、断线对照或最终双卡状态不一致")
        return
    if version == 291:
        from tools.verify_pfi_session import audit
        library = Path(os.environ.get("TOPAZ_PFI_LIBRARY") or
                       Path.home() / "Library/Application Support/ScopeDesk/SD200")
        expected = json.loads((project / "docs/v291-pfi.json").read_bytes())
        passive = (root / "4-end.json").exists() or (root / "attachment-4.json").exists()
        final = "4-end" if passive else "3-end"
        if not identical(load(final).get("cards"), cards) or not identical(audit(root, library), expected):
            raise ValueError("v291 回环记录或最终双卡状态不一致")
        if passive:
            expected = json.loads((project / "docs/v291-p6139b.json").read_bytes())
            if not identical(audit(root, library, p6139b=True), expected):
                raise ValueError("v291 探头记录或倍率不一致")
        return
    if version == 290:
        from tools.verify_ram import audit
        modes = ["4s-500-8m", "1s-667-8m", "1s-667-8m"]
        last = "3-1s-667-8m"
        expected = json.loads((project / "docs/v290-ram.json").read_bytes())
        if not identical(load(last + "-end").get("cards"), cards) or not identical(
                audit(root, version, modes, include_timing=True), expected) or not identical(
                audit(root, version, modes), load("verified-" + last)):
            raise ValueError("v290 内存流回执或最终双卡状态不一致")
        return
    if version == 289:
        # No file was published by the second run. Reconcile the one
        # completed pair and the exact, fully quiescent stop on A.
        from tools.verify_ram_stop import audit, session
        _, _, last = session(version)
        expected = json.loads((project / "docs/v289-ram.json").read_bytes())
        if not identical(load(last + "-end").get("cards"), cards) or not identical(
                audit(root, version), expected):
            raise ValueError("双卡内存基线、高速档停机记录或设备状态不一致")
        return
    if version in (286, 287):
        # The last three rounds have the same rate. Bind all five records
        # to their actual ordinals and to both independent service snapshots.
        from tools.verify_ram import audit
        modes = (["4s-250", "4s-333", "4s-400", "4s-400", "4s-400"] if version == 286 else
                 ["4s-200-8m", "4s-400-8m", "4s-500-8m", "4s-500-8m", "4s-500-8m"])
        end = "5-" + modes[-1]
        expected = json.loads((project / f"docs/v{version}-ram.json").read_bytes())
        if not identical(load(end + "-end").get("cards"), cards):
            raise ValueError("当前双卡服务与第五轮内存流记录不一致")
        if not identical(audit(root, version, modes, include_timing=True), expected) or not identical(
                audit(root, version, modes), load("verified-" + end)):
            raise ValueError("内存流采集顺序、设备状态或计时记录与实测不一致")
        return
    if version in (285, 288):
        # Only the four completed local Buffer commands identify this
        # binding, including the independent end state of each card.
        from tools.verify_buffer import audit as audit_buffer
        last = "buffer-2-B"
        if not identical(load(last).get("cards"), cards):
            raise ValueError("目标卡与全带宽 Buffer 末次枚举不符")
        library = Path.home() / "Library/Application Support/ScopeDesk/SD200"
        expected = json.loads((project / f"docs/v{version}-buffer.json").read_bytes())
        if not identical(audit_buffer(root, library, 4, command_times=True, version=version),
                         expected, load("verified-" + last)):
            raise ValueError("双卡全带宽 Buffer 记录、停机状态或时序与实测归档不符")
        return
    if version == 280:
        from tools.verify_ram import audit
        expected = json.loads((project / "docs/v280-ram-wide.json").read_bytes())
        if not identical(load("wide-end").get("cards"), cards) or not identical(
                audit(root, version, ["wide"]), expected, load("verified-ram")):
            raise ValueError("双卡内存流回执与当前绑定或停机状态不一致")
        return
    if version == 279:
        from tools.verify_desk_duo import audit as check_duo
        if not identical(load("duo-4").get("cards"), cards):
            raise ValueError("当前服务与第四轮双卡实录不一致")
        expected = json.loads((project / "docs/v279-desk-duo.json").read_bytes())
        if not identical(check_duo(root, version, "20s", 4), expected, load("verified-duo-4")):
            raise ValueError("四轮双卡回执、停止位置或实录与归档不符")
        return
    if version == 278:
        from tools.verify_desk_duo import audit as check_duo
        from tools.verify_duo import receipt_path as paired_path
        from tools.verify_duo_pulse import inspect
        if not identical(load("duo").get("cards"), cards):
            raise ValueError("双卡脉冲实录与当前设备状态不一致")
        expected = json.loads((project / "docs/v278-desk-duo.json").read_bytes())
        proof = json.loads((project / "docs/v278-desk-pulse.json").read_bytes())
        if not identical(check_duo(root, version, "20s-pxi0"), expected, load("verified-duo")):
            raise ValueError("双卡共同脉冲实录与归档不符")
        if not identical(inspect(paired_path(load("AB-duo"), version, local=True)), proof):
            raise ValueError("共同脉冲的两个接收端与归档不符")
        return
    if version == 277:
        # Distinct bindings used this build. A mixed directory or a
        # different service pair is not an admissible build identity.
        sessions = [name for name in ("joint-4", "duo", "paired-start")
                    if os.path.lexists(root / (name + ".json"))]
        if len(sessions) != 1 or not identical(load(sessions[0]).get("cards"), cards):
            raise ValueError("需要与当前两卡匹配的单一已完成会话")
        if sessions[0] == "joint-4":
            from tools.verify_desk_series import audit as check_series
            name = "series"
            actual = check_series(root, ni=True)
        elif sessions[0] == "paired-start":
            from tools.verify_desk_launch import audit as check_start
            name = "start"
            actual = check_start(root, version)
            if not identical(load("AB-start"), json.loads((project / "docs/v277-start-pair.json").read_bytes())):
                raise ValueError("双卡共同启动原始回执不符")
        else:
            from tools.verify_desk_duo import audit as check_duo
            name = "duo"
            actual = check_duo(root, version, "20s")
        reference = json.loads((project / "docs" / f"v{version}-desk-{name}.json").read_bytes())
        if not identical(actual, reference):
            raise ValueError("已完成的双卡会话与对应实录核验结果不符")
        return
    last = load("joint-2" if version in (275,276) else "joint")
    if not identical(last.get("cards"), cards):
        raise ValueError("目标卡与最后一次独立枚举不符")
    if version in (275, 276):
        if version == 275:
            from tools.verify_desk_stop import audit
        else:
            from tools.verify_desk_pages import audit
        reference = json.loads((project / "docs" / f"v{version}-desk-stop.json").read_bytes())
        if not identical(audit(root), reference):
            raise ValueError("上轮记录或保护停机状态与独立报告不符")
        return
    receipt = load("AB-desk")
    digests = [load(name + "-front")["tableSHA256"] for name in "AB"]
    recording = receipt_path(receipt, version, digests, local=True)
    reference = json.loads((project / "docs" / "v274-desk-four.json").read_bytes())
    if not identical(verify(root, recording, version=version), reference):
        raise ValueError("实录或会话归档与独立报告不符")


def validate_target(snapshot, target, *, survey=False, tomic=False):
    if target not in ('A', 'B', 'AB'):
        raise ValueError('必须明确选择 A、B 或 AB')
    entries = pxie.identification_ids(snapshot)
    cards = snapshot['cards']
    if ([c.get('port') for c in cards] != [2, 3] or snapshot['errors'] or not snapshot['capabilities_ok']
            or any(not pxie.identity_matches(c) for c in cards)):
        raise ValueError('无法确认同一台 8379 上的 A/B 卡和端口')
    if tomic and not survey:
        raise ValueError('Tomic 必须保留能力表校验')
    archived = {27: 'wave-a', 28: 'live', 29: 'events-a', 30: 'record-a', 31: 'live', 32: 'record-a', 33: 'record-a', 34: 'record-a', 35: 'wave2-a', 36: 'live', 37: 'live', 38: 'live', 39: 'live', 40: 'live', 41: 'live', 42: 'live', 43: 'record-a', 44: 'live', 45: 'live', 46: 'live', 47: 'record-a', 48: 'record-a', 49: 'live', 50: 'live', 51: 'live', 52: 'live', 53: 'live', 54: 'repeat-a', 55: 'live', 56: 'wave-a', 57: 'live', 58: 'live', 59: 'live', 60: 'live', 61: 'live', 62: 'live', 63: 'live', 64: 'live', 65: 'live', 66: 'stream-b', 67: 'live', 68: 'stream-b', 69: 'live', 70: 'live', 71: 'listen-a', 72: 'listen-a', 73: 'live', 74: 'live', 75: 'deferred-a', 76: 'deferred-a', 77: 'live', 78: 'live', 79: 'live', 80: 'live', 81: 'live', 82: 'live', 83: 'live', 84: 'live', 85: 'depth-a1', 86: 'live', 87: 'live', 89: 'calibration-a', 90: 'capture-a', 94: 'full-a', 95: 'capture-a', 96: 'capture-a', 97: 'capture-b', 98: 'live', 99: 'live', 100: 'live', 101: 'full-a-2', 102: 'live', 103: 'full-a', 104: 'full-a', 105: 'full-a-2', 106: 'joint', 107: 'joint', 108: 'live', 109: 'live', 110: 'full-a-3', 111: 'live', 113: 'live', 114: 'live', 115: 'tick-a', 116: 'manual-a', 117: 'live', 118: 'stream-front-a', 120: 'live', 124: 'live', 128: 'live', 129: 'live', 130: 'live', 131: 'live', 132: 'live', 133: 'live', 135: 'live', 136: 'live', 137: 'live', 138: 'live', 139: 'live', 140: 'live', 141: 'manual-a', 170: 'live', 171: 'live', 172: 'live', 175: 'joint-input', 176: 'live', 177: 'live', 179: 'live', 180: 'joint-input', 182: 'live', 183: 'stream-front-b', 184: 'live', 185: 'burst-a', 186: 'live', 188: 'joint-input', 189: 'live', 190: 'live', 191: 'live', 192: 'live', 196: 'live', 197: 'manual-b', 198: 'stream-front-2-a', 219: 'live', 220: 'live', 223: 'comparator-start-a', 224: 'live', 225: 'paired-start', 227: 'live', 228: 'live', 229: 'live', 232: 'burst-a', 233: 'paired-start', 234: 'live', 235: 'live', 237: 'live', 240: 'live'}
    allowed = (4, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, *DESK_BUILDS, *archived) if tomic else (4, 5, 6, 7, 8)
    for card in cards:
        probe = card['probe']
        if (probe.get('ProbeVersion') not in allowed
                or any(probe.get(k) != v for k, v in dict(
                    BAR0Bytes=0x40000, PCICommand=0, CoreDescriptor=0x50489030,
                    IOPortDescriptor=0x02090004, DMABase=0x2000).items())):
            raise ValueError('缺少 v4 或更新版本对两张实卡的能力确认')
    if tomic:
        # Build-time evidence only. The driver separately requires a cold
        # load, recheck and matching inventory in the NEW service instance.
        version = cards[0]['probe']['ProbeVersion']
        if target != 'AB' or version != cards[1]['probe']['ProbeVersion']:
            raise ValueError('需要同一版本的两张目标卡')
        if version in DESK_BUILDS:
            completed_desk(cards, version)
            return entries, [c['probe']['BDF'] for c in cards]
        if version in archived:
            from tools.verify_session import verify
            # Use the archived, verified end state only as a build prerequisite.
            # Never authorize a second request against an existing instance.
            project = Path(__file__).resolve().parents[1]
            root = project / 'build' / f'verified-v{version}'
            report = verify(root, version)
            reference = json.loads((project / 'docs' / f'v{version}-session.json').read_bytes())
            saved = json.loads((root / f'v{version}-{archived[version]}.json').read_bytes())
            if version in (61,):
                from tools.rearm import replay
                repeated = project / 'build' / f'rearm-v{version}'
                last = replay(root, repeated, version)
                doc = project / 'docs' / f'v{version}-rearm' / f'v{version}-session.json'
                if last != json.loads(doc.read_bytes()) or last != json.loads((repeated / doc.name).read_bytes()):
                    raise ValueError('第二轮归档校验失败')
                saved = json.loads((repeated / f'v{version}-live.json').read_bytes())
            if report != reference or saved['cards'] != cards:
                raise ValueError('本次目标与上一绑定的归档及末次快照不符')
            return entries, [c['probe']['BDF'] for c in cards]
        for card in cards:
            p = card['probe']
            # A fresh diagnostic-only installation can proceed directly.
            # The v10 experiment stopped at serial readiness, before any
            # startup write on A. B remained cold. Do not accept a partial boot.
            if version == 20:
                expected = dict(RecoveryReady=0, RecoveryFailure=10, RecoveryRestored=1,
                                RecoveryReads=42, RecoveryWrites=0, RecoveryStopped=0) if card['port']==2 else {}
                if ({k:v for k,v in p.items() if k.startswith('Recovery')} != expected or
                        any(p.get(k) != v for k,v in dict(ConfigStatus=1, FPGAProbe=1, FPGASignature=0).items())
                        or any(k.startswith(('Topaz','Survey','Start','Align','Pattern','Map','Stamp','Recheck'))
                               or (k.startswith('Link') and k != 'LinkStatus') for k in p)):
                    raise ValueError('v20 与冷态停止证据不一致')
                continue
            if version == 4 or (version == 10 and card['port'] == 3):
                if (p.get('ConfigStatus') != 1 or p.get('FPGAProbe') != 1
                        or p.get('FPGASignature') != 0 or any(k in p for k in
                            ('TopazStage','SurveyFailure','StartStage','AlignStage'))):
                    raise ValueError('初次绑定目标未确认冷态')
                continue
            if version in (12, 13, 14, 15, 16, 17, 18, 19, 21, 22, 23, 24, 25, 26):
                if any(p.get(k) != v for k, v in dict(PatternCount=96, PatternMatched=1,
                        PatternRestored=1, PatternFailure=0).items()):
                    raise ValueError('缺少成功的内部图样记录')
                if version >= 15:
                    if (any(p.get(k) != v for k, v in dict(MapFailure=0, MapReady=1, MapRestored=1,
                            MapPrepared=4, MapCompleted=4, MapReads=42).items())
                            or 'ResponseFailure' in p or 'PreviewCount' in p
                            or p.get('Recheck', 0) < (2 if version in (16,18,19,21,22,23,24,25,26) else 3)):
                        raise ValueError('上一绑定的 DMA 缓冲检查不完整')
                    if version >= 17:
                        ev = p.get('LinkEvidence', 0)
                        if (any(p.get(k) != v for k,v in dict(LinkFailure=0, LinkFlags=0xeff,
                                LinkReady=1, LinkRestored=1, LinkPrepared=3, LinkCompleted=3,
                                LinkStopped=65535, LinkWrites=57).items()) or p.get('LinkReads', 0) < 149
                                or not 0 < ev < 1024 or ev & 0x202 == 2 or ev & 0x41 == 1
                                or (ev & 0x94).bit_count() > 1 or (ev & 0x128).bit_count() > 1
                                or not (ev & 2 or ev & 48 == 48 or ev & 77 == 77)):
                            raise ValueError('缺少双卡双链读取和安全停机证据')
                    if version in (25, 26):
                        expected = dict(StampFailure=0, StampFlags=30687, StampDMA=0xeff, StampBytes=16,
                            StampReads=338, StampWrites=81, StampPrepared=3, StampCompleted=3, StampReady=1,
                            StampRestored=1, StampEvidence=562, StampStopped=65535, StampRoute=1)
                        if version==26 and card['port']==2:
                            expected.update(RecordReady=0,RecordFailure=17,RecordFlags=32255,RecordRestored=1,
                                RecordState=10,RecordIdle=1,RecordReads=190,RecordWrites=52,RecordPolls=2,
                                RecordCount=1,RecordBytes=0,RecordAfterCount=1,RecordAfterBytes=0,
                                RecordSources=4,RecordPulses=0,RecordIdlePolls=4,RecordStopped=65535)
                        if version==25 and card['port']==2:
                            expected.update(RecordReady=0,RecordFailure=7,RecordFlags=26751,RecordRestored=1,
                                RecordState=2,RecordIdle=2,RecordReads=433,RecordWrites=294,RecordPolls=128,
                                RecordCount=0,RecordBytes=0,RecordAfterCount=2**64-1,RecordAfterBytes=2**64-1,
                                RecordStopped=65535)
                        if {k:v for k,v in p.items() if k.startswith(('Recovery','Stamp','Record','Wave'))} != expected:
                            raise ValueError(f'v{version} 双卡时间戳或单卡停止证据不符')
                    if version == 24:
                        expected = dict(StampFailure=32,StampReady=0,StampDMA=0xeff,StampFlags=14303,
                            StampBytes=16,StampReads=338,StampWrites=81,StampPrepared=3,
                            StampCompleted=3,StampRestored=1,StampEvidence=562,StampStopped=65535,
                            StampRoute=1) if card['port']==2 else {}
                        if {k:v for k,v in p.items() if k.startswith(('Recovery','Stamp'))} != expected:
                            raise ValueError('v24 事件和停止证据不符')
                    if version == 23:
                        expected = dict(StampFailure=29,StampReady=0,StampDMA=0x1efb,StampFlags=13279,
                            StampBytes=0,StampReads=5523,StampWrites=81,StampPrepared=1,
                            StampCompleted=1,StampRestored=1,StampEvidence=31,StampStopped=65535
                            ) if card['port']==2 else {}
                        if {k:v for k,v in p.items() if k.startswith(('Recovery','Stamp'))} != expected:
                            raise ValueError('v23 单页停止证据不符')
                    if version == 22:
                        expected = dict(StampFailure=29,StampReady=0,StampDMA=3839,StampFlags=13279,
                            StampBytes=0,StampReads=5493,StampWrites=79,StampPrepared=3,
                            StampCompleted=3,StampRestored=1,StampEvidence=48,StampStopped=65535
                            ) if card['port']==2 else {}
                        if {k:v for k,v in p.items() if k.startswith(('Recovery','Stamp'))} != expected:
                            raise ValueError('v22 时间戳停止证据不符')
                    if version == 21:
                        expected = dict(RecoveryReady=1,RecoveryFailure=0,RecoveryRestored=1,
                            RecoveryStopped=65535,RecoveryReads=83,RecoveryWrites=2,
                            StampFailure=29,StampReady=0,StampDMA=3839,StampFlags=13279,StampBytes=0,
                            StampReads=5065,StampWrites=78,StampPrepared=3,StampCompleted=3,
                            StampRestored=1,StampEvidence=48,StampStopped=65535) if card['port']==2 else {}
                        if {k:v for k,v in p.items() if k.startswith(('Recovery','Stamp'))} != expected:
                            raise ValueError('v21 恢复或时间戳停止证据不符')
                    if version == 19:
                        if card['port'] == 2:
                            if any(p.get(k) != v for k,v in dict(StampFailure=29,StampReady=0,StampDMA=1887,
                                    StampFlags=7,StampBytes=0,StampReads=135,StampWrites=67,
                                    StampPrepared=3,StampCompleted=0,StampRestored=1,StampEvidence=562,
                                    StampStopped=0).items()):
                                raise ValueError('v19 A 卡停止记录不匹配')
                        elif any(k.startswith('Stamp') for k in p):
                            raise ValueError('v19 B 卡不应有时间戳尝试')
                    if version == 18:
                        if card['port'] == 2:
                            if any(p.get(k) != v for k,v in dict(StampFailure=28, StampReady=0, StampDMA=192,
                                    StampFlags=768, StampBytes=0, StampReads=89, StampWrites=54,
                                    StampPrepared=3, StampCompleted=3, StampRestored=1,
                                    StampEvidence=0, StampStopped=0).items()):
                                raise ValueError('v18 A 卡未核实安全停止与解除映射')
                        elif any(k.startswith('Stamp') for k in p):
                            raise ValueError('v18 B 卡不应有时间戳测试')
                    if version == 16:
                        if card['port'] == 2:
                            if any(p.get(k) != v for k,v in dict(LinkFailure=16, LinkFlags=0x2fb,
                                    LinkReady=0, LinkRestored=1, LinkPrepared=2, LinkCompleted=2,
                                    LinkStopped=65535, LinkEvidence=0, LinkReads=4223, LinkWrites=54).items()):
                                raise ValueError('v16 A 卡取链停止和清理证据不完整')
                        elif 'LinkFailure' in p:
                            raise ValueError('v16 B 卡不应有取链尝试')
                elif version == 14:
                    if (any(p.get(k) != v for k, v in dict(ResponseReady=1, ResponseFrame=7,
                            ResponseCount=7, ResponseWrites=56, ResponseFailure=0, ResponseRestored=1,
                            ResponseCenter=1, PreviewReady=1, PreviewCount=96, PreviewRestored=1,
                            PreviewFailure=0).items()) or not 1 <= p.get('PreviewSequence', 0) <= 64
                            or p.get('Recheck', 0) < 3):
                        raise ValueError('v14 偏置响应或恢复短记录未完全通过')
                elif version == 13:
                    if (any(p.get(k) != v for k, v in dict(PreviewReady=1, PreviewCount=96,
                            PreviewRestored=1, PreviewFailure=0).items()) or
                            not 4 <= p.get('PreviewSequence', 0) <= 64 or p.get('Recheck', 0) < 3):
                        raise ValueError('上次正常模式短记录未完全通过')
                elif card['port'] == 2:
                    if any(p.get(k) != v for k, v in dict(PreviewReady=0, PreviewCount=0,
                            PreviewRestored=0, PreviewFailure=10).items()):
                        raise ValueError('上次短记录状态与 v12 停止记录不符')
                elif 'PreviewCount' in p:
                    raise ValueError('B 卡存在未知的短记录')
            if version in (11, 12, 13, 14, 15, 16, 17, 18, 19, 21, 22, 23, 24, 25, 26):
                startup = pxie.board_startup(card)
                if (not startup or not startup['adcAligned'] or startup['adcIdentifier'] != 0x41c
                        or startup['adcStatus'] != 0x8e0 or startup['pllStatus'] != 0
                        or startup['clockStatus'] != 0x80000440 or startup['memoryStatus'] != 0xd3):
                    raise ValueError('上一绑定的 ADC、时钟或内存就绪证据与目标不一致')
            elif version == 10:
                if any(p.get(k) != v for k, v in dict(
                        StartStage=2, StartFailure=8, StartWrites=0, StartFrames=0, StartRestored=1,
                        StartClock=0x800004c0, StartPLL=13, StartADC=0x10805).items()):
                    raise ValueError('无法核对上一版的零写入停止记录')
            elif 'StartStage' in p:
                raise ValueError('已有未知的启动记录')
            expected = dict(TableCRC=0x625f, HardwareWord=257, OldestHW=1, TableRevision=1,
                            TableNodes=4, TableReads=148, BankTypes=0x1212,
                            Bank0MiB=1024, Bank1MiB=1024, FPGAOptions=0x728,
                            ADCStatus=0x10805, ClockStatus=0x800004c0, PLLStatus=0xd,
                            ConfigStatus=0x20, TopazFinalStatus=0x20, RecheckRestored=1)
            if (not pxie.transfer_verified(card) or not pxie.board_inventory(card)
                    or not p.get('Recheck', 0) > 0
                    or any(p.get(key) != value for key, value in expected.items())
                    or (version < 11 and 'AlignStage' in p)):
                raise ValueError('时钟、能力表或固件记录与目标机箱不匹配')
        return entries, [c['probe']['BDF'] for c in cards]
    if survey:
        # A version change never authorizes a second attempt on the current
        # service. Explicit host action and a fresh cold check are still required.
        for card in cards:
            probe = card['probe']
            verified = (pxie.fpga_matches(card) and pxie.transfer_verified(card)
                        and probe.get('Recheck', 0) > 0 and probe.get('RecheckRestored') == 1)
            if probe['ProbeVersion'] == 8 and card.get('port') == 3:
                verified = (probe.get('ConfigStatus') == 1 and probe.get('FPGAProbe') == 1
                            and probe.get('FPGASignature') == 0 and 'TopazStage' not in probe
                            and 'SurveyFailure' not in probe)
            elif probe['ProbeVersion'] == 8:
                verified = verified and all(probe.get(k) == v for k, v in dict(
                    SurveyFailure=9, TableFailure=11, SurveyRestored=1,
                    TableReads=152, TableNodes=4).items())
            if (probe['ProbeVersion'] not in (7, 8) or not verified or
                    probe['ProbeVersion'] != cards[0]['probe']['ProbeVersion']):
                raise ValueError('需要两张已核对的卡及完整的上一版结果')
        return entries, [c['probe']['BDF'] for c in cards]
    for name, card in zip('AB', cards):
        if name not in target and pxie.fpga_matches(card):
            continue
        p = card['probe']
        if (p.get('FPGAProbe') != 1 or p.get('ConfigStatus') != 1
                or p.get('FPGASignature') != 0 or 'TopazStage' in p):
            raise ValueError(f'{name} 卡未确认冷启动状态或已尝试配置，拒绝生成加载器')
    return entries, [c['probe']['BDF'] for c in cards]


def prepare(source, dest, host, team, snapshot, target, *, survey=False, tomic=False):
    if not re.fullmatch(r'[A-Z0-9]{10}', team) or not re.fullmatch(r'[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+', host):
        raise ValueError('无效的签名团队或宿主标识')
    with source.open('rb') as stream:
        image = verified(stream.read(5926701))
    (a, b), (first, second) = validate_target(snapshot, target, survey=survey, tomic=tomic)
    header = (f'#define PXIE_ENTRY_A {a}ULL\n#define PXIE_ENTRY_B {b}ULL\n'
              f'#define PXIE_BDF_A 0x{first:x}u\n#define PXIE_BDF_B 0x{second:x}u\n'
              f'#define PXIE_ALLOW_A {int("A" in target)}\n#define PXIE_ALLOW_B {int("B" in target)}\n'
              f'#define PXIE_HOST_APP "{team}.{host}"\n#define PXIE_TEAM "{team}"\n')
    with (dest / 'topaz.cfg').open('xb') as out:
        out.write(image)
    with (dest / 'TopazTarget.h').open('x') as out:
        out.write(header)
    print(f'Topaz {target}  2={a}/{first:#x}  3={b}/{second:#x}  {FILE_SHA256}')


if __name__ == '__main__':
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument('image', type=Path)
    args.add_argument('output', type=Path)
    args.add_argument('host')
    args.add_argument('team')
    args.add_argument('card', choices=('A', 'B', 'AB'))
    options = args.parse_args()
    try:
        prepare(options.image, options.output, options.host, options.team, pxie.check(pxie.scan()), options.card,
                survey=os.getenv('TOPAZ_SURVEY') == '1', tomic=os.getenv('TOPAZ_TOMIC') == '1')
    except (OSError, ValueError) as error:
        args.error(str(error))
