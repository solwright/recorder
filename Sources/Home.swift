import SwiftUI
import UniformTypeIdentifiers

/// A script that's being written. It's kept if you go away and come back.
struct Draft: Equatable { var title = "", text = "", wide = false }

struct Round: View {
  let icon: String; var on = true; let act: () -> Void
  var body: some View {
    Button(action: act) { Image(systemName: icon).font(.system(size: T.bodyStyle.size, weight: .semibold)).foregroundStyle(on ? T.text : T.disabledText).frame(width: 44, height: 44).background(T.surfaceSecondary, in: Circle()).contentShape(Circle()) }.buttonStyle(.plain).allowsHitTesting(on)
  }
}
struct Underlined: View {
  let title: String; let act: () -> Void
  var body: some View { Button(action: act) { Text(title).underline().font(.system(size: T.bodyStyle.size)).contentShape(Rectangle()) }.buttonStyle(.plain) }
}
struct Deleted: View {
  let what: (text: String, undo: () -> Void)
  var body: some View { HStack(spacing: T.lg) { Text(what.text).style(T.bodyStyle, .semibold).lineLimit(1); Underlined(title: "Undo", act: what.undo) } }
}

struct Home: View {
  @ObservedObject var s: Studio
  var body: some View {
    VStack(alignment: .leading, spacing: T.xl) {
      HStack(spacing: T.xl) {
        Text("Films").style(T.displayStyle, .bold); Spacer()
        if let g = s.gone { Deleted(what: g) }
        Underlined(title: "Where they’re kept") { s.chooseFolder() }.help(filmsHome.path)
        if !s.shelves.isEmpty { Pill(title: "New film", main: true) { s.page = .new }.frame(width: 200) }
      }.frame(height: T.buttonHeight)
      if s.shelves.isEmpty {
        VStack(spacing: T.lg) {
          Text(s.lost ? "I can’t find your films folder" : "Nothing here yet").style(T.titleStyle, .bold)
          Text(s.lost ? "It’s \(filmsHome.path). If that’s on another drive, plug it in." : "Paste a script in, or drop a file here.").style(T.bodyStyle).foregroundStyle(T.textSecondary)
          Pill(title: "New film", main: true) { s.page = .new }.frame(width: 200)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).opacity(s.looked ? 1 : 0)
      } else {
        ScrollView {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 240, maximum: 320), spacing: T.lg, alignment: .top)], alignment: .leading, spacing: T.xl) {
            ForEach(s.shelves) { f in Button { s.open(f.url) } label: { Tile(film: f, cover: s.covers[f.url]?.image) }.buttonStyle(.plain) }
          }.padding(.bottom, T.xl)
        }.scrollIndicators(.never)
      }
    }.padding(.horizontal, T.xxl).padding(.top, T.xxl).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .dropDestination(for: URL.self) { u, _ in u.first.map(s.load) != nil }
  }
}
struct Tile: View {
  let film: Shelf, cover: NSImage?
  var body: some View {
    VStack(alignment: .leading, spacing: T.smd) {
      // You're in the bottom half of the picture, so that's the half that's kept.
      T.surface.aspectRatio(4 / 5, contentMode: .fit).overlay(alignment: .bottom) {
        if let cover { Image(nsImage: cover).resizable().scaledToFill() }
      }.overlay(alignment: .topLeading) {
        if cover == nil { Text(film.opens).style(T.subtitleStyle, .semibold).foregroundStyle(T.textSecondary).multilineTextAlignment(.leading).lineLimit(7).padding(T.lg) }
      }.clipShape(RoundedRectangle(cornerRadius: T.radiusXl, style: .continuous))
      VStack(alignment: .leading, spacing: 2) {
        Text(film.title).font(.system(size: T.rowTitle, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading)
        Text("\(film.made.formatted(.dateTime.day().month(.wide))), \(film.done == 0 || film.done >= film.total ? film.status.lowercased() : film.status)").style(T.bodySmallStyle).foregroundStyle(T.textSecondary)
      }
    }.contentShape(Rectangle())
  }
}

/// Pasting, importing or changing a script, with how it'll be filmed next to it.
struct Write: View {
  @ObservedObject var s: Studio
  let isNew: Bool
  @FocusState private var typing: Bool
  var d: Binding<Draft> { isNew ? $s.fresh : $s.change }
  func shape(_ title: String, _ wide: Bool) -> some View {
    let on = d.wrappedValue.wide == wide
    return Button { d.wrappedValue.wide = wide } label: { Text(title).style(T.bodyStyle, .semibold).foregroundStyle(on ? T.text : T.textSecondary).padding(.horizontal, T.lg).frame(height: 44).background(on ? T.surfaceSecondary : .clear, in: Capsule()).contentShape(Capsule()) }.buttonStyle(.plain)
  }
  var body: some View {
    let lines = s.reading(isNew).lines, long = lines.map { Double($0.say.split(separator: " ").count) / 212 * 60 }.reduce(0, +)
    HStack(alignment: .top, spacing: T.xxl) {
      VStack(alignment: .leading, spacing: T.md) {
        HStack(spacing: T.md) { Round(icon: "chevron.left") { s.back() }.help("Back"); Text(isNew ? "New film" : "Change the script").style(T.titleStyle, .bold) }
        TextField("", text: d.title).textFieldStyle(.plain).font(.system(size: T.bodyStyle.size))
          .overlay(alignment: .leading) { if d.wrappedValue.title.isEmpty { Text(s.name(isNew)).style(T.bodyStyle).foregroundStyle(T.textSecondary).lineLimit(1).allowsHitTesting(false) } }.padding(.horizontal, T.md).frame(height: 52).background(T.surface, in: RoundedRectangle(cornerRadius: T.radiusLg, style: .continuous))
        TextEditor(text: d.text).font(.system(size: T.bodyStyle.size)).lineSpacing(T.xs).scrollContentBackground(.hidden).focused($typing).padding(.horizontal, T.md - 5).padding(.vertical, T.md)
          .overlay(alignment: .topLeading) { if d.wrappedValue.text.isEmpty { Text("Paste your script here, or drop a file in").style(T.bodyStyle).foregroundStyle(T.textSecondary).padding(T.md).allowsHitTesting(false) } }
          .background(T.surface, in: RoundedRectangle(cornerRadius: T.radiusLg, style: .continuous))
        HStack(spacing: T.md) {
          if isNew { Pill(title: "Import a file") { s.chooseFile() }.frame(width: 200); Spacer(); shape("Upright", false); shape("Wide", true) }
          else { Spacer(); Underlined(title: "Delete this film") { s.deleteFilm() } }
        }.frame(height: T.buttonHeight)
      }.frame(maxWidth: .infinity)
      VStack(alignment: .leading, spacing: T.md) {
        HStack(alignment: .firstTextBaseline) { Text("What you’ll say").style(T.titleStyle, .bold); Spacer(); if !lines.isEmpty { Text("\(lines.count) \(lines.count == 1 ? "line" : "lines"), about \(clock(long))").style(T.bodySmallStyle).foregroundStyle(T.textSecondary) } }.frame(height: 44)
        ScrollView { LazyVStack(alignment: .leading, spacing: T.md) { ForEach(lines.indices, id: \.self) { i in
          HStack(alignment: .top, spacing: T.smd) {
            Text("\(i + 1)").style(T.bodyStyle).foregroundStyle(T.textSecondary).frame(width: 24, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
              Text(lines[i].say).style(T.bodyStyle).fixedSize(horizontal: false, vertical: true)
              if !lines[i].note.isEmpty { Text(lines[i].note).style(T.bodySmallStyle).foregroundStyle(T.textSecondary).fixedSize(horizontal: false, vertical: true) }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        } } }.scrollIndicators(.never)
        if let p = s.problem { Text(p).style(T.bodyStyle).foregroundStyle(T.warning).fixedSize(horizontal: false, vertical: true) }
        Text(isNew ? "Every new line is its own clip. Put what to do, not say, in [square brackets]." : "Any line you change needs filming again. The rest keep their clips.").style(T.bodySmallStyle).foregroundStyle(T.textSecondary).fixedSize(horizontal: false, vertical: true)
        Pill(title: "Save it", main: true, on: !lines.isEmpty) { s.save(isNew) }
      }.frame(width: 440)
    }.padding(.horizontal, T.xxl).padding(.top, T.xxl).padding(.bottom, T.xl).tint(T.fill)
      .dropDestination(for: URL.self) { u, _ in isNew && u.first.map(s.load) != nil }
      .onAppear { typing = true }
  }
}
