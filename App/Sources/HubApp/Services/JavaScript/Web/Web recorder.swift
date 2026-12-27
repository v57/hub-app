//
//  Web recorder.swift
//  Hub
//
//  A video of a page (`page.record`): moments drawn once or several times and averaged (motion blur), encoded as they
//  come. Everything stays on the GPU: WebKit's layers → the sum of the drawings → 10-bit 4:2:0 (BT.709) → the hardware
//  encoder. From the trailers' tools (Videos/Animatic/webkit/FilmWriter.swift).
//

#if os(macOS) || os(iOS)
import AVFoundation
import HubService
import Metal
import VideoToolbox

@MainActor
final class WebRecorder {
  enum Codec: String { case hevc, prores }
  private let page: WebPage
  private let add: MTLComputePipelineState, luma: MTLComputePipelineState, chroma: MTLComputePipelineState
  private let cache: CVMetalTextureCache
  private var sum: MTLTexture?

  init(_ page: WebPage) throws {
    self.page = page
    // The average is taken of the values a screen gets, as a video editor does it
    let library = try page.device.makeLibrary(source: """
      #include <metal_stdlib>
      using namespace metal;
      kernel void add(texture2d<float> in [[texture(0)]], texture2d<float, access::read_write> sum [[texture(1)]], constant float &n [[buffer(0)]], constant uint &k [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {
        float4 c = in.read(p) / n;
        sum.write(k == 0 ? c : sum.read(p) + c, p);
      }
      // 10 bits in the upper bits of 16
      static float code(float v) { return clamp(round(v), 0.0, 1023.0) * 64.0 / 65535.0; }
      static float y709(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
      kernel void luma(texture2d<float> in [[texture(0)]], texture2d<float, access::write> y [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
        y.write(code(64.0 + 876.0 * y709(in.read(p).rgb)), p);
      }
      // Chroma sits at the left of its pair of pixels and between two lines, where every player expects it
      kernel void chroma(texture2d<float> in [[texture(0)]], texture2d<float, access::write> uv [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
        uint2 q = p * 2; uint w = in.get_width() - 1; float3 c = 0;
        for (uint j = 0; j < 2; j++) c += in.read(uint2(q.x == 0 ? 0 : q.x - 1, q.y + j)).rgb + 2.0 * in.read(uint2(q.x, q.y + j)).rgb + in.read(uint2(min(q.x + 1, w), q.y + j)).rgb;
        c /= 8.0;
        float y = y709(c);
        uv.write(float4(code(512.0 + 896.0 * (c.b - y) / 1.8556), code(512.0 + 896.0 * (c.r - y) / 1.5748), 0, 1), p);
      }
      """, options: nil)
    func pipeline(_ name: String) throws -> MTLComputePipelineState {
      guard let function = library.makeFunction(name: name) else { throw HubError("no shader \(name)") }
      return try page.device.makeComputePipelineState(function: function)
    }
    add = try pipeline("add")
    luma = try pipeline("luma")
    chroma = try pipeline("chroma")
    var cache: CVMetalTextureCache?
    CVMetalTextureCacheCreate(nil, nil, page.device, nil, &cache)
    guard let cache else { throw HubError.unavailable("Not enough memory for the video") }
    self.cache = cache
  }

  /// `frames[i]` are the values `draw` (a function in the page) gets for frame `i`, one after another
  func write(_ frames: [[Any]], draw: String, fps: Int, codec: Codec, quality: Double, to file: URL, progress: (Int) -> Void) async throws {
    let width = Int((page.size.width * page.scale).rounded()), height = Int((page.size.height * page.scale).rounded())
    guard width % 2 == 0, height % 2 == 0 else { throw HubError.invalidInput("a video needs an even width and height, not \(width)x\(height)") }
    try? FileManager.default.removeItem(at: file)
    let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
    var isDone = false
    defer { if !isDone, writer.status == .writing { writer.cancelWriting() } }
    let color = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
    var settings: [String: Any] = [AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoColorPropertiesKey: color]
    switch codec {
    case .prores: settings[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ
    case .hevc:
      settings[AVVideoCodecKey] = AVVideoCodecType.hevc
      settings[AVVideoCompressionPropertiesKey] = [
        AVVideoQualityKey: quality, AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
        AVVideoMaxKeyFrameIntervalKey: fps, AVVideoAllowFrameReorderingKey: false,
      ] as [String: Any]
    }
    guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw HubError.unavailable("This device doesn’t encode \(codec.rawValue)") }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    input.mediaTimeScale = CMTimeScale(fps * 100)
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
      kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    ])
    writer.add(input)
    guard writer.startWriting(), let pool = adaptor.pixelBufferPool else { throw writer.error ?? HubError("the encoder didn’t start") }
    writer.startSession(atSourceTime: .zero)
    if sum?.width != width || sum?.height != height {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
      descriptor.usage = [.shaderRead, .shaderWrite]
      descriptor.storageMode = .private
      sum = page.device.makeTexture(descriptor: descriptor)
    }
    guard let sum else { throw HubError.unavailable("Not enough memory for the video") }
    try await page.call("globalThis.__hubDraw = (\(draw)\n)")
    for (index, values) in frames.enumerated() {
      for (number, value) in values.enumerated() {
        try await page.call("await __hubDraw(value)", ["value": value])
        await page.presented()
        let picture = try page.draw()
        // Done before the page changes the layers this was drawn from
        try await compute { encoder in
          var count = Float(values.count), number = UInt32(number)
          encoder.setComputePipelineState(add)
          encoder.setTexture(picture, index: 0)
          encoder.setTexture(sum, index: 1)
          encoder.setBytes(&count, length: 4, index: 0)
          encoder.setBytes(&number, length: 4, index: 1)
          encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
      }
      while !input.isReadyForMoreMediaData {
        try await Task.sleep(for: .milliseconds(1))
        if writer.status == .failed { throw writer.error ?? HubError("the encoder stopped") }
      }
      var buffer: CVPixelBuffer?
      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
      guard let buffer else { throw HubError.unavailable("Not enough memory for the video") }
      var kept: [CVMetalTexture] = []
      try await compute { encoder in
        for (plane, state, format) in [(0, luma, MTLPixelFormat.r16Unorm), (1, chroma, .rg16Unorm)] {
          var texture: CVMetalTexture?
          CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, width >> plane, height >> plane, plane, &texture)
          guard let texture else { throw HubError.unavailable("Not enough memory for the video") }
          kept.append(texture)
          encoder.setComputePipelineState(state)
          encoder.setTexture(sum, index: 0)
          encoder.setTexture(CVMetalTextureGetTexture(texture), index: 1)
          encoder.dispatchThreads(MTLSize(width: width >> plane, height: height >> plane, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
      }
      withExtendedLifetime(kept) {}
      guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index * 100), timescale: CMTimeScale(fps * 100))) else {
        throw writer.error ?? HubError("frame \(index) was refused")
      }
      progress(index + 1)
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames.count * 100), timescale: CMTimeScale(fps * 100)))
    await writer.finishWriting()
    isDone = true
    if writer.status != .completed { throw writer.error ?? HubError("the video wasn’t finished") }
  }
  private func compute(_ encode: (MTLComputeCommandEncoder) throws -> Void) async throws {
    guard let buffer = page.queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else { throw HubError.unavailable("The graphics processor is busy") }
    do { try encode(encoder) } catch {
      encoder.endEncoding()
      throw error
    }
    encoder.endEncoding()
    buffer.commit()
    await buffer.completed()
    if let error = buffer.error { throw error }
  }
}
#endif
