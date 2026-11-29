@preconcurrency import AVFoundation
import AudioToolbox
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import VideoToolbox

enum NativeMediaError: LocalizedError {
  case metalUnavailable
  case hardwareEncoderUnavailable
  case unsupportedSource(String)
  case unsupportedContainer
  case setupFailed(String)
  case readingFailed(String)
  case writingFailed(String)
  case cancelled
  case validationFailed(String)

  var errorDescription: String? {
    switch self {
    case .metalUnavailable:
      return "找不到可用的 Metal GPU。"
    case .hardwareEncoderUnavailable:
      return "Apple 硬體 HEVC 編碼器目前不可用；為避免回退 CPU，已停止處理。"
    case .unsupportedSource(let reason):
      return "原生硬體管線不支援此素材：\(reason)"
    case .unsupportedContainer:
      return "原生硬體管線目前支援 MP4 與 MOV。"
    case .setupFailed(let reason):
      return "無法建立原生轉檔管線：\(reason)"
    case .readingFailed(let reason):
      return "讀取影片失敗：\(reason)"
    case .writingFailed(let reason):
      return "寫入影片失敗：\(reason)"
    case .cancelled:
      return "已停止原生硬體轉檔。"
    case .validationFailed(let reason):
      return "輸出驗證失敗：\(reason)"
    }
  }
}

private final class NativeAudioPipeline: @unchecked Sendable {
  let output: AVAssetReaderTrackOutput
  let input: AVAssetWriterInput

  init(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput) {
    self.output = output
    self.input = input
  }
}

private final class NativeActiveSession: @unchecked Sendable {
  let reader: AVAssetReader
  let writer: AVAssetWriter

  init(reader: AVAssetReader, writer: AVAssetWriter) {
    self.reader = reader
    self.writer = writer
  }
}

private struct HardwareEncoderCapabilities {
  let verified: Bool
  let recommendedParallelizationLimit: Int
}

private final class NativePumpContext: @unchecked Sendable {
  let reader: AVAssetReader
  let writer: AVAssetWriter
  let videoOutput: AVAssetReaderTrackOutput
  let videoInput: AVAssetWriterInput
  let adaptor: AVAssetWriterInputPixelBufferAdaptor
  let audioPipelines: [NativeAudioPipeline]
  let imageContext: CIContext?
  let sourceTransform: CGAffineTransform
  let outputSize: CGSize
  let outputColorSpace: CGColorSpace
  let canAppendSourcePixelBuffersDirectly: Bool
  let pixelBufferAllocationAttributes: CFDictionary
  let duration: Double?
  let resourceUsageMode: ResourceUsageMode
  let progress: (Double) -> Void

  init(
    reader: AVAssetReader,
    writer: AVAssetWriter,
    videoOutput: AVAssetReaderTrackOutput,
    videoInput: AVAssetWriterInput,
    adaptor: AVAssetWriterInputPixelBufferAdaptor,
    audioPipelines: [NativeAudioPipeline],
    imageContext: CIContext?,
    sourceTransform: CGAffineTransform,
    outputSize: CGSize,
    outputColorSpace: CGColorSpace,
    canAppendSourcePixelBuffersDirectly: Bool,
    duration: Double?,
    resourceUsageMode: ResourceUsageMode,
    progress: @escaping (Double) -> Void
  ) {
    self.reader = reader
    self.writer = writer
    self.videoOutput = videoOutput
    self.videoInput = videoInput
    self.adaptor = adaptor
    self.audioPipelines = audioPipelines
    self.imageContext = imageContext
    self.sourceTransform = sourceTransform
    self.outputSize = outputSize
    self.outputColorSpace = outputColorSpace
    self.canAppendSourcePixelBuffersDirectly = canAppendSourcePixelBuffersDirectly
    self.pixelBufferAllocationAttributes = [
      kCVPixelBufferPoolAllocationThresholdKey as String:
        resourceUsageMode.maximumInFlightFrames
    ] as CFDictionary
    self.duration = duration
    self.resourceUsageMode = resourceUsageMode
    self.progress = progress
  }
}

private final class NativePumpCoordinator: @unchecked Sendable {
  private let lock = NSLock()
  private let continuation: CheckedContinuation<Void, Error>
  private let pump: NativePumpContext
  private var remainingInputs: Int
  private var hasCompleted = false
  private var monitor: DispatchSourceTimer?

  init(
    continuation: CheckedContinuation<Void, Error>,
    pump: NativePumpContext,
    inputCount: Int
  ) {
    self.continuation = continuation
    self.pump = pump
    self.remainingInputs = inputCount
  }

  var isComplete: Bool {
    lock.lock()
    defer { lock.unlock() }
    return hasCompleted
  }

  func installMonitor(_ timer: DispatchSourceTimer) {
    lock.lock()
    if hasCompleted {
      lock.unlock()
      timer.resume()
      timer.cancel()
      return
    }
    monitor = timer
    lock.unlock()
    timer.resume()
  }

  func finishInput() {
    lock.lock()
    guard !hasCompleted else {
      lock.unlock()
      return
    }
    remainingInputs -= 1
    let shouldFinishWriter = remainingInputs == 0
    lock.unlock()

    guard shouldFinishWriter else { return }
    pump.writer.finishWriting { [self] in
      guard pump.writer.status == .completed else {
        fail(
          NativeMediaError.writingFailed(
            pump.writer.error?.localizedDescription ?? "輸出未完成"
          ))
        return
      }
      pump.progress(1)
      complete(with: .success(()))
    }
  }

