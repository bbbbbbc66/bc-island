//
//  LiquidGlassBackdrop.swift
//  boringNotch
//
//  Real desktop-backed Liquid Glass for the expanded floating island.
//
//  ScreenCaptureKit supplies a small, self-excluding crop around the island. A Metal fragment
//  shader softly refracts that crop at the rim and limits luminance behind labels.
//  The AppKit visual effect
//  view remains underneath as a graceful fallback when screen recording is unavailable.
//

import AppKit
import Combine
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import MetalKit
import ScreenCaptureKit
import SwiftUI

// MARK: - Capture service

/// Owns the screen-capture stream for the lifetime of the app. SwiftUI views only express demand;
/// this service decides whether a prompt is needed, excludes our own windows, and keeps the last
/// frame available for the closing transition.
@MainActor
final class LiquidGlassBackdropService: NSObject, ObservableObject {
    static let shared = LiquidGlassBackdropService()

    enum Status: Equatable {
        case notDetermined
        case authorized
        case denied
        case unavailable
    }

    @Published private(set) var image: CGImage?
    /// Monotonic frame token. `CGImage` addresses can be reused after a frame is released, so the
    /// renderer keys texture uploads on this token instead of an object identity.
    @Published private(set) var frameToken: Int = 0
    @Published private(set) var status: Status

    private let permissionRequestedKey = "liquidGlass.backdrop.captureRequested.v1"
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var captureOutput: LiquidGlassCaptureOutput?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var notificationToken: NSObjectProtocol?
    private var streamGeneration = 0
    private var activeDemand = false
    private var prewarmDemand = false
    private var requestedScreenUUID: String?
    private var requestedCanvasSize: CGSize = .zero
    private var streamTarget: StreamTarget?
    private var permissionRequestInFlight = false

    private struct StreamTarget: Equatable {
        let screenUUID: String?
        let canvasWidth: Double
        let canvasHeight: Double
    }

