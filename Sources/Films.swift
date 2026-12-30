import AppKit
import AVFoundation

// MARK: films. Each one's a folder: film.json has the script, and takes/ has what's been shot.
/// They're in Movies/Recorder unless you've picked somewhere else. A rehearsal points this away so it never touches yours.
var filmsPicked = UserDefaults.standard.string(forKey: "films") != nil
var filmsHome = UserDefaults.standard.string(forKey: "films").map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Recorder")
struct Film: Codable {
  var title: String; var made = Date(); var jobs: [Job]
  var url = URL(fileURLWithPath: "/")
  enum CodingKeys: String, CodingKey { case title, made, jobs }
  var takes: URL { url.appendingPathComponent("takes") }

  static func read(_ dir: URL) -> Film? {
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    guard let raw = try? Data(contentsOf: dir.appendingPathComponent("film.json")), var f = try? d.decode(Film.self, from: raw), !f.jobs.isEmpty, f.jobs.allSatisfy(\.safe) else { return nil }
    f.url = dir; return f
  }
  func write() throws {
    let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    try FileManager.default.createDirectory(at: takes, withIntermediateDirectories: true)
    try e.encode(self).write(to: url.appendingPathComponent("film.json"), options: .atomic)
  }
  /// Newest first.
  static func all() -> [Film] {
    ((try? FileManager.default.contentsOfDirectory(at: filmsHome, includingPropertiesForKeys: nil)) ?? []).compactMap(read).sorted { ($0.made, $0.url.path) > ($1.made, $1.url.path) }
  }
  /// A new film in a folder named after it. It never lands on top of one that's already there.
  static func add(_ title: String, _ jobs: [Job]) throws -> Film {
    let plain = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).replacingOccurrences(of: "[’']", with: "", options: .regularExpression)
    let slug = String(plain.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-").prefix(60)), base = slug.isEmpty ? "film" : slug
    var dir = filmsHome.appendingPathComponent(base), n = 2
    while FileManager.default.fileExists(atPath: dir.path) { dir = filmsHome.appendingPathComponent("\(base)-\(n)"); n += 1 }
    let f = Film(title: title, jobs: jobs, url: dir); try f.write(); return f
  }
  /// What there is to film for one script. The empty chair is what the room gets put behind you with.
  static func parts(_ lines: [Line], wide: Bool) -> [Job] {
    [Job(id: "script", title: "The script", sub: wide ? "Wide" : "Upright", wide: wide, seconds: 0, lines: lines),
     Job(id: "empty-chair", title: "The empty chair", sub: "Ten seconds", wide: wide, seconds: 10, lines: [])]
  }
  var shelf: Shelf {
    let clips = jobs.map { newestClips(of: $0, in: takes) }, at = clips.firstIndex { !$0.isEmpty }
    return Shelf(url: url, title: title, made: made, done: clips.map(\.count).reduce(0, +), total: jobs.map { max(1, $0.lines.count) }.reduce(0, +),
                 cover: at.flatMap { clips[$0].min { $0.key < $1.key }?.value }, opens: jobs.lazy.compactMap(\.lines.first).first?.say ?? "")
  }
}
/// What the home page shows of a film.
struct Shelf: Identifiable, Equatable {
  let url: URL, title: String, made: Date, done, total: Int, cover: Clip?, opens: String
  var id: URL { url }
  var status: String { done == 0 ? "Not filmed yet" : done >= total ? "All filmed" : "\(done) of \(total) filmed" }
}
/// A small picture of a clip, from halfway in, where you're talking, not where you're taking a breath.
func still(_ c: Clip, _ side: CGFloat) async -> NSImage? {
  let g = AVAssetImageGenerator(asset: AVURLAsset(url: c.url)); g.appliesPreferredTrackTransform = true; g.maximumSize = .init(width: side, height: side)
  return (try? await g.image(at: CMTime(seconds: c.from + min(1.5, ((c.to ?? c.from + 1) - c.from) / 2), preferredTimescale: 600)).image).map { NSImage(cgImage: $0, size: .zero) }
}
/// Puts things in the Mac's Bin and gives back how to undo it.
var binHome: URL?
func trash(_ files: [URL]) throws -> () -> Void {
  let fm = FileManager.default; var moved: [(URL, URL)] = []
  for f in files {
    if let binHome { let to = binHome.appendingPathComponent(UUID().uuidString + f.lastPathComponent); try fm.moveItem(at: f, to: to); moved.append((to, f)) }
    else { var to: NSURL?; try fm.trashItem(at: f, resultingItemURL: &to); if let to { moved.append((to as URL, f)) } }
  }
  return { for (from, to) in moved { try? fm.moveItem(at: from, to: to) } }
}