  func fail(_ error: Error) {
    lock.lock()
    guard !hasCompleted else {
      lock.unlock()
      return
    }
    hasCompleted = true
    let timer = monitor
    monitor = nil
    lock.unlock()

    timer?.cancel()
    pump.reader.cancelReading()
    pump.writer.cancelWriting()
    continuation.resume(throwing: error)
  }

  private func complete(with result: Result<Void, Error>) {
    lock.lock()
    guard !hasCompleted else {
      lock.unlock()
      return
    }
    hasCompleted = true
    let timer = monitor
    monitor = nil
    lock.unlock()

    timer?.cancel()
    continuation.resume(with: result)
  }
}

final class NativeMediaService: @unchecked Sendable {
  private let lock = NSLock()
  private let pauseCondition = NSCondition()
  private var activeSessions: [UUID: NativeActiveSession] = [:]
  private var cancellationRequested = false
  private var pauseRequested = false
  private let useVideoToolboxPreprocessing: Bool
  private let useHighSpeedTuning: Bool

  let metalDevice: MTLDevice?
  let hardwareEncoderVerified: Bool
  let hardwareMain10EncoderVerified: Bool
  let recommendedParallelEncoderSessions: Int

  init(
    useVideoToolboxPreprocessing: Bool = true,
    useHighSpeedTuning: Bool = true
  ) {
    self.useVideoToolboxPreprocessing = useVideoToolboxPreprocessing
    self.useHighSpeedTuning = useHighSpeedTuning
    let device = MTLCreateSystemDefaultDevice()
    metalDevice = device
    let main =
      device.map {
        Self.hardwareHEVCCapabilities(device: $0, profile: kVTProfileLevel_HEVC_Main_AutoLevel)
      } ?? HardwareEncoderCapabilities(verified: false, recommendedParallelizationLimit: 1)
    let main10 =
      device.map {
        Self.hardwareHEVCCapabilities(device: $0, profile: kVTProfileLevel_HEVC_Main10_AutoLevel)
      } ?? HardwareEncoderCapabilities(verified: false, recommendedParallelizationLimit: 1)
    hardwareEncoderVerified = main.verified
    hardwareMain10EncoderVerified = main10.verified
    recommendedParallelEncoderSessions = min(
      4,
      max(1, min(main.recommendedParallelizationLimit, main10.recommendedParallelizationLimit))
    )
  }

  var isAvailable: Bool { metalDevice != nil && hardwareEncoderVerified }
  var hardwareName: String { metalDevice?.name ?? "無可用 Metal GPU" }

  func prepareForBatch() {
    lock.lock()
    if activeSessions.isEmpty {
      cancellationRequested = false
    }
    lock.unlock()
    resumeActiveProcesses()
  }

  func pauseActiveProcesses() {
    pauseCondition.lock()
    pauseRequested = true
    pauseCondition.unlock()
  }

  func resumeActiveProcesses() {
    pauseCondition.lock()
    pauseRequested = false
    pauseCondition.broadcast()
    pauseCondition.unlock()
  }

  func cancelActiveProcess() {
    lock.lock()
    cancellationRequested = true
    let sessions = Array(activeSessions.values)
    lock.unlock()
    resumeActiveProcesses()
    for session in sessions {
      session.reader.cancelReading()
      session.writer.cancelWriting()
    }
  }

  private func waitWhilePaused() -> Bool {
    pauseCondition.lock()
    while pauseRequested {
      pauseCondition.wait()
    }
    pauseCondition.unlock()
    return isCancellationRequested()
  }

