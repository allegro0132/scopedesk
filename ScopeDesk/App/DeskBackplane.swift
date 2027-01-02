import SwiftUI

/// The controller's ×1 management link and the two digitizer links are
/// siblings. Don't draw the digitizers downstream of port 4.
struct DeskBackplane:View {
    @ObservedObject var desk:DeskModel
    let map:DeskBusMap

    private var root:InstrumentStatus.Card {map.controller}
    private var verified:Bool {
        map.connected && desk.hardware != nil && desk.hardware==desk.devices.observation.trusted &&
            !desk.verifyAfterWake && !desk.devicesSleeping && !desk.devices.rechecking
    }
    private var ready:Bool {
        !desk.locked && !desk.waitingForDevice && !desk.devices.scanning && !desk.devices.rechecking
    }
    private let height:CGFloat=64
    private let gap:CGFloat=8

    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            HStack(spacing:10) {
                Label(L("Controller and backplane"),systemImage:"point.3.connected.trianglepath.dotted")
                    .font(.headline)
                Spacer(minLength:6)
                Text("PCIe").font(mono(12,.semibold)).foregroundStyle(DeskColor.blue)
            }
            HStack(spacing:0) {
                VStack(spacing:6) {
                    Image(systemName:"cpu").font(.system(size:22,weight:.medium))
                        .foregroundStyle(map.switchKnown ? DeskColor.blue:DeskColor.amber)
                    Text(verbatim:map.switchKnown ? "PLX 8632":"—").font(mono(13,.semibold))
                    Text(L("PCIe switch")).font(.caption).foregroundStyle(DeskColor.muted)
                }
                .frame(width:103,height:95)
                .background(DeskColor.well,in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(DeskColor.line))
                branches.frame(width:40)
                VStack(spacing:gap) {
                    row(root.port,card:root,slot:nil)
                    ForEach(map.slots) { slot in
                        row(slot.port,card:slot.endpoint,slot:slot)
                    }
                }
            }
            .frame(height:height*3+gap*2)
            HStack(spacing:16) {
                badge(L("One PCIe switch"),ok:map.linked)
                badge(L("Matched drivers · {0}/2",map.services),ok:map.services==2)
                badge(L("Host handshake"),ok:verified)
            }
            if map.unplaced>0 {
                Text(L("{0} digitizers could not be placed on a unique port 2 or 3.",map.unplaced))
                    .font(.callout).foregroundStyle(DeskColor.amber)
            }
            if !map.switchKnown {
                Text(L("The switch or controller port could not be identified. Check the PCI inventory below."))
                    .font(.callout).foregroundStyle(DeskColor.amber)
            } else if map.slots.contains(where:{$0.canFocus}) {
                Text(L("Select a connector to open its settings. Each link label belongs to one PCIe port."))
                    .font(.callout).foregroundStyle(DeskColor.muted)
            }
            inventory
        }
        .padding(16)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(DeskColor.line))
    }

    private func badge(_ text:String,ok:Bool)->some View {
        Label(text,systemImage:ok ? "checkmark.circle.fill":"circle.dashed")
            .font(.system(size:12,weight:.medium))
            .foregroundStyle(ok ? DeskColor.accent:DeskColor.muted)
            .accessibilityValue(ok ? L("Verified"):L("Unconfirmed"))
    }

    private var branches:some View {
        GeometryReader { proxy in
            let w=proxy.size.width,h=proxy.size.height
            ForEach(0..<3,id:\.self) { row in
                let same=row==0 ? map.switchKnown:map.slots[row-1].routed
                let y=height/2+CGFloat(row)*(height+gap)
                Path { path in
                    path.move(to:CGPoint(x:0,y:h/2))
                    path.addLine(to:CGPoint(x:w*0.48,y:h/2))
                    path.addLine(to:CGPoint(x:w*0.48,y:y))
                    path.addLine(to:CGPoint(x:w,y:y))
                }
                .stroke(same ? DeskColor.blue:DeskColor.muted.opacity(0.65),
                        style:StrokeStyle(lineWidth:1.6,lineJoin:.round,dash:same ? []:[3,4]))
            }
        }.accessibilityHidden(true)
    }

    private func row(_ port:Int?,card:InstrumentStatus.Card?,slot:DeskBusMap.Slot?)->some View {
        HStack(spacing:12) {
            VStack(alignment:.leading,spacing:5) {
                Text(port.map{L("Port {0}",$0)} ?? "—").font(.caption.weight(.medium))
                Text(verbatim:card?.linkLabel ?? "—").font(mono(11))
            }
            .foregroundStyle(DeskColor.muted).frame(width:72,alignment:.leading)
            VStack(alignment:.leading,spacing:5) {
                if let slot {
                    HStack(spacing:7) {
                        Text(verbatim:slot.role)
                            .foregroundStyle(slot.routed ? DeskColor.trace(slot.role+"0"):DeskColor.muted)
                        Text(verbatim:"PXIe-5160")
                        if slot.stage == .unsupported,let n=card?.channels,n>0 {
                            Text(L("{0} inputs",n)).foregroundStyle(DeskColor.muted)
                        }
                    }.font(mono(13,.semibold))
                    status(slot).font(.system(size:12))
                        .foregroundStyle(slot.bound ? DeskColor.accent:DeskColor.amber)
                        .lineLimit(2)
                } else {
                    Text(verbatim:"PXIe-8379").font(mono(13,.semibold))
                    Text(verbatim:"Thunderbolt  ·  PCI "+root.bdf).font(mono(11)).foregroundStyle(DeskColor.muted)
                }
            }
            Spacer(minLength:2)
            if let slot,slot.canFocus {
                HStack(spacing:6) {
                    connector(slot,0,false)
                    connector(slot,1,false)
                    connector(slot,0,true)
                }
                .disabled(!ready)
            } else if slot==nil {
                Label(root.resourced==true ? L("Enumerated"):L("Check resources"),
                      systemImage:root.resourced==true ? "bolt.fill":"exclamationmark.triangle")
                    .font(.caption).foregroundStyle(root.resourced==true ? DeskColor.accent:DeskColor.amber)
            }
        }
        .padding(.horizontal,12).frame(height:height)
        .background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
    }

    @ViewBuilder private func status(_ slot:DeskBusMap.Slot)->some View {
        switch slot.stage {
        case .missing:Text(L("No digitizer detected"))
        case .ambiguous:Text(L("Conflicting addresses or ports"))
        case .unrouted:Text(L("Switch not confirmed"))
        case .unsupported:Text(L("Inventory only"))
        case .resources:Text(L("Check link and BAR size"))
        case .noService:Text(L("No service"))
        case .version(let version):Text(L("Interface {0} · requires {1}",deskContract(version),deskContract(SD200Target.versionNumber)))
        case .unbound:Text(L("Check driver binding"))
        case .connected,.bound:
            if let card = slot.endpoint { DeskDriverLabel(card:card) }
        }
    }

    private func connector(_ slot:DeskBusMap.Slot,_ index:Int,_ trigger:Bool)->some View {
        let title=trigger ? "TRIG":"CH"+String(index)
        let key=slot.role+(trigger ? " · TRIG":String(index))
        let tint=trigger ? DeskColor.muted:DeskColor.trace(key)
        let name=L("Show settings for {0}",key)
        return Button {
            desk.showBusInput(map,port:slot.port,input:index,trigger:trigger)
        } label:{
            Text(verbatim:title).font(mono(11,.semibold)).foregroundStyle(tint)
                .frame(width:46,height:29)
                .background(tint.opacity(0.12),in:RoundedRectangle(cornerRadius:6))
                .overlay(RoundedRectangle(cornerRadius:6).stroke(tint.opacity(0.26)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(name).help(name)
    }

    private var inventory:some View {
        DisclosureGroup(L("PCI inventory")) {
            ForEach(desk.devices.list.indices,id:\.self) { i in
                let item=desk.devices.list[i]
                HStack(spacing:14) {
                    Text(item.port.map{L("Port {0}",$0)} ?? "—").frame(width:68,alignment:.leading)
                    Text(verbatim:item.channels==0 ? "PXIe-8379":"PXIe-5160")
                    Spacer()
                    Text(verbatim:"PCI  "+item.bdf)
                    Text(verbatim:item.linkLabel).frame(width:80,alignment:.trailing)
                    Text(verbatim:item.identity).frame(width:112,alignment:.trailing).textSelection(.enabled)
                }.font(mono(12)).padding(.top,7)
            }
        }.font(.system(size:12,weight:.medium))
    }
}
