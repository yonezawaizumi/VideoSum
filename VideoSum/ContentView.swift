// ============================================================
// VideoTimerApp - 写真ライブラリのビデオ合計再生時間計算アプリ
// ============================================================
// Xcode で新規プロジェクト (iOS App, SwiftUI) を作成し、
// このファイルの内容をすべてメインの .swift ファイルに貼り付けてください。
//
// 【重要】Info.plist に以下を追加してください：
//   Key:   NSPhotoLibraryUsageDescription
//   Value: ビデオの一覧表示と再生時間の計算に使用します
// ============================================================

import SwiftUI
@preconcurrency import Photos
import AVFoundation
import Combine

// MARK: - Video Model

struct VideoItem: Identifiable, Equatable {
    let id: String
    let asset: PHAsset
    let duration: TimeInterval

    var formattedDuration: String {
        formatTime(duration)
    }

    static func == (lhs: VideoItem, rhs: VideoItem) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - ViewModel

@MainActor
class VideoLibraryViewModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published var videos: [VideoItem] = []
    @Published var selectedIDs: Set<String> = []
    @Published var authorizationStatus: PHAuthorizationStatus = .notDetermined
    @Published var isLoading = false
    @Published var thumbnails: [String: UIImage] = [:]

    private let imageManager = PHCachingImageManager()
    private let thumbnailSize = CGSize(width: 200, height: 200)

    /// 現在のフェッチ結果を保持（変更検出に使用）
    private var currentFetchResult: PHFetchResult<PHAsset>?

    override init() {
        super.init()
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    var selectedCount: Int {
        selectedIDs.count
    }

    var totalSelectedDuration: TimeInterval {
        videos
            .filter { selectedIDs.contains($0.id) }
            .reduce(0) { $0 + $1.duration }
    }

    var formattedTotalDuration: String {
        formatTime(totalSelectedDuration)
    }

    // MARK: - Authorization

    /// 起動時に現在の認可状態を確認し、許可済みならすぐにビデオを取得
    func checkCurrentStatus() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        authorizationStatus = status
        if status == .authorized || status == .limited {
            startObserving()
            fetchVideos()
        }
    }