  func probe(_ url: URL) async throws -> VideoMetadata {
    let asset = AVURLAsset(url: url)
    let readable = try await asset.load(.isReadable)
    guard readable else { throw NativeMediaError.unsupportedSource("AVFoundation 無法讀取檔案") }
    let duration = try await asset.load(.duration)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    guard let videoTrack = videoTracks.first else {
      throw NativeMediaError.unsupportedSource("找不到影像軌")
    }

    let naturalSize = try await videoTrack.load(.naturalSize)
    let transform = try await videoTrack.load(.preferredTransform)
    let frameRate = try await videoTrack.load(.nominalFrameRate)
    let descriptions = try await videoTrack.load(.formatDescriptions)
    let format = descriptions.first
    let codec = format.map { Self.codecName(CMFormatDescriptionGetMediaSubType($0)) }
    let extensions: NSDictionary?
    if let format, let values = CMFormatDescriptionGetExtensions(format) {
      extensions = values as NSDictionary
    } else {
      extensions = nil
    }
    let primaries = extensions?[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
    let transfer = extensions?[kCMFormatDescriptionExtension_TransferFunction as String] as? String
    let matrix = extensions?[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
    let bitDepth =
      extensions?[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber
    let detectedBits =
      bitDepth?.intValue ?? Self.bitDepthFromCodecConfiguration(extensions, codec: codec)
    let pixelFormat = detectedBits.map { $0 > 8 ? "native-\($0)-bit" : "native-8-bit" }

    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    let subtitleTracks = try await asset.loadTracks(withMediaType: .subtitle)
    let textTracks = try await asset.loadTracks(withMediaType: .text)
    let captionTracks = try await asset.loadTracks(withMediaType: .closedCaption)

    return VideoMetadata(
      duration: duration.isNumeric ? duration.seconds : nil,
      width: Int(abs(naturalSize.width).rounded()),
      height: Int(abs(naturalSize.height).rounded()),
      codec: codec,
      pixelFormat: pixelFormat,
      colorTransfer: Self.normalizedTransferFunction(transfer),
      colorPrimaries: primaries,
      colorMatrix: matrix,
      frameRate: frameRate > 0 ? Double(frameRate) : nil,
      rotationDegrees: Self.rotationDegrees(from: transform),
      audioStreamCount: audioTracks.count,
      subtitleStreamCount: subtitleTracks.count + textTracks.count + captionTracks.count
    )
  }

  func transcode(
    input: URL,
    output: URL,
    settings: CompressionSettings,
    inputMetadata: VideoMetadata,
    duration: Double?,
    progress: @escaping (Double) -> Void
  ) async throws {
    guard let metalDevice else { throw NativeMediaError.metalUnavailable }
    guard hardwareEncoderVerified else { throw NativeMediaError.hardwareEncoderUnavailable }
    guard settings.videoEncoder == .hevcVideoToolbox else {
      throw NativeMediaError.unsupportedSource("所選編碼器不是內建的 Apple HEVC 硬體編碼器")
    }
    guard settings.container == .mp4 || settings.container == .mov else {
      throw NativeMediaError.unsupportedContainer
    }
    let highBitDepth = Self.shouldUseHighBitDepth(settings: settings, input: inputMetadata)
    if highBitDepth && !hardwareMain10EncoderVerified {
      throw NativeMediaError.unsupportedSource("這台 Mac 無法建立 HEVC Main10 硬體編碼器")
    }

    let asset = AVURLAsset(url: input)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    guard let videoTrack = videoTracks.first else {
      throw NativeMediaError.unsupportedSource("找不到影像軌")
    }
    let sourceTransform = try await videoTrack.load(.preferredTransform)
    let naturalSize = try await videoTrack.load(.naturalSize)
    let sourceFrameRate = try await videoTrack.load(.nominalFrameRate)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    let outputSize = Self.outputSize(
      naturalSize: naturalSize,
      transform: sourceTransform,
      target: settings.targetDimensions
    )

    let reader = try AVAssetReader(asset: asset)
    let writer = try AVAssetWriter(
      outputURL: output,
      fileType: settings.container == .mov ? .mov : .mp4
    )
    writer.directoryForTemporaryFiles = FileManager.default.temporaryDirectory
    if let duration, duration > 0 {
      writer.overallDurationHint = CMTime(seconds: duration, preferredTimescale: 600)
    }
    writer.shouldOptimizeForNetworkUse = settings.optimizeForNetworkUse
    if settings.preserveMetadata {
      writer.metadata = try await asset.load(.commonMetadata)
    }

    let decoderProperties: [String: Any] = [
      kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true
    ]
    let readerPixelFormat =
      inputMetadata.isHigherThanEightBit
      ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let videoReaderSettings: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat,
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      AVVideoDecompressionPropertiesKey: decoderProperties,
    ]
    let videoOutput = AVAssetReaderTrackOutput(
      track: videoTrack, outputSettings: videoReaderSettings)
    videoOutput.alwaysCopiesSampleData = false
    guard reader.canAdd(videoOutput) else {
      throw NativeMediaError.setupFailed("無法加入系統影像解碼輸出")
    }
    reader.add(videoOutput)

    let videoWriterSettings = makeVideoWriterSettings(
      size: outputSize,
      settings: settings,
      frameRate: sourceFrameRate,
      duration: duration,
      highBitDepth: highBitDepth,
      inputMetadata: inputMetadata
    )
    guard writer.canApply(outputSettings: videoWriterSettings, forMediaType: .video) else {
      throw NativeMediaError.hardwareEncoderUnavailable
    }
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterSettings)
    videoInput.expectsMediaDataInRealTime = false
    guard writer.canAdd(videoInput) else {
      throw NativeMediaError.setupFailed("無法加入 HEVC 硬體編碼輸入")
    }
    writer.add(videoInput)

    let writerPixelFormat =
      highBitDepth
      ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let outputColorSpace = Self.videoColorSpace(from: inputMetadata)
    let sourceDimensionsMatchOutput =
      Int(naturalSize.width.rounded()) == Int(outputSize.width.rounded())
      && Int(naturalSize.height.rounded()) == Int(outputSize.height.rounded())
    let canAppendSourcePixelBuffersDirectly =
      sourceTransform.isIdentity
      && (useVideoToolboxPreprocessing
        || (readerPixelFormat == writerPixelFormat && sourceDimensionsMatchOutput))
    // AVAssetWriter/VideoToolbox can perform the required YUV scaling and bit-depth transfer
    // inside the encoder. Supplying the decoder's IOSurface directly avoids an RGB
    // intermediate and a second full-resolution pixel-buffer allocation for every frame.
    let pixelBufferAttributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: writerPixelFormat,
      kCVPixelBufferWidthKey as String: Int(outputSize.width),
      kCVPixelBufferHeightKey as String: Int(outputSize.height),
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: videoInput,
      sourcePixelBufferAttributes: canAppendSourcePixelBuffersDirectly ? nil : pixelBufferAttributes
    )

    var audioPipelines: [NativeAudioPipeline] = []
    for track in audioTracks {
      if let pipeline = try await makeAudioPipeline(
        track: track,
        settings: settings,
        reader: reader,
        writer: writer
      ) {
        audioPipelines.append(pipeline)
      }
    }

    let sessionID = registerActive(reader: reader, writer: writer)
    defer { unregisterActive(sessionID) }
    guard writer.startWriting() else {
      throw NativeMediaError.writingFailed(writer.error?.localizedDescription ?? "無法開始寫入")
    }
    guard reader.startReading() else {
      writer.cancelWriting()
      let reason = reader.error?.localizedDescription ?? "系統解碼器無法啟動"
      throw NativeMediaError.readingFailed("系統解碼器無法啟動：\(reason)")
    }
    writer.startSession(atSourceTime: .zero)

    let context =
      canAppendSourcePixelBuffersDirectly
      ? nil
      : CIContext(
        mtlDevice: metalDevice,
        options: [
          .cacheIntermediates: false,
          .priorityRequestLow: settings.resourceUsageMode.usesLowPriorityGPU,
          .workingFormat: highBitDepth ? CIFormat.RGBAh : CIFormat.RGBA8,
          .workingColorSpace: Self.workingColorSpace(
            from: inputMetadata,
            highBitDepth: highBitDepth
          ),
        ]
      )
    defer {
      context?.clearCaches()
      context?.reclaimResources()
    }

    do {
      try await pumpMedia(
        reader: reader,
        writer: writer,
        videoOutput: videoOutput,
        videoInput: videoInput,
        adaptor: adaptor,
        audioPipelines: audioPipelines,
        context: context,
        sourceTransform: sourceTransform,
        outputSize: outputSize,
        outputColorSpace: outputColorSpace,
        canAppendSourcePixelBuffersDirectly: canAppendSourcePixelBuffersDirectly,
        duration: duration,
        resourceUsageMode: settings.resourceUsageMode,
        progress: progress
      )
    } catch {
      reader.cancelReading()
      writer.cancelWriting()
      throw error
    }
  }

