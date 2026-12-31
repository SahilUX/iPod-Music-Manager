import SwiftUI

struct AlbumGridView: View {
    let artist: ArtistDetailResponse
    @EnvironmentObject var libraryVM: LibraryViewModel
    @EnvironmentObject var queueVM: QueueViewModel
    @State private var isAddingAll = false
    @State private var queueError: String?

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 180), spacing: 16)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(artist.album ?? []) { album in
                    AlbumCard(album: album)
                        .onTapGesture { Task { await libraryVM.selectAlbum(album) } }
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .top) {
            artistHeader
        }
        .alert("Couldn't Add to Queue", isPresented: Binding(
            get: { queueError != nil },
            set: { if !$0 { queueError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(queueError ?? "")
        }
    }

    private var artistHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .font(.title2).fontWeight(.bold)
                let count = artist.album?.count ?? 0
                Text("\(count) album\(count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(isAddingAll ? "Adding…" : "Add All to Queue") {
                addAllToQueue()
            }
            .buttonStyle(.bordered)
            .disabled(isAddingAll)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private func addAllToQueue() {
        guard !isAddingAll else { return }
        isAddingAll = true
        Task {
            var failures: [String] = []
            for album in artist.album ?? [] {
                do {
                    let songs = try await libraryVM.albumSongs(id: album.id)
                    if !songs.isEmpty { queueVM.enqueue(tracks: songs) }
                } catch {
                    failures.append("\(album.name): \(error.localizedDescription)")
                }
            }
            isAddingAll = false
            if let first = failures.first {
                queueError = failures.count == 1
                    ? first
                    : "\(failures.count) albums couldn't be added. \(first)"
            }
        }
    }
}

struct AlbumCard: View {
    let album: NavidromeAlbum
    @EnvironmentObject var libraryVM: LibraryViewModel
    @EnvironmentObject var queueVM: QueueViewModel
    @State private var isAdding = false
    @State private var queueError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncCoverArt(url: libraryVM.coverArtURL(id: album.coverArt, size: 200))
                .frame(width: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .shadow(radius: 3)

            Text(album.name)
                .font(.caption).fontWeight(.medium)
                .lineLimit(1)
            if let year = album.year {
                Text(String(year))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button("Add Album to Queue") {
                addToQueue()
            }
            .disabled(isAdding)
        }
        .alert("Couldn't Add to Queue", isPresented: Binding(
            get: { queueError != nil },
            set: { if !$0 { queueError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(queueError ?? "")
        }
    }

    private func addToQueue() {
        guard !isAdding else { return }
        isAdding = true
        Task {
            do {
                let songs = try await libraryVM.albumSongs(id: album.id)
                if !songs.isEmpty { queueVM.enqueue(tracks: songs) }
            } catch {
                queueError = error.localizedDescription
            }
            isAdding = false
        }
    }
}
