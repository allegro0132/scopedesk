import Foundation

/// Shared by the Mac and iPad workspaces. A page change cancels the previous
/// read. A display hold does not stop the hardware writer.
struct DeskFeedReader {
    let source:DeskFeed
    let samples:Int
    let estimate,held:Bool
    var group:DeskFeed.Group?
    var selectedSamples:Int?

    struct Query:Equatable {
        let identity:ObjectIdentifier
        let card:String
        let offset:Int
        let samples:Int
        let estimate,held:Bool
        var rings=[ObjectIdentifier]()
    }
    var query:Query {
        switch source {
        case let .playback(file,offset):
            return Query(identity:ObjectIdentifier(file),card:"",offset:offset,samples:samples,estimate:false,held:false)
        case let .clip(clip):
            return Query(identity:ObjectIdentifier(clip),card:"",offset:0,samples:samples,estimate:false,held:false)
        case let .rolling(memory,card):
            return Query(identity:ObjectIdentifier(memory),card:card,offset:0,samples:samples,estimate:estimate,held:held,
                         rings:group?.memories.map(ObjectIdentifier.init) ?? [])
        case let .saved(recording,offset):
            return Query(identity:ObjectIdentifier(recording),card:recording.cards,offset:offset,samples:selectedSamples ?? source.liveInitialSpan ?? samples,estimate:estimate,held:false)
        case let .stream(monitor,card):
            return Query(identity:ObjectIdentifier(monitor),card:card,offset:0,samples:samples,estimate:estimate,held:held)
        }
    }
    var fixed:Bool {
        switch source {
        case .clip,.saved,.playback:return true
        default:return false
        }
    }

    /// Backpressure is limited to the preview. Never queue a second analysis
    /// while the previous one is running or read hardware from this view.
    @MainActor func follow(_ analysis:DeskModel,wiring:DeskConnections?,failure:(String?)->Void) async {
        let request=query
        if request.held && analysis.serial>1 {return}
        analysis.prepareHistory(source,wiring:wiring)
        let initialSpan:Int
        if case .rolling(let memory,_)=source {
            // A newly focused reader may already have a full ring. Do not
            // show the capacity-derived default before the selected window.
            let preferred=min(262144,analysis.liveWindowSamples(capacityBytes:memory.capacity,bytesPerSample:memory.bytesPerSample))
            let startup=DeskFeed.initialSpan(capacityBytes:memory.capacity)
            initialSpan=memory.progress.retained >= preferred*memory.bytesPerSample ? preferred : min(startup,preferred)
        } else {initialSpan=selectedSamples ?? source.liveInitialSpan ?? request.samples}
        var position:UInt64?
        // Resuming the same ring keeps its analysis window. A replacement
        // ring was reset by prepareHistory and must deliver a first page.
        var liveReady=analysis.serial>1 && analysis.historyView != nil
        var previousTrigger:TriggerSearch?
        var previousChannel:String?
        while !Task.isCancelled {
            if request.held && analysis.serial>1 {return}
            if case .rolling(let memory,_)=source,memory.previewBacklogged {
                // Yield preview work to acquisition. Resume on the newest
                // complete history window, without queueing missed refreshes.
                do {try await Task.sleep(nanoseconds:20_000_000)} catch {return}
                continue
            }
            do {
                let trigger=analysis.armed ? analysis.trigger:nil
                let channel=analysis.triggerChannel
                let changed=trigger != previousTrigger || channel != previousChannel
                if analysis.historyView != nil || (liveReady && analysis.fullHistoryAnalysis) {position=nil}
                else if let next=try await analysis.updateFeed(source,samples:selectedSamples ?? analysis.followingSamples(initialSpan),
                                                         estimate:request.estimate,after:changed ? nil:position,group:group) {
                    guard !Task.isCancelled else {return}
                    failure(nil)
                    position=next.position
                    if case .rolling = source {liveReady=true}
                    previousTrigger=trigger
                    previousChannel=channel
                    if fixed {return}
                }
                // During hot switching the previous frame remains on screen. Its
                // serial, sample interval and channel names belong to the old
                // ring. Opening history early would block updateFeed forever.
                if liveReady,case .rolling(let memory,_) = source,!request.held,!Task.isCancelled {
                    if analysis.analysisSamples==nil,analysis.serial>1 {
                        analysis.setAnalysisWindow(analysis.liveWindowSamples(capacityBytes:memory.capacity,bytesPerSample:memory.bytesPerSample),
                                                   memory:memory,remember:false)
                    }
                    await analysis.refreshHistory(memory,group:group)
                }
            } catch {
                guard !Task.isCancelled else {return}
                failure(error.scopeDescription)
                if fixed {return}
            }
            do {try await Task.sleep(nanoseconds:analysis.previewDelay)} catch {return}
        }
    }
}