  func validate(output: URL, against input: VideoJob, settings: CompressionSettings) async throws
    -> VideoMetadata
  {
    let values = try output.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard values.isRegularFile == true, (values.fileSize ?? 0) > 1_024 else {
      throw NativeMediaError.validationFailed("輸出不存在或內容為空")
    }
    let metadata = try await probe(output)
    guard metadata.codec == "hevc" else {
      throw NativeMediaError.validationFailed("輸出不是 HEVC")
    }
    if let dimensions = settings.targetDimensions,
      let display = metadata.displayDimensions
    {
      if max(display.width, display.height) > dimensions.long
        || min(display.width, display.height) > dimensions.short
      {
        throw NativeMediaError.validationFailed("解析度超過設定上限")
      }
    }
    if input.metadata.audioStreamCount > 0 && metadata.audioStreamCount == 0 {
      throw NativeMediaError.validationFailed("來源含有音訊，但輸出沒有音軌")
    }
    if Self.shouldUseHighBitDepth(settings: settings, input: input.metadata),
      !metadata.isHigherThanEightBit
    {
      throw NativeMediaError.validationFailed("輸出未保留 10-bit 位深")
    }
    if input.metadata.isHDR && !metadata.isHDR {
      throw NativeMediaError.validationFailed("輸出未保留 HDR／HLG 轉換函數")
    }
    if let sourceDuration = input.metadata.duration,
      let outputDuration = metadata.duration,
      sourceDuration > 2,
      abs(sourceDuration - outputDuration) > max(2, sourceDuration * 0.03)
    {
      throw NativeMediaError.validationFailed("輸出時長與來源不一致")
    }
    return metadata
  }

