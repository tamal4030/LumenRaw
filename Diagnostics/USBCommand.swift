import Foundation

// Flat UTF-8 string values keep the Windows 5.1 and Swift decoders identical.
// A configuration is committed only after validating the complete candidate.
struct USBCommand {
    typealias Fields = [String:String]
    let op: String
    let fields: Fields
    static let controls = Set("mode lens resolution ratio format edr look kelvin tint iso shutter ev focus timer style tripod seconds persistence smooth dark physicalND meteors zebras scope".split(separator: " ").map(String.init))
    static let allowed: [String:Set<String>] = [
        "status": [], "state": [], "finish": [], "set": controls,
        "meterDark": [], "calibrate": ["covered"], "ettr": [], "scope": ["count"],
        "probe": ["step"], "recover": ["saveToPhotos"],
        "capture": ["count","expectedFPS","saveToPhotos","stopAfter","interrupt","stress30","bracketCap","expectBlocked","requireHDR","kill"]
    ]
    static let invalid = CameraFailure("Invalid USB command, parameter or control combination.")

    init(_ fields: Fields) throws {
        guard let op = fields["op"], let keys = Self.allowed[op],
              Set(fields.keys).subtracting(["op"]).isSubset(of: keys) else { throw Self.invalid }
        self.op = op
        self.fields = fields
        for key in ["edr","tripod","dark","physicalND","meteors","zebras","covered","saveToPhotos","interrupt",
                    "stress30","expectBlocked","requireHDR","kill"] {
            if let v = fields[key], v != "true", v != "false" { throw Self.invalid }
        }
        if let n = fields["count"], !(1...60).contains(Int(n) ?? 0) { throw Self.invalid }
        if let fps = fields["expectedFPS"], !LongSettings.ladder.contains(Int(fps) ?? 0) { throw Self.invalid }
        if let n = fields["stopAfter"], !(1...600).contains(Int(n) ?? 0) { throw Self.invalid }
        if let n = fields["bracketCap"], !["2","3","4"].contains(n) { throw Self.invalid }
        if op == "probe", !["0","1","2","3","4","5","6"].contains(fields["step"] ?? "") { throw Self.invalid }
        if op == "calibrate", !flag("covered") { throw Self.invalid }
        if flag("interrupt"), fields["stopAfter"] == nil { throw Self.invalid }
        if flag("interrupt") || flag("kill") || flag("expectBlocked") {
            guard !flag("saveToPhotos"), !flag("requireHDR"), !flag("stress30"),
                  !(flag("kill") && fields["stopAfter"] != nil),
                  !(flag("expectBlocked") && (fields["stopAfter"] != nil || flag("kill"))) else { throw Self.invalid }
        }
    }
    func flag(_ key: String) -> Bool { fields[key] == "true" }
    var count: Int { Int(fields["count"] ?? "") ?? 1 }

    func configure(_ p: inout CapturePlan, _ c: inout Controls, _ l: inout LongSettings,
                   _ long: inout Bool, _ tiff: inout Bool, _ timer: inout Int,
                   _ scope: inout ScopeMode, _ zebra: inout Bool) throws {
        let bad = Self.invalid
        func choice(_ key: String, _ options: [String]) throws -> Int? {
            guard let s = fields[key] else { return nil }
            guard let i = options.firstIndex(of: s) else { throw bad }
            return i
        }
        func number(_ key: String, _ range: ClosedRange<Double>, _ previous: Double?) throws -> Double? {
            guard let s = fields[key] else { return previous }
            if s == "auto" { return nil }
            guard let x = Double(s), x.isFinite, range.contains(x) else { throw bad }
            return x
        }
        if let i = try choice("mode",["pro","long"]) { long = i == 1 }
        if let i = try choice("lens",["wide","uw"]) { p.lens = i == 0 ? .wide : .ultraWide }
        if let i = try choice("resolution",["12","48"]) { p.high = i == 1 }
        if let i = try choice("format",["DNG","HEIC","TIFF"]) { p.format = i == 0 ? .raw : .heic; tiff = i == 2 }
        if let v = fields["ratio"] { guard let r = FrameRatio(rawValue: v) else { throw bad }; p.ratio = r }
        if let v = fields["look"] { guard let x = ZeroProcessLook(rawValue: v) else { throw bad }; p.look = x }
        if fields["edr"] != nil { p.edr = flag("edr") }
        c.iso = try number("iso",p.lens.iso,c.iso)
        c.shutter = try number("shutter",Controls.seconds,c.shutter)
        c.kelvin = try number("kelvin",2500...10000,c.kelvin)
        c.tint = try number("tint",-150...150,c.kelvin == nil ? 0 : c.tint) ?? 0
        c.ev = try number("ev",-3...3,c.ev) ?? 0
        c.focus = try number("focus",0...1,c.focus)
        if let v = fields["timer"] { guard let n = Int(v), (0...60).contains(n) else { throw bad }; timer = n }
        if let i = try choice("style",["trails","smooth","bulb"]), let style = LongExpStyle(rawValue: i) { l.style = style }
        if let v = fields["seconds"] { guard let n = Int(v), LongSettings.durations.contains(n) else { throw bad }; l.seconds = n }
        if let i = try choice("persistence",["Permanent","Decay"]) { l.comet = i == 1 }
        if let i = try choice("smooth",["Default","Preserve Water","Remove Crowds"]) { l.water = i == 1; l.tukey = i == 2 }
        if fields["tripod"] != nil { l.tripod = flag("tripod") }
        if fields["dark"] != nil { l.useDark = flag("dark") }
        if fields["physicalND"] != nil { l.physicalND = flag("physicalND") }
        if fields["meteors"] != nil { l.meteors = flag("meteors") }
        if fields["zebras"] != nil { zebra = flag("zebras") }
        if let v = fields["scope"] { guard let x = ScopeMode(rawValue: v) else { throw bad }; scope = x }
        var checked = c
        checked.constrain(p.lens)
        guard checked == c, !p.high || (p.lens == .wide && !long),
              !(long || p.high || p.edr) || (p.format == .heic && !tiff),
              !(zebra || scope.sensor) || (!long && !p.high),
              !l.useDark || (long && l.raw) else { throw bad }
    }
}