    private override init() {
        if CGPreflightScreenCaptureAccess() {
            status = .authorized
        } else if UserDefaults.standard.bool(forKey: permissionRequestedKey) {
            status = .denied
        } else {
            status = .notDetermined
        }
        super.init()

        notificationToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAuthorization()
            }
        }
    }

    /// Views call this when the island opens or is about to open on hover. A prompt is only issued
    /// for an actual open, never merely for prewarming while the capsule is still closed.
    func updateDemand(active: Bool,
                      prewarm: Bool,
                      screenUUID: String?,
                      canvas: CGSize) {
        activeDemand = active
        prewarmDemand = prewarm
        requestedScreenUUID = screenUUID
        requestedCanvasSize = canvas

        guard active || prewarm else {
            scheduleStop()
            return
        }

        stopTask?.cancel()
        stopTask = nil

        if CGPreflightScreenCaptureAccess() {
            status = .authorized
            startStreamIfNeeded(screenUUID: screenUUID, canvas: canvas)
            return
        }

        if UserDefaults.standard.bool(forKey: permissionRequestedKey) {
            status = .denied
            return
        }

        status = .notDetermined
        if active {
            requestScreenCapturePermission()
        }
    }

    func clearDemand() {
        activeDemand = false
        prewarmDemand = false
        scheduleStop()
    }

    func openPrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    private func refreshAuthorization() {
        if CGPreflightScreenCaptureAccess() {
            status = .authorized
            if activeDemand || prewarmDemand {
                startStreamIfNeeded(screenUUID: requestedScreenUUID, canvas: requestedCanvasSize)
            }
        } else if UserDefaults.standard.bool(forKey: permissionRequestedKey) {
            status = .denied
        }
    }

    private func requestScreenCapturePermission() {
        guard !permissionRequestInFlight else { return }
        permissionRequestInFlight = true
        UserDefaults.standard.set(true, forKey: permissionRequestedKey)

        let granted = CGRequestScreenCaptureAccess()
        permissionRequestInFlight = false
        if granted && CGPreflightScreenCaptureAccess() {
            status = .authorized
            startStreamIfNeeded(screenUUID: requestedScreenUUID, canvas: requestedCanvasSize)
        } else {
            status = .denied
        }
    }

    private func scheduleStop() {
        stopTask?.cancel()
        stopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self, !self.activeDemand, !self.prewarmDemand else { return }
            self.stopStream(clearImage: false)
        }
    }

    private func startStreamIfNeeded(screenUUID: String?, canvas: CGSize) {
        let target = StreamTarget(
            screenUUID: screenUUID,
            canvasWidth: Double(canvas.width),
            canvasHeight: Double(canvas.height)
        )
        guard target != streamTarget || stream == nil else { return }
        startCapture(target: target, canvas: canvas)
    }

    private func startCapture(target: StreamTarget, canvas: CGSize) {
        stopStream(clearImage: true)
        streamTarget = target
        streamGeneration += 1
        let generation = streamGeneration

        let screen = target.screenUUID.flatMap { NSScreen.screen(withUUID: $0) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen,
              let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        else {
            status = .unavailable
            return
        }
        let backingScale = max(1, screen.backingScaleFactor)

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    self.status = .unavailable
                    return
                }

                let ownPID = ProcessInfo.processInfo.processIdentifier
                let ownWindows = content.windows.filter {
                    $0.owningApplication?.processID == ownPID
                }
                let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

                let captureWidth = min(max(1, canvas.width), CGFloat(display.width))
                let captureHeight = min(max(1, canvas.height), CGFloat(display.height))
                let sourceRect = CGRect(
                    x: (CGFloat(display.width) - captureWidth) / 2,
                    y: 0,
                    width: captureWidth,
                    height: captureHeight
                )

                let configuration = SCStreamConfiguration()
                configuration.sourceRect = sourceRect
                configuration.width = max(1, Int((captureWidth * backingScale).rounded()))
                configuration.height = max(1, Int((captureHeight * backingScale).rounded()))
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 24)
                configuration.queueDepth = 3
                configuration.pixelFormat = kCVPixelFormatType_32BGRA
                configuration.showsCursor = false
                configuration.capturesAudio = false
                configuration.scalesToFit = true
                configuration.preservesAspectRatio = true

                // Prime with a still so the first opened frame already carries real desktop colour.
                if let still = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                ) {
                    guard !Task.isCancelled, self.streamGeneration == generation else { return }
                    self.frameToken &+= 1
                    self.image = still
                }

                let output = LiquidGlassCaptureOutput(imageContext: self.imageContext) { [weak self] image in
                    Task { @MainActor [weak self] in
                        guard let self, self.streamGeneration == generation else { return }
                        self.frameToken &+= 1
                        self.image = image
                    }
                }
                let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
                let captureQueue = DispatchQueue(
                    label: "BoringNotch.LiquidGlassCapture",
                    qos: .userInteractive
                )
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: captureQueue)
                self.captureOutput = output
                self.stream = stream
                try await stream.startCapture()
            } catch {
                guard self.streamGeneration == generation else { return }
                NSLog("Liquid Glass desktop capture failed: %@", String(describing: error))
                self.status = CGPreflightScreenCaptureAccess() ? .unavailable : .denied
                self.stream = nil
                self.captureOutput = nil
            }
        }
    }

    private func stopStream(clearImage: Bool) {
        startTask?.cancel()
        startTask = nil
        streamGeneration += 1
        streamTarget = nil
        if let stream {
            stream.stopCapture { _ in }
        }
        stream = nil
        captureOutput = nil
        if clearImage {
            image = nil
        }
    }
}

extension LiquidGlassBackdropService: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            NSLog("Liquid Glass desktop stream stopped: %@", String(describing: error))
            self.stream = nil
            self.captureOutput = nil
            self.status = CGPreflightScreenCaptureAccess() ? .unavailable : .denied
        }
    }
}

