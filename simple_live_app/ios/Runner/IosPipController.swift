import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Darwin
import Flutter
import OpenGLES
import UIKit

private let RTLD_DEFAULT_HANDLE = UnsafeMutableRawPointer(bitPattern: -2)

private typealias MpvRenderUpdateFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
private typealias MpvRenderContextCreateFn = @convention(c) (
  UnsafeMutablePointer<OpaquePointer?>,
  OpaquePointer,
  UnsafeMutablePointer<sl_mpv_render_param>
) -> Int32
private typealias MpvRenderContextSetUpdateCallbackFn = @convention(c) (
  OpaquePointer,
  MpvRenderUpdateFn?,
  UnsafeMutableRawPointer?
) -> Void
private typealias MpvRenderContextUpdateFn = @convention(c) (OpaquePointer) -> UInt64
private typealias MpvRenderContextRenderFn = @convention(c) (
  OpaquePointer,
  UnsafeMutablePointer<sl_mpv_render_param>
) -> Int32
private typealias MpvRenderContextFreeFn = @convention(c) (OpaquePointer) -> Void
private typealias MpvGetPropertyFn = @convention(c) (
  OpaquePointer,
  UnsafePointer<CChar>,
  Int32,
  UnsafeMutableRawPointer
) -> Int32
private typealias MpvSetPropertyStringFn = @convention(c) (
  OpaquePointer,
  UnsafePointer<CChar>,
  UnsafePointer<CChar>
) -> Int32

private let mpvFormatInt64: Int32 = 4

private let mpvRenderParamInvalid: Int32 = 0
private let mpvRenderParamApiType: Int32 = 1
private let mpvRenderParamOpenglInitParams: Int32 = 2
private let mpvRenderParamOpenglFbo: Int32 = 3
private let mpvRenderParamSwSize: Int32 = 17
private let mpvRenderParamSwFormat: Int32 = 18
private let mpvRenderParamSwStride: Int32 = 19
private let mpvRenderParamSwPointer: Int32 = 20
private let mpvRenderUpdateFrame: UInt64 = 1

private struct MpvAPI {
  let create: MpvRenderContextCreateFn
  let setUpdateCallback: MpvRenderContextSetUpdateCallbackFn
  let update: MpvRenderContextUpdateFn
  let render: MpvRenderContextRenderFn
  let free: MpvRenderContextFreeFn
  let getProperty: MpvGetPropertyFn
  let setPropertyString: MpvSetPropertyStringFn

  static func load() -> MpvAPI? {
    guard
      let createSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_create"),
      let setCallbackSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_set_update_callback"),
      let updateSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_update"),
      let renderSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_render"),
      let freeSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_free"),
      let getPropSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_get_property"),
      let setPropSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_set_property_string")
    else {
      return nil
    }
    return MpvAPI(
      create: unsafeBitCast(createSym, to: MpvRenderContextCreateFn.self),
      setUpdateCallback: unsafeBitCast(setCallbackSym, to: MpvRenderContextSetUpdateCallbackFn.self),
      update: unsafeBitCast(updateSym, to: MpvRenderContextUpdateFn.self),
      render: unsafeBitCast(renderSym, to: MpvRenderContextRenderFn.self),
      free: unsafeBitCast(freeSym, to: MpvRenderContextFreeFn.self),
      getProperty: unsafeBitCast(getPropSym, to: MpvGetPropertyFn.self),
      setPropertyString: unsafeBitCast(setPropSym, to: MpvSetPropertyStringFn.self)
    )
  }
}

private func openGLESGetProcAddress(
  _ ctx: UnsafeMutableRawPointer?,
  _ name: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
  guard let name = name else { return nil }
  guard let symbol = CFStringCreateWithCString(
    kCFAllocatorDefault,
    name,
    kCFStringEncodingASCII
  ) else {
    return nil
  }
  guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengles" as CFString) else {
    return nil
  }
  return CFBundleGetFunctionPointerForName(bundle, symbol)
}

private func parseOptionalInt64(_ value: Any?) -> Int64? {
  if let num = value as? NSNumber {
    return num.int64Value
  }
  if let str = value as? String {
    if str.isEmpty || str == "null" {
      return nil
    }
    return Int64(str)
  }
  return nil
}

private func computeCappedEvenSize(width: Int, height: Int, maxEdge: Double = 640.0) -> (Int, Int) {
  let safeW = max(width, 2)
  let safeH = max(height, 2)
  let w = Double(safeW)
  let h = Double(safeH)
  let scale = min(1.0, maxEdge / max(w, h))
  var outW = Int((w * scale).rounded())
  var outH = Int((h * scale).rounded())
  outW = max(2, outW & ~1)
  outH = max(2, outH & ~1)
  return (outW, outH)
}

private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
  var formatDescription: CMVideoFormatDescription?
  let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
    allocator: kCFAllocatorDefault,
    imageBuffer: pixelBuffer,
    formatDescriptionOut: &formatDescription
  )
  guard fmtStatus == noErr, let formatDesc = formatDescription else {
    return nil
  }

  let now = CMClockGetTime(CMClockGetHostTimeClock())
  var timing = CMSampleTimingInfo(
    duration: .invalid,
    presentationTimeStamp: now,
    decodeTimeStamp: .invalid
  )
  var sampleBuffer: CMSampleBuffer?
  let sbStatus = CMSampleBufferCreateForImageBuffer(
    allocator: kCFAllocatorDefault,
    imageBuffer: pixelBuffer,
    dataReady: true,
    makeDataReadyCallback: nil,
    refcon: nil,
    formatDescription: formatDesc,
    sampleTiming: &timing,
    sampleBufferOut: &sampleBuffer
  )
  guard sbStatus == noErr, let sb = sampleBuffer else {
    return nil
  }

  if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
    let dict = unsafeBitCast(
      CFArrayGetValueAtIndex(attachments, 0),
      to: CFMutableDictionary.self
    )
    CFDictionarySetValue(
      dict,
      Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
      Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
    )
  }

  return sb
}

private final class UnifiedFlutterTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var latestBuffer: CVPixelBuffer?

  func setPixelBuffer(_ buffer: CVPixelBuffer) {
    lock.lock()
    latestBuffer = buffer
    lock.unlock()
  }

  var latestPixelBuffer: CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    return latestBuffer
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let pb = latestBuffer else { return nil }
    return Unmanaged.passRetained(pb)
  }
}

private final class SampleBufferDisplayView: UIView {
  override class var layerClass: AnyClass {
    return AVSampleBufferDisplayLayer.self
  }

  var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer {
    return layer as! AVSampleBufferDisplayLayer
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    commonInit()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    commonInit()
  }

  private func commonInit() {
    sampleBufferDisplayLayer.videoGravity = .resizeAspect
    backgroundColor = .clear
    isUserInteractionEnabled = false
    isHidden = false
    alpha = 0.01
  }
}

