//
//  ReaderViewModel.swift
//  ehviewer apple
//
//  阅读器 ViewModel — 管理页面加载、双页逻辑、预加载策略、内存优化
//  从 ImageReaderView.swift 分离，对齐 Android GalleryActivity ViewModel
//

import SwiftUI
import EhModels
import EhSpider
import EhSettings
import EhDownload
import EhAPI
import CoreImage

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import ImageIO

// MARK: - Reading Direction

enum ReadingDirection: Int, CaseIterable {
    case leftToRight = 0
    case rightToLeft = 1
    case topToBottom = 2

    var label: String {
        switch self {
        case .leftToRight: return "从左到右"
        case .rightToLeft: return "从右到左"
        case .topToBottom: return "从上到下"
        }
    }

    var icon: String {
        switch self {
        case .leftToRight: return "arrow.right"
        case .rightToLeft: return "arrow.left"
        case .topToBottom: return "arrow.down"
        }
    }
}

// MARK: - Scale Mode

enum ScaleMode: Int, CaseIterable {
    case origin = 0
    case fitWidth = 1
    case fitHeight = 2
    case fit = 3
    case fixed = 4

    var label: String {
        switch self {
        case .origin: return "原始大小"
        case .fitWidth: return "适应宽度"
        case .fitHeight: return "适应高度"
        case .fit: return "适应屏幕"
        case .fixed: return "固定缩放"
        }
    }
}

// MARK: - Start Position

enum StartPosition: Int, CaseIterable {
    case topLeft = 0
    case topRight = 1
    case bottomLeft = 2
    case bottomRight = 3
    case center = 4

    var label: String {
        switch self {
        case .topLeft: return "左上"
        case .topRight: return "右上"
        case .bottomLeft: return "左下"
        case .bottomRight: return "右下"
        case .center: return "居中"
        }
    }
}

// MARK: - Page Spread (双页模式数据模型)

/// 一个"展页"— 单页或双页并排
struct PageSpread: Identifiable, Equatable {
    let id: Int
    let primaryPage: Int
    let secondaryPage: Int?

    var pages: [Int] {
        if let s = secondaryPage { return [primaryPage, s] } else { return [primaryPage] }
    }

    var isSingle: Bool { secondaryPage == nil }
}

// MARK: - ReaderViewModel

@MainActor
@Observable
class ReaderViewModel {

    // MARK: - Page State

    var currentPage: Int = 0
    var totalPages: Int = 0
    var gid: Int64 = 0
    var token: String = ""
    var isDownloaded: Bool = false
    /// Perf P0-1: scrollPosition 绑定用 Optional Int (ScrollView 要求 Binding<Int?>)
    var lazyCurrentPage: Int? = 0
    /// Perf P0-2: 垂直滚动模式页码追踪 (scrollPosition 绑定)
    var verticalScrollPage: Int? = 0

    // MARK: - Double Page

    /// 是否启用双页模式 (screenWidth > 600pt)
    var isDoublePageEnabled: Bool = false
    /// 页面展页列表 (单页模式下每个 spread 只有一页)
    var spreads: [PageSpread] = []
    /// 当前展页索引 (Perf P0-1: Optional for scrollPosition binding)
    var currentSpreadIndex: Int? = 0

    // MARK: - Image Loading

    var imageURLs: [Int: String] = [:]
    /// 已解码的图片 (Observable 层，触发 SwiftUI 刷新)
    var cachedImages: [Int: PlatformImage] = [:]
    /// 收到系统内存警告后进入「省内存模式」：缩小预取窗口与常驻预算
    @ObservationIgnored private(set) var memoryPressureMode = false
    /// 阅读器退出后置位 —— 所有在途任务看到它就尽快结束，不再往缓存里写图
    @ObservationIgnored private(set) var isTornDown = false
    var errorPages: Set<Int> = []
    var errorMessages: [Int: String] = [:]
    var retryingPages: [Int: Int] = [:]
    var downloadProgress: [Int: Double] = [:]
    var retryGeneration: [Int: Int] = [:]

    // MARK: - Visual

    // dominantColors 已移除 — 节省 OLED 电量，使用纯黑背景

    // MARK: - Private (不驱动 UI，无需触发 SwiftUI 刷新)

    /// Perf: 以下属性仅用于内部状态管理，不被任何 View 读取，
    /// 标记 @ObservationIgnored 避免写入时触发冗余 body 重绘
    @ObservationIgnored private var pTokens: [Int: String] = [:]
    @ObservationIgnored private var showKeys: [Int: String] = [:]
    /// 每页最近一次页面返回的 nl key — 用于跳过挂掉的 H@H 节点 (对齐 Android skipHathKey)
    @ObservationIgnored private var skipHathKeys: [Int: String] = [:]
    /// 已经用过的 nl key — 服务器重复返回同一个 key 说明没有别的节点了，不再重试
    @ObservationIgnored private var usedSkipHathKeys: [Int: Set<String>] = [:]
    @ObservationIgnored private var loadingPages: Set<Int> = []
    @ObservationIgnored private var downloadingImages: Set<Int> = []
    /// 后台预加载任务 —— 翻页时取消上一轮，避免快速翻页堆积并发请求
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
    /// 上一次预加载的锚点页 —— 用来推断翻页方向
    @ObservationIgnored private var lastPreloadAnchor: Int?
    @ObservationIgnored private var downloadDir: URL?
    /// 页码 → 本地文件 URL 的映射 —— 已下载画廊一次性枚举建立 (1.4.1 计划 P2-D)
    /// 省掉每页最多 4 次 fileExists 的 stat 开销；miss 时仍回退 SpiderInfoFile 逐扩展名探测
    @ObservationIgnored private var localFileURLs: [Int: URL] = [:]

    /// NSCache composite key: "gid:pageIndex" — 防止切换画廊时命中旧画廊的图片缓存
    private func cacheKey(for page: Int) -> NSString {
        "\(gid):\(page)" as NSString
    }

    /// 最大解码像素尺寸 (屏幕长边 × 3 倍，限制超大图解码内存)
    /// 15000×20000 的长条漫会被降采样到合理尺寸，避免 OOM
    /// 使用固定保守值避免在非主线程访问 UIApplication (MainActor-isolated)
    /// CGFloat 是 Sendable 的，nonisolated let 可安全跨隔离域访问
    nonisolated private static let maxDecodePixelSize: CGFloat = {
        #if os(iOS)
        // iPhone Pro Max @3x ≈ 2868px (当前最大 iPhone 屏幕像素)
        let screenMax: CGFloat = 2868
        #else
        // Mac Retina 5K 显示器
        let screenMax: CGFloat = 5120
        #endif
        return max(screenMax * 3, 4096) // 至少 4096px，最大约 3× 屏幕
    }()

    /// NSCache 后端: 根据设备物理内存动态调整
    /// 审计修复 M-1: iPhone SE (3GB) → 80MB; iPhone 15 Pro (6GB) → 200MB; Mac → 400MB
    /// cost 使用解码后像素字节数而非压缩数据大小
    private static let imageCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        let physicalMemory = ProcessInfo.processInfo.physicalMemory // bytes
        let memoryGB = Double(physicalMemory) / (1024 * 1024 * 1024)
        
        let cacheLimitMB: Int
        if memoryGB < 4 {
            cacheLimitMB = 60   // iPhone SE, 低端设备
        } else if memoryGB < 6 {
            cacheLimitMB = 100  // iPhone 15 等中端
        } else if memoryGB < 8 {
            cacheLimitMB = 160  // iPhone 15 Pro, iPad
        } else {
            cacheLimitMB = 240  // Mac, 高端 iPad
        }
        
