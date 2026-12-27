import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Darwin
import Flutter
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

private let mpvRenderParamInvalid: Int32 = 0
private let mpvRenderParamApiType: Int32 = 1
private let mpvRenderParamSwSize: Int32 = 17
private let mpvRenderParamSwFormat: Int32 = 18
private let mpvRenderParamSwStride: Int32 = 19
private let mpvRenderParamSwPointer: Int32 = 20
private let mpvRenderUpdateFrame: UInt64 = 1

private struct MpvRenderAPI {
  let create: MpvRenderContextCreateFn
  let setUpdateCallback: MpvRenderContextSetUpdateCallbackFn
  let update: MpvRenderContextUpdateFn
  let render: MpvRenderContextRenderFn
  let free: MpvRenderContextFreeFn

  static func load() -> MpvRenderAPI? {
    guard
      let createSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_create"),
      let setCallbackSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_set_update_callback"),
      let updateSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_update"),
      let renderSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_render"),
      let freeSym = dlsym(RTLD_DEFAULT_HANDLE, "mpv_render_context_free")
    else {
      return nil
    }
    return MpvRenderAPI(
      create: unsafeBitCast(createSym, to: MpvRenderContextCreateFn.self),
      setUpdateCallback: unsafeBitCast(setCallbackSym, to: MpvRenderContextSetUpdateCallbackFn.self),
      update: unsafeBitCast(updateSym, to: MpvRenderContextUpdateFn.self),
      render: unsafeBitCast(renderSym, to: MpvRenderContextRenderFn.self),
      free: unsafeBitCast(freeSym, to: MpvRenderContextFreeFn.self)
    )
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
    sampleBufferDisplayLayer.videoGravity = .resizeAspect
    backgroundColor = .clear
    isUserInteractionEnabled = false
    isHidden = false
    alpha = 0.01
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    sampleBufferDisplayLayer.videoGravity = .resizeAspect
    backgroundColor = .clear
    isUserInteractionEnabled = false
    isHidden = false
    alpha = 0.01
  }
}

@objc public class IosPipPlugin: NSObject, FlutterPlugin {
  private static let channelName = "com.xycz.simple_live/ios_pip"

  private let channel: FlutterMethodChannel
  private var controller: AnyObject?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = IosPipPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    if #available(iOS 15.0, *) {
      self.controller = IosPipController(channel: channel)
    }
    super.init()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if #available(iOS 15.0, *), let pip = controller as? IosPipController {
      pip.handle(call, result: result)
    } else if call.method == "isSupported" {
      result(false)
    } else if call.method == "detachPip" || call.method == "updatePlaybackState" || call.method == "updateAspectRatio" {
      result(nil)
    } else {
      result(false)
    }
  }
}