private final class GLESFrameSlot {
  let pixelBuffer: CVPixelBuffer
  let texture: CVOpenGLESTexture
  let frameBuffer: GLuint
  let width: Int
  let height: Int

  init?(context: EAGLContext, textureCache: CVOpenGLESTextureCache, width: Int, height: Int) {
    let attrs: [String: Any] = [
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    ]

    for _ in 0..<4 {
      var pbOpt: CVPixelBuffer?
      let pbStatus = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &pbOpt
      )
      guard pbStatus == kCVReturnSuccess, let pb = pbOpt else {
        continue
      }

      var texOpt: CVOpenGLESTexture?
      let texStatus = CVOpenGLESTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault,
        textureCache,
        pb,
        nil,
        GLenum(GL_TEXTURE_2D),
        GL_RGBA,
        GLsizei(width),
        GLsizei(height),
        GLenum(GL_BGRA),
        GLenum(GL_UNSIGNED_BYTE),
        0,
        &texOpt
      )
      guard texStatus == kCVReturnSuccess, let tex = texOpt else {
        continue
      }

      let previousContext = EAGLContext.current()
      EAGLContext.setCurrent(context)

      let texName = CVOpenGLESTextureGetName(tex)
      glBindTexture(GLenum(GL_TEXTURE_2D), texName)

      var fbo: GLuint = 0
      glGenFramebuffers(1, &fbo)
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
      glFramebufferTexture2D(
        GLenum(GL_FRAMEBUFFER),
        GLenum(GL_COLOR_ATTACHMENT0),
        GLenum(GL_TEXTURE_2D),
        texName,
        0
      )
      let fboStatus = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER))
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
      glBindTexture(GLenum(GL_TEXTURE_2D), 0)

      if fboStatus == GLenum(GL_FRAMEBUFFER_COMPLETE) {
        if previousContext !== context {
          EAGLContext.setCurrent(previousContext)
        }
        self.pixelBuffer = pb
        self.texture = tex
        self.frameBuffer = fbo
        self.width = width
        self.height = height
        return
      }

      var delFbo = fbo
      glDeleteFramebuffers(1, &delFbo)
      var delTex = texName
      glDeleteTextures(1, &delTex)
      if previousContext !== context {
        EAGLContext.setCurrent(previousContext)
      }
    }

    return nil
  }

  func destroy(context: EAGLContext) {
    let previousContext = EAGLContext.current()
    EAGLContext.setCurrent(context)
    var fbo = frameBuffer
    if fbo != 0 {
      glDeleteFramebuffers(1, &fbo)
    }
    var texName = CVOpenGLESTextureGetName(texture)
    if texName != 0 {
      glDeleteTextures(1, &texName)
    }
    if previousContext !== context {
      EAGLContext.setCurrent(previousContext)
    }
  }
}

private enum RenderBackend {
  case none
  case opengl
  case software
}

@available(iOS 15.0, *)
private final class UnifiedVideoOutput {
  static let isSimulator: Bool = {
    #if targetEnvironment(simulator)
      return true
    #else
      return false
    #endif
  }()

  let handle: Int64
  let mpvHandle: OpaquePointer
  let enableHardwareAcceleration: Bool
  let textureProxy = UnifiedFlutterTexture()

  private let api: MpvAPI
  private let registry: FlutterTextureRegistry
  private let onResize: (Int64, Int64, CGSize) -> Void
  private let shouldFeedPipLayer: (Int64) -> Bool
  private let needsPipPrimeFrame: (Int64) -> Bool
  private let onPipSampleBuffer: (Int64, CMSampleBuffer) -> Void

  private let renderQueue: DispatchQueue
  private let propertyQueue: DispatchQueue

  private let stateLock = NSLock()
  private var textureId: Int64 = -1
  private var renderScheduled: Bool = false
  private var sizeQueryInFlight: Bool = false
  private var fixedWidth: Int64?
  private var fixedHeight: Int64?
  private var flutterSurfaceAttachedStorage: Bool = true
  private var savedHwdecStorage: String = "auto"

  // Accessed only on renderQueue
  private var disposed: Bool = false
  private var isInBackground: Bool = false
  private var backend: RenderBackend = .none
  private var renderContext: OpaquePointer?
  private var glContext: EAGLContext?
  private var textureCache: CVOpenGLESTextureCache?
  private var glSlots: [GLESFrameSlot] = []
  private var glSlotIndex: Int = 0
  private var glSize: CGSize = .zero

  private var swPool: CVPixelBufferPool?
  private var swSize: (Int, Int) = (0, 0)

  private var reportedSize: CGSize = .zero
  private var forceNextRender: Bool = false