        cache.totalCostLimit = cacheLimitMB * 1024 * 1024
        cache.countLimit = min(32, cacheLimitMB / 5) // 每张约 5MB 估算
        return cache
    }()

    /// 预取窗口上限：当前页往后最多备 100 页。
    ///
    /// 从 20 提到 100 是产品决定：现代手机内存足够，而漫画阅读的痛点是
    /// 「翻到后面卡一下」——提前铺满比按需加载更接近「随便翻都不卡」。
    ///
    /// 两个前提保证它不会把内存撑爆：
    /// 1. 解码走 ImageIO 降采样（见 `downsampledImage`），长条漫也不会按原尺寸常驻；
    /// 2. `retainedCostLimit` 仍是硬上限，真到阈值会从最远的页开始淘汰。
    ///    也就是说「尽量铺 100 页，内存吃紧时自动收窄」，不是无条件保留。
    ///
    /// 在线画廊不套用这个窗口：预取走的是网络原图，一次会话往后 100 张会触发
    /// 站点带宽限制，代价远大于「翻页慢一拍」。在线仍按设备预算推进（见 `preloadWindow`）。
    ///
    /// nonisolated: 常量，单元测试需在非 MainActor 上下文读取。
    nonisolated static let maxPreloadAhead = 100

    /// cachedImages 这层的常驻解码字节上限 —— NSCache 的 costLimit 只能约束缓存自身，
    /// 管不住 Observable 字典持有的引用。长条漫单页降采样后仍可达 40MB，
    /// 20 页窗口叠起来足以触发 Jetsam (1.4.1 计划 P2-C)。
    nonisolated private static let defaultRetainedCostLimit = 350 * 1024 * 1024

    /// 「整本加载」的文件体积门槛：本地漫画文件总量 ≤ 500MB 时，一次性把整本铺进内存。
    /// 用户诉求原文：「小于 500MB 的直接整个加载进来，减少 IO 操作，内存很多」。
    nonisolated static let wholeComicFileBudget = 500 * 1024 * 1024

    /// 是否处于「整本加载」模式。
    ///
    /// 这不是无条件铺满：真正的约束是 `retainedCostLimit`（解码后字节），
    /// 文件小 ≠ 解码后也小（JPEG 解码后可能是文件的十几倍）。
    /// 所以两个条件同时成立才铺：文件 ≤ 500MB 且解码字节没到上限。
    private(set) var loadsEntireComic = false

    /// 本地页文件总量（探测时超过门槛就提前停在门槛之上，不必精确）
    private(set) var totalLocalFileBytes = 0

    /// 整本加载模式的解码字节上限。
    ///
    /// 旧实现用 `物理内存/4`（12GB 设备上高达 2.5GB），这有两个致命问题：
    /// 1. 加上 SwiftUI/UIKit 的渲染纹理、ImageIO 临时缓冲，整机内存很快触顶，
    ///    系统在高压下让纹理/解码失败 —— 表现就是已下载的页「闪一下然后变黑」；
    /// 2. 一旦旧的阅读器没被及时销毁，多本漫画叠加直接把进程撑到 Jetsam 闪退。
    /// 因此整本模式只按物理内存的 1/12 放宽，并设 192MB ~ 768MB 的硬上下限。
    nonisolated static func wholeComicRetainedLimit(physicalMemory: UInt64) -> Int {
        let floor = 192 * 1024 * 1024
        let ceil = 768 * 1024 * 1024
        return min(max(Int(physicalMemory / 12), floor), ceil)
    }

    /// 常驻解码字节上限：整本模式按物理内存适度放宽，但始终有硬上限。
    private var retainedCostLimit: Int {
        let base: Int
        if loadsEntireComic {
            base = Self.wholeComicRetainedLimit(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        } else {
            base = Self.defaultRetainedCostLimit
        }
        // 系统已经告过内存警告：收紧常驻，优先保证当前页能正常渲染
        if memoryPressureMode {
            return min(base, 160 * 1024 * 1024)
        }
        return base
    }

    /// 当前常驻解码字节（用于判断「还塞不塞得下」）
    private var retainedDecodedBytes: Int {
        var total = 0
        for image in cachedImages.values {
            total += Self.decodedCost(of: image)
        }
        return total
    }

    /// 带并发闸门的本地解码（最多 2 路同时解码，避免 8 路预取同时分配巨量像素内存）
    nonisolated private static func decodeLocalImageGated(at fileURL: URL) async -> PlatformImage? {
        await ConcurrencyGate.readerDecode.acquire()
        let image = await Task.detached(priority: .userInitiated) {
            Self.decodeLocalImage(at: fileURL)
        }.value
        await ConcurrencyGate.readerDecode.release()
        return image
    }

    /// 带并发闸门的 Data 解码
    nonisolated private static func decodeDownsampledImageGated(data: Data) async -> PlatformImage? {
        await ConcurrencyGate.readerDecode.acquire()
        let image = await Task.detached(priority: .userInitiated) {
            Self.downsampledImage(data: data)
        }.value
        await ConcurrencyGate.readerDecode.release()
        return image
    }

    /// 降采样解码: 用 ImageIO 在解码阶段限制像素尺寸，而非先全量解码再缩放
    /// 一张 15000×20000 JPEG 全量解码 = 1.2GB; 降采样到 4096px 宽 ≈ 40MB
    /// 对于 GIF 动画: 直接使用 PlatformImage(data:) 保留所有帧，不做降采样
    nonisolated private static func downsampledImage(data: Data) -> PlatformImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false  // 不缓存原始数据
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return nil }

        // GIF 动画检测: 多帧图片直接解码，保留动画帧
        // CGImageSourceCreateThumbnailAtIndex 只提取第一帧, 会丢失动画
        let frameCount = CGImageSourceGetCount(source)
        if frameCount > 1 {
            return PlatformImage(data: data)
        }

        // 获取原图尺寸
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat else {
            // 无法读取尺寸，退回普通解码但仍有 NSCache 保护
            return PlatformImage(data: data)
        }

        let maxDimension = max(pixelWidth, pixelHeight)

        // 如果图片在安全范围内，直接解码
        if maxDimension <= maxDecodePixelSize {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
                return PlatformImage(data: data)
            }
            #if os(iOS)
            return UIImage(cgImage: cgImage)
            #else
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            #endif
        }

        // 超大图: 降采样到 maxDecodePixelSize
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDecodePixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        #if os(iOS)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    /// 是否必须整体解码（保留全部帧）。抽成纯函数只为让回归测试锁住这个判断 ——
    /// 一旦误改成始终走缩略图分支，动图会被静默降级成第一帧。
    nonisolated static func shouldDecodeAllFrames(frameCount: Int) -> Bool {
        frameCount > 1
    }

    /// 本地图片解码 —— 直接从文件映射读取，不经过 URLSession / Data 中转
    ///
    /// 1.4.1 计划 P2-A: 与 `downsampledImage(data:)` 的关键区别是不把整个文件读进内存
    /// （`CGImageSourceCreateWithURL` 走 mmap）。GIF 仍保留全部帧。
    /// 非 private 是为了让单元测试直接验证解码分支（见 PaginationAndSearchTests）。
    nonisolated static func decodeLocalImage(at fileURL: URL) -> PlatformImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options as CFDictionary) else {
            return nil
        }

        // GIF/APNG 动画: 多帧必须整体解码, 缩略图接口只取第一帧会丢动画
        // 用 PlatformImage(data:) 与网络路径 downsampledImage 保持一致
        if Self.shouldDecodeAllFrames(frameCount: CGImageSourceGetCount(source)) {
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            return PlatformImage(data: data)
        }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat else {
            return PlatformImage(contentsOfFile: fileURL.path)
        }

        // 超大图降采样, 安全范围内按原尺寸解码 (与 downsampledImage 同策略)
        let targetSize = min(max(pixelWidth, pixelHeight), maxDecodePixelSize)
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return PlatformImage(contentsOfFile: fileURL.path)
        }
        #if os(iOS)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    /// 一次性枚举下载目录, 建立「页码 → 文件 URL」映射 (1.4.1 计划 P2-D)
    /// 下载文件命名为 8 位十进制页码 + 扩展名, 如 `00000001.jpg`
    /// 非 private 是为了让单元测试直接验证命名解析。
    nonisolated static func scanLocalImageURLs(in directory: URL) -> [Int: URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var result: [Int: URL] = [:]
        for name in names {
            let nsName = name as NSString
            guard ["jpg", "png", "gif", "webp"].contains(nsName.pathExtension.lowercased()) else { continue }
            let stem = nsName.deletingPathExtension
            guard stem.count == 8, let pageNumber = Int(stem), pageNumber >= 1 else { continue }
            result[pageNumber - 1] = directory.appendingPathComponent(name)
        }
        return result
    }

    /// 计算解码后图片的实际像素内存占用 (bytes)
    nonisolated private static func decodedCost(of image: PlatformImage) -> Int {
        #if os(iOS)
        guard let cg = image.cgImage else { return 1024 * 1024 } // 1MB fallback
        return cg.bytesPerRow * cg.height
        #else
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return 1024 * 1024 }
        return rep.bytesPerRow * rep.pixelsHigh
        #endif
    }

    /// 共享 URLSession (保持 cookies)
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    private static let pTokenUrlPattern = try! NSRegularExpression(
        pattern: #"/s/([0-9a-f]+)/(\d+)-(\d+)"#
    )

    private static let pagesPattern = try! NSRegularExpression(
        pattern: #"(\d+)\s*pages?"#, options: .caseInsensitive
    )

    // MARK: - Double Page Logic

    /// 根据屏幕尺寸更新双页模式 — 仅横屏 + 宽度 > 700pt 时启用
    /// 修复: iPad 竖屏不再触发双页模式
    func updateLayout(screenWidth: CGFloat, screenHeight: CGFloat) {
        let shouldDouble = screenWidth > screenHeight && screenWidth > 700
        guard shouldDouble != isDoublePageEnabled else { return }
        isDoublePageEnabled = shouldDouble
        computeSpreads()
        syncSpreadIndex()
    }

    /// 计算 spreads 数组 — 封面(page 0)单独显示，后续两两配对
    func computeSpreads() {
        guard totalPages > 0 else { spreads = []; return }

        if !isDoublePageEnabled {
            spreads = (0..<totalPages).map {
                PageSpread(id: $0, primaryPage: $0, secondaryPage: nil)
            }
            return
        }

        var result: [PageSpread] = []
        // 封面始终独占
        result.append(PageSpread(id: 0, primaryPage: 0, secondaryPage: nil))
        var i = 1
        var spreadIdx = 1
        while i < totalPages {
            if i + 1 < totalPages {
                result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: i + 1))
                i += 2
            } else {
                result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: nil))
                i += 1
            }
            spreadIdx += 1
        }
        spreads = result
    }

    /// 根据 currentPage 同步 currentSpreadIndex
    func syncSpreadIndex() {
        currentSpreadIndex = spreadIndex(for: currentPage)
    }

    /// 查找某页所在的 spread 索引
    func spreadIndex(for page: Int) -> Int {
        spreads.firstIndex(where: { $0.pages.contains(page) }) ?? 0
    }

    /// 获取某 spread 的主页码
    func pageForSpread(_ idx: Int) -> Int {
        guard idx >= 0 && idx < spreads.count else { return 0 }
        return spreads[idx].primaryPage
    }

    // MARK: - Composite Image (双页合成)

    /// 将一个 spread 的两页合成为一张图片
    func spreadImage(at index: Int, direction: ReadingDirection) -> PlatformImage? {
        guard index >= 0 && index < spreads.count else { return nil }
        let spread = spreads[index]

        guard let primary = cachedImages[spread.primaryPage] else { return nil }
        guard let secPage = spread.secondaryPage,
              let secondary = cachedImages[secPage] else {
            return primary
        }

        // RTL: 高页码在左 (漫画翻书序)
        let (left, right): (PlatformImage, PlatformImage)
        if direction == .rightToLeft {
            left = secondary
            right = primary
        } else {
            left = primary
            right = secondary
        }
        return compositeImages(left: left, right: right)
    }

    /// 双页合成: 将两张图片水平拼合
    /// 安全限制: 合成结果不超过 maxDecodePixelSize，防止双大图合成导致 OOM
    private func compositeImages(left: PlatformImage, right: PlatformImage) -> PlatformImage {
        var maxH = max(left.size.height, right.size.height)
        var totalW = left.size.width + right.size.width

        // 安全阀: 如果合成尺寸过大，按比例缩小
        let maxDimension = max(totalW, maxH)
        let scale: CGFloat = maxDimension > Self.maxDecodePixelSize
            ? Self.maxDecodePixelSize / maxDimension
            : 1.0

        if scale < 1.0 {
            totalW *= scale
            maxH *= scale
        }

        #if os(iOS)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: totalW, height: maxH))
        return renderer.image { _ in
            let lw = left.size.width * scale
            let lh = left.size.height * scale
            let rw = right.size.width * scale
            let rh = right.size.height * scale
            let leftY = (maxH - lh) / 2
            left.draw(in: CGRect(x: 0, y: leftY, width: lw, height: lh))
            let rightY = (maxH - rh) / 2
            right.draw(in: CGRect(x: lw, y: rightY, width: rw, height: rh))
        }
        #else
        let composited = NSImage(size: NSSize(width: totalW, height: maxH))
        composited.lockFocus()
        let lw = left.size.width * scale
        let lh = left.size.height * scale
        let rw = right.size.width * scale
        let rh = right.size.height * scale
        let leftY = (maxH - lh) / 2
        left.draw(in: NSRect(x: 0, y: leftY, width: lw, height: lh),
                  from: .zero, operation: .copy, fraction: 1.0)
        let rightY = (maxH - rh) / 2
        right.draw(in: NSRect(x: lw, y: rightY, width: rw, height: rh),
                   from: .zero, operation: .copy, fraction: 1.0)
        composited.unlockFocus()
        return composited
        #endif
    }

    // MARK: - Dominant Color (已移除)
    // 平均色计算已移除 — 节省 OLED 电量，使用纯黑背景

    // MARK: - Memory Management

    /// 主动释放距当前页过远的图片，防止 OOM
    /// Perf: 批量移除 — 构建新字典后一次性赋值，避免 N 次 Observable 通知
    func evictDistantPages(from page: Int) {
        // 保留范围跟随预加载窗口，避免刚预取的页被立刻淘汰
        let radius = retentionRadius
        let lo = max(0, page - radius)
        let hi = min(max(0, totalPages - 1), page + radius)
        // max(lo, hi): page 越界(理论上不该发生)时避免构造非法区间崩溃
        let keepRange = lo...max(lo, hi)

        // 先只挑出要删的 key —— 不整份拷贝字典。
        // 大画廊里 cachedImages 可能有几十项，每次翻页都拷一遍是白花的开销。
        let doomed = cachedImages.keys.filter { !keepRange.contains($0) }

        // 图片本体仍在 NSCache 里，这里只是把它移出 Observable 层，
        // 回头翻回来由 restoreCachedImages 直接取回，不需要重新下载。
        for p in doomed {
            cachedImages.removeValue(forKey: p)
        }

        // 页数窗口之外再补一道字节预算 —— 长条漫单页可达 40MB，
        // 只看页数不足以守住内存 (1.4.1 计划 P2-C)
        enforceRetainedCostBudget(around: page)
    }

    /// 常驻解码字节超限时，从离当前页最远的开始逐出（至少保住当前页 ±2）
    ///
    /// `evictDistantPages` 只按页数距离淘汰，不看单页大小；本地画廊一次预取 20 页时，
    /// 若碰上长条漫（每页降采样后仍达几十 MB），页数窗口内也足以触发 Jetsam。
    private func enforceRetainedCostBudget(around page: Int) {
        var total = 0
        for image in cachedImages.values {
            total += Self.decodedCost(of: image)
        }
        guard total > retainedCostLimit else { return }

        let lower = max(0, page - 2)
        let upper = min(max(lower, totalPages - 1), page + 2)
        let protectedPages = Set(lower...upper)

        // ★ 必须先物化成数组再删：边遍历 keys 视图边改字典是未定义行为
        //   （搜索触底闪退就是同类问题，见 PaginationAndSearchTests）
        for p in cachedImages.keys.sorted(by: { abs($0 - page) > abs($1 - page) }) {
            if total <= retainedCostLimit { break }
            guard !protectedPages.contains(p), let image = cachedImages[p] else { continue }
            total -= Self.decodedCost(of: image)
            cachedImages.removeValue(forKey: p)
        }
    }

    /// 从 NSCache 恢复当前页附近的图片到 Observable 层
    /// 切换阅读模式 (水平 ↔ 垂直) 时调用，避免已下载的图片因 eviction 被移出
    /// cachedImages 后需要重新网络下载
    func restoreCachedImages(around page: Int) {
        let radius = retentionRadius
        let lo = max(0, page - radius)
        let hi = min(max(0, totalPages - 1), page + radius)
        // max(lo, hi): page 越界(理论上不该发生)时避免构造非法区间崩溃
        let restoreRange = lo...max(lo, hi)
        var restored = false
        for p in restoreRange {
            if cachedImages[p] == nil {
                let key = cacheKey(for: p)
                if let img = Self.imageCache.object(forKey: key) {
                    cachedImages[p] = img
                    restored = true
                }
            }
        }
        if restored {
            debugLog("[Reader] Restored cached images around page \(page)")
            // 恢复同样受字节预算约束（长条漫 20 页窗口可能超限）
            enforceRetainedCostBudget(around: page)
        }
    }

    // MARK: - Context Switch (画廊切换身份守卫)

    /// 身份核对守卫 — 检测是否需要切换画廊上下文
    /// - Hit Cache: `gid` 未变且已有数据 → 跳过重新加载
    /// - Context Switch: `gid` 变更 → 重置全部状态后加载新画廊
    /// - Returns: `true` = 需要重新加载; `false` = 命中缓存可跳过
    func prepareForGallery(targetGid: Int64, targetToken: String) -> Bool {
        if self.gid == targetGid && self.totalPages > 0 {
            // Hit Cache: 同一画廊且数据已就绪 → 不重新加载
            return false
        }

        if self.gid != targetGid {
            // Context Switch: 换书了 → 先清空旧状态
            resetState()
        }

        // 设置新身份
        self.gid = targetGid
        self.token = targetToken
        return true
    }

    /// 彻底重置所有状态 — 在加载新画廊前调用
    /// UI 会因 totalPages == 0 立即切入 Loading 状态
    private func resetState() {
        // 页面状态
        currentPage = 0
        totalPages = 0
        isDownloaded = false
        lazyCurrentPage = 0
        verticalScrollPage = 0

        // 双页模式
        spreads = []
        currentSpreadIndex = 0

        // 图片数据
        imageURLs.removeAll()
        cachedImages.removeAll()
        errorPages.removeAll()
        errorMessages.removeAll()
        retryingPages.removeAll()
        downloadProgress.removeAll()
        retryGeneration.removeAll()

        // ⚠️ 关键: 清空 NSCache 防止旧画廊图片被复用
        Self.imageCache.removeAllObjects()



        // 私有状态
        pTokens.removeAll()
        showKeys.removeAll()
        skipHathKeys.removeAll()
        usedSkipHathKeys.removeAll()
        preloadTask?.cancel()
        preloadTask = nil
        lastPreloadAnchor = nil
        loadingPages.removeAll()
        downloadingImages.removeAll()
        downloadDir = nil
        localFileURLs.removeAll()
    }

    // MARK: - Teardown / 内存回收

    /// 阅读器退出时调用：取消后台预取、清空所有已解码图片与静态缓存。
    ///
    /// 旧实现只在 `cleanupReader` 里停掉了定时器和翻译，**没有取消 `preloadTask`**。
    /// 整本加载模式下，用户退出后旧的 ViewModel 仍会继续把整本漫画解码完，
    /// 并一直持有 2GB 级的 `cachedImages`；连续看几本就会叠加多份，最终 Jetsam 闪退，
    /// 或内存高压下系统渲染失败出现黑页/闪烁后变黑。这里必须把尾巴收干净。
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        preloadTask?.cancel()
        preloadTask = nil
        lastPreloadAnchor = nil

        cachedImages.removeAll()
        imageURLs.removeAll()
        errorPages.removeAll()
        errorMessages.removeAll()
        retryingPages.removeAll()
        downloadProgress.removeAll()
        retryGeneration.removeAll()
        loadingPages.removeAll()
        downloadingImages.removeAll()
        pTokens.removeAll()
        showKeys.removeAll()
        skipHathKeys.removeAll()
        usedSkipHathKeys.removeAll()
        downloadDir = nil
        localFileURLs.removeAll()
        loadsEntireComic = false
        totalLocalFileBytes = 0

        // 静态 NSCache 不随 ViewModel 释放，必须显式清
        Self.imageCache.removeAllObjects()
    }

    /// 收到系统内存警告：立即释放非当前页的解码缓存，并重新解码当前页。
    ///
    /// 内存高压时已渲染的页面可能变黑/被系统回收，只清缓存不重载的话，
    /// 用户看到的还是黑页，只能杀进程重开；这里主动重载当前页实现自愈。
    func handleMemoryWarning() {
        guard !isTornDown else { return }
        memoryPressureMode = true
        preloadTask?.cancel()
        preloadTask = nil
        Self.imageCache.removeAllObjects()

        let page = currentPage
        cachedImages.removeAll()
        errorPages.remove(page)
        errorMessages.removeValue(forKey: page)

        Task { [weak self] in
            guard let self, !self.isTornDown else { return }
            if self.imageURLs[page] == nil {
                await self.loadPage(page)
            }
            guard !self.isTornDown else { return }
            await self.downloadImageData(page)
        }
    }

    // MARK: - Setup (Fix D-1, B-1: 从 DownloadManager 查询真实下载状态，不再信任调用方传入的 Bool)

    /// 检查本地下载目录 — 替代旧的硬编码 `isDownloaded` + `gid-token` 路径
    /// 有下载记录且目录里至少有一张图就启用本地读取，缺失的页由 loadPage 逐页回退网络
    func setupLocalGallery() async {
        diag("setupLocalGallery: 进入 gid=\(gid)")
        // ★ 不再要求"整本下载完成"才读本地 (对齐 Android SpiderDen: 逐页判断)
        //   之前只要 isGalleryFullyDownloaded 判错 (下载中断、少一页、目录存在但文件不全)，
        //   整本都会退回网络加载 —— 表现为"下载完了还是很慢 / 断网完全打不开" (issue #8 问题二)
        //   loadPage 里本地文件缺失时仍会逐页回退网络，因此这里放宽是安全的
        let dir = await DownloadManager.shared.localGalleryDirectory(gid: gid)
        self.downloadDir = dir
        self.isDownloaded = dir != nil
        // 目录枚举一次，建立页码 → 文件 URL 映射（1.4.1 计划 P2-D）
        self.localFileURLs = dir.map { Self.scanLocalImageURLs(in: $0) } ?? [:]
        // 把目录名和「本地缺页数」也打出来：下次遇到「下载过却要重新下」能直接定位是
        // 目录名不对（标题变过）还是文件确实缺失。
        let dirName = dir?.lastPathComponent ?? "nil"
        diag("setupLocalGallery: 完成 isDownloaded=\(isDownloaded) 目录=\(dirName) 本地页数=\(localFileURLs.count)")
        if !localFileURLs.isEmpty {
            let urls = localFileURLs.keys.sorted().compactMap { localFileURLs[$0] }
            probeLocalFileBudget(urls)
        }
    }

    /// 本地漫画：页面来自一组**已排好序**的文件，和下载目录无关
    ///
    /// 为什么不复用 `setupLocalGallery`：那条路要先去 DownloadManager 查 gid 对应的下载目录，
    /// 本地漫画没有 gid（用的是负数伪 id），查不到就会退回网络。这里直接铺映射表，
    /// 之后 `loadPage` 走的是现成的「本地文件 → ImageIO 解码」分支。
    func setupLocalPages(_ urls: [URL]) {
        var map: [Int: URL] = [:]
        for (index, url) in urls.enumerated() {
            map[index] = url
        }
        localFileURLs = map
        downloadDir = urls.first?.deletingLastPathComponent()
        isDownloaded = true
        totalPages = urls.count
        diag("setupLocalPages: \(urls.count) 页")
        probeLocalFileBudget(urls)
    }

    /// 探测本地页文件总量，决定要不要「整本加载」。
    ///
    /// 放到后台做：1554 个文件的 stat 不能压在主线程上（那就是「进阅读器卡一下」）。
    /// 超出门槛立刻停 —— 结论都一样是「不整本加载」，没必要数完。
    private func probeLocalFileBudget(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let snapshot = urls
        Task { [weak self] in
            let bytes = await Task.detached(priority: .utility) {
                var total = 0
                for url in snapshot {
                    total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if total > Self.wholeComicFileBudget { break }
                }
                return total
            }.value
            guard let self else { return }
            self.applyLocalFileBudget(bytes)
        }
    }

    /// 是否应当整本加载 —— 纯函数，边界由单元测试钉住
    /// （0 表示探测失败/空目录，不该触发整本加载）。
    nonisolated static func shouldLoadEntireComic(fileBytes: Int) -> Bool {
        fileBytes > 0 && fileBytes <= wholeComicFileBudget
    }

    private func applyLocalFileBudget(_ bytes: Int) {
        totalLocalFileBytes = bytes
        let shouldLoadAll = Self.shouldLoadEntireComic(fileBytes: bytes)
        guard shouldLoadAll != loadsEntireComic else { return }
        loadsEntireComic = shouldLoadAll
        diag("ReaderVM: 整本加载=\(shouldLoadAll) 文件总量=\(bytes / (1024 * 1024))MB 页数=\(totalPages) 上限=\(retainedCostLimit / (1024 * 1024))MB")
        guard shouldLoadAll else { return }
        // 放开窗口后立刻补一轮预取，而不是等下次翻页
        preloadTask?.cancel()
        let start = currentPage
        preloadTask = Task { [weak self] in
            await self?.preload(around: start)
        }
    }

    func extractPTokens(from previewSet: PreviewSet) {
        let urls: [String]
        switch previewSet {
        case .normal(let items): urls = items.map { $0.pageUrl }
        case .large(let items): urls = items.map { $0.pageUrl }
        }

        for url in urls {
            let range = NSRange(url.startIndex..., in: url)
            if let match = Self.pTokenUrlPattern.firstMatch(in: url, range: range),
               let ptRange = Range(match.range(at: 1), in: url),
               let pnRange = Range(match.range(at: 3), in: url) {
                let pt = String(url[ptRange])
                let pn = Int(url[pnRange]) ?? 0
                pTokens[pn - 1] = pt
            }
        }
    }

    // MARK: - Network: Gallery Info

    func fetchGalleryInfo() async {
        let site = GalleryActionService.siteBaseURL
        let urlStr = "\(site)g/\(gid)/\(token)/"
        guard let url = URL(string: urlStr) else { return }

        do {
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
                             forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15

            let (data, _) = try await Self.session.data(for: request)
            let html = String(data: data, encoding: .utf8) ?? ""

            if let match = Self.pagesPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                let pages = Int(html[range]) ?? 0
                await MainActor.run { self.totalPages = pages }
            }

            let range = NSRange(html.startIndex..., in: html)
            let matches = Self.pTokenUrlPattern.matches(in: html, range: range)
            for m in matches {
                guard let ptRange = Range(m.range(at: 1), in: html),
                      let pnRange = Range(m.range(at: 3), in: html) else { continue }
                let pt = String(html[ptRange])
                let pn = Int(html[pnRange]) ?? 0
                pTokens[pn - 1] = pt
            }
        } catch {}
    }

    // MARK: - Page Loading

    func loadCurrentPage() async {
        guard !isTornDown else { return }
        await loadPage(currentPage)
        await downloadImageData(currentPage)

        preloadTask?.cancel()
        preloadTask = Task { [weak self] in
            guard let self else { return }
            await self.preload(around: self.currentPage)
        }
    }

    func onPageChange(_ page: Int) async {
        guard !isTornDown else { return }
        // 更新 spread 索引
        let spreadIdx = spreadIndex(for: page)
        if spreadIdx != currentSpreadIndex {
            await MainActor.run { self.currentSpreadIndex = spreadIdx }
        }

        await loadPage(page)
        await downloadImageData(page)

        // 双页模式下同时加载副页
        if isDoublePageEnabled, spreadIdx < spreads.count {
            let spread = spreads[spreadIdx]
            for p in spread.pages where p != page {
                await loadPage(p)
                await downloadImageData(p)
            }
        }

        // 释放远处页面
        evictDistantPages(from: page)

        // 预加载不阻塞翻页: 原先 await preload 会把整个 TaskGroup 等完
        // (默认 5 页 = 6 次网络往返)，翻页手势要等它结束才算完成，大画廊尤其明显。
        // 改为后台推进，并在下次翻页时取消上一次未完成的预加载。
        preloadTask?.cancel()
        preloadTask = Task { [weak self] in
            await self?.preload(around: page)
        }
    }

    /// 本地已下载页的快速加载 —— 纯磁盘 + ImageIO 解码，不走 URLSession
    ///
    /// 1.4.1 计划 P2-A：本地文件没有"下载"这回事，不需要进度 UI、Referer、UA、
    /// H@H 换节点、EhAPI 回退那一整套网络管线。解码失败就报错，由用户手动重试。
    private func loadLocalImage(index: Int, fileURL: URL) async {
        guard !isTornDown else { return }
        diag("loadLocalImage[\(index)]: 开始 ImageIO 解码")
        let image = await Self.decodeLocalImageGated(at: fileURL)
        guard !isTornDown else { return }

        guard let image else {
            diag("loadLocalImage[\(index)]: 解码失败")
            await MainActor.run {
                self.errorPages.insert(index)
                self.errorMessages[index] = "本地图片读取失败"
                self.downloadProgress.removeValue(forKey: index)
            }
            return
        }
        diag("loadLocalImage[\(index)]: 解码完成")

        let cost = Self.decodedCost(of: image)
        Self.imageCache.setObject(image, forKey: self.cacheKey(for: index), cost: cost)
        await MainActor.run {
            self.cachedImages[index] = image
            self.errorPages.remove(index)
            self.downloadProgress.removeValue(forKey: index)
            self.evictDistantPages(from: self.currentPage)
        }
    }

    /// 下载图片数据到 NSCache，带进度追踪
    func downloadImageData(_ index: Int) async {
        guard !isTornDown else { return }
        // 已缓存 → 直接提升到 Observable 层 (使用 gid:page 复合 key)
        let key = cacheKey(for: index)
        if let cached = Self.imageCache.object(forKey: key) {
            await MainActor.run {
                if self.cachedImages[index] == nil {
                    self.cachedImages[index] = cached
                }
            }
            return
        }
        guard let urlString = imageURLs[index], let initialURL = URL(string: urlString) else { return }
        guard !downloadingImages.contains(index) else { return }
        downloadingImages.insert(index)
        defer { downloadingImages.remove(index) }

        // ★ 本地文件快速路径 (1.4.1 计划 P2-A):
        //   以前本地 file:// 也被塞进 URLSession.bytes 逐字节迭代，每页都要等
        //   「下载图片中 xx%」的伪进度跑完才解码 —— 用户看到的就是"已下载的漫画
        //   每幅画还得先加载再显示"。这里直接走 ImageIO 映射读取 + 解码。
        if initialURL.isFileURL {
            diag("downloadImageData[\(index)]: 本地文件快速路径")
            await loadLocalImage(index: index, fileURL: initialURL)
            return
        }
        diag("downloadImageData[\(index)]: 网络路径")

        // 可变: 换 H@H 节点后 URL 会变 (对齐 Android SpiderQueen 的 nl= 重试)
        var url = initialURL

        // 立即设置初始进度 0，让 UI 渲染圆形进度条而非纯 spinner
        await MainActor.run {
            if self.downloadProgress[index] == nil {
                self.downloadProgress[index] = 0.0
            }
        }

        let maxAttempts = 4
        for attempt in 0..<maxAttempts {
            do {
                var request = URLRequest(url: url)
                request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36",
                                 forHTTPHeaderField: "User-Agent")
                request.setValue(GalleryActionService.siteBaseURL, forHTTPHeaderField: "Referer")
                request.timeoutInterval = 60

                // 使用 bytes(for:) 流式读取 + 手动进度追踪
                // ⚠️ download(for:delegate:) 的 async 包装不转发 URLSessionDownloadDelegate 的
                //    didWriteData 回调，导致进度始终为 0 → 直接跳到 100%
                // bytes(for:) 虽逐字节迭代，但配合 16KB 缓冲区按 chunk 更新进度，开销可控
                let (asyncBytes, response) = try await Self.session.bytes(for: request)
                let expectedLength = response.expectedContentLength > 0
                    ? response.expectedContentLength
                    : Int64(2_000_000) // 估算 ~2MB
                var data = Data(capacity: Int(min(expectedLength, 10_000_000)))
                var received: Int64 = 0
                var lastReportedProgress: Double = 0.0
                let chunkSize = 16_384 // 16KB — 每累计一个 chunk 检查是否需要更新进度
                var buffer = [UInt8]()
                buffer.reserveCapacity(chunkSize)

                for try await byte in asyncBytes {
                    buffer.append(byte)
                    if buffer.count >= chunkSize {
                        data.append(contentsOf: buffer)
                        received += Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)
                        // 每 5% 进度变化更新一次 UI
                        let progress = min(0.95, Double(received) / Double(expectedLength))
                        if progress - lastReportedProgress >= 0.05 {
                            lastReportedProgress = progress
                            let p = progress
                            await MainActor.run {
                                self.downloadProgress[index] = p
                            }
                        }
                    }
                }
                // 处理剩余不足一个 chunk 的数据
                if !buffer.isEmpty {
                    data.append(contentsOf: buffer)
                }

                // 下载完成 → 标记 100%，让用户看到从进度到解码的过渡
                await MainActor.run {
                    self.downloadProgress[index] = 1.0
                }

                // 图片解码移到后台线程（带并发闸门），避免阻塞 MainActor 或同时分配过多像素内存
                let img = await Self.decodeDownsampledImageGated(data: data)
                guard !isTornDown else { return }

                if let img = img {
                    // 阅读时同步下载 (对齐 Android 上游 sync_download_while_reading)
                    await syncDownloadIfEnabled(index: index, data: data, url: url)
                    guard !isTornDown else { return }

                    let cost = Self.decodedCost(of: img)
                    let cacheKey = self.cacheKey(for: index)
                    Self.imageCache.setObject(img, forKey: cacheKey, cost: cost)
                    await MainActor.run {
                        self.cachedImages[index] = img
                        self.downloadProgress.removeValue(forKey: index)
                        // 审计修复 M-2: 每次新图片加入后立即淘汰远处页面
                        self.evictDistantPages(from: self.currentPage)
                    }
                    return
                } else {
                    await MainActor.run {
                        self.errorPages.insert(index)
                        self.errorMessages[index] = "图片数据无效"
                        self.downloadProgress.removeValue(forKey: index)
                    }
                    return
                }
            } catch is CancellationError {
                await MainActor.run { _ = self.downloadProgress.removeValue(forKey: index) }
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                await MainActor.run { _ = self.downloadProgress.removeValue(forKey: index) }
                return
            } catch {
                if Task.isCancelled {
                    await MainActor.run { _ = self.downloadProgress.removeValue(forKey: index) }
                    return
                }
                debugLog("[Reader] Image download error page \(index) attempt \(attempt + 1): \(error.localizedDescription)")

                // ★ 兜底 1: 改走 EhAPI 的域名前置直连回退
                //   TLS 握手失败 / DNS 解析失败时裸 session 永远失败 (issue #6)
                if Self.shouldFallbackToEhAPI(error) {
                    if let data = try? await EhAPI.shared.fetchImageData(
                        url: url.absoluteString,
                        referer: GalleryActionService.siteBaseURL
                    ), !data.isEmpty,
                       let img = await Self.decodeDownsampledImageGated(data: data) {
                        guard !isTornDown else { return }
                        Self.imageCache.setObject(img, forKey: self.cacheKey(for: index), cost: Self.decodedCost(of: img))
                        await MainActor.run {
                            self.cachedImages[index] = img
                            self.errorPages.remove(index)
                            self.downloadProgress.removeValue(forKey: index)
                            self.evictDistantPages(from: self.currentPage)
                        }
                        return
                    }
                }

                if Task.isCancelled { return }

                // ★ 兜底 2: 换一个 H@H 节点 (对齐 Android SpiderQueen 的 nl= 重试)
                //   节点掉线 / 证书异常时，同一个 URL 重试多少次都没用，必须换节点
                if attempt >= 1, let newURL = await switchHathNode(index) {
                    url = newURL
                    continue
                }

                if attempt < maxAttempts - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
                    if Task.isCancelled { return }
                    continue
                }
                await MainActor.run {
                    self.errorPages.insert(index)
                    self.errorMessages[index] = "下载失败: \(error.localizedDescription)"
                    self.downloadProgress.removeValue(forKey: index)
                }
            }
        }
    }

    /// 阅读时同步下载 — 浏览未下载的画廊时把看过的图片顺手存进下载目录
    ///
    /// 对齐 Android 上游 2026-06-16「添加"阅读时同步下载"功能」。
    /// Android 是在 SpiderDen 的写管道里分流；Apple 端阅读器自己下图，所以挂在这里。
    /// 已经在读本地文件 (isDownloaded) 时不重复写。
    private func syncDownloadIfEnabled(index: Int, data: Data, url: URL) async {
        guard AppSettings.shared.syncDownloadWhileReading else { return }
        guard !isDownloaded else { return }          // 本地已有整本，无需再存
        guard !url.isFileURL else { return }         // 读的就是本地文件
        guard let info = GalleryCache.shared.getDetail(gid: gid)?.info else { return }

        // 扩展名优先用图片 URL 上的，拿不到就按数据头猜
        var ext = "." + url.pathExtension.lowercased()
        if url.pathExtension.isEmpty { ext = Self.imageExtension(for: data) }

        await DownloadManager.shared.saveWhileReading(
            gallery: info, pageIndex: index, data: data, extension: ext
        )
    }

    /// 按文件头判断图片扩展名 (对齐 SpiderDen.detectImageExtension)
    private static func imageExtension(for data: Data) -> String {
        guard data.count >= 12 else { return ".jpg" }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return ".jpg" }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return ".png" }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return ".gif" }
        if b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return ".webp" }
        return ".jpg"
    }

    /// 换一个 H@H 节点重新获取图片 URL — 对齐 Android SpiderQueen 的 `?nl=<skipHathKey>` 重试
    ///
    /// E-Hentai 把图片分发到用户自建的 H@H 节点上，某个节点掉线 / 证书过期 / 被墙时，
    /// 该页会一直下载失败。带上 nl= 参数重新请求页面，服务器就会换一个节点。
    /// 这是"检索和预览都正常、点进阅读加载不出图片"最常见的原因之一 (issue #6)。
    private func switchHathNode(_ index: Int) async -> URL? {
        guard let key = skipHathKeys[index], !key.isEmpty else { return nil }
        var used = usedSkipHathKeys[index] ?? []
        // 同一个 key 再次出现 → 服务器已经没有别的节点可分配 (对齐 Android leakSkipHathKey)
        guard !used.contains(key), used.count < 3 else { return nil }
        used.insert(key)
        usedSkipHathKeys[index] = used

        guard let pToken = pTokens[index] else { return nil }
        let site = GalleryActionService.siteBaseURL
        var pageUrl = "\(site)s/\(pToken)/\(gid)-\(index + 1)"
        pageUrl += pageUrl.contains("?") ? "&nl=\(key)" : "?nl=\(key)"

        guard let result = try? await EhAPI.shared.getGalleryPage(url: pageUrl),
              !result.imageUrl.isEmpty,
              let newURL = URL(string: result.imageUrl) else { return nil }

        skipHathKeys[index] = result.skipHathKey
        if let showKey = result.showKey { showKeys[index] = showKey }
        GalleryCache.shared.putImageURL(result.imageUrl, gid: gid, page: index)
        await MainActor.run { self.imageURLs[index] = result.imageUrl }
        debugLog("[Reader] Page \(index): switched H@H node → \(newURL.host ?? "?")")
        return newURL
    }

    /// 是否值得改走 EhAPI 的域名前置回退 (对应 EhAPI.shouldTryDirectFallback)
    private static func shouldFallbackToEhAPI(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .timedOut, .networkConnectionLost,
             .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return true
        default:
            return false
        }
    }

    /// 带重试的页面 URL 获取 (最多 5 次)
    func loadPageWithRetry(_ index: Int) async {
        let maxRetries = 5
        for attempt in 0..<maxRetries {
            guard !Task.isCancelled else { return }
            await MainActor.run { self.retryingPages[index] = attempt }
            await loadPage(index)
            if imageURLs[index] != nil {
                await MainActor.run { _ = self.retryingPages.removeValue(forKey: index) }
                return
            }
            if errorPages.contains(index) { return }
            guard !Task.isCancelled else { return }
            let delay = UInt64(pow(2.0, Double(attempt))) * 1_000_000_000
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
        }
        guard !Task.isCancelled else { return }
        await MainActor.run {
            self.errorPages.insert(index)
            self.errorMessages[index] = "加载超时，请点击重试"
            self.retryingPages.removeValue(forKey: index)
        }
    }

    func loadPage(_ index: Int) async {
        guard !isTornDown else { return }
        guard index >= 0, index < totalPages else { return }
        guard imageURLs[index] == nil else { return }
        guard !loadingPages.contains(index) else { return }

        // 优先本地 (Fix D-1: 通过 DownloadManager 统一路径，本地找不到时回退网络)
        if isDownloaded, let dir = downloadDir {
            // 先查一次性建立的映射 (P2-D)，miss 再逐扩展名探测 —— 覆盖阅读中正好下载完成的页
            if let localURL = localFileURLs[index] ?? SpiderInfoFile.getLocalImageURL(in: dir, pageIndex: index) {
                localFileURLs[index] = localURL
                diag("loadPage[\(index)]: 命中本地文件")
                await MainActor.run {
                    self.imageURLs[index] = localURL.absoluteString
                    self.errorPages.remove(index)
                }
                return
            }
            // 本地文件缺失 — 不 return，继续尝试网络加载
        }

        // URL 缓存
        if let cached = GalleryCache.shared.getImageURL(gid: gid, page: index) {
            await MainActor.run {
                self.imageURLs[index] = cached
                self.errorPages.remove(index)
            }
            return
        }

        loadingPages.insert(index)
        defer { loadingPages.remove(index) }

        do {
            let site = GalleryActionService.siteBaseURL
            let pageUrl: String

            if let pToken = pTokens[index] {
                pageUrl = "\(site)s/\(pToken)/\(gid)-\(index + 1)"
            } else {
                let pToken = try await fetchPToken(page: index)
                pTokens[index] = pToken
                pageUrl = "\(site)s/\(pToken)/\(gid)-\(index + 1)"
            }

            // ★ 统一走 EhAPI (对齐 Android EhEngine.getGalleryPage):
            //   Cookie 清洁 + 速率限制 + 自动重试 + 域名前置直连回退,
            //   不再用裸 URLSession 直连 —— 那会在 DNS 污染/SNI 拦截时直接 TLS 失败 (issue #6)
            //   同时用 GalleryPageParser 解析, 图片 URL 中的 &amp; 等实体会被正确反转义
            let result = try await EhAPI.shared.getGalleryPage(url: pageUrl)
            let imgUrl = result.imageUrl
            guard !imgUrl.isEmpty else {
                debugLog("[Reader] Failed to extract image URL from page HTML for page \(index)")
                // 抓不到图片 URL 通常意味着 EH 改了页面结构，留个现场
                if let html = try? await EhAPI.shared.fetchHTML(url: pageUrl) {
                    LogManager.shared.saveParseErrorBody(html, context: "gallery-page-\(gid)-\(index + 1)")
                }
                await MainActor.run { _ = self.errorPages.insert(index) }
                return
            }
            GalleryCache.shared.putImageURL(imgUrl, gid: gid, page: index)
            await MainActor.run {
                self.imageURLs[index] = imgUrl
                self.errorPages.remove(index)
            }
            if let key = result.showKey {
                showKeys[index] = key
            }
            skipHathKeys[index] = result.skipHathKey
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            if !Task.isCancelled {
                debugLog("[Reader] Page \(index) load error: \(error.localizedDescription)")
            }
        }
    }

    func retryLoadPage(_ index: Int) async {
        await MainActor.run {
            self.imageURLs[index] = nil
            self.cachedImages.removeValue(forKey: index)
            self.errorPages.remove(index)
            self.errorMessages.removeValue(forKey: index)
            self.retryingPages.removeValue(forKey: index)
            self.downloadProgress.removeValue(forKey: index)
            self.retryGeneration[index, default: 0] += 1
        }
        Self.imageCache.removeObject(forKey: cacheKey(for: index))
        pTokens.removeValue(forKey: index)
        usedSkipHathKeys.removeValue(forKey: index)
        GalleryCache.shared.removeImageURL(gid: gid, page: index)
        loadingPages.remove(index)
        await loadPageWithRetry(index)
        await downloadImageData(index)
    }

    /// 预加载 — 前 1 页 + 后 preloadImage 页 (并行)
    // MARK: - 动态预加载

    /// 设备档位决定预加载窗口 —— Mac / iPad 内存和带宽都更宽裕，
    /// iPhone 上激进预加载反而会挤掉当前页的解码时机
    static var platformPreloadBudget: Int {
        #if os(macOS)
        return 12
        #else
        let memoryGB = Double(ProcessInfo.processInfo.physicalMemory) / (1024 * 1024 * 1024)
        if UIDevice.current.userInterfaceIdiom == .pad { return memoryGB >= 8 ? 10 : 7 }
        return memoryGB >= 6 ? 6 : 4
        #endif
    }

    /// 实际生效的预加载页数 = 用户设置与设备预算取较小值
    private var effectivePreloadCount: Int {
        max(1, min(AppSettings.shared.preloadImage, Self.platformPreloadBudget))
    }

    /// 需要常驻 Observable 层的页数 —— 必须 ≥ 预加载窗口，
    /// 否则刚预加载好的页会被 evictDistantPages 立刻扔掉，来回空转
    var retentionRadius: Int {
        // 整本模式：不按距离淘汰，交给解码字节上限兜底
        if loadsEntireComic { return max(0, totalPages) }
        // 常驻范围必须 ≥ 预取窗口，否则刚预加载好的页会被 evictDistantPages
        // 立刻扔掉，来回空转。窗口提到 100 后这里也同步放大。
        return isDownloaded ? Self.maxPreloadAhead + 4 : max(5, effectivePreloadCount + 2)
    }

    /// 预取窗口计算 —— 纯函数，便于回归测试 (1.4.1 计划 P2-B/P2-D)
    ///
    /// - 本地已下载画廊: 固定 100 页前向窗口 + 3 页回看余量（纯磁盘读取，无网络压力）
    /// - 在线画廊: 仍是设备预算 + 阅读方向倾斜。
    ///   这里**不**跟着放到 100 页是刻意的：一次会话往后预取 100 张原图会实实在在地
    ///   吃掉站点带宽，EH 对图片带宽超限的处理是临时封 IP——那是比「翻页慢一拍」
    ///   严重得多的故障，且用户无法自行恢复。想要在线也铺满，得先确认这个代价。
    nonisolated static func preloadWindow(
        isDownloaded: Bool,
        budget: Int,
        forward: Bool
    ) -> (ahead: Int, behind: Int) {
        if isDownloaded {
            return (maxPreloadAhead, 3)
        }
        return (
            forward ? budget : max(1, budget / 3),
            forward ? max(1, budget / 4) : budget
        )
    }

    /// 预加载 —— 方向感知 + 由近及远
    ///
    /// 相比原来的固定窗口有三点改进:
    ///   1. 按翻页方向倾斜: 往后翻就多备后面的页，回头页只留 1~2 页兜底
    ///   2. 按距离排序后分批发出，保证「下一页」永远排在「下五页」前面拿到带宽
    ///   3. 每批之间检查取消，快速连翻时上一轮会被立刻中止
    func preload(around page: Int) async {
        guard !isTornDown else { return }
        let forward = lastPreloadAnchor.map { page >= $0 } ?? true
        lastPreloadAnchor = page

        let window: (ahead: Int, behind: Int)
        if loadsEntireComic {
            // 整本模式：窗口即整本，从第 0 页铺到最后一页
            window = (ahead: max(0, totalPages), behind: max(0, totalPages))
        } else {
            window = Self.preloadWindow(
                isDownloaded: isDownloaded,
                budget: effectivePreloadCount,
                forward: forward
            )
        }
        let ahead = memoryPressureMode ? min(window.ahead, 1) : window.ahead
        let behind = memoryPressureMode ? min(window.behind, 1) : window.behind
        // 一批 5 页：用户打开后最先看到的 5 页必须在第一批里凑齐，
        // 否则会出现「前几页还在转圈，第 20 页已经好了」。
        // 整本模式放宽到 8 页一批：文件已在本地，IO 不是瓶颈；
        // 但不再往上加 —— 多余并发解码会把 CPU 与内存峰值打满。
        let batchSize = memoryPressureMode ? 2 : (loadsEntireComic ? 8 : 5)

        let lo = max(0, page - behind)
        let hi = min(totalPages - 1, page + ahead)
        guard lo <= hi else { return }

        let candidates = (lo...hi)
            .filter { $0 != page && imageURLs[$0] == nil && !loadingPages.contains($0) }
            // 距离近的先来；同距离时优先阅读方向那一侧
            .sorted {
                let d0 = abs($0 - page), d1 = abs($1 - page)
                if d0 != d1 { return d0 < d1 }
                return forward ? ($0 > $1) : ($0 < $1)
            }
        guard !candidates.isEmpty else { return }

        // 分批而不是一次性全丢进 TaskGroup:
        // 全量并发时第 6 页可能比第 1 页先回来，用户等的恰恰是第 1 页
        for chunk in stride(from: 0, to: candidates.count, by: batchSize) {
            if Task.isCancelled || isTornDown { return }
            // 解码字节已达上限就停手：继续塞只会触发「刚加载就被淘汰」的空转，
            // 白白烧 CPU（用户反馈的发烫，有一部分就是这个）。
            if retainedDecodedBytes >= retainedCostLimit { return }
            let batch = candidates[chunk..<min(chunk + batchSize, candidates.count)]
            await withTaskGroup(of: Void.self) { group in
                for p in batch {
                    group.addTask { [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        await self.loadPage(p)
                        guard !Task.isCancelled else { return }
                        await self.downloadImageData(p)
                    }
                }
            }
            guard !isTornDown else { return }
        }
    }

    private func fetchPToken(page: Int) async throws -> String {
        let site = GalleryActionService.siteBaseURL
        let detailPage = page / 20
        let urlStr = "\(site)g/\(gid)/\(token)/\(detailPage > 0 ? "?p=\(detailPage)" : "")"
        guard let url = URL(string: urlStr) else {
            throw NSError(domain: "", code: -1, userInfo: [NSLocalizedDescriptionKey: "Bad URL"])
        }

        // 同样走 EhAPI 的回退链路, 不再裸连 (issue #6)
        let html = try await EhAPI.shared.fetchHTML(url: url.absoluteString)

        let range = NSRange(html.startIndex..., in: html)
        let matches = Self.pTokenUrlPattern.matches(in: html, range: range)

        for m in matches {
            guard let ptRange = Range(m.range(at: 1), in: html),
                  let pnRange = Range(m.range(at: 3), in: html) else { continue }
            let pt = String(html[ptRange])
            let pn = Int(html[pnRange]) ?? 0
            pTokens[pn - 1] = pt
        }

        if let pt = pTokens[page] { return pt }
        throw NSError(domain: "", code: -1, userInfo: [NSLocalizedDescriptionKey: "pToken not found"])
    }
}