// MARK: reading a script. Importing, pasting and --add all come through here.
let wordFiles: [String: NSAttributedString.DocumentType] = ["docx": .officeOpenXML, "doc": .docFormat, "rtf": .rtf, "rtfd": .rtfd, "odt": .openDocument]
let scriptFiles = wordFiles.keys.sorted() + ["txt", "text", "md", "markdown"]
struct Unreadable: LocalizedError { var errorDescription: String? { "I can read Word and text files. For anything else, copy the words and paste them in." } }
func words(in file: URL) throws -> String {
  let kind = file.pathExtension.lowercased()
  guard scriptFiles.contains(kind) else { throw Unreadable() }
  if ["txt", "text", "md", "markdown"].contains(kind) { var used = String.Encoding.utf8; return try (try? String(contentsOf: file, encoding: .utf8)) ?? String(contentsOf: file, usedEncoding: &used) }
  // Told what it is, never left to guess. A web page called .docx would be opened as one, and go online for its pictures.
  guard let type = wordFiles[kind] else { throw Unreadable() }
  return try NSAttributedString(url: file, options: [.documentType: type], documentAttributes: nil).string
}
/// Every new line is its own clip, and a long one's split where a sentence ends. Anything in [square brackets], or a
/// heading, is what to do and not what to say. When a script's being changed, lines that are the same stay as they were.
func readScript(_ text: String, keeping old: [Line] = []) -> (title: String?, lines: [Line]) {
  var title: String?, out: [Line] = [], notes: [String] = []
  func cut(_ t: String, _ rx: String) -> String { t.replacingOccurrences(of: rx, with: "", options: .regularExpression) }
  for raw in text.components(separatedBy: .newlines) {
    var t = cut(raw, "\u{FFFC}|\\*\\*|__").trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("#") { let h = cut(t, "^#+\\s*"); if title == nil, out.isEmpty { title = h } else if !h.isEmpty { notes.append(h) }; continue }
    t = cut(t, "^([-*•◦▪‣]|\\d{1,2}[.)])\\s+")
    while let r = t.range(of: "\\[[^\\]]*\\]", options: .regularExpression) { let n = t[r].dropFirst().dropLast().trimmingCharacters(in: .whitespaces); if !n.isEmpty { notes.append(n) }; t.replaceSubrange(r, with: " ") }
    t = t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if t.hasPrefix("("), t.hasSuffix(")"), t.count > 2 { notes.append(String(t.dropFirst().dropLast())); continue }
    guard t.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
    for c in old.contains(where: { $0.say == t }) ? [t] : chunks(t) {
      out.append(Line(say: c, note: notes.joined(separator: ". "), hold: old.first { $0.say == c }?.hold ?? false)); notes = []
    }
  }
  if let l = out.last, !notes.isEmpty { out[out.count - 1] = Line(say: l.say, note: ([l.note].filter { !$0.isEmpty } + notes).joined(separator: ". "), hold: l.hold) }
  return (title, out)
}
/// About as many words as you can say in one go.
func chunks(_ t: String, cap: Int = 30) -> [String] {
  func split(_ w: [String], _ marks: String) -> [[String]] {
    var out: [[String]] = [[]]
    for x in w { out[out.count - 1].append(x); if let e = x.last(where: { !"\"”’')".contains($0) }), marks.contains(e) { out.append([]) } }
    return out.filter { !$0.isEmpty }
  }
  let most = cap * 4 / 3
  let parts = split(t.split(separator: " ").map(String.init), ".?!…").flatMap { $0.count <= most ? [$0] : split($0, ",;:") }
    .flatMap { p in stride(from: 0, to: p.count, by: most).map { Array(p[$0..<min(p.count, $0 + most)]) } }
  var out: [[String]] = []
  for p in parts { if let l = out.last, l.count + p.count <= cap { out[out.count - 1] += p } else { out.append(p) } }
  return out.map { $0.joined(separator: " ") }
}
/// The other way round, for changing a script that's already in.
func scriptText(_ lines: [Line]) -> String { lines.map { $0.note.isEmpty ? $0.say : "[\($0.note)] \($0.say)" }.joined(separator: "\n\n") }

/// Loads a script in without opening the app, so another program can do it: Recorder --add <file> [--title "..."] [--wide] [--replace]
/// The file's Word or text, or a .json list of parts like sample.json. It shows up on the home page by itself.
func addFilm(_ a: [String]) -> Never {
  func after(_ k: String) -> String? { a.firstIndex(of: k).flatMap { a.indices.contains($0 + 1) ? a[$0 + 1] : nil } }
  func stop(_ t: String) -> Never { print(t); exit(1) }
  guard let path = after("--add") else { stop("Which file?") }
  let u = URL(fileURLWithPath: path)
  do {
    var title = after("--title"); let jobs: [Job]
    if u.pathExtension == "json" { jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: u)) }
    else { let r = readScript(try words(in: u)); title = title ?? r.title; jobs = r.lines.isEmpty ? [] : Film.parts(r.lines, wide: a.contains("--wide")) }
    guard !jobs.isEmpty else { stop("There aren't any words in that file.") }
    guard jobs.allSatisfy(\.safe) else { stop("Every part's id can only have letters, numbers and dashes in it.") }
    let name = title ?? u.deletingPathExtension().lastPathComponent
    var film: Film
    if let old = Film.all().first(where: { $0.title == name }) {
      guard a.contains("--replace") else { stop("There's already a film called \"\(name)\". Add --replace to change its script. Any line that's changed needs filming again, and the old script's kept in film-before.json.") }
      // The old script's kept next to it. Words on their own only change the first script, so the film's shape and its other parts stay.
      let was = old.url.appendingPathComponent("film.json"), keep = old.url.appendingPathComponent("film-before.json"), i = old.jobs.firstIndex { !$0.lines.isEmpty }
      try Data(contentsOf: was).write(to: keep, options: .atomic); film = old; film.jobs = jobs
      if u.pathExtension != "json", let i { let j = old.jobs[i]; film.jobs = old.jobs; film.jobs[i] = Job(id: j.id, title: j.title, sub: j.sub, wide: j.wide, seconds: j.seconds, lines: readScript(try words(in: u), keeping: j.lines).lines) }
      try film.write()
    } else { film = try Film.add(name, jobs) }
    print("\"\(name)\" is in, \(jobs.map(\.lines.count).reduce(0, +)) lines: \(film.url.path)"); exit(0)
  } catch { stop("That didn't work. \(error.localizedDescription)") }
}
