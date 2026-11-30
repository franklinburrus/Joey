import Foundation
import CoreGraphics

public struct StreamInfo: Codable, Equatable, Sendable {
    public struct SideData: Codable, Equatable, Sendable {
        public var rotation: Double?
    }
    public var index: Int?
    public var codec_type: String?
    public var codec_name: String?
    public var profile: String?
    public var width: Int?
    public var height: Int?
    public var pix_fmt: String?
    public var field_order: String?
    public var sample_aspect_ratio: String?
    public var avg_frame_rate: String?
    public var duration: String?
    public var start_time: String?
    public var channels: Int?
    public var sample_rate: String?
    public var bit_rate: String?
    public var side_data_list: [SideData]?
    public var fps: Double {
        let p = (avg_frame_rate ?? "0/1").split(separator:"/").compactMap { Double($0) }
        return p.count == 2 && p[1] != 0 ? p[0]/p[1] : (p.first ?? 0)
    }
}
public struct MediaProbe: Codable, Sendable {
    public struct Format: Codable, Sendable { public var duration: String?; public var size: String?; public var format_name: String?; public var start_time: String? }
    public var streams: [StreamInfo]
    public var format: Format
    public var duration: Double { Double(format.duration ?? "") ?? 0 }
    public var video: StreamInfo? { streams.first { $0.codec_type == "video" } }
    public var audio: StreamInfo? { streams.first { $0.codec_type == "audio" } }
}
public struct RenderReceipt: Codable, Sendable {
    public var recipe = "shared-source-only-v1"
    public var joeBranding: JoeBranding?
    public var selectedAudio: String?
    public var waveformPCM: String?
    public var background: String?
    public var waveform: AudioEnvelope?
    public var pictureWidth: Int
    public var pictureHeight: Int
}
public enum Media {
    // Buffer's Instagram surface caps audio at 128 kbps. Leave room for
    // AAC's variable packet sizes, then verify the measured stream bitrate.
    // Full-source fidelity checks selected AudioToolbox AAC. Its 120 kbps
    // CBR request can quantize above 128 kbps; 112 kbps retains strict headroom.
    static let audioEncodingBitrate = 112_000
    static let maximumAudioBitrate = 128_000
    static let maximumVideoBitrate = 25_000_000
    static func audioEncodingArguments(channels: Int, duration: Double) -> [String] {
        // AudioToolbox can emit codec flush packets past the planned ending.
        // Retain negative priming timestamps and every in-range packet payload;
        // only exclude wholly post-ending packets and shorten the crossing
        // packet's presentation duration on the integer sample clock. Applying
        // this before waveform extraction also preserves decoded PCM at muxing.
        let ending = "noise=amount=0:drop='gte(pts,round(\(duration)/tb))',"
            + "setts=duration='max(0,min(DURATION,round(\(duration)/TB)-PTS))'"
        return ["-c:a","aac_at","-profile:a","1","-ac",String(channels),"-ar","48000",
                "-b:a",String(audioEncodingBitrate),"-aac_at_mode","cbr","-aac_at_quality","2","-bsf:a",ending]
    }
    static func audioEncodingFormat(channels: Int) -> String {
        // Preserve the established float downmix before AudioToolbox's integer
        // conversion; combining both steps would normalize surround gain.
        "aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=\(channels == 1 ? "mono" : "stereo")"
    }
    public static func probe(_ url: URL) async throws -> MediaProbe {
        let result = try await Processes.run("ffprobe",["-v","error","-show_streams","-show_format","-of","json",url.path])
        let probe = try JSONDecoder().decode(MediaProbe.self, from: result.stdout)
        guard probe.duration.isFinite, probe.duration > 0, probe.audio != nil || probe.video != nil else { throw JoeyError.invalid("Media has no valid finite streams") }
        return probe
    }
    public static func decode(_ url: URL) async throws {
        _ = try await Processes.run("ffmpeg", ["-nostdin","-v","error","-xerror","-err_detect","explode","-i",url.path,"-map","0:v?","-map","0:a?","-f","null","-"])
    }
    private static func lines(in url: URL, _ visit: (String) throws -> Void) throws {
        let file = try FileHandle(forReadingFrom:url);defer {try? file.close()}
        var pending = Data()
        while let chunk = try file.read(upToCount:64*1024), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(chunk)
            while let end = pending.firstIndex(of:10) {
                try visit(String(decoding:pending[..<end],as:UTF8.self))
                pending.removeSubrange(...end)
            }
        }
        if !pending.isEmpty {try visit(String(decoding:pending,as:UTF8.self))}
    }
    static func sourceTimeline(_ url: URL, probe: MediaProbe) async throws -> (duration: Double, streams: [StreamInfo]) {
        let origin = Double(probe.format.start_time ?? "") ?? probe.streams.compactMap {Double($0.start_time ?? "")}.min() ?? 0
        var streams = probe.streams
        let media = streams.indices.filter {["audio","video"].contains(streams[$0].codec_type ?? "")}
        // Container duration is not uniformly a span: NUT can report the last
        // absolute timestamp, while MPEG-TS reports a span despite a nonzero
        // start. Prefer stream spans, or measure packet endpoints when absent.
        if media.contains(where:{Double(streams[$0].duration ?? "") == nil}) {
            let packets = try Persistence.activeTemporaryDirectory().appendingPathComponent("joey-source-packets-"+UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:packets)}
            _ = try await Processes.run("ffprobe",["-v","error","-show_packets","-show_entries","packet=stream_index,pts_time,duration_time","-of","compact=p=0:nk=0",url.path],output:packets)
            var first: [Int:Double] = [:], last: [Int:Double] = [:]
            try lines(in:packets) { line in
                let fields = Dictionary(line.split(separator:"|").compactMap {part -> (String,String)? in
                    let pieces = part.split(separator:"=",maxSplits:1)
                    return pieces.count == 2 ? (String(pieces[0]),String(pieces[1])) : nil
                },uniquingKeysWith:{_,new in new})
                guard let index = Int(fields["stream_index"] ?? ""), let pts = Double(fields["pts_time"] ?? ""), pts.isFinite,
                      let position = media.first(where:{(streams[$0].index ?? $0) == index}) else {return}
                let fallback = streams[position].codec_type == "video" && streams[position].fps > 0 ? 1/streams[position].fps : 0
                let duration = Double(fields["duration_time"] ?? "") ?? fallback
                guard duration.isFinite, duration >= 0 else {return}
                first[index] = min(first[index] ?? pts,pts)
                last[index] = max(last[index] ?? pts,pts+duration)
            }
            for position in media where Double(streams[position].duration ?? "") == nil {
                let index = streams[position].index ?? position
                guard let end = last[index], let observedStart = first[index] else {continue}
                let start = Double(streams[position].start_time ?? "") ?? observedStart
                streams[position].start_time = String(start)
                streams[position].duration = String(max(0,end-start))
            }
        }
        let ends = media.compactMap {position -> Double? in
            let start = Double(streams[position].start_time ?? "") ?? origin
            guard let duration = Double(streams[position].duration ?? ""),
                  start.isFinite,duration.isFinite,duration >= 0 else {return nil}
            return start+duration
        }
        guard ends.count == media.count,let end = ends.max(),end > origin else {throw JoeyError.failed("Cannot establish the source's actual timestamped timeline extent")}
        return (end-origin,streams)
    }
    static func validateVideoMapping(_ streams: [StreamInfo]) throws {
        guard streams.filter({$0.codec_type == "video"}).count <= 1 else {
            throw JoeyError.dependency("Multiple source video tracks require an explicit preservation mapping")
        }
    }
    static func validateSourceDuration(_ actual: Double, expected: Double?) throws {
        guard actual.isFinite, actual > 0 else {throw JoeyError.invalid("Source duration must be finite and positive")}
        if let expected {
            guard expected.isFinite, expected > 0, abs(actual-expected) <= max(0.1,expected*0.001) else {
                throw JoeyError.invalid("Incomplete source: duration conflicts with source evidence")
            }
        }
    }

    /// Hash every decoded picture without scaling, grayscale conversion or frame
    /// rate conversion. Audio is fully decoded in the same supervised process.
    /// Only identical-picture candidates need a second, structured geometry pass:
    /// rawvideo's stream header alone cannot prove that frame geometry stayed
    /// constant, and diagnostic logs are not a reliable machine-readable format.
    static func classificationProof(_ url: URL, hasAudio: Bool, sha256: String) async throws -> SourceClassificationProof {
        let work = try Persistence.activeTemporaryDirectory().appendingPathComponent("joey-classification-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer {try? FileManager.default.removeItem(at:work)}
        let hashes = work.appendingPathComponent("frames.sha256"), frames = work.appendingPathComponent("frames.txt")
        var args = ["-nostdin","-v","error","-xerror","-err_detect","explode","-noautorotate","-reinit_filter","0","-i",url.path,
                    "-map","0:v:0","-an","-c:v","rawvideo","-pix_fmt","+","-noautoscale",
                    "-fps_mode","passthrough","-f","framehash","-hash","sha256","-"]
        if hasAudio {args += ["-map","0:a:0","-vn","-f","null","/dev/null"]}
        _ = try await Processes.run("ffmpeg",args,output:hashes)
        let pictures = try classificationHashes(hashes)
        var proof = SourceClassificationProof(version:1,sourceSHA256:sha256,decodedFrameCount:pictures.count,uniformFrameSHA256:nil)
        if hasAudio,pictures.uniformHash != nil {
            _ = try await Processes.run("ffprobe",["-v","error","-err_detect","explode","-select_streams","v:0","-show_frames",
                "-show_entries","frame=width,height,pix_fmt:frame_side_data=","-of","compact=p=0:nk=0",url.path],output:frames)
            proof = try parseClassificationProof(hashes:hashes,frames:frames,sha256:sha256)
        }
        try Task.checkCancellation()
        guard try Integrity.sha256(url) == sha256 else {throw JoeyError.failed("Original source changed during classification")}
        return proof
    }

    static func parseClassificationProof(hashes: URL, frames: URL, sha256: String) throws -> SourceClassificationProof {
        let pictures = try classificationHashes(hashes)
        var frameCount = 0, uniform = true
        var firstGeometry: String?
        try lines(in:frames) {line in
            guard !line.isEmpty else {return}
            var fields: [String:String] = [:]
            // FFprobe can leave a trailing delimiter for an excluded empty
            // side-data section; it is not a missing geometry field.
            for part in line.split(separator:"|") {
                let pair = part.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
                guard pair.count == 2,fields.updateValue(String(pair[1]),forKey:String(pair[0])) == nil else {
                    throw JoeyError.failed("Malformed source classification frame evidence")
                }
            }
            guard fields.count == 3,let width = Int(fields["width"] ?? ""),let height = Int(fields["height"] ?? ""),width > 0,height > 0,
                  let format = fields["pix_fmt"],!format.isEmpty,!["unknown","none","N/A"].contains(format) else {
                throw JoeyError.failed("Incomplete or malformed source classification frame evidence")
            }
            let value = "\(format):\(width)x\(height)"
            if let firstGeometry {uniform = uniform && firstGeometry == value} else {firstGeometry = value}
            frameCount += 1
        }
        guard frameCount > 0,frameCount == pictures.count else {throw JoeyError.failed("Incomplete source classification evidence")}
        return SourceClassificationProof(version:1,sourceSHA256:sha256,decodedFrameCount:frameCount,uniformFrameSHA256:uniform ? pictures.uniformHash : nil)
    }

    private static func classificationHashes(_ hashes: URL) throws -> (count: Int, uniformHash: String?) {
        var hashCount = 0, uniform = true
        var firstHash: String?, firstSize: Int?
        var headers: Set<String> = []
        try lines(in:hashes) {line in
            if line.hasPrefix("#") {headers.insert(line);return}
            guard !line.isEmpty else {return}
            let fields = line.split(separator:",",omittingEmptySubsequences:false).map {$0.trimmingCharacters(in:.whitespaces)}
            guard fields.count == 6,fields[0] == "0",Int64(fields[1]) != nil,Int64(fields[2]) != nil,
                  let duration = Int64(fields[3]),duration >= 0,let size = Int(fields[4]),size > 0,
                  fields[5].count == 64,fields[5].allSatisfy({"0123456789abcdef".contains($0)}) else {
                throw JoeyError.failed("Incomplete or malformed source classification hash evidence")
            }
            if let firstHash,let firstSize {uniform = uniform && firstHash == fields[5] && firstSize == size}
            else {firstHash = fields[5];firstSize = size}
            hashCount += 1
        }
        guard headers.isSuperset(of:["#format: frame checksums","#version: 2","#hash: SHA256","#media_type 0: video","#codec_id 0: rawvideo"]),
              hashCount > 0 else {throw JoeyError.failed("Incomplete source classification evidence")}
        return (hashCount,uniform ? firstHash : nil)
    }

    static func validateAudioClassification(_ source: SourceRecord) throws {
        try Task.checkCancellation()
        guard source.kind == .audio,source.streams.contains(where:{$0.codec_type == "video"}) else {return}
        guard source.hasAudio,source.classificationProof?.provesStaticVideo(sha256:source.sha256) == true else {
            throw JoeyError.failed("Audio presentation requires complete source-bound static-video classification proof")
        }
        guard try Integrity.sha256(URL(fileURLWithPath:source.path)) == source.sha256 else {
            throw JoeyError.failed("Original source changed; audio classification proof no longer applies")
        }
    }

    static func revalidatingClassification(_ source: SourceRecord, request: JobRequest) async throws -> SourceRecord {
        guard source.kind == .audio,source.streams.contains(where:{$0.codec_type == "video"}),
              source.classificationProof?.provesStaticVideo(sha256:source.sha256) != true else {return source}
        let inspected = try await inspect(URL(fileURLWithPath:source.path),request:request)
        guard inspected.sha256 == source.sha256 else {throw JoeyError.failed("Original source changed during classification")}
        var checked = source
        checked.kind = inspected.kind;checked.classificationEvidence = inspected.classificationEvidence
        checked.classificationProof = inspected.classificationProof
        return checked
    }

    public static func inspect(_ url: URL, request: JobRequest) async throws -> SourceRecord {
        try Task.checkCancellation()
        let sha256 = try Integrity.sha256(url)
        let p = try await probe(url)
        let timeline = try await sourceTimeline(url,probe:p)
        try validateSourceDuration(timeline.duration,expected:request.expectedDuration)
        guard p.streams.filter({$0.codec_type == "audio"}).count <= 1 else { throw JoeyError.dependency("Multiple source audio tracks require an explicit preservation mapping") }
        try validateVideoMapping(p.streams)
        guard p.streams.allSatisfy({$0.codec_type != "subtitle"}) else { throw JoeyError.dependency("Separate subtitle stream needs a preservation mapping; source has not been changed") }
        var kind: MediaKind = .audio
        var evidence = "No video stream"
        var proof: SourceClassificationProof?
        if p.video != nil {
            let checked = try await classificationProof(url,hasAudio:p.audio != nil,sha256:sha256)
            proof = checked
            kind = p.audio != nil && checked.uniformFrameSHA256 != nil ? .audio : .nativeVideo
            evidence = "All \(checked.decodedFrameCount) decoded frames checked at original resolution and pixel format using SHA-256; " +
                (kind == .audio ? "identical geometry, format, byte size and picture hashes; static presentation with audio." : "native picture retained; differing frames or no audio program.")
        } else {try await decode(url)}
        try Task.checkCancellation()
        guard try Integrity.sha256(url) == sha256 else {throw JoeyError.failed("Original source changed during inspection")}
        let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
        return SourceRecord(id:request.sourceID,owner:request.owner,title:request.title,episodeDate:request.episodeDate,
            originalURL:request.originalURL,path:url.path,bytes:(attrs[.size] as? NSNumber)?.int64Value ?? 0,
            sha256:sha256,duration:timeline.duration,width:p.video?.width ?? 0,height:p.video?.height ?? 0,
            fps:p.video?.fps ?? 0,hasAudio:p.audio != nil,kind:kind,streams:timeline.streams,
            authorizationBasis:request.authorizationBasis,archiveReference:request.archiveReference,classificationEvidence:evidence,classificationProof:proof)
    }
    static func intervalInputs(source: SourceRecord, intervals: [Interval]) -> [String] {
        let origin = source.streams.compactMap {Double($0.start_time ?? "")}.min() ?? 0
        let videoStart = (source.streams.first {$0.codec_type == "video"}.flatMap {Double($0.start_time ?? "")} ?? origin)-origin
        return ["-copyts","-start_at_zero"] + intervals.flatMap { interval in
            // Seeking even to zero can jump to the first video keyframe and
            // discard earlier audio when the source picture starts later.
            // Before that first picture, decode from the common file origin.
            let seek = interval.start > 0 && interval.start >= videoStart
            return (seek ? ["-ss",String(format:"%.9f",interval.start)] : [])
                + ["-t",String(format:"%.9f",seek ? interval.duration : interval.end),"-i",source.path]
        }
    }
    static func intervalAudioFilter(_ interval: Interval) -> String {
        // Both streams use the requested source interval as their origin.
        // Silence represents time where the source has no audio packets; it
        // must not move later samples forward or move a concat boundary.
        // The default resampler threshold ignores small timestamp gaps. Hard
        // compensation at 100 microseconds preserves millisecond packet gaps
        // without stretching subsequent source audio to absorb the difference.
        // Round the origin to native clock ticks before subtraction. Floating
        // division can otherwise advance packet timestamps by one sample.
        "atrim=start=\(interval.start):end=\(interval.end),asetpts=PTS-round(\(interval.start)/TB),aresample=48000:async=1:min_comp=0.0001:min_hard_comp=0.0001:first_pts=0,atrim=duration=\(interval.duration)"
    }
    static func hasSourceAudio(_ source: SourceRecord, in interval: Interval) -> Bool {
        guard let audio = source.streams.first(where: {$0.codec_type == "audio"}) else {return false}
        let origin = source.streams.compactMap {Double($0.start_time ?? "")}.min() ?? 0
        let start = (Double(audio.start_time ?? "") ?? origin)-origin
        let end = Double(audio.duration ?? "").map {start+$0} ?? .infinity
        return interval.end > start && interval.start < end
    }
    static func intervalAudioInput(_ source: SourceRecord, interval: Interval, index: Int) -> String {
        let channels = source.streams.first {$0.codec_type == "audio"}?.channels ?? 1
        let layout = channels == 1 ? "mono" : channels == 2 ? "stereo" : "\(channels)c"
        if !hasSourceAudio(source,in:interval) {return "anullsrc=r=48000:cl=\(layout):d=\(interval.duration)[a\(index)]"}
        // A finite silence input also covers an interior packet gap or unknown
        // audio end. Mix without normalization to preserve every source sample.
        return "anullsrc=r=48000:cl=\(layout):d=\(interval.duration)[silence\(index)];"
            + "[\(index):a:0]\(intervalAudioFilter(interval))[samples\(index)];"
            + "[silence\(index)][samples\(index)]amix=inputs=2:duration=first:normalize=0,atrim=duration=\(interval.duration)[a\(index)]"
    }
    static func audioFilter(_ source: SourceRecord, _ intervals: [Interval]) -> String {
        var filters = intervals.indices.map {intervalAudioInput(source,interval:intervals[$0],index:$0)}
        filters.append(intervals.indices.map {"[a\($0)]"}.joined()+"concat=n=\(intervals.count):v=0:a=1[a]")
        return filters.joined(separator:";")
    }
    static func fitFilter(_ profile: SharedProfile) -> String {
        "fps=30,scale=w='min(iw,\(profile.width))':h='min(ih,\(profile.height))':force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1,pad=\(profile.width):\(profile.height):(ow-iw)/2:(oh-ih)/2:black,setsar=1,format=yuv420p"
    }
    static func fittedPictureDimensions(_ video: StreamInfo, profile: SharedProfile) throws -> (width: Int, height: Int) {
        guard let codedWidth = video.width, let codedHeight = video.height, codedWidth > 0, codedHeight > 0 else {
            throw JoeyError.failed("Source picture display dimensions are unavailable")
        }
        let parts = (video.sample_aspect_ratio ?? "1:1").split(separator:":").compactMap {Double($0)}
        let ratio = parts.count == 2 && parts[0] > 0 && parts[1] > 0 ? parts[0]/parts[1] : 1
        guard ratio.isFinite, ratio > 0 else {throw JoeyError.failed("Source picture sample aspect is invalid")}
        var width = Double(codedWidth), height = Double(codedHeight), aspect = ratio
        let rotation = video.side_data_list?.compactMap(\.rotation).first ?? 0
        // FFmpeg autorotation precedes the fit filter. Quarter turns swap both
        // coded axes and the pixel aspect; other display rotations keep its
        // decoded frame dimensions. The output is always square-pixel video.
        let turn = abs(rotation.truncatingRemainder(dividingBy:180))
        if abs(turn-90) < 0.001 {swap(&width,&height); aspect = 1/aspect}
        let displayWidth = width*aspect
        let scale = min(min(width,Double(profile.width))/displayWidth,min(height,Double(profile.height))/height)
        return (Int(displayWidth*scale/2)*2,Int(height*scale/2)*2)
    }
    static func nativeFilter(_ source: SourceRecord, _ clip: ClipRecord, _ profile: SharedProfile) -> String {
        var filters: [String] = []
        for i in clip.intervals.indices {
            let interval = clip.intervals[i]
            filters.append("[\(i):v:0]trim=start=\(interval.start):end=\(interval.end),setpts=PTS-\(interval.start)/TB,\(fitFilter(profile))[picture\(i)]")
            // A finite black canvas retains absent source-picture time without
            // advancing video or repeating a frame before it actually exists.
            filters.append("color=c=black:s=\(profile.width)x\(profile.height):r=30:d=\(interval.duration)[canvas\(i)]")
            filters.append("[canvas\(i)][picture\(i)]overlay=eof_action=pass:repeatlast=0,trim=duration=\(interval.duration),setsar=1[v\(i)]")
            if source.hasAudio { filters.append(intervalAudioInput(source,interval:interval,index:i)) }
        }
        filters.append(clip.intervals.indices.map {"[v\($0)]"+(source.hasAudio ? "[a\($0)]":"")}.joined()+"concat=n=\(clip.intervals.count):v=1:a=\(source.hasAudio ? 1:0)[v]"+(source.hasAudio ? "[a]":""))
        return filters.joined(separator:";")
    }
    static func compositionInputs(source: SourceRecord, clip: ClipRecord, branding: JoeBranding?) -> [String] {
        intervalInputs(source:source,intervals:clip.intervals) + (branding.map {["-i",$0.logo.path,"-i",$0.outro.path]} ?? [])
    }
    static func joeAudioSegment(duration: Double) -> String {
        // Fix the layout before concatenation so WAV reference and AAC output
        // cannot negotiate different mono/stereo mixes at the outro boundary.
        "aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo,apad,atrim=duration=\(duration),asetpts=PTS-STARTPTS"
    }
    static func compositionFilter(_ source: SourceRecord, _ clip: ClipRecord, _ profile: SharedProfile, branding: JoeBranding?) -> String {
        let base = nativeFilter(source,clip,profile)
        guard let branding else {return base}
        let native = base.replacingOccurrences(of:"[v]",with:"[nv]").replacingOccurrences(of:"[a]",with:"[na]")
        let logo = clip.intervals.count, outro = logo+1
        return native + ";[nv]null[content];[na]\(joeAudioSegment(duration:clip.expectedDuration))[ca]"
            + ";[\(logo):v]scale=180:180,format=rgba[logo];[content][logo]overlay=x=34:y=866:eof_action=repeat[branded]"
            + ";[\(outro):v]setpts=PTS-STARTPTS,\(fitFilter(profile)),trim=duration=\(branding.outroDuration)[ov]"
            + ";[\(outro):a]\(joeAudioSegment(duration:branding.outroDuration))[oa]"
            // A/V concat pads audio to the rounded video-frame boundary. Keep
            // the exact source/outro audio boundary independent of that rounding.
            + ";[branded][ov]concat=n=2:v=1:a=0[v];[ca][oa]concat=n=2:v=0:a=1[a]"
    }
    public static func render(source: SourceRecord, clip: ClipRecord, profile: SharedProfile, artwork: Artwork?, work: URL, output: URL, branding: JoeBranding? = nil) async throws -> RenderReceipt {
        try Task.checkCancellation()
        try validateVideoMapping(source.streams)
        try validateAudioClassification(source)
        let outputProfile = try profile.outputProfile(for:source.kind)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        try Persistence.checkDisk(at:work,requiredBytes:StorageManager.peakBytes(duration:clip.expectedDuration,sourceBytes:0,clipDuration:clip.expectedDuration+(branding?.outroDuration ?? 0),audio:source.kind == .audio))
        var receipt = RenderReceipt(pictureWidth:0,pictureHeight:0)
        if let branding {
            try branding.validate()
            guard profile.driveOnlyJoe == true, source.kind == .nativeVideo, source.hasAudio else {throw JoeyError.invalid("Joe branding requires native video with audio and the Drive-only export contract")}
            receipt.joeBranding = branding;receipt.recipe = "joe-dub-lower-left-and-approved-outro-v1"
        }
        let outputDuration = clip.expectedDuration + (branding?.outroDuration ?? 0)
        // Preserve mono/stereo and fit multichannel sources to the shared
        // upload contract. Joe's approved composition already uses stereo.
        let audioChannels = branding != nil ? 2 : min(2,source.streams.first {$0.codec_type == "audio"}?.channels ?? 1)
        if source.kind == .nativeVideo {
            // Re-probe display metadata so older source checkpoints, which did
            // not serialize display matrices, remain recoverable unchanged.
            guard let video = try await probe(URL(fileURLWithPath:source.path)).video else {throw JoeyError.failed("Native source picture is unavailable")}
            let picture = try fittedPictureDimensions(video,profile:outputProfile)
            receipt.pictureWidth = picture.width;receipt.pictureHeight = picture.height
        }
        let input = intervalInputs(source:source,intervals:clip.intervals)
        if source.hasAudio {
            let selected = work.appendingPathComponent("selected.wav")
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y"]+input+["-filter_complex",audioFilter(source,clip.intervals),"-map","[a]","-c:a","pcm_s16le",selected.path])
            if let branding {
                let composed = work.appendingPathComponent("selected-with-outro.wav")
                let filter = "[0:a]\(joeAudioSegment(duration:clip.expectedDuration))[c];[1:a]\(joeAudioSegment(duration:branding.outroDuration))[o];[c][o]concat=n=2:v=0:a=1[a]"
                _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y","-i",selected.path,"-i",branding.outro.path,"-filter_complex",filter,"-map","[a]","-c:a","pcm_s16le",composed.path])
                receipt.selectedAudio = composed.path
            } else {receipt.selectedAudio = selected.path}
        }
        let maxVideoRate = Int(max(64_000,min(6_000_000,Double(profile.maxBytes)*8/outputDuration*0.90-Double(audioEncodingBitrate))))
        if source.kind == .nativeVideo {
            let filter = compositionFilter(source,clip,outputProfile,branding:branding)
                + (source.hasAudio ? ";[a]\(audioEncodingFormat(channels:audioChannels))[encoded-a]" : "")
            var args = ["-nostdin","-v","error","-y"]+compositionInputs(source:source,clip:clip,branding:branding)+["-filter_complex",filter,"-map","[v]"]
            if source.hasAudio { args += ["-map","[encoded-a]"]+audioEncodingArguments(channels:audioChannels,duration:outputDuration) }
            args += ["-c:v","libx264","-preset","veryfast","-crf","18","-maxrate",String(maxVideoRate),"-bufsize",String(maxVideoRate*2),"-pix_fmt","yuv420p","-r","30","-g","60","-movflags","+faststart","-t",String(outputDuration),output.path]
            _ = try await Processes.run("ffmpeg",args)
        } else {
            guard let artwork, artwork.owner == source.owner,
                  source.owner != .taxstone || artwork.sourceID == source.id,
                  source.owner != .dub || artwork.driveID == "1fRg-Dfd-V_VdZQuPZVGDM3kdHD-qi6V1",
                  source.owner != .dub || artwork.file.sha256 == "1522d2fbbbb6d943cd08cb07b617212be4fafcb841c7dcdba713fe81c4fdc790",
                  let selected = receipt.selectedAudio else { throw JoeyError.dependency("Missing approved \(source.owner.rawValue) artwork matching source \(source.id)") }
            let audio = work.appendingPathComponent("final-audio.m4a")
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y","-i",selected,"-af",audioEncodingFormat(channels:audioChannels)]+audioEncodingArguments(channels:audioChannels,duration:clip.expectedDuration)+[audio.path])
            let pcm = work.appendingPathComponent("waveform.f32")
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",audio.path,"-vn","-ac","1","-ar","48000","-f","f32le","-"],output:pcm)
            let wave = AudioPresentation.envelope(samples:try AudioPresentation.samples(pcm),sampleRate:48000)
            let background = try AudioPresentation.background(artwork:artwork,title:clip.title,width:outputProfile.width,height:outputProfile.height)
            let backgroundURL = work.appendingPathComponent("background.png")
            try AudioPresentation.writePNG(background,to:backgroundURL)
            let video = try Persistence.activeRendersDirectory(fallback:work).appendingPathComponent("joey-audio-video-"+UUID().uuidString+".mp4")
            defer {if video.deletingLastPathComponent().standardizedFileURL != work.standardizedFileURL {try? FileManager.default.removeItem(at:video)}}
            if FileManager.default.fileExists(atPath:video.path) { try FileManager.default.removeItem(at:video) }
            try await AudioPresentation.render(background:background,envelope:wave,owner:source.owner,duration:clip.expectedDuration,output:video)
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y","-i",video.path,"-i",audio.path,"-map","0:v:0","-map","1:a:0",
                "-c:v","libx264","-preset","veryfast","-crf","18","-maxrate",String(maxVideoRate),"-bufsize",String(maxVideoRate*2),"-pix_fmt","yuv420p","-vf","setsar=1","-r","30","-c:a","copy","-movflags","+faststart","-t",String(clip.expectedDuration),output.path])
            receipt.recipe = "approved-\(source.owner.rawValue)-audio-fixed-bars-v1"
            receipt.background = backgroundURL.path; receipt.waveformPCM = pcm.path; receipt.waveform = wave
            receipt.pictureWidth = outputProfile.width; receipt.pictureHeight = outputProfile.height
        }
        try Persistence.save(receipt,to:work.appendingPathComponent("render.json"))
        return receipt
    }
    static func audioReference(source: SourceRecord, clip: ClipRecord, profile: SharedProfile, artwork: Artwork, output: URL, work: URL) async throws -> RenderReceipt {
        try validateAudioClassification(source)
        let selected = work.appendingPathComponent("expected-source.wav")
        _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y"]+intervalInputs(source:source,intervals:clip.intervals)+["-filter_complex",audioFilter(source,clip.intervals),"-map","[a]","-c:a","pcm_s16le",selected.path])
        let pcm = work.appendingPathComponent("final-waveform.f32")
        _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",output.path,"-vn","-ac","1","-ar","48000","-f","f32le","-"],output:pcm)
        let wave = AudioPresentation.envelope(samples:try AudioPresentation.samples(pcm),sampleRate:48000)
        let background = work.appendingPathComponent("expected-artwork.png")
        try AudioPresentation.writePNG(AudioPresentation.background(artwork:artwork,title:clip.title,width:profile.width,height:profile.height),to:background)
        var receipt = RenderReceipt(pictureWidth:profile.width,pictureHeight:profile.height)
        receipt.selectedAudio = selected.path;receipt.background = background.path
        receipt.waveformPCM = pcm.path;receipt.waveform = wave;receipt.recipe = "reconciled-existing-taxstone-audio"
        return receipt
    }
    static func validateAudioSamples(_ a: [Float], _ b: [Float], channels: Int, duration: Double) throws -> String {
        guard abs(a.count-b.count) <= 900*channels else { throw JoeyError.failed("Audio duration differs beyond 75ms encoding tolerance") }
        var minimum = 1.0, comparisons = 0, quietComparisons = 0
        // Decoding and resampling can retain packet padding after the cut.
        // Compare every intended sample, including a fractional final window,
        // but never treat padding beyond the planned interval as source audio.
        let plannedCount = Int((duration * 12000).rounded(.down)) * channels
        let count = min(a.count,b.count,plannedCount)
        for channel in 0..<channels {
            for start in stride(from:channel,to:count,by:12000*channels) {
                let end = min(count,start+12000*channels)
                var aa = 0.0, bb = 0.0, ab = 0.0, ee = 0.0, sampleCount = 0
                for i in stride(from:start,to:end,by:channels) {
                    let source = Double(a[i]), output = Double(b[i]), difference = source-output
                    aa += source*source; bb += output*output; ab += source*output; ee += difference*difference
                    sampleCount += 1
                }
                // Reuse the existing one-second silence energy allowance as
                // a per-channel RMS budget, including fractional final windows.
                // Quiet acceptance requires both signals and their zero-lag
                // absolute error to fit; low source energy alone is not enough.
                let quietBudget = 0.001 * Double(sampleCount) / 12000
                if aa < quietBudget, bb < quietBudget, ee < quietBudget {
                    quietComparisons += 1
                } else {
                    guard aa != 0 else {
                        throw JoeyError.failed("Source silence changed beyond the quiet-audio budget at sample \(start): output energy \(bb), limit \(quietBudget)")
                    }
                    let correlation = ab/sqrt(max(1e-20,aa*bb)), gain = sqrt(bb/aa)
                    guard correlation >= 0.90, gain >= 0.7, gain <= 1.4 else { throw JoeyError.failed("Audio fidelity/sync failed at sample \(start): correlation \(correlation), gain \(gain)") }
                    minimum = min(minimum,correlation); comparisons += 1
                }
            }
        }
        var shortComparisons = 0
        // A one-second correlation can hide 100 ms of missing speech. Compare
        // overlapping 50 ms windows at zero lag against the independent source
        // oracle. Retain the same absolute quiet budget and allow 50% relative
        // error energy for codec transients, without shifting either signal.
        // Only the shared planned span is examined, preserving AAC priming and
        // the existing 75 ms endpoint allowance.
        for channel in 0..<channels {
            let step = 300*channels, window = 600*channels
            func windowSourceEnergy(at windowStart: Int) -> Double {
                guard windowStart >= channel, windowStart < count else {return 0}
                let windowEnd = min(count,windowStart+window)
                var energy = 0.0
                for index in stride(from:windowStart,to:windowEnd,by:channels) {
                    let source = Double(a[index])
                    energy += source*source
                }
                return energy
            }
            for start in stride(from:channel,to:count,by:step) {
                let end = min(count,start+window)
                var sourceEnergy = 0.0, outputEnergy = 0.0, errorEnergy = 0.0, sampleCount = 0
                for index in stride(from:start,to:end,by:channels) {
                    let source = Double(a[index]), output = Double(b[index]), difference = source-output
                    sourceEnergy += source*source
                    outputEnergy += output*output
                    errorEnergy += difference*difference
                    sampleCount += 1
                }
                let quietBudget = 0.001*Double(sampleCount)/12000
                if sourceEnergy > quietBudget {
                    // Apple AudioToolbox AAC-LC uses 2048-sample (42.67 ms at
                    // 48 kHz) overlapping MDCT frames. A near-silent 50 ms
                    // window immediately adjacent to a steep transient can
                    // receive MDCT pre-echo or post-ringing from the shared
                    // ±25–50 ms neighbor while 1-second zero-lag correlation
                    // passes; a dropout (outputEnergy < 0.5 * sourceEnergy)
                    // never receives transient leakage credit.
                    let adjacentSourceEnergy = max(
                        windowSourceEnergy(at:start-window),
                        windowSourceEnergy(at:start-step),
                        windowSourceEnergy(at:start+step),
                        windowSourceEnergy(at:start+window)
                    )
                    let transientLeakageBudget = (outputEnergy >= sourceEnergy*0.5 && sourceEnergy < adjacentSourceEnergy*0.02)
                        ? adjacentSourceEnergy*0.01 : 0
                    guard errorEnergy <= max(quietBudget,sourceEnergy*0.5,transientLeakageBudget) else {
                        throw JoeyError.failed("Audio short-window fidelity failed at sample \(start): error energy \(errorEnergy), source energy \(sourceEnergy)")
                    }
                    shortComparisons += 1
                }
            }
        }
        let relative = comparisons == 0 ? "0 relative-fidelity channel windows"
            : "\(comparisons) relative-fidelity channel windows; minimum zero-lag correlation \(minimum); gain 0.7–1.4"
        return "\(relative); \(quietComparisons) quiet channel windows with source, output and zero-lag error energies below sample-scaled budget (0.001 per 12000 channel samples); checked within the planned interval at 12kHz; \(shortComparisons) audible overlapping 50 ms channel windows at 25 ms spacing, relative error energy at most 0.5 or the absolute quiet budget"
    }
    static func sourceTimelineAudio(source: SourceRecord, intervals: [Interval], channels: Int, work: URL) async throws -> [Float] {
        try Task.checkCancellation()
        let rate = 12_000
        let total = intervals.reduce(0.0) {$0+$1.duration}
        let expectedCount = Int((total*Double(rate)).rounded())*channels
        guard expectedCount > 0 else {return []}
        let nativeRate: Int
        if let recorded = source.streams.first(where: {$0.codec_type == "audio"})?.sample_rate.flatMap(Int.init), recorded > 0 {
            nativeRate = recorded
        } else {
            let actual = try await probe(URL(fileURLWithPath:source.path))
            guard let decoded = actual.audio?.sample_rate.flatMap(Int.init), decoded > 0 else {
                throw JoeyError.failed("Audio source native sample rate is unavailable")
            }
            nativeRate = decoded
        }
        let nativeCount = Int((total*Double(nativeRate)).rounded())*channels
        let largestInterval = intervals.map(\.duration).max() ?? 0
        let intervalCount = Int((largestInterval*Double(nativeRate)).rounded())*channels
        try Persistence.checkDisk(at:work,requiredBytes:Int64(nativeCount+intervalCount+expectedCount)*4)
        var samples = [Float](repeating:0,count:nativeCount)
        var outputStart = 0.0
        for interval in intervals {
            try Task.checkCancellation()
            if !hasSourceAudio(source,in:interval) {
                outputStart += interval.duration
                continue
            }
            let stem = "qa-source-timeline-"+UUID().uuidString
            let timed = work.appendingPathComponent(stem+".framecrc"), raw = work.appendingPathComponent(stem+".f32")
            defer {try? FileManager.default.removeItem(at:timed);try? FileManager.default.removeItem(at:raw)}
            // This oracle never resets timestamps, pads, mixes or concatenates
            // streams. Decode PCM with its source PTS, then place every packet
            // on the requested output timeline independently of render filters.
            // Placement must precede resampling: a resampler carries delayed
            // samples from the preceding packet across gaps and overlaps.
            let layout = channels == 1 ? "mono" : "stereo"
            let filter = "[0:a:0]atrim=start=\(interval.start):end=\(interval.end),aformat=sample_fmts=flt:channel_layouts=\(layout),asplit=2[pcm][clock]"
            // The text sidecar remains valid with zero frames. Empty NUT
            // containers cannot be probed, so they cannot represent packet gaps.
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y"] + intervalInputs(source:source,intervals:[interval]) +
                ["-filter_complex",filter,"-map","[pcm]","-c:a","pcm_f32le","-f","f32le",raw.path,
                 "-map","[clock]","-c:a","pcm_f32le","-f","framecrc",timed.path])
            let rawBytes = (try FileManager.default.attributesOfItem(atPath:raw.path)[.size] as? NSNumber)?.intValue ?? -1
            let decoded: [Float] = rawBytes == 0 ? [] : try AudioPresentation.samples(raw)
            var cursor = 0
            var timebase: Double?
            let intervalEnd = Int(((outputStart+interval.duration)*Double(nativeRate)).rounded())*channels
            try lines(in:timed) {line in
                try Task.checkCancellation()
                if line.hasPrefix("#sample_rate 0:") {
                    guard Int(line.dropFirst(15).trimmingCharacters(in:.whitespaces)) == nativeRate else {
                        throw JoeyError.failed("Audio source native rate differs from decoded PCM")
                    }
                    return
                }
                if line.hasPrefix("#tb 0:") {
                    let terms = line.dropFirst(6).trimmingCharacters(in:.whitespaces).split(separator:"/").compactMap {Double($0)}
                    if terms.count == 2,terms[1] > 0 {timebase = terms[0]/terms[1]}
                    return
                }
                if line.isEmpty || line.hasPrefix("#") {return}
                let fields = line.split(separator:",").map {$0.trimmingCharacters(in:.whitespaces)}
                guard fields.count >= 6, fields[0] == "0",let base = timebase,base.isFinite,base > 0,
                      let ticks = Double(fields[2]),ticks.isFinite,let bytes = Int(fields[4]),bytes >= 0,bytes%(4*channels) == 0 else {
                    throw JoeyError.failed("Audio source timeline packet metadata is invalid")
                }
                let pts = ticks*base
                let count = bytes/4
                guard cursor+count <= decoded.count else {throw JoeyError.failed("Audio source timeline packet coverage differs from decoded PCM")}
                let destination = Int(((outputStart+pts-interval.start)*Double(nativeRate)).rounded())*channels
                let lower = max(0,-destination), upper = min(count,min(samples.count,intervalEnd)-destination)
                if lower < upper {
                    samples.replaceSubrange((destination+lower)..<(destination+upper),with:decoded[(cursor+lower)..<(cursor+upper)])
                }
                cursor += count
            }
            guard cursor == decoded.count else {throw JoeyError.failed("Audio source timeline has unaccounted decoded samples")}
            outputStart += interval.duration
        }
        try Task.checkCancellation()
        let stem = "qa-source-timeline-"+UUID().uuidString
        let native = work.appendingPathComponent(stem+"-native.f32"), resampled = work.appendingPathComponent(stem+"-12000.f32")
        defer {try? FileManager.default.removeItem(at:native);try? FileManager.default.removeItem(at:resampled)}
        try samples.withUnsafeBufferPointer {try Data(buffer:$0).write(to:native)}
        _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y","-f","f32le","-ar",String(nativeRate),
            "-ac",String(channels),"-i",native.path,"-ar",String(rate),"-ac",String(channels),"-f","f32le",resampled.path])
        var reference = try AudioPresentation.samples(resampled)
        // Native and QA sample clocks can round the final duration one frame
        // apart. Preserve the established requested-timeline sample count.
        guard abs(reference.count-expectedCount) <= channels else {
            throw JoeyError.failed("Audio source resampling changed timeline coverage")
        }
        if reference.count > expectedCount {reference.removeLast(reference.count-expectedCount)}
        if reference.count < expectedCount {reference += [Float](repeating:0,count:expectedCount-reference.count)}
        return reference
    }
    private static func sourcePictureFrames(source: SourceRecord, origin: Double, interval: Interval,
                                            localTimes: [Double], width: Int, height: Int, comparison: String) async throws -> [Data] {
        guard let firstTime = localTimes.first, let lastTime = localTimes.last else {return []}
        let work = try Persistence.activeTemporaryDirectory().appendingPathComponent("joey-picture-clock-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer {try? FileManager.default.removeItem(at:work)}
        let pixels = work.appendingPathComponent("frames.rgb"), clock = work.appendingPathComponent("frames.framecrc")
        let sourceTime = interval.start+firstTime
        // Retain the preceding keyframe instead of accurate-seek's first frame
        // after the requested time. Only original timestamps and pixel fitting
        // are used here: no fps/setpts, renderer graph, or image-based search.
        let seek = max(0,sourceTime-1), end = min(interval.end,interval.start+lastTime+1.0/30)
        let maximumFrames = 4096, frameBytes = 160*90*3
        let filter = "[0:v:0]trim=start=\(origin+interval.start):end=\(origin+end),scale=\(width):\(height),\(comparison),split[pixels][clock]"
        _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-threads","1","-filter_complex_threads","1",
            "-copyts","-noaccurate_seek","-ss",String(seek),"-i",source.path,"-filter_complex",filter,
            "-map","[pixels]","-an","-c:v","rawvideo","-threads","1","-enc_time_base","demux","-fps_mode","passthrough",
            "-frames:v",String(maximumFrames),"-f","rawvideo",pixels.path,
            "-map","[clock]","-an","-c:v","rawvideo","-threads","1","-enc_time_base","demux","-fps_mode","passthrough",
            "-frames:v",String(maximumFrames),"-f","framecrc",clock.path],timeout:60)
        let data = try Data(contentsOf:pixels,options:.mappedIfSafe)
        guard data.count%frameBytes == 0, data.count <= maximumFrames*frameBytes else {
            throw JoeyError.failed("Source picture timeline frame coverage is invalid")
        }
        var timebase: Double?, previous = -Double.infinity
        var ticks: [Double] = []
        // Round source presentation times to the fixed output grid, with exact
        // half-frame ties away from zero. When several source frames map to the
        // same output tick, the last frame wins. A fractional interval offset
        // may place the requested output time between local ticks; never select
        // a source frame assigned to a later tick.
        let target = lastTime*30
        try lines(in:clock) { line in
            if line.hasPrefix("#tb 0:") {
                let terms = line.dropFirst(6).trimmingCharacters(in:.whitespaces).split(separator:"/").compactMap {Double($0)}
                if terms.count == 2,terms[0] > 0,terms[1] > 0 {timebase = terms[0]/terms[1]}
                return
            }
            if line.isEmpty || line.hasPrefix("#") {return}
            let fields = line.split(separator:",").map {$0.trimmingCharacters(in:.whitespaces)}
            guard fields.count >= 6, fields[0] == "0", let base = timebase,base.isFinite,base > 0,
                  let timestampTicks = Double(fields[2]),timestampTicks.isFinite, Int(fields[4]) == frameBytes,
                  (ticks.count+1)*frameBytes <= data.count else {
                throw JoeyError.failed("Source picture timeline frame metadata is invalid")
            }
            let pts = timestampTicks*base-origin
            guard pts.isFinite,pts >= previous else {throw JoeyError.failed("Source picture timeline timestamps are not ordered")}
            previous = pts
            // Subtract on the native tick clock before converting to seconds.
            // FFmpeg's -start_at_zero and setpts=PTS-start/TB truncate the
            // shifted native tick to an integer frame PTS (D2TS) before fps=30
            // rescales to the output grid.
            let originTicks = (origin/base).rounded()
            let shiftedTicks = ((timestampTicks-originTicks)-interval.start/base).rounded(.towardZero)
            let localTick = shiftedTicks*base*30
            // The numerical allowance is a few floating-point ulps, not a
            // temporal tolerance or permission to choose an adjacent frame.
            let halfTick = (localTick*2).rounded()/2
            let stableTick = abs(localTick-halfTick) <= max(localTick.ulp,halfTick.ulp)*4 ? halfTick : localTick
            ticks.append(stableTick.rounded(.toNearestOrAwayFromZero))
        }
        let reachedLaterFrame = ticks.last.map {$0 > target+max(target.ulp,$0.ulp)*4} ?? false
        guard ticks.count*frameBytes == data.count, ticks.count < maximumFrames || reachedLaterFrame else {
            throw JoeyError.failed("Source picture timeline bounded decode did not establish the sampled frame")
        }
        var cursor = 0
        return try localTimes.map {time in
            let target = time*30
            while cursor < ticks.count, ticks[cursor] <= target+max(target.ulp,ticks[cursor].ulp)*4 {cursor += 1}
            if cursor > 0 {return data.subdata(in:(cursor-1)*frameBytes..<cursor*frameBytes)}
            guard !ticks.isEmpty else {throw JoeyError.failed("Source picture timeline has no frame coverage at the requested time")}
            return Data(repeating:0,count:frameBytes)
        }
    }
    static func validateSourcePictureTiming(output: URL, source: SourceRecord, clip: ClipRecord, profile: SharedProfile, render: RenderReceipt) async throws -> String {
        let sourceURL = URL(fileURLWithPath:source.path)
        let probe = try await probe(sourceURL)
        let origin = Double(probe.format.start_time ?? "") ?? source.streams.compactMap {Double($0.start_time ?? "")}.min() ?? 0
        var offset = 0.0, comparisons = 0
        let width = render.pictureWidth, height = render.pictureHeight
        guard width > 0, height > 0, width <= profile.width, height <= profile.height else {throw JoeyError.failed("Source picture timeline geometry is absent")}
        guard let video = probe.video else {throw JoeyError.failed("Source picture timeline stream is absent")}
        let cachedVideo = source.streams.first(where: {$0.codec_type == "video"})
        var videoStart = Double(video.start_time ?? "") ?? Double(cachedVideo?.start_time ?? "") ?? origin
        var videoDuration = Double(video.duration ?? "") ?? Double(cachedVideo?.duration ?? "")
        if videoDuration == nil {
            // Legacy records and containers such as NUT can omit stream spans.
            // Measure actual packet endpoints with the existing source inspector;
            // a longer audio/container duration is not the video's ending. Keep
            // this measured view local rather than rewriting the saved source.
            let measured = try await sourceTimeline(sourceURL,probe:probe)
            if let measuredVideo = measured.streams.first(where: {$0.codec_type == "video"}) {
                videoStart = Double(measuredVideo.start_time ?? "") ?? videoStart
                videoDuration = Double(measuredVideo.duration ?? "")
            }
        }
        guard let videoDuration,videoDuration.isFinite,videoDuration > 0,videoStart.isFinite else {
            throw JoeyError.failed("Source picture timeline video extent is unavailable")
        }
        let first = videoStart-origin, last = first+videoDuration
        let picture = try fittedPictureDimensions(video,profile:profile)
        guard width == picture.width, height == picture.height else {throw JoeyError.failed("Source picture timeline geometry conflicts with display metadata")}
        // Keep color in the independent source reference. Luminance alone
        // cannot detect desaturation or hue changes with unchanged timing.
        var comparison = "scale=160:90,format=rgb24"
        if render.joeBranding != nil {
            // Map only the approved logo footprint into the fitted picture
            // rectangle. Apply the identical mask before sampling both images;
            // source timing elsewhere remains independent of compositionFilter.
            let left = (profile.width-width)/2, top = (profile.height-height)/2
            let x = max(0,34-left), y = max(0,866-top)
            let right = min(width,214-left), bottom = min(height,1046-top)
            if right > x, bottom > y {
                comparison = "drawbox=x=\(x):y=\(y):w=\(right-x):h=\(bottom-y):color=black:t=fill,"+comparison
            }
        }
        for interval in clip.intervals {
            // Compare only the picture rectangle so black portrait padding
            // cannot hide a shift. Source frames are selected independently by
            // original PTS, not by forward-seek behavior at fractional cuts.
            // Retain the previous three interval samples, adding every half-
            // second output tick. Batches cap decoded source pixels at 4096
            // frames and output samples at 16, independent of clip duration.
            var outputTicks = Set([0.1,0.5,0.9].map {Int(floor((offset+interval.duration*$0)*30))})
            for tick in stride(from:Int(ceil(offset*2))*15,to:Int(ceil(((offset+interval.duration)*30)-1e-6)),by:15) {
                let time = Double(tick)/30, end = offset+interval.duration
                // A fractional concat boundary can assign its crossing video
                // frame to either neighboring interval while audio keeps the
                // exact sample boundary. Retain the original interval probes;
                // omit an added grid sample only within that one-frame region.
                let fractionalStart = abs(offset*30-(offset*30).rounded()) > max(1,(offset*30).ulp)*1e-9
                let fractionalEnd = abs(end*30-(end*30).rounded()) > max(1,(end*30).ulp)*1e-9
                if end-time < 1e-6 {continue}
                if fractionalStart && time-offset < 1.0/30 {continue}
                if fractionalEnd && end-time < 1.0/30 {continue}
                outputTicks.insert(tick)
            }
            let times = outputTicks.sorted().map {Double($0)/30}
            for start in stride(from:0,to:times.count,by:16) {
                try Task.checkCancellation()
                let batch = Array(times[start..<min(start+16,times.count)])
                let localTimes = batch.map {$0-offset}
                let firstTick = ((first-interval.start)*30).rounded(.toNearestOrAwayFromZero)
                let lastTick = ((last-interval.start)*30).rounded(.toNearestOrAwayFromZero)
                // The source's first/end timestamps bound its presence on the
                // same 30 fps grid. After an early video EOF the canvas remains
                // black while longer source audio continues; never freeze the
                // final frame merely because a backward decode can find it.
                let present = localTimes.indices.filter {index in
                    let localTick = localTimes[index]*30
                    let epsilon = max(localTick.ulp,max(firstTick.ulp,lastTick.ulp))*4
                    return localTick+epsilon >= firstTick && localTick+epsilon < lastTick
                }
                let sourceFrames = try await sourcePictureFrames(source:source,origin:origin,interval:interval,
                    localTimes:present.map {localTimes[$0]},width:width,height:height,comparison:comparison)
                let firstOutputTick = Int((batch[0]*30).rounded())
                let selection = batch.map {"eq(n,\(Int(($0*30).rounded())-firstOutputTick))"}.joined(separator:"+")
                let actual = try await Processes.run("ffmpeg",["-nostdin","-v","error","-ss",String(batch[0]),"-i",output.path,
                    "-frames:v",String(batch.count),"-vf","select='\(selection)',crop=\(width):\(height):(iw-\(width))/2:(ih-\(height))/2,\(comparison)",
                    "-fps_mode","passthrough","-an","-f","rawvideo","-"])
                let frameBytes = 160*90*3
                guard actual.stdout.count == batch.count*frameBytes else {throw JoeyError.failed("Source picture timeline sample coverage mismatch")}
                var sourceIndex = 0
                for index in batch.indices {
                    var expected = Data(repeating:0,count:frameBytes)
                    if present.contains(index) {
                        expected = sourceFrames[sourceIndex]
                        sourceIndex += 1
                    }
                    let pixels = actual.stdout[(index*frameBytes)..<((index+1)*frameBytes)]
                    let mean = maximumRGBMeanError(Data(pixels),expected)
                    // Retain the existing picture-fidelity bound; source PTS must
                    // establish which frame is compared before examining pixels.
                    guard mean <= 16 else {throw JoeyError.failed("Source picture timeline differs at output \(batch[index])s: maximum RGB channel mean pixel error \(mean)")}
                    comparisons += 1
                }
            }
            offset += interval.duration
        }
        return "\(comparisons) independent source-PTS/output-frame RGB comparisons inside the picture rectangle at 2fps plus interval samples, each channel mean error at most 16/255; common file origin and interval positions checked"
            + (render.joeBranding == nil ? "" : "; only the approved logo footprint masked during source content; outro checked separately")
    }
    /// Both inputs use packed RGB24. Bound each channel independently so a
    /// changed color channel cannot hide behind two unchanged channels.
    private static func maximumRGBMeanError(_ a: Data, _ b: Data) -> Double {
        var errors = [Double](repeating:0,count:3)
        for (index,pair) in zip(a,b).enumerated() {errors[index%3] += abs(Double(pair.0)-Double(pair.1))}
        return (errors.max() ?? 0)/Double(min(a.count,b.count)/3)
    }
    public static func validate(output: URL, source: SourceRecord, clip: ClipRecord, profile: SharedProfile, render: RenderReceipt, work: URL) async throws -> QAReport {
        try validateVideoMapping(source.streams)
        try validateAudioClassification(source)
        let outputProfile = try profile.outputProfile(for:source.kind)
        try await decode(output)
        let p = try await probe(output)
        let branding = render.joeBranding
        if let branding {try branding.validate()}
        guard (profile.driveOnlyJoe == true) == (branding != nil) else {throw JoeyError.failed("Export contract and branding evidence disagree")}
        let outputDuration = clip.expectedDuration + (branding?.outroDuration ?? 0)
        try DurationPolicy(profile:profile).validateMeasured(p.duration,expected:outputDuration)
        let bytes = ((try FileManager.default.attributesOfItem(atPath:output.path))[.size] as? NSNumber)?.int64Value ?? 0
        let videoBitrate = Int(p.video?.bit_rate ?? "") ?? 0
        let audioBitrate = Int(p.audio?.bit_rate ?? "") ?? 0
        guard let v = p.video, v.codec_name == "h264", v.pix_fmt == "yuv420p", v.width == outputProfile.width, v.height == outputProfile.height,
              abs(v.fps-30) < 0.001, v.sample_aspect_ratio == "1:1", v.field_order == "progressive",
              bytes > 0, bytes <= profile.maxBytes,
              videoBitrate > 0, videoBitrate < maximumVideoBitrate,
              (source.hasAudio ? p.audio?.codec_name == "aac" && p.audio?.profile == "LC"
                  && p.audio?.sample_rate == "48000" && (1...2).contains(p.audio?.channels ?? 0)
                  && audioBitrate > 0 && audioBitrate < maximumAudioBitrate : p.audio == nil),
              p.streams.count == (source.hasAudio ? 2:1) else { throw JoeyError.failed("Output technical profile/duration/stream/size validation failed") }
        var checks = ["complete_decode":"FFmpeg full decode with error escalation passed",
            "technical":"H.264/yuv420p/progressive/SAR 1:1/30fps; measured video bitrate \(videoBitrate) bps below 25000000; AAC-LC/48kHz/mono or stereo where source has audio, measured audio bitrate \(audioBitrate) bps below 128000; measured \(p.duration)s, \(bytes) bytes",
            "intervals":"Exact planned source intervals assembled; measured duration tolerance 0.075s",
            "framing":"Source \(source.width)x\(source.height); effective picture \(render.pictureWidth)x\(render.pictureHeight) inside \(outputProfile.width)x\(outputProfile.height), no quality-upscale claim"]
        let file = try FileHandle(forReadingFrom:output); defer {try? file.close()}
        let header = try file.read(upToCount:min(Int(bytes),4*1024*1024)) ?? Data()
        guard let moov = header.range(of:Data("moov".utf8)), let mdat = header.range(of:Data("mdat".utf8)), moov.lowerBound < mdat.lowerBound else { throw JoeyError.failed("MP4 faststart metadata not before media") }
        checks["web_playback"] = "moov precedes mdat"
        if source.hasAudio {
            let actualPCM = work.appendingPathComponent("qa-actual.f32")
            let channels = branding != nil ? 2 : min(2,source.streams.first {$0.codec_type == "audio"}?.channels ?? 1)
            var a = try await sourceTimelineAudio(source:source,intervals:clip.intervals,channels:channels,work:work)
            if let branding {
                var outro = source
                outro.path = branding.outro.path; outro.streams = try await probe(URL(fileURLWithPath:outro.path)).streams
                a += try await sourceTimelineAudio(source:outro,intervals:[Interval(0,branding.outroDuration)],channels:channels,work:work)
            }
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",output.path,"-vn","-ac",String(channels),"-ar","12000","-f","f32le","-"],output:actualPCM)
            let b = try AudioPresentation.samples(actualPCM)
            checks["audio_fidelity_sync"] = "Independent source-PTS oracle; "+(try validateAudioSamples(a,b,channels:channels,duration:outputDuration))
        }
        if source.kind == .nativeVideo {
            let expected = work.appendingPathComponent("expected-picture.rgb")
            var filter = compositionFilter(source,clip,outputProfile,branding:branding)
            if source.hasAudio { filter += ";[a]anullsink" }
            filter += ";[v]fps=2,scale=160:284,format=rgb24[q]"
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error"]+compositionInputs(source:source,clip:clip,branding:branding)+["-filter_complex",filter,"-map","[q]","-t",String(outputDuration),"-f","rawvideo","-"],output:expected)
            let actual = work.appendingPathComponent("actual-picture.rgb")
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",output.path,"-vf","fps=2,scale=160:284,format=rgb24","-an","-f","rawvideo","-"],output:actual)
            let a = try Data(contentsOf:expected,options:.mappedIfSafe), b = try Data(contentsOf:actual,options:.mappedIfSafe)
            guard !a.isEmpty, !b.isEmpty, abs(a.count-b.count) <= 160*284*3 else { throw JoeyError.failed("Picture sample coverage mismatch") }
            let mean = maximumRGBMeanError(a,b)
            guard mean <= 6 else { throw JoeyError.failed("Source-only picture fidelity failed: maximum RGB channel mean pixel error \(mean)") }
            // Check padding locally at each sampled frame. A short overlay
            // must not disappear into a clip-wide or padding-wide average.
            // Exclude a two-sample border around the source picture to avoid
            // attributing scaling/chroma edge interpolation to added graphics.
            let left = Double(outputProfile.width-render.pictureWidth)/2/Double(outputProfile.width)*160-2
            let right = 160-left
            let top = Double(outputProfile.height-render.pictureHeight)/2/Double(outputProfile.height)*284-2
            let bottom = 284-top
            let frameBytes = 160*284*3, frames = min(a.count,b.count)/frameBytes
            guard a.count%frameBytes == 0,b.count%frameBytes == 0 else {throw JoeyError.failed("Picture sample geometry mismatch")}
            var maximumPaddingError = 0.0
            for frame in 0..<frames {
                try Task.checkCancellation()
                for y in stride(from:0,to:284,by:16) {
                    for x in stride(from:0,to:160,by:16) {
                        var errors = [Double](repeating:0,count:3), samples = 0
                        for row in y..<min(y+16,284) {
                            for column in x..<min(x+16,160) {
                                if Double(column) >= left,Double(column) <= right,Double(row) >= top,Double(row) <= bottom {continue}
                                let index = frame*frameBytes+(row*160+column)*3
                                for channel in 0..<3 {errors[channel] += abs(Double(a[index+channel])-Double(b[index+channel]))}
                                samples += 1
                            }
                        }
                        if samples > 0 {
                            let localMean = (errors.max() ?? 0)/Double(samples)
                            guard localMean <= 16 else {throw JoeyError.failed("Source-only picture padding fidelity failed at sampled frame \(frame): local mean pixel error \(localMean)")}
                            maximumPaddingError = max(maximumPaddingError,localMean)
                        }
                    }
                }
            }
            checks["picture_fidelity"] = "2fps whole-frame 160x284 RGB comparison; maximum channel mean pixel error \(mean)/255; includes padding and source graphics; per-frame 16x16 padding tiles each channel at most 16/255, observed maximum \(maximumPaddingError)"
            checks["source_picture_timeline"] = try await validateSourcePictureTiming(output:output,source:source,clip:clip,profile:outputProfile,render:render)
            checks["unrequested_additions"] = branding == nil ? "Source-only render recipe and whole-frame comparison; no added artwork, captions, logos or outro" : "Only hash-pinned DUB logo at x34 y866 size180×180, plus the full approved 7.300-second outro; whole-composition picture and audio comparison passed"
            if let branding {
                checks["approved_logo"] = JoeBranding.logoID+" SHA-256 "+branding.logo.sha256
                checks["approved_outro"] = JoeBranding.outroID+" SHA-256 "+branding.outro.sha256+"; full video ending and silent tail preserved"
            }
        } else {
            guard let background = render.background, let waveform = render.waveform, let pcm = render.waveformPCM else { throw JoeyError.failed("Audio presentation evidence absent") }
            let decoded = work.appendingPathComponent("qa-wave.f32")
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",output.path,"-vn","-ac","1","-ar","48000","-f","f32le","-"],output:decoded)
            let expectedSamples = try AudioPresentation.samples(URL(fileURLWithPath:pcm)), finalSamples = try AudioPresentation.samples(decoded)
            guard abs(expectedSamples.count-finalSamples.count) <= 3600 else { throw JoeyError.failed("Waveform/final audio mismatch") }
            let wave = AudioPresentation.envelope(samples:finalSamples,sampleRate:48000)
            guard zip(wave.levels,waveform.levels).allSatisfy({abs($0-$1) < 0.05}) else { throw JoeyError.failed("Waveform response does not match final audio") }
            checks["waveform"] = "Fixed 120 horizontal positions, vertical source-PCM amplitude; decoded final audio envelope matched within 0.05; PCM SHA256 \(try Integrity.sha256(URL(fileURLWithPath:pcm)))"
            let box = AudioPresentation.waveBox(owner:source.owner,width:outputProfile.width)
            let wavePixels = work.appendingPathComponent("qa-wave.rgb")
            let bw = Int(box.width), bh = Int(box.height)
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",output.path,"-vf",
                "select='not(mod(n,15))',format=rgb24,crop=\(bw):\(bh):\(Int(box.minX)):\(Int(box.minY)):exact=1",
                "-fps_mode","passthrough","-an","-f","rawvideo","-"],output:wavePixels)
            let pixels = try Data(contentsOf:wavePixels,options:.mappedIfSafe)
            let frameBytes = bw*bh*3, sampledFrames = pixels.count/frameBytes
            guard sampledFrames > 0, pixels.count%frameBytes == 0 else {throw JoeyError.failed("Decoded waveform frame geometry mismatch")}
            let target = source.owner == .dub ? [230,174,57] : [255,255,255]
            var measured = 0, matching = 0
            for frame in 0..<sampledFrames {
                let level = waveform.levels[min(frame*15,waveform.levels.count-1)]
                for bar in stride(from:0,to:120,by:3) {
                    let expected = waveform.shape[bar]*level*Double(bh)*0.46
                    // Keep these arithmetic steps separate so newer Swift
                    // compilers can type-check the QA geometry in time.
                    let originX = box.minX - floor(box.minX)
                    let barCenter = (Double(bar) + 0.5) * box.width / 120
                    let halfStroke = max(1, box.width / 250) / 2
                    let x = min(bw - 1, Int((originX + barCenter + halfStroke).rounded()))
                    let originY = box.minY - floor(box.minY)
                    let center = Int((originY + box.height / 2).rounded())
                    var extent = 0
                    for y in 0..<bh {
                        // Narrow bars acquire chroma-edge interpolation in
                        // yuv420p. Inspect their center and immediate neighbors,
                        // without moving to the next fixed horizontal bar.
                        for dx in -1...1 where x+dx >= 0 && x+dx < bw {
                            let offset = frame*frameBytes+(y*bw+x+dx)*3
                            let difference = (0..<3).reduce(0) {$0+abs(Int(pixels[offset+$1])-target[$1])}
                            if difference < 110 {extent = max(extent,abs(y-center))}
                        }
                    }
                    measured += 1
                    if abs(Double(extent)-expected) <= 4 {matching += 1}
                }
            }
            guard measured > 0, Double(matching)/Double(measured) >= 0.92 else {
                throw JoeyError.failed("Rendered waveform missing/frozen/misaligned: \(matching)/\(measured) bar heights match final audio")
            }
            checks["waveform_pixels"] = "Decoded 2fps fixed-position/color bar-height comparison: \(matching)/\(measured) within 4 pixels of final-audio envelope"
            let sample = work.appendingPathComponent("qa-art.raw")
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",output.path,"-vf","fps=2,drawbox=x=\(Int(box.minX)-4):y=\(Int(box.minY)-4):w=\(Int(box.width)+8):h=\(Int(box.height)+8):color=black:t=fill,scale=160:284,format=rgb24","-an","-f","rawvideo","-"],output:sample)
            let baseline = try await Processes.run("ffmpeg",["-nostdin","-v","error","-i",background,"-vf","drawbox=x=\(Int(box.minX)-4):y=\(Int(box.minY)-4):w=\(Int(box.width)+8):h=\(Int(box.height)+8):color=black:t=fill,scale=160:284,format=rgb24","-frames:v","1","-f","rawvideo","-"])
            let actual = try Data(contentsOf:sample,options:.mappedIfSafe), ref = [UInt8](baseline.stdout)
            guard !actual.isEmpty, ref.count == 160*284*3 else { throw JoeyError.failed("Artwork comparison has no samples") }
            var sum = 0.0
            for (i,b) in actual.enumerated() { sum += abs(Double(b)-Double(ref[i%ref.count])) }
            let mean = sum/Double(actual.count)
            guard mean < 6 else { throw JoeyError.failed("Approved artwork/layout fidelity failed: \(mean)") }
            checks["artwork_layout"] = "2fps protected full artwork/title/background RGB comparison; mean pixel error \(mean)/255; waveform region excluded"
        }
        return QAReport(checkedAt:Date(),checks:checks,outputSHA256:try Integrity.sha256(output),passed:true,
            limitations:["Automated technical/editorial checks are not infallible semantic judgment.","Picture sampling is 2fps, not exhaustive visual recognition.","Packaging compliance does not establish platform ingestion or Instagram placement."])
    }
}