  var flutterSurfaceAttached: Bool {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return flutterSurfaceAttachedStorage
    }
    set {
      stateLock.lock()
      flutterSurfaceAttachedStorage = newValue
      stateLock.unlock()
    }
  }

  var savedHwdec: String {
    get {
      stateLock.lock()
      defer { stateLock.unlock() }
      return savedHwdecStorage
    }
    set {
      stateLock.lock()
      savedHwdecStorage = newValue
      stateLock.unlock()
    }
  }

  var currentVideoSize: CGSize {
    stateLock.lock()
    defer { stateLock.unlock() }
    return reportedSize
  }

  var latestPixelBuffer: CVPixelBuffer? {
    return textureProxy.latestPixelBuffer
  }

  init(
    handle: Int64,
    mpvHandle: OpaquePointer,
    width: Int64?,
    height: Int64?,
    enableHardwareAcceleration: Bool,
    api: MpvAPI,
    registry: FlutterTextureRegistry,
    onResize: @escaping (Int64, Int64, CGSize) -> Void,
    shouldFeedPipLayer: @escaping (Int64) -> Bool,
    needsPipPrimeFrame: @escaping (Int64) -> Bool,
    onPipSampleBuffer: @escaping (Int64, CMSampleBuffer) -> Void
  ) {
    self.handle = handle
    self.mpvHandle = mpvHandle
    self.fixedWidth = width
    self.fixedHeight = height
    self.enableHardwareAcceleration = enableHardwareAcceleration
    self.api = api
    self.registry = registry
    self.onResize = onResize
    self.shouldFeedPipLayer = shouldFeedPipLayer
    self.needsPipPrimeFrame = needsPipPrimeFrame
    self.onPipSampleBuffer = onPipSampleBuffer
    self.renderQueue = DispatchQueue(
      label: "com.xycz.simple_live.ios_video.render.\(handle)",
      qos: .userInteractive
    )
    self.propertyQueue = DispatchQueue(
      label: "com.xycz.simple_live.ios_video.prop.\(handle)",
      qos: .userInitiated
    )
    self.isInBackground = UIApplication.shared.applicationState == .background
  }

  func start() {
    let tid = registry.register(textureProxy)
    stateLock.lock()
    textureId = tid
    stateLock.unlock()
    onResize(handle, tid, .zero)

    renderQueue.async { [weak self] in
      guard let self = self, !self.disposed else { return }
      let targetBackend: RenderBackend =
        (!UnifiedVideoOutput.isSimulator && self.enableHardwareAcceleration && !self.isInBackground)
        ? .opengl
        : .software
      self.setupBackendOnRenderQueue(targetBackend)
      self.queryVideoSizeIfNeeded()
      self.scheduleRender(force: true)
    }
  }

  func setSize(width: Int64?, height: Int64?) {
    stateLock.lock()
    fixedWidth = width
    fixedHeight = height
    stateLock.unlock()

    renderQueue.async { [weak self] in
      guard let self = self, !self.disposed else { return }
      if let w = width, let h = height, w > 0, h > 0 {
        self.applyVideoSizeOnRenderQueue(CGSize(width: Double(w), height: Double(h)))
      } else {
        self.queryVideoSizeIfNeeded()
      }
      self.scheduleRender(force: true)
    }
  }

  func handleDidEnterBackground(isPipActiveOrStarting: Bool) {
    var shouldSwitchToSw = false
    renderQueue.sync {
      guard !self.disposed else { return }
      self.isInBackground = true
      if self.backend == .opengl {
        if let ctx = self.glContext {
          EAGLContext.setCurrent(ctx)
          glFinish()
          EAGLContext.setCurrent(nil)
        }
        if isPipActiveOrStarting {
          self.teardownBackendOnRenderQueue()
          self.setupBackendOnRenderQueue(.software)
          self.forceNextRender = true
          shouldSwitchToSw = true
        }
      }
    }

    if shouldSwitchToSw {
      let targetHwdec = enableHardwareAcceleration ? "auto-copy" : "no"
      propertyQueue.async { [weak self] in
        guard let self = self else { return }
        self.setMpvPropertyOnPropertyQueue("hwdec", targetHwdec)
        self.setMpvPropertyOnPropertyQueue("vo", "libmpv")
        self.setMpvPropertyOnPropertyQueue("vid", "auto")
        self.scheduleRender(force: true)
      }
    }
  }

  func handleWillEnterForeground() {
    var shouldSwitchToGl = false
    renderQueue.sync {
      guard !self.disposed else { return }
      self.isInBackground = false
      let wantsOpenGL = !UnifiedVideoOutput.isSimulator && self.enableHardwareAcceleration
      if wantsOpenGL && self.backend != .opengl {
        self.teardownBackendOnRenderQueue()
        self.setupBackendOnRenderQueue(.opengl)
        self.forceNextRender = true
        shouldSwitchToGl = true
      } else {
        self.forceNextRender = true
      }
    }

    if shouldSwitchToGl {
      let hwdecToRestore = savedHwdec
      propertyQueue.async { [weak self] in
        guard let self = self else { return }
        self.setMpvPropertyOnPropertyQueue("hwdec", hwdecToRestore)
        self.setMpvPropertyOnPropertyQueue("vo", "libmpv")
        self.setMpvPropertyOnPropertyQueue("vid", "auto")
        self.scheduleRender(force: true)
      }
    } else {
      scheduleRender(force: true)
    }
  }

  func ensureSoftwareForActiveBackgroundPip() {
    var shouldSwitchToSw = false
    renderQueue.sync {
      guard !self.disposed else { return }
      if self.isInBackground && self.backend == .opengl {
        if let ctx = self.glContext {
          EAGLContext.setCurrent(ctx)
          glFinish()
          EAGLContext.setCurrent(nil)
        }
        self.teardownBackendOnRenderQueue()
        self.setupBackendOnRenderQueue(.software)
        self.forceNextRender = true
        shouldSwitchToSw = true
      }
    }

    if shouldSwitchToSw {
      let targetHwdec = enableHardwareAcceleration ? "auto-copy" : "no"
      propertyQueue.async { [weak self] in
        guard let self = self else { return }
        self.setMpvPropertyOnPropertyQueue("hwdec", targetHwdec)
        self.setMpvPropertyOnPropertyQueue("vo", "libmpv")
        self.setMpvPropertyOnPropertyQueue("vid", "auto")
        self.scheduleRender(force: true)
      }
    }
  }

  func scheduleRender(force: Bool = false) {
    stateLock.lock()
    if force {
      // Marked on renderQueue below to avoid race on forceNextRender.
    }
    if renderScheduled {
      stateLock.unlock()
      if force {
        renderQueue.async { [weak self] in
          guard let self = self, !self.disposed else { return }
          self.forceNextRender = true
          self.renderFrameOnRenderQueue()
        }
      }
      return
    }
    renderScheduled = true
    stateLock.unlock()

    renderQueue.async { [weak self] in
      guard let self = self else { return }
      if force {
        self.forceNextRender = true
      }
      self.stateLock.lock()
      self.renderScheduled = false
      self.stateLock.unlock()
      self.renderFrameOnRenderQueue()
    }
  }

  func dispose() {
    renderQueue.sync {
      self.disposed = true
      self.teardownBackendOnRenderQueue()
    }
    propertyQueue.sync {
      // Wait for all in-flight mpv property calls to finish before Dispose returns.
    }

    stateLock.lock()
    let tid = textureId
    textureId = -1
    renderScheduled = false
    stateLock.unlock()

    if tid >= 0 {
      if Thread.isMainThread {
        registry.unregisterTexture(tid)
      } else {
        DispatchQueue.main.async { [registry] in
          registry.unregisterTexture(tid)
        }
      }
    }
  }

  // MARK: - Backend Setup / Teardown (renderQueue only)

  private func setupBackendOnRenderQueue(_ target: RenderBackend) {
    guard !disposed else { return }
    teardownBackendOnRenderQueue()

    switch target {
    case .none:
      return
    case .opengl:
      if setupOpenGLOnRenderQueue() {
        backend = .opengl
      } else {
        NSLog("IosPipController: OpenGL setup failed, falling back to software renderer")
        if setupSoftwareOnRenderQueue() {
          backend = .software
        }
      }
    case .software:
      if setupSoftwareOnRenderQueue() {
        backend = .software
      }
    }
  }

  private func setupOpenGLOnRenderQueue() -> Bool {
    guard let glCtx = EAGLContext(api: .openGLES3) else {
      NSLog("IosPipController: failed to create EAGLContext(.openGLES3)")
      return false
    }

    var cache: CVOpenGLESTextureCache?
    let cacheStatus = CVOpenGLESTextureCacheCreate(
      kCFAllocatorDefault,
      nil,
      glCtx,
      nil,
      &cache
    )
    guard cacheStatus == kCVReturnSuccess, let texCache = cache else {
      NSLog("IosPipController: CVOpenGLESTextureCacheCreate failed: \(cacheStatus)")
      return false
    }

    EAGLContext.setCurrent(glCtx)
    defer { EAGLContext.setCurrent(nil) }

    var createdCtx: OpaquePointer?
    var glInitParams = sl_mpv_opengl_init_params(
      get_proc_address: openGLESGetProcAddress,
      get_proc_address_ctx: nil
    )

    let status: Int32 = "opengl".withCString { apiPtr in
      withUnsafeMutablePointer(to: &glInitParams) { initPtr in
        var params: [sl_mpv_render_param] = [
          sl_mpv_render_param(
            type: mpvRenderParamApiType,
            data: UnsafeMutableRawPointer(mutating: apiPtr)
          ),
          sl_mpv_render_param(
            type: mpvRenderParamOpenglInitParams,
            data: UnsafeMutableRawPointer(initPtr)
          ),
          sl_mpv_render_param(type: mpvRenderParamInvalid, data: nil),
        ]
        return params.withUnsafeMutableBufferPointer { buf in
          api.create(&createdCtx, mpvHandle, buf.baseAddress!)
        }
      }
    }

    guard status == 0, let ctx = createdCtx else {
      NSLog("IosPipController: mpv_render_context_create(opengl) failed: \(status)")
      CVOpenGLESTextureCacheFlush(texCache, 0)
      return false
    }

    self.glContext = glCtx
    self.textureCache = texCache
    self.renderContext = ctx
    self.glSlots = []
    self.glSlotIndex = 0
    self.glSize = .zero

    api.setUpdateCallback(
      ctx,
      { userData in
        guard let userData = userData else { return }
        let that = Unmanaged<UnifiedVideoOutput>.fromOpaque(userData).takeUnretainedValue()
        that.scheduleRender(force: false)
      },
      UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    )
    return true
  }

  private func setupSoftwareOnRenderQueue() -> Bool {
    var createdCtx: OpaquePointer?
    let status: Int32 = "sw".withCString { apiPtr in
      var params: [sl_mpv_render_param] = [
        sl_mpv_render_param(
          type: mpvRenderParamApiType,
          data: UnsafeMutableRawPointer(mutating: apiPtr)
        ),
        sl_mpv_render_param(type: mpvRenderParamInvalid, data: nil),
      ]
      return params.withUnsafeMutableBufferPointer { buf in
        api.create(&createdCtx, mpvHandle, buf.baseAddress!)
      }
    }

    guard status == 0, let ctx = createdCtx else {
      NSLog("IosPipController: mpv_render_context_create(sw) failed: \(status)")
      return false
    }

    self.renderContext = ctx
    self.swPool = nil
    self.swSize = (0, 0)

    api.setUpdateCallback(
      ctx,
      { userData in
        guard let userData = userData else { return }
        let that = Unmanaged<UnifiedVideoOutput>.fromOpaque(userData).takeUnretainedValue()
        that.scheduleRender(force: false)
      },
      UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    )
    return true
  }

  private func teardownBackendOnRenderQueue() {
    let ctx = renderContext
    let glCtx = glContext
    let cache = textureCache
    let slots = glSlots

    renderContext = nil
    glSlots = []
    glSlotIndex = 0
    glSize = .zero
    swPool = nil
    swSize = (0, 0)

    if let ctx = ctx {
      api.setUpdateCallback(ctx, nil, nil)
    }

    if let glCtx = glCtx {
      EAGLContext.setCurrent(glCtx)
      if let ctx = ctx {
        api.free(ctx)
      }
      for slot in slots {
        slot.destroy(context: glCtx)
      }
      if let cache = cache {
        CVOpenGLESTextureCacheFlush(cache, 0)
      }
      EAGLContext.setCurrent(nil)
    } else if let ctx = ctx {
      api.free(ctx)
    }

    textureCache = nil
    glContext = nil
    backend = .none
  }

  // MARK: - Dimension Discovery (propertyQueue only for mpv_get_property)

  private func queryVideoSizeIfNeeded() {
    stateLock.lock()
    if sizeQueryInFlight {
      stateLock.unlock()
      return
    }
    if let fw = fixedWidth, let fh = fixedHeight, fw > 0, fh > 0 {
      stateLock.unlock()
      renderQueue.async { [weak self] in
        guard let self = self, !self.disposed else { return }
        self.applyVideoSizeOnRenderQueue(CGSize(width: Double(fw), height: Double(fh)))
      }
      return
    }
    sizeQueryInFlight = true
    stateLock.unlock()

    propertyQueue.async { [weak self] in
      guard let self = self else { return }
      var dw: Int64 = 0
      var dh: Int64 = 0
      var rotate: Int64 = 0

      let dwStatus = self.getMpvInt64OnPropertyQueue("video-out-params/dw", out: &dw)
      let dhStatus = self.getMpvInt64OnPropertyQueue("video-out-params/dh", out: &dh)
      _ = self.getMpvInt64OnPropertyQueue("video-out-params/rotate", out: &rotate)

      self.stateLock.lock()
      let fw = self.fixedWidth
      let fh = self.fixedHeight
      self.sizeQueryInFlight = false
      self.stateLock.unlock()

      var finalW: Double = 0
      var finalH: Double = 0
      if let fw = fw, let fh = fh, fw > 0, fh > 0 {
        finalW = Double(fw)
        finalH = Double(fh)
      } else if dwStatus == 0, dhStatus == 0, dw > 0, dh > 0 {
        let rotated = (rotate == 90 || rotate == 270)
        finalW = Double(rotated ? dh : dw)
        finalH = Double(rotated ? dw : dh)
      }

      if finalW > 0 && finalH > 0 {
        let size = CGSize(width: finalW, height: finalH)
        self.renderQueue.async { [weak self] in
          guard let self = self, !self.disposed else { return }
          self.applyVideoSizeOnRenderQueue(size)
          self.renderFrameOnRenderQueue()
        }
      }
    }
  }

  private func getMpvInt64OnPropertyQueue(_ name: String, out: inout Int64) -> Int32 {
    return name.withCString { ptr in
      withUnsafeMutablePointer(to: &out) { outPtr in
        api.getProperty(mpvHandle, ptr, mpvFormatInt64, UnsafeMutableRawPointer(outPtr))
      }
    }
  }

  private func setMpvPropertyOnPropertyQueue(_ name: String, _ value: String) {
    _ = name.withCString { namePtr in
      value.withCString { valPtr in
        api.setPropertyString(mpvHandle, namePtr, valPtr)
      }
    }
  }

  private func applyVideoSizeOnRenderQueue(_ size: CGSize) {
    guard size.width > 0 && size.height > 0 else { return }
    stateLock.lock()
    let tid = textureId
    let changed = reportedSize != size
    if changed {
      reportedSize = size
    }
    stateLock.unlock()

    if changed && tid >= 0 {
      onResize(handle, tid, size)
    }
  }

  // MARK: - Rendering (renderQueue only)

  private func ensureGLSlotsOnRenderQueue(size: CGSize) -> Bool {
    guard let glCtx = glContext, let cache = textureCache else { return false }
    let targetW = max(2, Int(size.width.rounded()) & ~1)
    let targetH = max(2, Int(size.height.rounded()) & ~1)
    let roundedSize = CGSize(width: targetW, height: targetH)

    if glSize == roundedSize && glSlots.count == 4 {
      return true
    }

    for slot in glSlots {
      slot.destroy(context: glCtx)
    }
    glSlots = []
    glSlotIndex = 0
    CVOpenGLESTextureCacheFlush(cache, 0)

    var newSlots: [GLESFrameSlot] = []
    for _ in 0..<4 {
      guard let slot = GLESFrameSlot(
        context: glCtx,
        textureCache: cache,
        width: targetW,
        height: targetH
      ) else {
        break
      }
      newSlots.append(slot)
    }

    guard !newSlots.isEmpty else {
      NSLog("IosPipController: failed to create GLESFrameSlots for \(targetW)x\(targetH)")
      return false
    }

    glSlots = newSlots
    glSize = roundedSize
    return true
  }

  private func ensureSwPoolOnRenderQueue(width: Int, height: Int) -> CVPixelBufferPool? {
    if let pool = swPool, swSize == (width, height) {
      return pool
    }
    let poolAttrs: [String: Any] = [
      kCVPixelBufferPoolMinimumBufferCountKey as String: 4,
    ]
    let pixelBufferAttrs: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    ]
    var pool: CVPixelBufferPool?
    let status = CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      poolAttrs as CFDictionary,
      pixelBufferAttrs as CFDictionary,
      &pool
    )
    guard status == kCVReturnSuccess, let created = pool else {
      NSLog("IosPipController: CVPixelBufferPoolCreate failed: \(status)")
      return nil
    }
    swPool = created
    swSize = (width, height)
    return created
  }

  private func renderFrameOnRenderQueue() {
    guard !disposed, let ctx = renderContext else { return }

    let flags = api.update(ctx)
    let hasUpdate = (flags & mpvRenderUpdateFrame) != 0
    if !hasUpdate && !forceNextRender {
      return
    }

    let size = currentVideoSize
    if size.width <= 0 || size.height <= 0 {
      queryVideoSizeIfNeeded()
      return
    }

    if backend == .opengl && isInBackground {
      // Strictly never execute OpenGL ES work while in iOS background.
      return
    }

    let feedPip = shouldFeedPipLayer(handle)
    let primePip = needsPipPrimeFrame(handle)

    var renderedBuffer: CVPixelBuffer?

    switch backend {
    case .none:
      return

    case .opengl:
      guard let glCtx = glContext, ensureGLSlotsOnRenderQueue(size: size) else {
        return
      }
      let slot = glSlots[glSlotIndex % glSlots.count]
      glSlotIndex = (glSlotIndex + 1) % glSlots.count

      EAGLContext.setCurrent(glCtx)
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), slot.frameBuffer)

      var fbo = sl_mpv_opengl_fbo(
        fbo: Int32(slot.frameBuffer),
        w: Int32(slot.width),
        h: Int32(slot.height),
        internal_format: 0
      )
      let renderStatus: Int32 = withUnsafeMutablePointer(to: &fbo) { fboPtr in
        var params: [sl_mpv_render_param] = [
          sl_mpv_render_param(
            type: mpvRenderParamOpenglFbo,
            data: UnsafeMutableRawPointer(fboPtr)
          ),
          sl_mpv_render_param(type: mpvRenderParamInvalid, data: nil),
        ]
        return params.withUnsafeMutableBufferPointer { buf in
          api.render(ctx, buf.baseAddress!)
        }
      }

      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
      if feedPip || primePip {
        glFinish()
      } else {
        glFlush()
      }
      EAGLContext.setCurrent(nil)

      guard renderStatus == 0 else { return }
      renderedBuffer = slot.pixelBuffer

    case .software:
      // Only downscale when Flutter no longer needs the full-size image.
      let pipOnly = feedPip && (isInBackground || !flutterSurfaceAttached)
      let (swW, swH) = computeCappedEvenSize(
        width: Int(size.width), height: Int(size.height),
        maxEdge: pipOnly ? 640 : Double(max(size.width, size.height))
      )
      guard let pool = ensureSwPoolOnRenderQueue(width: swW, height: swH) else {
        return
      }

      var pbOpt: CVPixelBuffer?
      let allocStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
      guard allocStatus == kCVReturnSuccess, let pb = pbOpt else {
        return
      }

      CVPixelBufferLockBaseAddress(pb, [])
      guard let baseAddress = CVPixelBufferGetBaseAddress(pb) else {
        CVPixelBufferUnlockBaseAddress(pb, [])
        return
      }

      var dims: [Int32] = [Int32(swW), Int32(swH)]
      var stride: Int = CVPixelBufferGetBytesPerRow(pb)
      let renderStatus: Int32 = "bgr0".withCString { fmtPtr in
        dims.withUnsafeMutableBufferPointer { dimBuf in
          withUnsafeMutablePointer(to: &stride) { stridePtr in
            var params: [sl_mpv_render_param] = [
              sl_mpv_render_param(
                type: mpvRenderParamSwSize,
                data: UnsafeMutableRawPointer(dimBuf.baseAddress!)
              ),
              sl_mpv_render_param(
                type: mpvRenderParamSwFormat,
                data: UnsafeMutableRawPointer(mutating: fmtPtr)
              ),
              sl_mpv_render_param(
                type: mpvRenderParamSwStride,
                data: UnsafeMutableRawPointer(stridePtr)
              ),
              sl_mpv_render_param(
                type: mpvRenderParamSwPointer,
                data: baseAddress
              ),
              sl_mpv_render_param(type: mpvRenderParamInvalid, data: nil),
            ]
            return params.withUnsafeMutableBufferPointer { buf in
              api.render(ctx, buf.baseAddress!)
            }
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(pb, [])

      guard renderStatus == 0 else { return }
      renderedBuffer = pb
    }

    guard let pb = renderedBuffer else { return }
    forceNextRender = false

    textureProxy.setPixelBuffer(pb)

    if !isInBackground && flutterSurfaceAttached {
      stateLock.lock()
      let tid = textureId
      stateLock.unlock()
      if tid >= 0 {
        let reg = registry
        DispatchQueue.main.async {
          reg.textureFrameAvailable(tid)
        }
      }
    }

    if feedPip || primePip {
      if let sampleBuffer = makeSampleBuffer(from: pb) {
        onPipSampleBuffer(handle, sampleBuffer)
      }
    }
  }
}