    func requestAccess() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            DispatchQueue.main.async {
                self?.authorizationStatus = status
                if status == .authorized || status == .limited {
                    self?.startObserving()
                    self?.fetchVideos()
                }
            }
        }
    }

    // MARK: - Photo Library Change Observer

    private func startObserving() {
        PHPhotoLibrary.shared().register(self)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) { // swiftlint:disable:this function_body_length
        Task { @MainActor [weak self] in
            guard let self,
                  let currentResult = self.currentFetchResult,
                  let changes = changeInstance.changeDetails(for: currentResult) else {
                return
            }

            // フェッチ結果を更新
            self.currentFetchResult = changes.fetchResultAfterChanges

            // 変更がある場合のみ一覧を再構築
            if changes.hasIncrementalChanges {
                var updatedVideos = self.videos
                let currentIDs = Set(updatedVideos.map { $0.id })

                // 削除されたアセットを除去
                if let removed = changes.removedIndexes {
                    let removedIDs = removed.map { currentResult.object(at: $0).localIdentifier }
                    updatedVideos.removeAll { removedIDs.contains($0.id) }
                    // 削除されたビデオの選択状態とサムネイルも除去
                    for id in removedIDs {
                        self.selectedIDs.remove(id)
                        self.thumbnails.removeValue(forKey: id)
                    }
                }

                // 追加されたアセットを挿入
                if let inserted = changes.insertedIndexes {
                    var newItems: [VideoItem] = []
                    for index in inserted {
                        let asset = changes.fetchResultAfterChanges.object(at: index)
                        if !currentIDs.contains(asset.localIdentifier) {
                            let item = VideoItem(
                                id: asset.localIdentifier,
                                asset: asset,
                                duration: asset.duration
                            )
                            newItems.append(item)
                        }
                    }
                    if !newItems.isEmpty {
                        self.prefetchThumbnails(for: newItems)
                    }
                    // 新しいアイテムを先頭に追加（新しい順）
                    updatedVideos.insert(contentsOf: newItems, at: 0)
                }

                // 変更があったアセットを更新
                if let changed = changes.changedIndexes {
                    for index in changed {
                        let asset = changes.fetchResultAfterChanges.object(at: index)
                        if let existingIndex = updatedVideos.firstIndex(where: { $0.id == asset.localIdentifier }) {
                            updatedVideos[existingIndex] = VideoItem(
                                id: asset.localIdentifier,
                                asset: asset,
                                duration: asset.duration
                            )
                        }
                    }
                }

                // 並び替えが必要な場合は全体を再構築
                if changes.hasMoves {
                    self.rebuildFromFetchResult()
                    return
                }

                self.videos = updatedVideos
            } else {
                // インクリメンタルでない場合は全体を再構築
                self.rebuildFromFetchResult()
            }
        }
    }

    /// currentFetchResult からビデオ一覧を全体再構築
    private func rebuildFromFetchResult() {
        guard let result = currentFetchResult else { return }

        var items: [VideoItem] = []
        result.enumerateObjects { asset, _, _ in
            items.append(VideoItem(
                id: asset.localIdentifier,
                asset: asset,
                duration: asset.duration
            ))
        }

        // 削除済みビデオの選択状態を除去
        let validIDs = Set(items.map { $0.id })
        selectedIDs = selectedIDs.intersection(validIDs)

        // 新しいサムネイルのみ取得
        let newItems = items.filter { thumbnails[$0.id] == nil }
        if !newItems.isEmpty {
            prefetchThumbnails(for: newItems)
        }

        videos = items
    }

    // MARK: - Fetch Videos

    /// 最初にこの件数だけ即座に表示し、残りはバックグラウンドで順次追加する
    private let initialBatchSize = 30
    /// バックグラウンド追加時の1バッチあたりの件数
    private let backgroundBatchSize = 50

    func fetchVideos() {
        isLoading = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            fetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)

            let results = PHAsset.fetchAssets(with: fetchOptions)
            let totalCount = results.count

            // ── 第1バッチ：先頭 initialBatchSize 件だけ即座に取得してUI表示 ──
            let firstCount = min(self.initialBatchSize, totalCount)
            var firstItems: [VideoItem] = []
            if firstCount > 0 {
                let firstRange = NSRange(location: 0, length: firstCount)
                results.enumerateObjects(at: IndexSet(integersIn: Range(firstRange)!),
                                         options: []) { asset, _, _ in
                    firstItems.append(VideoItem(
                        id: asset.localIdentifier,
                        asset: asset,
                        duration: asset.duration
                    ))
                }
            }

            DispatchQueue.main.async {
                self.currentFetchResult = results
                self.videos = firstItems
                self.isLoading = false
                // 第1バッチのサムネイルを高優先度で取得
                self.fetchThumbnails(for: firstItems, priority: .high)
            }

            // ── 第2バッチ以降：残りをバックグラウンドで順次追加 ──
            guard firstCount < totalCount else { return }

            DispatchQueue.global(qos: .utility).async {
                var offset = firstCount
                while offset < totalCount {
                    let length = min(self.backgroundBatchSize, totalCount - offset)
                    let range = NSRange(location: offset, length: length)
                    var batchItems: [VideoItem] = []

                    results.enumerateObjects(at: IndexSet(integersIn: Range(range)!),
                                             options: []) { asset, _, _ in
                        batchItems.append(VideoItem(
                            id: asset.localIdentifier,
                            asset: asset,
                            duration: asset.duration
                        ))
                    }

                    DispatchQueue.main.async {
                        self.videos.append(contentsOf: batchItems)
                        // 後続バッチのサムネイルは低優先度で取得
                        self.fetchThumbnails(for: batchItems, priority: .low)
                    }

                    offset += length
                }
            }
        }
    }

    // MARK: - Thumbnails

    enum ThumbnailPriority { case high, low }

    func fetchThumbnails(for items: [VideoItem], priority: ThumbnailPriority = .low) {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        // 高優先度（初期表示分）は確定画像のみ、低優先度はopportunisticで速度優先
        options.deliveryMode = priority == .high ? .highQualityFormat : .opportunistic

        let qos: DispatchQoS.QoSClass = priority == .high ? .userInitiated : .utility

        DispatchQueue.global(qos: qos).async { [weak self] in
            guard let self else { return }
            for item in items {
                self.imageManager.requestImage(
                    for: item.asset,
                    targetSize: self.thumbnailSize,
                    contentMode: .aspectFill,
                    options: options
                ) { image, _ in
                    if let image = image {
                        DispatchQueue.main.async {
                            self.thumbnails[item.id] = image
                        }
                    }
                }
            }
        }
    }

    /// 後方互換用：引数なしで呼ばれる旧 prefetchThumbnails の代替
    func prefetchThumbnails(for items: [VideoItem]) {
        fetchThumbnails(for: items, priority: .low)
    }

    // MARK: - Selection

    func toggle(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    func selectAll() {
        selectedIDs = Set(videos.map { $0.id })
    }

    func deselectAll() {
        selectedIDs.removeAll()
    }

    func isSelected(_ id: String) -> Bool {
        selectedIDs.contains(id)
    }
}