/// Converts ScreenCaptureKit pixel buffers away from the main actor before publishing the frame.
private final class LiquidGlassCaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let imageContext: CIContext
    private let onImage: @Sendable (CGImage) -> Void

    init(imageContext: CIContext, onImage: @escaping @Sendable (CGImage) -> Void) {
        self.imageContext = imageContext
        self.onImage = onImage
    }

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        guard let image = imageContext.createCGImage(source, from: source.extent) else { return }
        onImage(image)
    }
}

// MARK: - SwiftUI demand bridge

/// Bridges the persistent capture service into the animated surface. The Metal view is only
/// created once a real frame exists, so the fallback path remains allocation-light.
struct LiquidGlassDesktopBackdrop: View {
    @ObservedObject private var service = LiquidGlassBackdropService.shared

    let canvas: CGSize
    let rect: CGRect
    let radius: CGFloat
    let isActive: Bool
    let isPrewarming: Bool
    let screenUUID: String?

    var body: some View {
        Group {
            if let image = service.image {
                LiquidGlassMetalBackdrop(
                    image: image,
                    frameToken: service.frameToken,
                    canvas: canvas,
                    rect: rect,
                    radius: radius
                )
                .transition(.opacity)
            } else {
                Color.clear
            }
        }
        .animation(.easeOut(duration: 0.24), value: service.image != nil)
        .allowsHitTesting(false)
        .onAppear {
            synchronizeDemand()
        }
        .onChange(of: isActive) { _, _ in
            synchronizeDemand()
        }
        .onChange(of: isPrewarming) { _, _ in
            synchronizeDemand()
        }
        .onChange(of: screenUUID) { _, _ in
            synchronizeDemand()
        }
        .onChange(of: canvas) { _, _ in
            synchronizeDemand()
        }
        .onDisappear {
            service.clearDemand()
        }
    }

    private func synchronizeDemand() {
        service.updateDemand(
            active: isActive,
            prewarm: isPrewarming,
            screenUUID: screenUUID,
            canvas: canvas
        )
    }
}

// MARK: - Metal renderer

private struct LiquidGlassMetalBackdrop: NSViewRepresentable {
    @Environment(\.colorScheme) private var scheme
    let image: CGImage
    let frameToken: Int
    let canvas: CGSize
    let rect: CGRect
    let radius: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> LiquidGlassMTKView {
        let view = LiquidGlassMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.framebufferOnly = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.delegate = context.coordinator.renderer
        context.coordinator.renderer?.setImage(image, token: frameToken)
        return view
    }

    func updateNSView(_ view: LiquidGlassMTKView, context: Context) {
        context.coordinator.renderer?.setImage(image, token: frameToken)
        context.coordinator.renderer?.updateGeometry(
            canvas: canvas,
            rect: rect,
            radius: radius,
            light: scheme == .light ? 1 : 0
        )
        view.setNeedsDisplay(view.bounds)
    }

    final class Coordinator {
        let renderer: LiquidGlassMetalRenderer?

        init() {
            renderer = LiquidGlassMetalRenderer.makeDefault()
        }
    }
}

private final class LiquidGlassMTKView: MTKView {
    override var acceptsFirstResponder: Bool { false }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct LiquidGlassUniforms {
    var canvasWidth: Float
    var canvasHeight: Float
    var rectX: Float
    var rectY: Float
    var rectWidth: Float
    var rectHeight: Float
    var radius: Float
    var light: Float
}

private final class LiquidGlassMetalRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private var texture: MTLTexture?
    private var uploadBuffer = [UInt8]()
    private var lastFrameToken: Int?
    private var uniforms = LiquidGlassUniforms(
        canvasWidth: 640,
        canvasHeight: 210,
        rectX: 0,
        rectY: 0,
        rectWidth: 640,
        rectHeight: 156,
        radius: 34,
        light: 0
    )

