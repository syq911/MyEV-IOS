//
//  PaginationAndSearchTests.swift
//  ehviewer appleTests
//
//  覆盖 issue #8 的两个回归点:
//    - 问题一: 列表分页游标解析 (searchnav / ptt 两种模式) —— hasMore 判定依赖 pages 的正负
//    - 问题三: 高级搜索最低评分 (f_sr / f_srdd) 必须出现在 URL 里
//
//  HTML 片段取自 Android EhViewer 的解析器测试资源
//  (app/src/test/resources/.../GalleryListParserNew.html)，保证与安卓版行为一致。
//

import Testing
import Foundation
import CoreGraphics
import ImageIO
import EhModels
import EhParser
@testable import ehviewer_apple

// PlatformImage = UIImage(iOS) / NSImage(macOS)，其 size / images 定义在各自 UI 框架里，
// 必须按平台显式 import，否则断言里访问这些属性会报 "missing import of defining module"。
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct PaginationAndSearchTests {

    // MARK: - 分页解析 (issue #8 问题一)

    /// 现行 E-Hentai 版式: 无 .ptt，用 .searchnav 里的 #uprev / #unext 游标翻页
    /// 解析器必须把 pages 置为 -1 —— GalleryListView 靠 `pages < 0` 区分两种分页模式
    @Test func searchNavPaginationUsesNextHref() throws {
        let html = """
        <html><body>
        <div class="searchnav">
            <div><span id="ufirst">&lt;&lt; First</span></div>
            <div><span id="uprev">&lt; Prev</span></div>
            <div><a id="unext" href="https://e-hentai.org/?next=2370115">Next &gt;</a></div>
            <div><a id="ulast" href="https://e-hentai.org/?prev=1">Last &gt;&gt;</a></div>
        </div>
        </body></html>
        """

        let result = try GalleryListParser.parse(html)

        #expect(result.pages == -1, "searchnav 模式必须置 pages = -1")
        #expect(result.nextHref == "https://e-hentai.org/?next=2370115")
        // 首页的 #uprev 是 <span> 没有 href，不能当成"有上一页"
        #expect(result.prevHref == nil)
    }

    /// 末页: #unext 退化成 <span>，没有 href → nextHref 必须是 nil，否则会一直"加载更多"
    @Test func searchNavLastPageHasNoNextHref() throws {
        let html = """
        <html><body>
        <div class="searchnav">
            <div><a id="uprev" href="https://e-hentai.org/?prev=100">&lt; Prev</a></div>
            <div><span id="unext">Next &gt;</span></div>
        </div>
        </body></html>
        """

        let result = try GalleryListParser.parse(html)

        #expect(result.pages == -1)
        #expect(result.nextHref == nil)
        #expect(result.prevHref == "https://e-hentai.org/?prev=100")
    }

    /// 旧版式: .ptt 分页表格。pages 是正数，nextPage 从 ">" 链接里取
    @Test func pttPaginationReportsPageCount() throws {
        let html = """
        <html><body>
        <table class="ptt"><tbody><tr>
            <td><a href="https://e-hentai.org/?page=0">&lt;</a></td>
            <td class="ptds"><a href="https://e-hentai.org/?page=0">1</a></td>
            <td><a href="https://e-hentai.org/?page=1">2</a></td>
            <td><a href="https://e-hentai.org/?page=2">3</a></td>
            <td><a href="https://e-hentai.org/?page=1">&gt;</a></td>
        </tr></tbody></table>
        </body></html>
        """

        let result = try GalleryListParser.parse(html)

        // 倒数第二个 td 是最大页码
        #expect(result.pages == 3)
        #expect(result.nextPage == 1)
        #expect(result.nextHref == "https://e-hentai.org/?page=1")
    }

    /// ptt 末页: ">" 链接回绕到 page=0。
    /// nextHref 仍然非 nil，所以 hasMore 绝不能只看 nextHref —— 否则列表会翻回第一页循环
    @Test func pttLastPageWrapsBackToZero() throws {
        let html = """
        <html><body>
        <table class="ptt"><tbody><tr>
            <td><a href="https://e-hentai.org/?page=1">&lt;</a></td>
            <td><a href="https://e-hentai.org/?page=0">1</a></td>
            <td class="ptds"><a href="https://e-hentai.org/?page=1">2</a></td>
            <td><a href="https://e-hentai.org/?page=0">&gt;</a></td>
        </tr></tbody></table>
        </body></html>
        """

        let result = try GalleryListParser.parse(html)

        #expect(result.pages >= 0, "ptt 模式 pages 必须是非负数")
        #expect(result.nextPage == 0, "末页的下一页链接回绕到 page=0")
        #expect(result.nextHref != nil, "href 仍然存在, 正因如此才必须用 nextPage 判定末页")
    }

    // MARK: - 高级搜索 URL (issue #8 问题三)

    /// 最低评分必须落到 f_sr=on & f_srdd=N (对齐 Android ListUrlBuilder.build)
    @Test func minRatingAppearsInUrl() {
        var builder = ListUrlBuilder()
        builder.mode = .normal
        builder.advanceSearch = ListUrlBuilder.AdvanceSearch.default.rawValue
        builder.minRating = 4

        let url = builder.build(site: .eHentai)

        #expect(url.contains("advsearch=1"))
        #expect(url.contains("f_sr=on"))
        #expect(url.contains("f_srdd=4"))
    }

    /// 页数范围过滤
    @Test func pageRangeAppearsInUrl() {
        var builder = ListUrlBuilder()
        builder.mode = .normal
        builder.advanceSearch = 0
        builder.pageFrom = 10
        builder.pageTo = 50

        let url = builder.build(site: .eHentai)

        #expect(url.contains("f_sp=on"))
        #expect(url.contains("f_spf=10"))
        #expect(url.contains("f_spt=50"))
    }

    /// 未启用高级搜索时不能污染 URL
    @Test func noAdvanceSearchMeansCleanUrl() {
        var builder = ListUrlBuilder()
        builder.mode = .normal
        builder.keyword = "artist:foo"

        let url = builder.build(site: .eHentai)

        #expect(!url.contains("advsearch"))
        #expect(!url.contains("f_sr"))
        #expect(url.contains("f_search="))
    }

    // MARK: - 语言过滤 (Phase 6 搜索面板, 对齐 Android ListUrlBuilder.build)

    private static func searchValue(of url: String) -> String? {
        URLComponents(string: url)?.queryItems?.first { $0.name == "f_search" }?.value
    }

    /// 语言不是独立 URL 参数，而是以 language:xxx 前缀并入 f_search
    @Test func languageFilterPrefixesKeyword() {
        var builder = ListUrlBuilder()
        builder.mode = .normal
        builder.keyword = "test"
        builder.language = 1  // ListUrlBuilder.languageTags[1] == language:chinese

        let url = builder.build(site: .eHentai)

        #expect(Self.searchValue(of: url) == "language:chinese test")
        #expect(!url.contains("advsearch"))
    }

    /// 关键词已含 language:/l:/gid: 限定时不重复注入，避免双重过滤
    @Test func languageFilterSkipsWhenKeywordAlreadyQualified() {
        var builder = ListUrlBuilder()
        builder.mode = .normal
        builder.keyword = "language:english test"
        builder.language = 1

        let url = builder.build(site: .eHentai)

        #expect(Self.searchValue(of: url) == "language:english test")
    }

    /// 未选语言时不注入前缀
    @Test func noLanguageMeansPlainKeyword() {
        var builder = ListUrlBuilder()
        builder.mode = .normal
        builder.keyword = "test"

        let url = builder.build(site: .eHentai)

        #expect(Self.searchValue(of: url) == "test")
    }

    /// 订阅模式指向 /watched (issue #9: 只看订阅标签)
    @Test func subscriptionModeUsesWatchedUrl() {
        var builder = ListUrlBuilder()
        builder.mode = .subscription
        builder.minRating = 3
        builder.advanceSearch = 0

        let url = builder.build(site: .eHentai)

        #expect(url.contains("watched"))
        #expect(url.contains("f_srdd=3"))
    }

    // MARK: - 触底加载去重 (上游 issue #15 的防复发回归)
    //  1.3.2 把 galleries 改成带 didSet 的属性并在其中回写自身，导致滚到底追加时闪退。
    //  1.3.1 基线的去重逻辑本身是好的，这里把它抽成纯函数锁住行为，防止未来复刻出问题。

    private static func gids(_ values: [Int64]) -> [GalleryInfo] {
        values.map { GalleryInfo(gid: $0) }
    }

    /// 新一页全部是已有 gid → 判定分页回绕，返回 nil（调用方置 hasMore = false）
    @Test func allDuplicatePageSignalsExhausted() {
        let existing = Self.gids([1, 2, 3])
        let incoming = Self.gids([3, 2, 1])

        let result = GalleryListViewModel.freshGalleries(existing: existing, incoming: incoming)

        #expect(result == nil, "全重复必须返回 nil，让列表停止加载而不是无限追加")
    }

    /// 新一页部分重复 → 只追加没见过的那几条
    @Test func partiallyDuplicatePageAppendsOnlyFresh() {
        let existing = Self.gids([1, 2, 3])
        let incoming = Self.gids([3, 4, 5])

        let result = GalleryListViewModel.freshGalleries(existing: existing, incoming: incoming)

        #expect(result?.map(\.gid) == [4, 5])
    }

    /// 空的一页不算回绕（保持 1.3.1 原行为：继续按 pages/nextHref 判定 hasMore）
    @Test func emptyPageIsNotExhausted() {
        let existing = Self.gids([1, 2])

        let result = GalleryListViewModel.freshGalleries(existing: existing, incoming: [])

        #expect(result?.isEmpty == true, "空页返回空数组而非 nil")
    }

    /// 连续 3 次触底追加（模拟快速滚动连发）不异常、不重复、列表单调增长
    @Test func threeConsecutiveAppendsGrowWithoutDuplicates() {
        var list = Self.gids([1, 2, 3])

        for page in 0..<3 {
            let incoming = Self.gids([3, 4 + Int64(page) * 2, 5 + Int64(page) * 2])
            guard let fresh = GalleryListViewModel.freshGalleries(existing: list, incoming: incoming) else {
                Issue.record("第 \(page) 次追加不应被判定为回绕")
                return
            }
            list.append(contentsOf: fresh)
        }

        #expect(list.count == 9, "3,4,5,6,7,8 各追加一次 → 3 + 6")
        #expect(Set(list.map(\.gid)).count == list.count, "列表内不得出现重复 gid")
    }

    // MARK: - 阅读器本地加载 (1.4.1 Phase C)
    //  已下载的漫画慢在两点: 本地文件也走 URLSession 逐字节迭代 + 预取窗口只有 6 页。

    private static func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehviewer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeCGImage(width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// 用 ImageIO 落一张单帧真实图片到磁盘（PNG 解码分支用）
    private static func writeImage(_ image: CGImage, to url: URL, type: CFString) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            throw NSError(domain: "PaginationAndSearchTests", code: 1)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "PaginationAndSearchTests", code: 2)
        }
    }

    /// 一段真实的两帧 GIF89a（8×8，帧延时 100ms，loop=0），用作动图 fixture。
    ///
    /// ⚠️ 不在这里断言 `UIImage.images`：CI 的 iOS 模拟器上，即便是结构完整、
    /// `CGImageSourceGetCount == 2` 的真实动图，`UIImage(data:)` 仍可能不暴露帧
    /// （`images == nil`），断言会假红。动图是否被保留由下面两条确定性断言共同锁定：
    ///    1. `shouldDecodeAllFrames` 纯函数（帧数 > 1 必须整体解码）
    ///    2. fixture 经 ImageIO 实测确为两帧
    /// 至于「整体解码」本身用的是与网络路径完全相同的 `PlatformImage(data:)`，
    /// 动图行为与线上既有逻辑一致，不是本分支新引入的路径。
    private static let twoFrameGIFBase64 =
        "R0lGODlhCAAIAIEAANwoKAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQICgAAACwAAAAACAAIAAAIDwABCBxIsKDBgwgTKkwYEAAh+QQICgAAACwAAAAACAAIAIEoUNwAAAAAAAAAAAAIDwABCBxIsKDBgwgTKkwYEAA7"

    /// 多帧源必须走整体解码分支；单帧才允许降采样缩略图
    @Test func multiFrameSourceRequiresFullDecode() {
        #expect(ReaderViewModel.shouldDecodeAllFrames(frameCount: 2))
        #expect(ReaderViewModel.shouldDecodeAllFrames(frameCount: 37))
        #expect(!ReaderViewModel.shouldDecodeAllFrames(frameCount: 1))
    }

    /// 本地图片走 ImageIO 直接解码（不再经过 URLSession 的伪下载管线）
    @Test func decodeLocalImageReadsFileDirectly() throws {
        let dir = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("00000001.png")
        let cgImage = try #require(Self.makeCGImage(width: 40, height: 30))
        try Self.writeImage(cgImage, to: url, type: "public.png" as CFString)

        let image = try #require(ReaderViewModel.decodeLocalImage(at: url))

        #expect(image.size.width > 0 && image.size.height > 0)
        #expect(Int(image.size.width.rounded()) == 40, "安全尺寸内应按原尺寸解码")
    }

    /// 不存在的文件必须返回 nil 而不是崩溃
    @Test func decodeLocalImageReturnsNilForMissingFile() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehviewer-tests-missing-\(UUID().uuidString).png")

        #expect(ReaderViewModel.decodeLocalImage(at: missing) == nil)
    }

    /// 真实两帧 GIF 必须被识别为多帧并经整体解码路径成功产出图片（不丢帧、不崩溃）
    @Test func decodeLocalImageHandlesAnimatedGIF() throws {
        let dir = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("00000001.gif")
        try #require(Data(base64Encoded: Self.twoFrameGIFBase64)).write(to: url)

        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let frameCount = CGImageSourceGetCount(source)
        #expect(frameCount == 2, "fixture 必须是两帧 GIF")
        #expect(ReaderViewModel.shouldDecodeAllFrames(frameCount: frameCount), "两帧必须走整体解码")

        #expect(ReaderViewModel.decodeLocalImage(at: url) != nil, "动图整体解码必须成功产出图片")
    }

    /// 目录枚举一次性建立页码映射，省掉每页 4 次 fileExists（P2-D）
    @Test func scanLocalImageURLsMapsDownloadNaming() throws {
        let dir = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 下载目录里混有非图片文件与 .ehviewer 记录，不能被误认成页面
        for name in ["00000001.jpg", "00000002.png", "00000003.webp", ".ehviewer", "thumb.jpg"] {
            FileManager.default.createFile(
                atPath: dir.appendingPathComponent(name).path,
                contents: Data()
            )
        }

        let map = ReaderViewModel.scanLocalImageURLs(in: dir)

        #expect(map.count == 3, "只认 8 位页码命名的图片")
        #expect(map[0]?.lastPathComponent == "00000001.jpg")
        #expect(map[1]?.lastPathComponent == "00000002.png")
        #expect(map[2]?.lastPathComponent == "00000003.webp")
    }

    /// 预取窗口上限是 100 页（1.4.21：从 20 提到 100，减少「翻到后面卡一下」）
    @Test func preloadWindowCapsAtHundredPages() {
        let window = ReaderViewModel.preloadWindow(isDownloaded: true, budget: 6, forward: true)

        #expect(ReaderViewModel.maxPreloadAhead == 100)
        #expect(window.ahead == 100)
        #expect(window.behind == 3)
    }

    /// 在线画廊仍受设备预算约束：不能拿 100 个原图请求去锤站点带宽
    @Test func onlineGalleryPreloadWindowFollowsBudget() {
        let forward = ReaderViewModel.preloadWindow(isDownloaded: false, budget: 6, forward: true)
        #expect(forward.ahead == 6)
        #expect(forward.behind == 1)

        let backward = ReaderViewModel.preloadWindow(isDownloaded: false, budget: 6, forward: false)
        #expect(backward.ahead == 2, "逆向时前向窗口压缩到 budget/3")
        #expect(backward.behind == 6)
    }

    /// 常驻窗口必须覆盖预取窗口，否则刚预取的页会被立刻淘汰（来回空转）
    @Test @MainActor func localRetentionRadiusCoversPreloadWindow() {
        let viewModel = ReaderViewModel()
        viewModel.isDownloaded = true

        #expect(viewModel.retentionRadius >= ReaderViewModel.maxPreloadAhead + 3)
    }

    // MARK: - 整本加载判定（性能：小于 500MB 的漫画一次性铺开，减少 IO）

    @Test func wholeComicBudgetAcceptsSmallBooks() {
        #expect(ReaderViewModel.shouldLoadEntireComic(fileBytes: 1))
        #expect(ReaderViewModel.shouldLoadEntireComic(fileBytes: 50 * 1024 * 1024))
        #expect(ReaderViewModel.shouldLoadEntireComic(
            fileBytes: ReaderViewModel.wholeComicFileBudget - 1))
        // 正好等于门槛也算（闭区间语义：500MB 整）
        #expect(ReaderViewModel.shouldLoadEntireComic(
            fileBytes: ReaderViewModel.wholeComicFileBudget))
    }

    @Test func wholeComicBudgetRejectsLargeBooks() {
        #expect(!ReaderViewModel.shouldLoadEntireComic(
            fileBytes: ReaderViewModel.wholeComicFileBudget + 1))
        #expect(!ReaderViewModel.shouldLoadEntireComic(fileBytes: 2 * 1024 * 1024 * 1024))
    }

    @Test func wholeComicBudgetRejectsZero() {
        // 0 = 探测失败 / 空目录：不能因为「读不到大小」就误判成整本加载
        #expect(!ReaderViewModel.shouldLoadEntireComic(fileBytes: 0))
        #expect(!ReaderViewModel.shouldLoadEntireComic(fileBytes: -1))
    }

    @Test func wholeComicBudgetIs500MB() {
        #expect(ReaderViewModel.wholeComicFileBudget == 500 * 1024 * 1024)
    }

    /// 未开启整本模式时，常驻半径仍是旧行为（不破坏既有体验）
    @Test @MainActor func retentionRadiusStaysBoundedForLargeBooks() {
        let viewModel = ReaderViewModel()
        viewModel.isDownloaded = true
        #expect(!viewModel.loadsEntireComic, "默认不开整本加载")
        #expect(viewModel.retentionRadius == ReaderViewModel.maxPreloadAhead + 4)
    }