@available(iOS 15.0, *)
private final class IosUnifiedVideoManager: NSObject,
  AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate
{
  private let pipChannel: FlutterMethodChannel
  private let videoChannel: FlutterMethodChannel
  private let registry: FlutterTextureRegistry
  private let api: MpvAPI

  private let outputsLock = NSLock()
  private var outputs: [Int64: UnifiedVideoOutput] = [:]

  // Protected by pipStateLock for cross-thread reads from renderQueue.
  private let pipStateLock = NSLock()
  private var activePipHandleStorage: Int64?
  private var isFeedingPipLayerStorage: Bool = false
  private var hasPrimedPipLayerStorage: Bool = false

  // Main-thread only
  private var displayView: SampleBufferDisplayView?
  private var pipController: AVPictureInPictureController?
  private var pipPossibleObservation: NSKeyValueObservation?
  private var pendingStartResult: FlutterResult?
  private var startTimeoutWorkItem: DispatchWorkItem?
  private var isPlaying: Bool = true
  private var autoStartOnBackground: Bool = false
  private var isPipStarting: Bool = false
  private var isPipActive: Bool = false
  private var restoredToForeground: Bool = false

  init(
    pipChannel: FlutterMethodChannel,
    videoChannel: FlutterMethodChannel,
    registry: FlutterTextureRegistry,
    api: MpvAPI
  ) {
    self.pipChannel = pipChannel
    self.videoChannel = videoChannel
    self.registry = registry
    self.api = api
    super.init()

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - MethodChannel: com.alexmercerind/media_kit_video

  func handleVideoCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "VideoOutputManager.Create":
      guard let args = call.arguments as? [String: Any],
            let handle = parseOptionalInt64(args["handle"]),
            let mpvHandle = OpaquePointer(bitPattern: Int(handle))
      else {
        result(FlutterError(code: "INVALID_ARGS", message: "Invalid handle", details: nil))
        return
      }
      let config = args["configuration"] as? [String: Any]
      let width = parseOptionalInt64(config?["width"])
      let height = parseOptionalInt64(config?["height"])
      let hwAccel = (config?["enableHardwareAcceleration"] as? Bool) ?? true

      outputsLock.lock()
      let previous = outputs.removeValue(forKey: handle)
      outputsLock.unlock()
      if let previous = previous {
        previous.dispose()
      }

      let output = UnifiedVideoOutput(
        handle: handle,
        mpvHandle: mpvHandle,
        width: width,
        height: height,
        enableHardwareAcceleration: hwAccel,
        api: api,
        registry: registry,
        onResize: { [weak self] h, tid, size in
          self?.emitVideoResize(handle: h, textureId: tid, size: size)
        },
        shouldFeedPipLayer: { [weak self] h in
          guard let self = self else { return false }
          self.pipStateLock.lock()
          defer { self.pipStateLock.unlock() }
          return self.activePipHandleStorage == h && self.isFeedingPipLayerStorage
        },
        needsPipPrimeFrame: { [weak self] h in
          guard let self = self else { return false }
          self.pipStateLock.lock()
          defer { self.pipStateLock.unlock() }
          return self.activePipHandleStorage == h && !self.hasPrimedPipLayerStorage
        },
        onPipSampleBuffer: { [weak self] h, sb in
          DispatchQueue.main.async {
            self?.enqueueSampleBufferOnMain(handle: h, sampleBuffer: sb)
          }
        }
      )

      outputsLock.lock()
      outputs[handle] = output
      outputsLock.unlock()

      output.start()
      result(nil)

    case "VideoOutputManager.SetSize":
      guard let args = call.arguments as? [String: Any],
            let handle = parseOptionalInt64(args["handle"])
      else {
        result(nil)
        return
      }
      let width = parseOptionalInt64(args["width"])
      let height = parseOptionalInt64(args["height"])
      if let output = getOutput(handle) {
        output.setSize(width: width, height: height)
      }
      result(nil)

    case "VideoOutputManager.Dispose":
      guard let args = call.arguments as? [String: Any],
            let handle = parseOptionalInt64(args["handle"])
      else {
        result(nil)
        return
      }
      outputsLock.lock()
      let output = outputs.removeValue(forKey: handle)
      outputsLock.unlock()
      if let output = output {
        output.dispose()
      }
      releasePipIfOwner(handle: handle)
      result(nil)

    case "Utils.EnterNativeFullscreen", "Utils.ExitNativeFullscreen":
      result(FlutterMethodNotImplemented)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func emitVideoResize(handle: Int64, textureId: Int64, size: CGSize) {
    let payload: [String: Any] = [
      "handle": handle,
      "id": textureId,
      "rect": [
        "top": 0,
        "left": 0,
        "width": size.width,
        "height": size.height,
      ],
    ]
    let send: () -> Void = { [weak self] in
      self?.videoChannel.invokeMethod("VideoOutput.Resize", arguments: payload)
    }
    if Thread.isMainThread {
      send()
    } else {
      DispatchQueue.main.async(execute: send)
    }
  }

  // MARK: - MethodChannel: com.xycz.simple_live/ios_pip

  func handlePipCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      result(AVPictureInPictureController.isPictureInPictureSupported())

    case "preparePip":
      guard let args = call.arguments as? [String: Any],
            let handle = parseOptionalInt64(args["handle"])
      else {
        result(false)
        return
      }
      let playing = (args["isPlaying"] as? Bool) ?? true
      let autoStart = (args["autoStartOnBackground"] as? Bool) ?? false
      let hwdec = (args["hwdec"] as? String) ?? "auto"
      let prepared = preparePipOnMain(
        handle: handle,
        isPlaying: playing,
        autoStartOnBackground: autoStart,
        hwdec: hwdec
      )
      result(prepared)

    case "startPip":
      guard let args = call.arguments as? [String: Any],
            let handle = parseOptionalInt64(args["handle"])
      else {
        result(false)
        return
      }
      startPipOnMain(handle: handle, result: result)

    case "stopPip":
      if let pip = pipController, pip.isPictureInPictureActive {
        pip.stopPictureInPicture()
      }
      result(nil)

    case "updatePlaybackState":
      if let args = call.arguments as? [String: Any],
         let handle = parseOptionalInt64(args["handle"]) {
        let playing = (args["isPlaying"] as? Bool) ?? isPlaying
        let autoStart = (args["autoStartOnBackground"] as? Bool) ?? autoStartOnBackground
        updatePlaybackStateOnMain(
          handle: handle,
          isPlaying: playing,
          autoStartOnBackground: autoStart
        )
      }
      result(nil)

    case "setFlutterSurfaceAttached":
      if let args = call.arguments as? [String: Any],
         let handle = parseOptionalInt64(args["handle"]),
         let attached = args["attached"] as? Bool,
         let output = getOutput(handle) {
        output.flutterSurfaceAttached = attached
        if attached {
          output.scheduleRender(force: true)
        }
      }
      result(nil)

    case "releasePip":
      if let args = call.arguments as? [String: Any],
         let handle = parseOptionalInt64(args["handle"]) {
        releasePipIfOwner(handle: handle)
      }
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - App Lifecycle (iOS Background GPU Safety)

  @objc private func handleDidEnterBackground() {
    let activeHandle = currentActivePipHandle()
    let pipLive = isPipActive || isPipStarting
    let snapshot = allOutputs()
    for output in snapshot {
      let isPipTarget = pipLive && (activeHandle == output.handle)
      output.handleDidEnterBackground(isPipActiveOrStarting: isPipTarget)
    }
  }

  @objc private func handleWillEnterForeground() {
    let snapshot = allOutputs()
    for output in snapshot {
      output.handleWillEnterForeground()
    }
  }

  // MARK: - PiP Management (Main Thread)

  private func getOutput(_ handle: Int64) -> UnifiedVideoOutput? {
    outputsLock.lock()
    defer { outputsLock.unlock() }
    return outputs[handle]
  }

  private func allOutputs() -> [UnifiedVideoOutput] {
    outputsLock.lock()
    defer { outputsLock.unlock() }
    return Array(outputs.values)
  }

  private func currentActivePipHandle() -> Int64? {
    pipStateLock.lock()
    defer { pipStateLock.unlock() }
    return activePipHandleStorage
  }

  private func findHostView() -> UIView? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    guard let scene = activeScene else { return nil }
    let keyWindow = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
    return keyWindow?.rootViewController?.view
  }

  private func computeHostFrame(size: CGSize) -> CGRect {
    if size.height > size.width {
      return CGRect(x: 0, y: 0, width: 90, height: 160)
    }
    return CGRect(x: 0, y: 0, width: 160, height: 90)
  }

  @discardableResult
  private func preparePipOnMain(
    handle: Int64,
    isPlaying: Bool,
    autoStartOnBackground: Bool,
    hwdec: String
  ) -> Bool {
    guard AVPictureInPictureController.isPictureInPictureSupported(),
          let output = getOutput(handle)
    else {
      return false
    }

    output.savedHwdec = hwdec

    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback)
      try session.setActive(true)
    } catch {
      NSLog("IosPipController: AVAudioSession setup failed: \(error.localizedDescription)")
    }

    self.isPlaying = isPlaying
    self.autoStartOnBackground = autoStartOnBackground

    let videoSize = output.currentVideoSize
    let frame = computeHostFrame(size: videoSize)

    if currentActivePipHandle() == handle,
       let pip = pipController,
       let view = displayView {
      if view.superview == nil, let hostView = findHostView() {
        hostView.addSubview(view)
      }
      view.frame = frame
      pip.canStartPictureInPictureAutomaticallyFromInline = autoStartOnBackground && isPlaying
      primeDisplayLayerIfPossible(handle: handle, output: output)
      pip.invalidatePlaybackState()
      return true
    }

    teardownPipControllerOnMain()

    guard let hostView = findHostView() else {
      NSLog("IosPipController: unable to find host view")
      return false
    }

    let view = SampleBufferDisplayView(frame: frame)
    hostView.addSubview(view)
    displayView = view

    let contentSource = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: view.sampleBufferDisplayLayer,
      playbackDelegate: self
    )
    let pip = AVPictureInPictureController(contentSource: contentSource)
    pip.delegate = self
    pip.requiresLinearPlayback = true
    pip.canStartPictureInPictureAutomaticallyFromInline = autoStartOnBackground && isPlaying
    pipController = pip

    pipStateLock.lock()
    activePipHandleStorage = handle
    isFeedingPipLayerStorage = false
    hasPrimedPipLayerStorage = false
    pipStateLock.unlock()

    isPipStarting = false
    isPipActive = false
    restoredToForeground = false

    primeDisplayLayerIfPossible(handle: handle, output: output)
    pip.invalidatePlaybackState()
    return true
  }

  private func primeDisplayLayerIfPossible(handle: Int64, output: UnifiedVideoOutput) {
    guard let pb = output.latestPixelBuffer,
          let sb = makeSampleBuffer(from: pb)
    else {
      return
    }
    enqueueSampleBufferOnMain(handle: handle, sampleBuffer: sb)
  }

  private func enqueueSampleBufferOnMain(handle: Int64, sampleBuffer: CMSampleBuffer) {
    guard currentActivePipHandle() == handle,
          let displayLayer = displayView?.sampleBufferDisplayLayer
    else {
      return
    }
    if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
      displayLayer.flush()
    }
    guard displayLayer.isReadyForMoreMediaData else {
      return
    }
    displayLayer.enqueue(sampleBuffer)

    pipStateLock.lock()
    let wasPrimed = hasPrimedPipLayerStorage
    hasPrimedPipLayerStorage = true
    pipStateLock.unlock()

    if !wasPrimed {
      pipController?.invalidatePlaybackState()
      attemptStartPipOnMain()
    }
  }

  private func startPipOnMain(handle: Int64, result: @escaping FlutterResult) {
    guard let output = getOutput(handle) else {
      result(false)
      return
    }

    if currentActivePipHandle() != handle || pipController == nil {
      guard preparePipOnMain(
        handle: handle,
        isPlaying: isPlaying,
        autoStartOnBackground: autoStartOnBackground,
        hwdec: output.savedHwdec
      ) else {
        result(false)
        return
      }
    }

    guard let pip = pipController else {
      result(false)
      return
    }

    if pip.isPictureInPictureActive {
      result(true)
      return
    }

    resolveStartResult(false)
    pendingStartResult = result
    isPipStarting = true
    restoredToForeground = false

    pipStateLock.lock()
    isFeedingPipLayerStorage = true
    pipStateLock.unlock()

    primeDisplayLayerIfPossible(handle: handle, output: output)
    pip.invalidatePlaybackState()

    pipStateLock.lock()
    let primed = hasPrimedPipLayerStorage
    pipStateLock.unlock()

    if pip.isPictureInPicturePossible && primed {
      pip.startPictureInPicture()
      // Add safety timeout in case system neither starts nor reports failure.
      scheduleStartTimeout()
      return
    }

    pipPossibleObservation = pip.observe(
      \.isPictureInPicturePossible,
      options: [.new, .initial]
    ) { [weak self] _, _ in
      DispatchQueue.main.async {
        self?.attemptStartPipOnMain()
      }
    }
    scheduleStartTimeout()
    output.scheduleRender(force: true)
    attemptStartPipOnMain()
  }

  private func scheduleStartTimeout() {
    startTimeoutWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      if !self.isPipActive {
        self.pipStateLock.lock()
        self.isFeedingPipLayerStorage = false
        self.pipStateLock.unlock()
        self.isPipStarting = false
      }
      self.resolveStartResult(false)
    }
    startTimeoutWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(3), execute: item)
  }

  private func attemptStartPipOnMain() {
    guard pendingStartResult != nil,
          let pip = pipController,
          !pip.isPictureInPictureActive,
          pip.isPictureInPicturePossible
    else {
      return
    }
    pipStateLock.lock()
    let primed = hasPrimedPipLayerStorage
    pipStateLock.unlock()
    guard primed else { return }

    pipPossibleObservation?.invalidate()
    pipPossibleObservation = nil
    pip.startPictureInPicture()
  }

  private func resolveStartResult(_ value: Bool) {
    startTimeoutWorkItem?.cancel()
    startTimeoutWorkItem = nil
    pipPossibleObservation?.invalidate()
    pipPossibleObservation = nil
    if let cb = pendingStartResult {
      pendingStartResult = nil
      cb(value)
    }
  }

  private func updatePlaybackStateOnMain(
    handle: Int64,
    isPlaying: Bool,
    autoStartOnBackground: Bool
  ) {
    guard currentActivePipHandle() == handle else { return }
    self.isPlaying = isPlaying
    self.autoStartOnBackground = autoStartOnBackground
    if let pip = pipController {
      pip.canStartPictureInPictureAutomaticallyFromInline = autoStartOnBackground && isPlaying
      pip.invalidatePlaybackState()
    }
  }

  private func releasePipIfOwner(handle: Int64) {
    let cleanup = { [weak self] in
      guard let self = self else { return }
      if self.currentActivePipHandle() == handle {
        self.teardownPipControllerOnMain()
      }
    }
    if Thread.isMainThread {
      cleanup()
    } else {
      DispatchQueue.main.async(execute: cleanup)
    }
  }

  private func teardownPipControllerOnMain() {
    resolveStartResult(false)

    pipStateLock.lock()
    activePipHandleStorage = nil
    isFeedingPipLayerStorage = false
    hasPrimedPipLayerStorage = false
    pipStateLock.unlock()

    isPipStarting = false
    isPipActive = false
    restoredToForeground = false

    if let pip = pipController {
      pip.delegate = nil
      if pip.isPictureInPictureActive {
        pip.stopPictureInPicture()
      }
    }
    pipController = nil

    if let view = displayView {
      view.sampleBufferDisplayLayer.flushAndRemoveImage()
      view.removeFromSuperview()
    }
    displayView = nil
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerWillStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    guard let handle = currentActivePipHandle() else { return }
    isPipStarting = true
    pipStateLock.lock()
    isFeedingPipLayerStorage = true
    pipStateLock.unlock()

    if let output = getOutput(handle) {
      primeDisplayLayerIfPossible(handle: handle, output: output)
      if UIApplication.shared.applicationState == .background {
        output.ensureSoftwareForActiveBackgroundPip()
      }
    }

    resolveStartResult(true)
    pipChannel.invokeMethod("onPipWillStart", arguments: ["handle": handle])
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    guard let handle = currentActivePipHandle() else { return }
    isPipActive = true
    isPipStarting = false
    resolveStartResult(true)
    pipChannel.invokeMethod("onPipStarted", arguments: ["handle": handle])
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    let handle = currentActivePipHandle()
    NSLog("IosPipController: failedToStart: \(error.localizedDescription)")
    isPipActive = false
    isPipStarting = false
    pipStateLock.lock()
    isFeedingPipLayerStorage = false
    pipStateLock.unlock()

    resolveStartResult(false)
    pipChannel.invokeMethod(
      "onPipFailed",
      arguments: [
        "handle": handle as Any,
        "error": error.localizedDescription,
      ]
    )
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    restoredToForeground = true
    guard let handle = currentActivePipHandle() else {
      completionHandler(true)
      return
    }

    var completed = false
    let finishOnce = {
      guard !completed else { return }
      completed = true
      completionHandler(true)
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
      finishOnce()
    }

    pipChannel.invokeMethod(
      "onPipRestoreUserInterface",
      arguments: ["handle": handle]
    ) { _ in
      DispatchQueue.main.async {
        finishOnce()
      }
    }
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    let handle = currentActivePipHandle()
    let restored = restoredToForeground
    let inBackground = UIApplication.shared.applicationState == .background

    restoredToForeground = false
    isPipActive = false
    isPipStarting = false
    pipStateLock.lock()
    isFeedingPipLayerStorage = false
    pipStateLock.unlock()

    pipChannel.invokeMethod(
      "onPipStopped",
      arguments: [
        "handle": handle as Any,
        "restored": restored,
        "inBackground": inBackground,
      ]
    )
  }

  // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    isPlaying = playing
    if let pip = pipController {
      pip.canStartPictureInPictureAutomaticallyFromInline = autoStartOnBackground && playing
      pip.invalidatePlaybackState()
    }
    pipChannel.invokeMethod(
      "onSetPlaying",
      arguments: [
        "handle": currentActivePipHandle() as Any,
        "playing": playing,
      ]
    )
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> CMTimeRange {
    return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    return !isPlaying
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {
    // Keep existing resolution & aspect ratio.
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}

@objc public class IosPipPlugin: NSObject, FlutterPlugin {
  private static let channelName = "com.xycz.simple_live/ios_pip"
  private static let videoChannelName = "com.alexmercerind/media_kit_video"

  private let channel: FlutterMethodChannel
  private let videoChannel: FlutterMethodChannel
  private var manager: AnyObject?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let videoChannel = FlutterMethodChannel(
      name: videoChannelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = IosPipPlugin(
      channel: channel,
      videoChannel: videoChannel,
      registry: registrar.textures()
    )
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  init(
    channel: FlutterMethodChannel,
    videoChannel: FlutterMethodChannel,
    registry: FlutterTextureRegistry
  ) {
    self.channel = channel
    self.videoChannel = videoChannel
    super.init()

    if #available(iOS 15.0, *), let api = MpvAPI.load() {
      let unified = IosUnifiedVideoManager(
        pipChannel: channel,
        videoChannel: videoChannel,
        registry: registry,
        api: api
      )
      self.manager = unified
      videoChannel.setMethodCallHandler { [weak unified] call, result in
        guard let unified = unified else {
          result(FlutterMethodNotImplemented)
          return
        }
        unified.handleVideoCall(call, result: result)
      }
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if #available(iOS 15.0, *), let unified = manager as? IosUnifiedVideoManager {
      unified.handlePipCall(call, result: result)
      return
    }
    switch call.method {
    case "isSupported":
      result(false)
    case "stopPip", "updatePlaybackState", "setFlutterSurfaceAttached", "releasePip":
      result(nil)
    default:
      result(false)
    }
  }
}