    static func makeDefault() -> LiquidGlassMetalRenderer? {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else { return nil }
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let vertex = library.makeFunction(name: "liquidGlassVertex"),
                  let fragment = library.makeFunction(name: "liquidGlassFragment")
            else { return nil }

            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

            let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
            return LiquidGlassMetalRenderer(
                device: device,
                commandQueue: queue,
                pipeline: pipeline,
                sampler: sampler
            )
        } catch {
            NSLog("Liquid Glass shader setup failed: %@", String(describing: error))
            return nil
        }
    }

    private init(device: MTLDevice,
                 commandQueue: MTLCommandQueue,
                 pipeline: MTLRenderPipelineState,
                 sampler: MTLSamplerState) {
        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.sampler = sampler
    }

    func setImage(_ image: CGImage, token: Int) {
        guard token != lastFrameToken else { return }
        lastFrameToken = token
        upload(image)
    }

    func updateGeometry(canvas: CGSize, rect: CGRect, radius: CGFloat, light: Float) {
        uniforms.canvasWidth = Float(canvas.width)
        uniforms.canvasHeight = Float(canvas.height)
        uniforms.rectX = Float(rect.minX)
        uniforms.rectY = Float(rect.minY)
        uniforms.rectWidth = Float(rect.width)
        uniforms.rectHeight = Float(rect.height)
        uniforms.radius = Float(radius)
        uniforms.light = light
    }

    private func upload(_ image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return }

        if texture == nil || texture?.width != width || texture?.height != height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: true
            )
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            texture = device.makeTexture(descriptor: descriptor)
            uploadBuffer = [UInt8](repeating: 0, count: width * height * 4)
        }
        guard let texture else { return }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue
        uploadBuffer.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress,
                  let context = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  )
            else { return }
            // CGImage and Metal textures both store row zero at the top edge. Drawing straight
            // into the bitmap context keeps the captured desktop upright; the shader already
            // maps uv.y = 0 to the top of the island.
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: uploadBuffer,
            bytesPerRow: width * 4
        )
        // Build the mip chain so the glass shader can sample a heavily downsampled copy of the
        // desktop. This turns text and window chrome behind the island into soft colour instead
        // of letting glyphs ghost through the refraction.
        if let commandBuffer = commandQueue.makeCommandBuffer(),
           let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commandBuffer.commit()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let texture,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.setFragmentBytes(
            &uniforms,
            length: MemoryLayout<LiquidGlassUniforms>.stride,
            index: 0
        )
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut liquidGlassVertex(uint vertexID [[vertex_id]]) {
        float2 position = float2((vertexID << 1) & 2, vertexID & 2);
        VertexOut out;
        out.position = float4(position * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(position.x, 1.0 - position.y);
        return out;
    }

    struct GlassUniforms {
        float canvasWidth;
        float canvasHeight;
        float rectX;
        float rectY;
        float rectWidth;
        float rectHeight;
        float radius;
        float light;
    };

    constant sampler glassSampler = sampler(
        address::clamp_to_edge,
        address::clamp_to_edge,
        filter::linear,
        mip_filter::linear
    );

    float roundedBoxSDF(float2 point, float2 halfSize, float radius) {
        float2 q = abs(point) - halfSize + radius;
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    }

    float2 roundedBoxNormal(float2 point, float2 halfSize, float radius) {
        float epsilon = 0.45;
        float2 offset = float2(epsilon, 0.0);
        float2 gradient = float2(
            roundedBoxSDF(point + offset.xy, halfSize, radius)
                - roundedBoxSDF(point - offset.xy, halfSize, radius),
            roundedBoxSDF(point + offset.yx, halfSize, radius)
                - roundedBoxSDF(point - offset.yx, halfSize, radius)
        );
        float magnitude = length(gradient);
        return magnitude > 0.0001 ? gradient / magnitude : float2(0.0, 1.0);
    }

    float3 blurredBackground(texture2d<float> texture,
                             float2 uv,
                             float2 pixel) {
        // Wide optical diffusion. The mip chain supplies the large kernel; these thirteen taps
        // spread it further so the result reads as frosted glass instead of a low-resolution
        // downsample. Text behind the island dissolves into colour rather than legible glyphs.
        float3 color = texture.sample(glassSampler, uv, level(4.75)).rgb * 0.16;
        color += texture.sample(glassSampler, uv + float2(11.0, 0.0) * pixel, level(4.75)).rgb * 0.10;
        color += texture.sample(glassSampler, uv - float2(11.0, 0.0) * pixel, level(4.75)).rgb * 0.10;
        color += texture.sample(glassSampler, uv + float2(0.0, 11.0) * pixel, level(4.75)).rgb * 0.10;
        color += texture.sample(glassSampler, uv - float2(0.0, 11.0) * pixel, level(4.75)).rgb * 0.10;
        color += texture.sample(glassSampler, uv + float2(8.0, 8.0) * pixel, level(4.75)).rgb * 0.07;
        color += texture.sample(glassSampler, uv + float2(-8.0, 8.0) * pixel, level(4.75)).rgb * 0.07;
        color += texture.sample(glassSampler, uv + float2(8.0, -8.0) * pixel, level(4.75)).rgb * 0.07;
        color += texture.sample(glassSampler, uv + float2(-8.0, -8.0) * pixel, level(4.75)).rgb * 0.07;
        color += texture.sample(glassSampler, uv + float2(22.0, 0.0) * pixel, level(5.0)).rgb * 0.04;
        color += texture.sample(glassSampler, uv - float2(22.0, 0.0) * pixel, level(5.0)).rgb * 0.04;
        color += texture.sample(glassSampler, uv + float2(0.0, 22.0) * pixel, level(5.0)).rgb * 0.04;
        color += texture.sample(glassSampler, uv - float2(0.0, 22.0) * pixel, level(5.0)).rgb * 0.04;
        return color;
    }

    fragment float4 liquidGlassFragment(
        VertexOut in [[stage_in]],
        constant GlassUniforms& uniforms [[buffer(0)]],
        texture2d<float> background [[texture(0)]]
    ) {
        float canvasWidth = max(uniforms.canvasWidth, 1.0);
        float canvasHeight = max(uniforms.canvasHeight, 1.0);
        float2 canvas = float2(canvasWidth, canvasHeight);
        float2 point = in.uv * canvas;
        float2 center = float2(
            uniforms.rectX + uniforms.rectWidth * 0.5,
            uniforms.rectY + uniforms.rectHeight * 0.5
        );
        float2 local = point - center;
        float2 halfSize = max(float2(uniforms.rectWidth, uniforms.rectHeight) * 0.5, float2(1.0));
        float radius = clamp(uniforms.radius, 0.0, min(halfSize.x, halfSize.y));

        float distanceToEdge = roundedBoxSDF(local, halfSize, radius);
        float insideDepth = max(0.0, -distanceToEdge);
        float rim = 1.0 - smoothstep(0.0, 12.0, insideDepth);
        float2 normal = roundedBoxNormal(local, halfSize, radius);
        float2 pixel = 1.0 / canvas;
        float2 uv = in.uv + normal * pixel * (7.0 * rim * rim);
        float3 soft = blurredBackground(background, uv, pixel);

        // Keep the desktop colour and luminance dominant so the material reads as translucent
        // glass. A light frost layer lifts dark content just enough to keep labels legible.
        float luma = dot(soft, float3(0.2126, 0.7152, 0.0722));
        float3 chroma = soft - luma;
        float3 lightTone = luma + chroma * 0.92;
        float3 darkTone = luma * 0.92 + chroma * 0.80;
        // Bright desktop colours pass through with only a thin frost layer. Darker areas get
        // a little more lift so dark labels stay readable without flattening colourful scenes.
        float frost = mix(0.30, 0.16, smoothstep(0.08, 0.62, luma));
        float3 lightBody = mix(lightTone, float3(0.965), frost);
        float3 darkBody = mix(darkTone, float3(0.055), 0.52);
        float3 glass = mix(darkBody, lightBody, uniforms.light);
        float reflection = saturate(dot(normal, float2(-0.6, -0.8)));
        glass = mix(glass, float3(1.0), rim * (0.02 + 0.07 * reflection));

        return float4(clamp(glass, 0.0, 1.0), 1.0);
    }
    """
}