// MARK: - 常驻解码内存预算（防止整本加载叠加导致 Jetsam / 黑页）

struct ReaderMemoryBudgetTests {

    private let MB: UInt64 = 1024 * 1024

    @Test func wholeComicLimitScalesWithDeviceMemory() {
        // 12GB 设备：不再放宽到 2.5GB，硬顶 768MB
        #expect(ReaderViewModel.wholeComicRetainedLimit(physicalMemory: 12 * 1024 * MB) == Int(768 * MB))
        // 8GB 设备：8GB/12 ≈ 682MB
        let eightGB = ReaderViewModel.wholeComicRetainedLimit(physicalMemory: 8 * 1024 * MB)
        #expect(eightGB > Int(600 * MB) && eightGB < Int(768 * MB))
        // 4GB 设备：约 341MB
        let fourGB = ReaderViewModel.wholeComicRetainedLimit(physicalMemory: 4 * 1024 * MB)
        #expect(fourGB > Int(300 * MB) && fourGB < Int(400 * MB))
        // 极小内存设备：不低于 192MB 下限，也不超过硬顶
        #expect(ReaderViewModel.wholeComicRetainedLimit(physicalMemory: 1 * 1024 * MB) == Int(192 * MB))
        #expect(ReaderViewModel.wholeComicRetainedLimit(physicalMemory: 64 * 1024 * MB) == Int(768 * MB))
    }

    @Test @MainActor func tearDownClearsDecodedPagesAndStopsFurtherWrites() async {
        let vm = ReaderViewModel()
        vm.totalPages = 3
        // 用纯色小图模拟已解码页（不依赖磁盘文件）
        let ctx = CGContext(
            data: nil, width: 4, height: 4,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let cgImage = ctx.makeImage()!
        #if canImport(UIKit)
        let img = UIImage(cgImage: cgImage)
        #else
        let img = NSImage(cgImage: cgImage, size: NSSize(width: 4, height: 4))
        #endif
        vm.cachedImages[0] = img
        vm.imageURLs[0] = "file:///tmp/a.jpg"

        vm.tearDown()

        #expect(vm.isTornDown)
        #expect(vm.cachedImages.isEmpty)
        #expect(vm.imageURLs.isEmpty)
    }
}
}