@available(iOS 15.0, *)
private final class IosPipController: NSObject,
  AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate
{
  private let channel: FlutterMethodChannel
  private let mpvAPI: MpvRenderAPI?
  private let renderQueue = DispatchQueue(
    label: "com.xycz.simple_live.ios_pip.render",
    qos: .userInitiated
  )
  private let stateLock = NSLock()

  private var renderContext: OpaquePointer?
  private var pixelBufferPool: CVPixelBufferPool?
  private var renderWidth: Int = 0
  private var renderHeight: Int = 0
  private var renderScheduled: Bool = false
  private var isDetaching: Bool = false
  private var forceFirstFrame: Bool = false

  private var displayView: SampleBufferDisplayView?
  private var pipController: AVPictureInPictureController?
  private var pipPossibleObservation: NSKeyValueObservation?

  private var isPlaying: Bool = true
  private var hasEnqueuedFrame: Bool = false
  private var restoredToForeground: Bool = false
  private var didCallStartPip: Bool = false

  private var pendingStartResult: FlutterResult?
  private var startTimeoutWorkItem: DispatchWorkItem?

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    self.mpvAPI = MpvRenderAPI.load()
    super.init()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      result(mpvAPI != nil && AVPictureInPictureController.isPictureInPictureSupported())

    case "attachPip":
      guard let args = call.arguments as? [String: Any],
            let handleNum = args["handle"] as? NSNumber,
            let width = args["width"] as? Int,
            let height = args["height"] as? Int,
            let playing = args["isPlaying"] as? Bool
      else {
        result(false)
        return
      }
      attachPip(
        handle: handleNum.int64Value,
        width: width,
        height: height,
        isPlaying: playing,
        result: result
      )

    case "startPip":
      startPip(result: result)

    case "updatePlaybackState":
      if let args = call.arguments as? [String: Any],
         let playing = args["isPlaying"] as? Bool {
        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          self.isPlaying = playing
          self.pipController?.invalidatePlaybackState()
        }
      }
      result(nil)

    case "updateAspectRatio":
      if let args = call.arguments as? [String: Any],
         let width = args["width"] as? Int,
         let height = args["height"] as? Int,
         width > 0, height > 0 {
        updateAspectRatio(width: width, height: height)
      }
      result(nil)

    case "detachPip":
      detachPip {
        result(nil)
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func computeCappedEvenSize(width: Int, height: Int) -> (Int, Int) {
    let safeW = max(width, 2)
    let safeH = max(height, 2)
    let maxEdge = 640.0
    let w = Double(safeW)
    let h = Double(safeH)
    let scale = min(1.0, maxEdge / max(w, h))
    var outW = Int((w * scale).rounded())
    var outH = Int((h * scale).rounded())
    outW = max(2, outW & ~1)
    outH = max(2, outH & ~1)
    return (outW, outH)
  }

  private func createPixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
    let poolAttrs: [String: Any] = [
      kCVPixelBufferPoolMinimumBufferCountKey as String: 3,
    ]
    let pixelBufferAttrs: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    ]
    var pool: CVPixelBufferPool?
    let status = CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      poolAttrs as CFDictionary,
      pixelBufferAttrs as CFDictionary,
      &pool
    )
    if status != kCVReturnSuccess {
      NSLog("IosPipController: CVPixelBufferPoolCreate failed with status \(status)")
      return nil
    }
    return pool
  }

  private func findHostView() -> UIView? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    guard let scene = activeScene else { return nil }
    let keyWindow = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
    return keyWindow?.rootViewController?.view
  }

  private func computeHostFrame(width: Int, height: Int) -> CGRect {
    if height > width {
      return CGRect(x: 0, y: 0, width: 90, height: 160)
    }
    return CGRect(x: 0, y: 0, width: 160, height: 90)
  }

  private func attachPip(
    handle: Int64,
    width: Int,
    height: Int,
    isPlaying: Bool,
    result: @escaping FlutterResult
  ) {
    guard let api = mpvAPI,
          AVPictureInPictureController.isPictureInPictureSupported(),
          let mpvHandle = OpaquePointer(bitPattern: Int(handle))
    else {
      result(false)
      return
    }

    detachPip { [weak self] in
      guard let self = self else {
        result(false)
        return
      }

      guard let hostView = self.findHostView() else {
        NSLog("IosPipController: unable to find host view")
        result(false)
        return
      }

      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback)
        try session.setActive(true)
      } catch {
        NSLog("IosPipController: AVAudioSession setup failed: \(error.localizedDescription)")
      }

      let (scaledW, scaledH) = self.computeCappedEvenSize(width: width, height: height)
      guard let pool = self.createPixelBufferPool(width: scaledW, height: scaledH) else {
        result(false)
        return
      }

      let displayView = SampleBufferDisplayView(
        frame: self.computeHostFrame(width: scaledW, height: scaledH)
      )
      hostView.addSubview(displayView)
      self.displayView = displayView
      self.isPlaying = isPlaying
      self.hasEnqueuedFrame = false
      self.restoredToForeground = false
      self.didCallStartPip = false

      let contentSource = AVPictureInPictureController.ContentSource(
        sampleBufferDisplayLayer: displayView.sampleBufferDisplayLayer,
        playbackDelegate: self
      )
      let pip = AVPictureInPictureController(contentSource: contentSource)
      pip.delegate = self
      pip.requiresLinearPlayback = true
      pip.canStartPictureInPictureAutomaticallyFromInline = false
      self.pipController = pip

      var createdCtx: OpaquePointer?
      let createStatus: Int32 = "sw".withCString { swPtr in
        var params: [sl_mpv_render_param] = [
          sl_mpv_render_param(
            type: mpvRenderParamApiType,
            data: UnsafeMutableRawPointer(mutating: swPtr)
          ),
          sl_mpv_render_param(type: mpvRenderParamInvalid, data: nil),
        ]
        return params.withUnsafeMutableBufferPointer { buf in
          api.create(&createdCtx, mpvHandle, buf.baseAddress!)
        }
      }

      guard createStatus == 0, let ctx = createdCtx else {
        NSLog("IosPipController: mpv_render_context_create(sw) failed with status \(createStatus)")
        self.teardownViewAndPip()
        result(false)
        return
      }

      self.renderQueue.sync {
        self.isDetaching = false
        self.renderWidth = scaledW
        self.renderHeight = scaledH
        self.pixelBufferPool = pool
        self.renderContext = ctx
        self.forceFirstFrame = true
      }

      self.stateLock.lock()
      self.renderScheduled = false
      self.stateLock.unlock()

      api.setUpdateCallback(
        ctx,
        { userData in
          guard let userData = userData else { return }
          let that = Unmanaged<IosPipController>.fromOpaque(userData).takeUnretainedValue()
          that.scheduleRender()
        },
        UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
      )

      // Kick one initial render in case the video frame is already decoded.
      self.scheduleRender()

      result(true)
    }
  }

  private func scheduleRender() {
    stateLock.lock()
    if renderScheduled {
      stateLock.unlock()
      return
    }
    renderScheduled = true
    stateLock.unlock()

    renderQueue.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      self.renderScheduled = false
      self.stateLock.unlock()
      self.renderFrame()
    }
  }

  private func renderFrame() {
    guard let api = mpvAPI,
          !isDetaching,
          let ctx = renderContext,
          let pool = pixelBufferPool,
          renderWidth > 0,
          renderHeight > 0
    else {
      return
    }

    let flags = api.update(ctx)
    let shouldRender = (flags & mpvRenderUpdateFrame) != 0 || forceFirstFrame
    if !shouldRender {
      return
    }

    var pixelBufferOpt: CVPixelBuffer?
    let allocStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOpt)
    guard allocStatus == kCVReturnSuccess, let pixelBuffer = pixelBufferOpt else {
      return
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
      CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
      return
    }

    var size: [Int32] = [Int32(renderWidth), Int32(renderHeight)]
    var stride: Int = CVPixelBufferGetBytesPerRow(pixelBuffer)

    let renderStatus: Int32 = "bgr0".withCString { fmtPtr in
      size.withUnsafeMutableBufferPointer { sizeBuf in
        withUnsafeMutablePointer(to: &stride) { stridePtr in
          var params: [sl_mpv_render_param] = [
            sl_mpv_render_param(
              type: mpvRenderParamSwSize,
              data: UnsafeMutableRawPointer(sizeBuf.baseAddress!)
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

    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    guard renderStatus == 0 else {
      return
    }

    forceFirstFrame = false

    guard let sampleBuffer = makeSampleBuffer(from: pixelBuffer) else {
      return
    }

    DispatchQueue.main.async { [weak self] in
      guard let self = self, let displayLayer = self.displayView?.sampleBufferDisplayLayer else {
        return
      }
      if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
        displayLayer.flush()
      }
      if displayLayer.isReadyForMoreMediaData {
        displayLayer.enqueue(sampleBuffer)
        if !self.hasEnqueuedFrame {
          self.hasEnqueuedFrame = true
          self.pipController?.invalidatePlaybackState()
          self.attemptStartPip()
        }
      }
    }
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

  private func startPip(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(false)
        return
      }
      guard let pip = self.pipController else {
        result(false)
        return
      }
      if pip.isPictureInPictureActive {
        result(true)
        return
      }

      self.resolveStartResult(false)
      self.pendingStartResult = result
      self.didCallStartPip = false

      self.pipPossibleObservation = pip.observe(
        \.isPictureInPicturePossible,
        options: [.new, .initial]
      ) { [weak self] _, _ in
        DispatchQueue.main.async {
          self?.attemptStartPip()
        }
      }

      let timeoutItem = DispatchWorkItem { [weak self] in
        self?.resolveStartResult(false)
      }
      self.startTimeoutWorkItem = timeoutItem
      DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(3), execute: timeoutItem)

      self.attemptStartPip()
    }
  }

  private func attemptStartPip() {
    guard pendingStartResult != nil,
          !didCallStartPip,
          hasEnqueuedFrame,
          let pip = pipController,
          pip.isPictureInPicturePossible,
          !pip.isPictureInPictureActive
    else {
      return
    }
    didCallStartPip = true
    pip.startPictureInPicture()
  }

  private func resolveStartResult(_ value: Bool) {
    startTimeoutWorkItem?.cancel()
    startTimeoutWorkItem = nil
    pipPossibleObservation?.invalidate()
    pipPossibleObservation = nil
    if let result = pendingStartResult {
      pendingStartResult = nil
      result(value)
    }
  }

  private func updateAspectRatio(width: Int, height: Int) {
    let (scaledW, scaledH) = computeCappedEvenSize(width: width, height: height)
    renderQueue.async { [weak self] in
      guard let self = self, !self.isDetaching else { return }
      if self.renderWidth == scaledW && self.renderHeight == scaledH {
        return
      }
      if let pool = self.createPixelBufferPool(width: scaledW, height: scaledH) {
        self.renderWidth = scaledW
        self.renderHeight = scaledH
        self.pixelBufferPool = pool
        self.forceFirstFrame = true
      }
    }
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let displayView = self.displayView else { return }
      displayView.frame = self.computeHostFrame(width: scaledW, height: scaledH)
      self.pipController?.invalidatePlaybackState()
    }
  }

  private func teardownViewAndPip() {
    resolveStartResult(false)
    if let pip = pipController {
      if pip.isPictureInPictureActive {
        pip.stopPictureInPicture()
      }
      pip.delegate = nil
    }
    pipController = nil
    if let view = displayView {
      view.sampleBufferDisplayLayer.flushAndRemoveImage()
      view.removeFromSuperview()
    }
    displayView = nil
    hasEnqueuedFrame = false
    didCallStartPip = false
    restoredToForeground = false
  }

  private func detachPip(completion: @escaping () -> Void) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        completion()
        return
      }

      self.resolveStartResult(false)

      var ctxToFree: OpaquePointer?
      self.renderQueue.sync {
        self.isDetaching = true
        ctxToFree = self.renderContext
      }

      if let api = self.mpvAPI, let ctx = ctxToFree {
        api.setUpdateCallback(ctx, nil, nil)
      }

      self.renderQueue.sync {
        self.pixelBufferPool = nil
        self.renderContext = nil
        self.renderWidth = 0
        self.renderHeight = 0
        self.forceFirstFrame = false
        if let api = self.mpvAPI, let ctx = ctxToFree {
          api.free(ctx)
        }
      }

      self.stateLock.lock()
      self.renderScheduled = false
      self.stateLock.unlock()

      self.teardownViewAndPip()
      completion()
    }
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    resolveStartResult(true)
    channel.invokeMethod("onPipStarted", arguments: nil)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    NSLog("IosPipController: failedToStart: \(error.localizedDescription)")
    resolveStartResult(false)
    channel.invokeMethod(
      "onPipFailed",
      arguments: ["error": error.localizedDescription]
    )
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    restoredToForeground = true
    completionHandler(true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    let restored = restoredToForeground
    let inBackground = UIApplication.shared.applicationState == .background
    restoredToForeground = false
    channel.invokeMethod(
      "onPipStopped",
      arguments: [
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
    channel.invokeMethod("onSetPlaying", arguments: ["playing": playing])
    pipController?.invalidatePlaybackState()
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
    // Keep capped SW render size for performance & battery efficiency.
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}