  private func makeVideoWriterSettings(
    size: CGSize,
    settings: CompressionSettings,
    frameRate: Float,
    duration: Double?,
    highBitDepth: Bool,
    inputMetadata: VideoMetadata
  ) -> [String: Any] {
    let requestsHighSpeed =
      settings.resourceUsageMode == .maximum || settings.speed == .fastest
      || settings.speed == .fast
    var compression: [String: Any] = [
      AVVideoProfileLevelKey: highBitDepth
        ? kVTProfileLevel_HEVC_Main10_AutoLevel
        : kVTProfileLevel_HEVC_Main_AutoLevel,
      AVVideoAllowFrameReorderingKey:
        useHighSpeedTuning
        ? !requestsHighSpeed
        : (settings.speed != .fastest && settings.resourceUsageMode != .maximum),
      AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded())),
      kVTCompressionPropertyKey_RealTime as String: false,
      kVTCompressionPropertyKey_MaximizePowerEfficiency as String:
        settings.resourceUsageMode == .responsive,
      kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String:
        requestsHighSpeed,
      kVTCompressionPropertyKey_PixelTransferProperties as String: [
        kVTPixelTransferPropertyKey_ScalingMode as String: kVTScalingMode_Normal,
        kVTPixelTransferPropertyKey_RealTime as String:
          settings.resourceUsageMode == .maximum,
      ],
    ]
    if let duration, duration > 0 {
      compression[kVTCompressionPropertyKey_ExpectedDuration as String] = duration
    }
    if settings.rateControl == .averageBitrate {
      let average = max(100_000, Int(settings.targetVideoBitrateMbps * 1_000_000))
      let maximumBytesPerSecond = max(average, Int(settings.maxVideoBitrateMbps * 1_000_000)) / 8
      compression[kVTCompressionPropertyKey_AverageBitRate as String] = average
      compression[kVTCompressionPropertyKey_DataRateLimits as String] = [maximumBytesPerSecond, 1]
    } else {
      compression[kVTCompressionPropertyKey_Quality as String] =
        Float(min(100, max(0, settings.hardwareQuality))) / 100
    }

    let encoderSpecification: [String: Any] = [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
      kVTVideoEncoderSpecification_PreferredEncoderGPURegistryID as String: metalDevice?.registryID
        ?? 0,
    ]
    var output: [String: Any] = [
      AVVideoCodecKey: AVVideoCodecType.hevc,
      AVVideoWidthKey: Int(size.width),
      AVVideoHeightKey: Int(size.height),
      AVVideoScalingModeKey: AVVideoScalingModeResize,
      AVVideoCompressionPropertiesKey: compression,
      AVVideoEncoderSpecificationKey: encoderSpecification,
    ]
    let colorProperties = Self.videoColorProperties(from: inputMetadata)
    if !colorProperties.isEmpty {
      output[AVVideoColorPropertiesKey] = colorProperties
    }
    return output
  }

  private func makeAudioPipeline(
    track: AVAssetTrack,
    settings: CompressionSettings,
    reader: AVAssetReader,
    writer: AVAssetWriter
  ) async throws -> NativeAudioPipeline? {
    let descriptions = try await track.load(.formatDescriptions)
    let formatHint = descriptions.first

    let readerSettings: [String: Any]?
    let writerSettings: [String: Any]?
    if settings.audioCodec == .copy {
      readerSettings = nil
      writerSettings = nil
    } else {
      readerSettings = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsNonInterleaved: false,
      ]
      var sampleRate = 48_000.0
      var channelCount = 2
      if let formatHint,
        let basic = CMAudioFormatDescriptionGetStreamBasicDescription(formatHint)
      {
        if basic.pointee.mSampleRate > 0 { sampleRate = basic.pointee.mSampleRate }
        if basic.pointee.mChannelsPerFrame > 0 {
          channelCount = Int(basic.pointee.mChannelsPerFrame)
        }
      }
      writerSettings = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: channelCount,
        AVEncoderBitRateKey: settings.audioBitrateKbps * 1_000,
      ]
    }

    let output = AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings)
    output.alwaysCopiesSampleData = false
    let input = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: writerSettings,
      sourceFormatHint: settings.audioCodec == .copy ? formatHint : nil
    )
    input.expectsMediaDataInRealTime = false
    guard reader.canAdd(output), writer.canAdd(input) else { return nil }
    reader.add(output)
    writer.add(input)
    return NativeAudioPipeline(output: output, input: input)
  }

  private func pumpMedia(
    reader: AVAssetReader,
    writer: AVAssetWriter,
    videoOutput: AVAssetReaderTrackOutput,
    videoInput: AVAssetWriterInput,
    adaptor: AVAssetWriterInputPixelBufferAdaptor,
    audioPipelines: [NativeAudioPipeline],
    context: CIContext?,
    sourceTransform: CGAffineTransform,
    outputSize: CGSize,
    outputColorSpace: CGColorSpace,
    canAppendSourcePixelBuffersDirectly: Bool,
    duration: Double?,
    resourceUsageMode: ResourceUsageMode,
    progress: @escaping (Double) -> Void
  ) async throws {
    let pump = NativePumpContext(
      reader: reader,
      writer: writer,
      videoOutput: videoOutput,
      videoInput: videoInput,
      adaptor: adaptor,
      audioPipelines: audioPipelines,
      imageContext: context,
      sourceTransform: sourceTransform,
      outputSize: outputSize,
      outputColorSpace: outputColorSpace,
      canAppendSourcePixelBuffersDirectly: canAppendSourcePixelBuffersDirectly,
      duration: duration,
      resourceUsageMode: resourceUsageMode,
      progress: progress
    )
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let qos: DispatchQoS.QoSClass = resourceUsageMode == .responsive ? .utility : .userInitiated
      let queue = DispatchQueue(
        label: "VideoArchiveCompressor.NativeMediaPump",
        qos: DispatchQoS(qosClass: qos, relativePriority: 0)
      )
      let coordinator = NativePumpCoordinator(
        continuation: continuation,
        pump: pump,
        inputCount: 1 + pump.audioPipelines.count
      )
      var lastProgressReportUptime: TimeInterval = 0

      pump.videoInput.requestMediaDataWhenReady(on: queue) { [weak self, pump, coordinator] in
        guard let self, !coordinator.isComplete else { return }
        while pump.videoInput.isReadyForMoreMediaData {
          if self.waitWhilePaused() {
            coordinator.fail(NativeMediaError.cancelled)
            return
          }
          if self.isCancellationRequested() {
            coordinator.fail(NativeMediaError.cancelled)
            return
          }
          guard let sample = pump.videoOutput.copyNextSampleBuffer() else {
            if pump.reader.status == .failed {
              coordinator.fail(
                NativeMediaError.readingFailed(
                  pump.reader.error?.localizedDescription ?? "未知錯誤"
                ))
            } else {
              pump.videoInput.markAsFinished()
              coordinator.finishInput()
            }
            return
          }

          do {
            let time = try Self.renderAndAppendFrame(sample, pump: pump)
            if let duration = pump.duration, duration > 0, time.isNumeric {
              let value = min(0.999, max(0, time.seconds / duration))
              let now = ProcessInfo.processInfo.systemUptime
              if lastProgressReportUptime == 0 || now - lastProgressReportUptime >= 0.2
                || value >= 0.999
              {
                pump.progress(value)
                lastProgressReportUptime = now
              }
            }
          } catch {
            coordinator.fail(error)
            return
          }
        }
      }

      for pipeline in pump.audioPipelines {
        pipeline.input.requestMediaDataWhenReady(on: queue) { [weak self, pump, coordinator] in
          guard let self, !coordinator.isComplete else { return }
          while pipeline.input.isReadyForMoreMediaData {
            if self.waitWhilePaused() {
              coordinator.fail(NativeMediaError.cancelled)
              return
            }
            if self.isCancellationRequested() {
              coordinator.fail(NativeMediaError.cancelled)
              return
            }
            guard let sample = pipeline.output.copyNextSampleBuffer() else {
              if pump.reader.status == .failed {
                coordinator.fail(
                  NativeMediaError.readingFailed(
                    pump.reader.error?.localizedDescription ?? "未知錯誤"
                  ))
              } else {
                pipeline.input.markAsFinished()
                coordinator.finishInput()
              }
              return
            }
            guard pipeline.input.append(sample) else {
              coordinator.fail(
                NativeMediaError.writingFailed(
                  pump.writer.error?.localizedDescription ?? "無法加入音訊"
                ))
              return
            }
          }
        }
      }

      let monitor = DispatchSource.makeTimerSource(queue: queue)
      monitor.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
      monitor.setEventHandler { [weak self, pump, coordinator] in
        guard let self, !coordinator.isComplete else { return }
        if self.isCancellationRequested() || pump.reader.status == .cancelled
          || pump.writer.status == .cancelled
        {
          coordinator.fail(NativeMediaError.cancelled)
        } else if pump.reader.status == .failed {
          coordinator.fail(
            NativeMediaError.readingFailed(
              pump.reader.error?.localizedDescription ?? "未知錯誤"
            ))
        } else if pump.writer.status == .failed {
          coordinator.fail(
            NativeMediaError.writingFailed(
              pump.writer.error?.localizedDescription ?? "未知錯誤"
            ))
        }
      }
      coordinator.installMonitor(monitor)
    }
  }

  private static func renderAndAppendFrame(
    _ sample: CMSampleBuffer,
    pump: NativePumpContext
  ) throws -> CMTime {
    try autoreleasepool {
      guard let sourceBuffer = CMSampleBufferGetImageBuffer(sample) else {
        throw NativeMediaError.writingFailed("無法取得來源像素緩衝區")
      }
      let time = CMSampleBufferGetPresentationTimeStamp(sample)

      if pump.canAppendSourcePixelBuffersDirectly {
        guard pump.adaptor.append(sourceBuffer, withPresentationTime: time) else {
          throw NativeMediaError.writingFailed(
            pump.writer.error?.localizedDescription ?? "無法直接加入來源影格"
          )
        }
        return time
      }

      guard let pool = pump.adaptor.pixelBufferPool else {
        throw NativeMediaError.writingFailed("無法取得 Metal 輸出像素緩衝區")
      }
      let destinationBuffer = try makeBoundedPixelBuffer(pool: pool, pump: pump)

      CVBufferPropagateAttachments(sourceBuffer, destinationBuffer)
      CVBufferSetAttachment(
        destinationBuffer,
        kCVImageBufferCGColorSpaceKey,
        pump.outputColorSpace,
        .shouldPropagate
      )
      let image = transformedImage(
        from: sourceBuffer,
        preferredTransform: pump.sourceTransform,
        outputSize: pump.outputSize,
        colorSpace: pump.outputColorSpace
      )
      guard let imageContext = pump.imageContext else {
        throw NativeMediaError.writingFailed("無法建立 Metal 影像處理環境")
      }
      imageContext.render(
        image,
        to: destinationBuffer,
        bounds: CGRect(origin: .zero, size: pump.outputSize),
        colorSpace: pump.outputColorSpace
      )
      guard pump.adaptor.append(destinationBuffer, withPresentationTime: time) else {
        throw NativeMediaError.writingFailed(
          pump.writer.error?.localizedDescription ?? "無法加入影格"
        )
      }
      return time
    }
  }

  private static func makeBoundedPixelBuffer(
    pool: CVPixelBufferPool,
    pump: NativePumpContext
  ) throws -> CVPixelBuffer {
    while true {
      var pixelBuffer: CVPixelBuffer?
      let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        nil,
        pool,
        pump.pixelBufferAllocationAttributes,
        &pixelBuffer
      )
      if status == kCVReturnSuccess, let pixelBuffer {
        return pixelBuffer
      }
      if status == kCVReturnWouldExceedAllocationThreshold {
        if pump.reader.status == .cancelled || pump.writer.status == .cancelled {
          throw NativeMediaError.cancelled
        }
        if pump.reader.status == .failed {
          throw NativeMediaError.readingFailed(
            pump.reader.error?.localizedDescription ?? "未知錯誤"
          )
        }
        if pump.writer.status == .failed {
          throw NativeMediaError.writingFailed(
            pump.writer.error?.localizedDescription ?? "未知錯誤"
          )
        }
        Thread.sleep(forTimeInterval: 0.001)
        continue
      }
      throw NativeMediaError.writingFailed("無法配置輸出影格（Core Video \(status)）")
    }
  }

  private func registerActive(reader: AVAssetReader, writer: AVAssetWriter) -> UUID {
    let id = UUID()
    lock.lock()
    activeSessions[id] = NativeActiveSession(reader: reader, writer: writer)
    let shouldCancel = cancellationRequested
    lock.unlock()
    if shouldCancel {
      reader.cancelReading()
      writer.cancelWriting()
    }
    return id
  }

  private func unregisterActive(_ id: UUID) {
    lock.lock()
    activeSessions.removeValue(forKey: id)
    lock.unlock()
  }

  private func isCancellationRequested() -> Bool {
    lock.lock()
    let value = cancellationRequested
    lock.unlock()
    return value
  }

  private static func hardwareHEVCCapabilities(
    device: MTLDevice,
    profile: CFString
  ) -> HardwareEncoderCapabilities {
    var session: VTCompressionSession?
    let specification: [String: Any] = [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
      kVTVideoEncoderSpecification_PreferredEncoderGPURegistryID as String: device.registryID,
    ]
    let status = VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      width: 1_920,
      height: 1_080,
      codecType: kCMVideoCodecType_HEVC,
      encoderSpecification: specification as CFDictionary,
      imageBufferAttributes: nil,
      compressedDataAllocator: nil,
      outputCallback: nil,
      refcon: nil,
      compressionSessionOut: &session
    )
    guard status == noErr, let session else {
      return HardwareEncoderCapabilities(verified: false, recommendedParallelizationLimit: 1)
    }
    defer { VTCompressionSessionInvalidate(session) }

    guard
      VTSessionSetProperty(
        session,
        key: kVTCompressionPropertyKey_ProfileLevel,
        value: profile
      ) == noErr,
      VTCompressionSessionPrepareToEncodeFrames(session) == noErr
    else {
      return HardwareEncoderCapabilities(verified: false, recommendedParallelizationLimit: 1)
    }

    let usesHardware =
      sessionProperty(
        session,
        key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder
      ) as? Bool == true
    let parallelization =
      (sessionProperty(session, key: kVTCompressionPropertyKey_RecommendedParallelizationLimit)
      as? NSNumber)?.intValue ?? 1
    return HardwareEncoderCapabilities(
      verified: usesHardware,
      recommendedParallelizationLimit: max(1, parallelization)
    )
  }

  private static func sessionProperty(
    _ session: VTCompressionSession,
    key: CFString
  ) -> CFTypeRef? {
    var propertyPointer: UnsafeMutableRawPointer?
    guard
      VTSessionCopyProperty(
        session,
        key: key,
        allocator: kCFAllocatorDefault,
        valueOut: &propertyPointer
      ) == noErr,
      let propertyPointer
    else { return nil }
    return Unmanaged<CFTypeRef>.fromOpaque(propertyPointer).takeRetainedValue()
  }

  private static func shouldUseHighBitDepth(
    settings: CompressionSettings,
    input: VideoMetadata
  ) -> Bool {
    switch settings.pixelFormat {
    case .automatic:
      return input.isHigherThanEightBit
    case .yuv420p8:
      return false
    case .yuv420p10, .yuv422p10:
      return true
    }
  }

  private static func bitDepthFromCodecConfiguration(
    _ extensions: NSDictionary?,
    codec: String?
  ) -> Int? {
    if codec == "prores" { return 10 }
    guard
      let atoms = extensions?[
        kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String
      ] as? NSDictionary
    else { return nil }

    if let hevc = atoms["hvcC"] as? Data, hevc.count > 1 {
      let profileIDC = hevc[hevc.startIndex + 1] & 0x1f
      return profileIDC == 2 ? 10 : 8
    }
    if let avc = atoms["avcC"] as? Data, avc.count > 1 {
      let profileIDC = avc[avc.startIndex + 1]
      return [110, 122, 244].contains(profileIDC) ? 10 : 8
    }
    return nil
  }

  private static func videoColorProperties(from metadata: VideoMetadata) -> [String: Any] {
    let primaries: String?
    let rawPrimaries = metadata.colorPrimaries?.lowercased() ?? ""
    if rawPrimaries.contains("2020") {
      primaries = AVVideoColorPrimaries_ITU_R_2020
    } else if rawPrimaries.contains("p3") {
      primaries = AVVideoColorPrimaries_P3_D65
    } else if rawPrimaries.contains("709") {
      primaries = AVVideoColorPrimaries_ITU_R_709_2
    } else {
      primaries = nil
    }

    let transfer: String?
    let rawTransfer = metadata.colorTransfer?.lowercased() ?? ""
    if rawTransfer.contains("2084") {
      transfer = AVVideoTransferFunction_SMPTE_ST_2084_PQ
    } else if rawTransfer.contains("b67") || rawTransfer.contains("hlg")
      || rawTransfer.contains("2100")
    {
      transfer = AVVideoTransferFunction_ITU_R_2100_HLG
    } else if rawTransfer.contains("709") {
      transfer = AVVideoTransferFunction_ITU_R_709_2
    } else {
      transfer = nil
    }

    let matrix: String?
    let rawMatrix = metadata.colorMatrix?.lowercased() ?? ""
    if rawMatrix.contains("2020") {
      matrix = AVVideoYCbCrMatrix_ITU_R_2020
    } else if rawMatrix.contains("601") {
      matrix = AVVideoYCbCrMatrix_ITU_R_601_4
    } else if rawMatrix.contains("709") {
      matrix = AVVideoYCbCrMatrix_ITU_R_709_2
    } else {
      matrix = nil
    }

    guard let primaries, let transfer, let matrix else { return [:] }
    return [
      AVVideoColorPrimariesKey: primaries,
      AVVideoTransferFunctionKey: transfer,
      AVVideoYCbCrMatrixKey: matrix,
    ]
  }

  private static func videoColorSpace(from metadata: VideoMetadata) -> CGColorSpace {
    let primaries = metadata.colorPrimaries?.lowercased() ?? ""
    let transfer = metadata.colorTransfer?.lowercased() ?? ""
    let isPQ = transfer.contains("2084") || transfer.contains("pq")
    let isHLG = transfer.contains("b67") || transfer.contains("hlg") || transfer.contains("2100")

    let name: CFString
    if primaries.contains("p3") {
      name =
        isPQ
        ? CGColorSpace.displayP3_PQ
        : (isHLG ? CGColorSpace.displayP3_HLG : CGColorSpace.displayP3)
    } else if primaries.contains("2020") {
      name =
        isPQ
        ? CGColorSpace.itur_2100_PQ
        : (isHLG ? CGColorSpace.itur_2100_HLG : CGColorSpace.itur_2020)
    } else {
      name =
        isPQ
        ? CGColorSpace.itur_709_PQ
        : (isHLG ? CGColorSpace.itur_709_HLG : CGColorSpace.itur_709)
    }
    return CGColorSpace(name: name) ?? CGColorSpace(name: CGColorSpace.itur_709)!
  }

  private static func workingColorSpace(
    from metadata: VideoMetadata,
    highBitDepth: Bool
  ) -> CGColorSpace {
    let primaries = metadata.colorPrimaries?.lowercased() ?? ""
    if primaries.contains("2020") {
      return CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    }
    if primaries.contains("p3") {
      return CGColorSpace(name: CGColorSpace.linearDisplayP3)!
    }
    let name = highBitDepth ? CGColorSpace.extendedLinearSRGB : CGColorSpace.linearSRGB
    return CGColorSpace(name: name)!
  }

  private static func outputSize(
    naturalSize: CGSize,
    transform: CGAffineTransform,
    target: (long: Int, short: Int)?
  ) -> CGSize {
    let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
    let displayWidth = abs(rect.width)
    let displayHeight = abs(rect.height)
    guard let target else {
      return CGSize(width: even(displayWidth), height: even(displayHeight))
    }
    let maximumWidth = displayWidth >= displayHeight ? CGFloat(target.long) : CGFloat(target.short)
    let maximumHeight = displayWidth >= displayHeight ? CGFloat(target.short) : CGFloat(target.long)
    let scale = min(1, min(maximumWidth / displayWidth, maximumHeight / displayHeight))
    return CGSize(width: even(displayWidth * scale), height: even(displayHeight * scale))
  }

  private static func transformedImage(
    from buffer: CVPixelBuffer,
    preferredTransform: CGAffineTransform,
    outputSize: CGSize,
    colorSpace: CGColorSpace
  ) -> CIImage {
    let transformed = CIImage(
      cvPixelBuffer: buffer,
      options: [.colorSpace: colorSpace]
    ).transformed(by: preferredTransform)
    let normalized = transformed.transformed(
      by: CGAffineTransform(
        translationX: -transformed.extent.origin.x,
        y: -transformed.extent.origin.y
      )
    )
    let scale = min(
      outputSize.width / normalized.extent.width,
      outputSize.height / normalized.extent.height
    )
    let scaled = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let translation = CGAffineTransform(
      translationX: (outputSize.width - scaled.extent.width) / 2 - scaled.extent.origin.x,
      y: (outputSize.height - scaled.extent.height) / 2 - scaled.extent.origin.y
    )
    return scaled.transformed(by: translation)
  }

  private static func even(_ value: CGFloat) -> CGFloat {
    CGFloat(max(2, Int(value.rounded(.down)) / 2 * 2))
  }

  private static func rotationDegrees(from transform: CGAffineTransform) -> Int? {
    let degrees = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
    return degrees == 0 ? nil : degrees
  }

  private static func codecName(_ subtype: FourCharCode) -> String {
    switch subtype {
    case kCMVideoCodecType_H264: return "h264"
    case kCMVideoCodecType_HEVC, FourCharCode(0x6865_7631): return "hevc"  // hvc1 / hev1
    case kCMVideoCodecType_AppleProRes422,
      kCMVideoCodecType_AppleProRes422HQ,
      kCMVideoCodecType_AppleProRes422LT,
      kCMVideoCodecType_AppleProRes422Proxy,
      kCMVideoCodecType_AppleProRes4444,
      kCMVideoCodecType_AppleProRes4444XQ:
      return "prores"
    default:
      let bytes: [UInt8] = [
        UInt8((subtype >> 24) & 0xff),
        UInt8((subtype >> 16) & 0xff),
        UInt8((subtype >> 8) & 0xff),
        UInt8(subtype & 0xff),
      ]
      return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces)
        ?? "unknown"
    }
  }

  private static func normalizedTransferFunction(_ value: String?) -> String? {
    guard let value else { return nil }
    if value.localizedCaseInsensitiveContains("2084")
      || value.localizedCaseInsensitiveContains("PQ")
    {
      return "smpte2084"
    }
    if value.localizedCaseInsensitiveContains("HLG")
      || value.localizedCaseInsensitiveContains("2100")
    {
      return "arib-std-b67"
    }
    return value
  }
}