// MARK: - Content View

struct ContentView: View {
    @StateObject private var viewModel = VideoLibraryViewModel()

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()

                switch viewModel.authorizationStatus {
                case .authorized, .limited:
                    videoListView
                case .denied, .restricted:
                    deniedView
                default:
                    requestAccessView
                }
            }
            .navigationTitle(String(localized: "title"))
            .onAppear {
                viewModel.checkCurrentStatus()
            }
            .toolbar {
                if viewModel.authorizationStatus == .authorized || viewModel.authorizationStatus == .limited {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button(String(localized: "select_all")) { viewModel.selectAll() }
                            Button(String(localized: "deselect_all")) { viewModel.deselectAll() }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Video List

    private var videoListView: some View {
        VStack(spacing: 0) {
            if viewModel.isLoading {
                Spacer()
                ProgressView(String(localized: "loading"))
                    .font(.headline)
                Spacer()
            } else if viewModel.videos.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text(String(localized: "no_videos"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                // Video Grid
                ScrollView {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 2),
                            GridItem(.flexible(), spacing: 2),
                            GridItem(.flexible(), spacing: 2)
                        ],
                        spacing: 2
                    ) {
                        ForEach(viewModel.videos) { video in
                            VideoThumbnailCell(
                                video: video,
                                thumbnail: viewModel.thumbnails[video.id],
                                isSelected: viewModel.isSelected(video.id)
                            )
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    viewModel.toggle(video.id)
                                }
                            }
                        }
                    }
                    .padding(.bottom, viewModel.selectedCount > 0 ? 100 : 0)
                }

                // Bottom Summary Bar
                if viewModel.selectedCount > 0 {
                    summaryBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .animation(.spring(response: 0.3), value: viewModel.selectedCount)
    }

    // MARK: - Summary Bar

    private var summaryBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: String(localized: "number_of_videos_format"),  viewModel.selectedCount))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(viewModel.formattedTotalDuration)
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                Spacer()
                Image(systemName: "clock.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.blue)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Request Access View

    private var requestAccessView: some View {
        VStack(spacing: 20) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 60))
                .foregroundStyle(.blue)
            Text(String(localized: "access_to_photo"))
                .font(.title2.bold())
            Text(String(localized: "need_access_photo"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                viewModel.requestAccess()
            } label: {
                Text(String(localized: "continue_button"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .padding(.horizontal, 40)
        }
        .padding()
    }

    // MARK: - Denied View

    private var deniedView: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield")
                .font(.system(size: 60))
                .foregroundStyle(.orange)
            Text(String(localized: "access_denied"))
                .font(.title2.bold())
            Text(String(localized: "please_allow_photo"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text(String(localized: "open_settings"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(.orange)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .padding(.horizontal, 40)
        }
        .padding()
    }
}

// MARK: - Video Thumbnail Cell

struct VideoThumbnailCell: View {
    /// セル外周からこのピクセル幅の帯領域はタップを無視する
    private let tapInset: CGFloat = 6

    let video: VideoItem
    let thumbnail: UIImage?
    let isSelected: Bool

    var body: some View {
        GeometryReader { geo in
            let size = geo.size

            ZStack {
                // サムネイル or プレースホルダー
                if let thumbnail = thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color(.systemGray5))
                }

                // 選択時オーバーレイ
                if isSelected {
                    Rectangle()
                        .fill(.blue.opacity(0.3))
                }

                // 右下：再生時間バッジ
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(video.formattedDuration)
                            .font(.caption2.monospacedDigit().bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .padding(5)
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            // タップ有効領域をセル内側に縮小し、外周 tapInset px 分は反応しない
            .contentShape(
                Rectangle().inset(by: tapInset)
            )
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(Rectangle())
        .overlay(
            Rectangle()
                .stroke(isSelected ? .blue : .clear, lineWidth: 3)
        )
    }
}

// MARK: - Helper

func formatTime(_ seconds: TimeInterval) -> String {
    let hours = Int(seconds) / 3600
    let minutes = (Int(seconds) % 3600) / 60
    let secs = Int(seconds) % 60

    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    } else {
        return String(format: "%d:%02d", minutes, secs)
    }
}

// MARK: - Preview

#Preview {
    ContentView()
}
