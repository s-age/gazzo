// sd-spike — a stable-diffusion.cpp verification executable (NOT a ring;
// build infrastructure spike only).
//
// Proves, end to end, that the statically linked stable-diffusion.cpp:
//   1. initializes its Metal backend (embedded shader library — watch the
//      `ggml_metal_*` log lines),
//   2. round-trips C function-pointer callbacks into Swift via the
//      Unmanaged trampoline pattern (log + progress),
//   3. generates an image and hands RGB8 back to Swift (saved as PNG via
//      ImageIO),
//   4. honors mid-run cancellation (`sd_cancel_generation`) from SIGINT or
//      a `--cancel-after` timer.
//
// Usage:
//   swift run -c release sd-spike \
//     --model ~/.gazzo/models/stable-diffusion-v1-5-pruned-emaonly-Q8_0.gguf \
//     --prompt "a photo of a cat" --output /tmp/cat.png \
//     [--steps 20] [--width 512] [--height 512] [--seed 42] \
//     [--cancel-after 5.0] [--verbose]

import CStableDiffusion
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Argument parsing (deliberately thin — no dependency for a spike)

struct Arguments {
    var model: String
    var prompt: String
    var output: String
    var steps: Int32 = 20
    var width: Int32 = 512
    var height: Int32 = 512
    var seed: Int64 = 42
    var cancelAfter: Double?
    var verbose = false
    var flashAttention = false

    static func parse(_ argv: [String]) -> Arguments? {
        var model: String?
        var prompt: String?
        var output: String?
        var args = Arguments(model: "", prompt: "", output: "")
        var it = argv.dropFirst().makeIterator()
        while let flag = it.next() {
            func value() -> String? { it.next() }
            switch flag {
            case "--model": model = value()
            case "--prompt": prompt = value()
            case "--output": output = value()
            case "--steps": args.steps = value().flatMap { Int32($0) } ?? args.steps
            case "--width": args.width = value().flatMap { Int32($0) } ?? args.width
            case "--height": args.height = value().flatMap { Int32($0) } ?? args.height
            case "--seed": args.seed = value().flatMap { Int64($0) } ?? args.seed
            case "--cancel-after": args.cancelAfter = value().flatMap { Double($0) }
            case "--verbose": args.verbose = true
            case "--flash-attn": args.flashAttention = true
            default:
                FileHandle.standardError.write(Data("sd-spike: unknown flag \(flag)\n".utf8))
                return nil
            }
        }
        guard let model, let prompt, let output else {
            let usage = """
            usage: sd-spike --model <gguf> --prompt <text> --output <png> \
            [--steps N] [--width N] [--height N] [--seed N] \
            [--cancel-after SECONDS] [--verbose]

            """
            FileHandle.standardError.write(Data(usage.utf8))
            return nil
        }
        args.model = (model as NSString).expandingTildeInPath
        args.prompt = prompt
        args.output = (output as NSString).expandingTildeInPath
        return args
    }
}

// MARK: - Callback trampoline state (Unmanaged pattern under test)

/// Receives the C log callback. `@unchecked Sendable`: stable-diffusion.cpp
/// may log from worker threads; the fields are monotonic flags/counters and
/// the spike only reads them after `generate_image` returns.
final class LogState: @unchecked Sendable {
    let verbose: Bool
    var metalEvidence: [String] = []
    init(verbose: Bool) { self.verbose = verbose }

    func log(level: sd_log_level_t, text: String) {
        if text.lowercased().contains("metal"), metalEvidence.count < 32 {
            metalEvidence.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard verbose || level != SD_LOG_DEBUG else { return }
        let tag: String
        switch level {
        case SD_LOG_DEBUG: tag = "DEBUG"
        case SD_LOG_INFO: tag = "INFO "
        case SD_LOG_WARN: tag = "WARN "
        default: tag = "ERROR"
        }
        FileHandle.standardError.write(Data("[\(tag)] \(text)".utf8))
    }
}

/// Receives the C progress callback — one call per sampler step.
final class ProgressState: @unchecked Sendable {
    var calls = 0
    var lastStep: Int32 = 0

    func report(step: Int32, steps: Int32, time: Float) {
        calls += 1
        lastStep = step
        FileHandle.standardError.write(
            Data(String(format: "[PROG ] step %d/%d (%.2fs/it)\n", step, steps, time).utf8))
    }
}

/// Carries the context pointer into the SIGINT / timer cancel paths.
/// `sd_cancel_generation` only flips an atomic flag inside the library, so
/// calling it from another thread while `generate_image` runs is its
/// intended use.
final class CancelHandle: @unchecked Sendable {
    let ctx: OpaquePointer
    init(_ ctx: OpaquePointer) { self.ctx = ctx }
    func cancel(reason: String) {
        FileHandle.standardError.write(Data("[SPIKE] cancel requested (\(reason))\n".utf8))
        sd_cancel_generation(ctx, SD_CANCEL_ALL)
    }
}

// MARK: - PNG output (ImageIO)

func writePNG(image: sd_image_t, to path: String) -> Bool {
    guard image.channel == 3, let data = image.data else {
        FileHandle.standardError.write(
            Data("[SPIKE] unexpected image format (channel=\(image.channel))\n".utf8))
        return false
    }
    let width = Int(image.width)
    let height = Int(image.height)
    let byteCount = width * height * 3
    guard
        let provider = CGDataProvider(data: Data(bytes: data, count: byteCount) as CFData),
        let cgImage = CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent)
    else { return false }
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(dest, cgImage, nil)
    return CGImageDestinationFinalize(dest)
}

// MARK: - Main

guard let args = Arguments.parse(CommandLine.arguments) else { exit(64) }

let logState = LogState(verbose: args.verbose)
sd_set_log_callback(
    { level, text, data in
        guard let data, let text else { return }
        Unmanaged<LogState>.fromOpaque(data).takeUnretainedValue()
            .log(level: level, text: String(cString: text))
    },
    Unmanaged.passUnretained(logState).toOpaque())

let progress = ProgressState()
sd_set_progress_callback(
    { step, steps, time, data in
        guard let data else { return }
        Unmanaged<ProgressState>.fromOpaque(data).takeUnretainedValue()
            .report(step: step, steps: steps, time: time)
    },
    Unmanaged.passUnretained(progress).toOpaque())

FileHandle.standardError.write(Data("[SPIKE] system info: \(String(cString: sd_get_system_info()))\n".utf8))

var ctxParams = sd_ctx_params_t()
sd_ctx_params_init(&ctxParams)
// The C side keeps char* views into these for the duration of new_sd_ctx;
// strdup keeps ownership trivially correct for a spike.
let modelPathC = strdup(args.model)
ctxParams.model_path = UnsafePointer(modelPathC)
ctxParams.n_threads = sd_get_num_physical_cores()
// Measurement flag: does flash attention help on this machine?
ctxParams.flash_attn = args.flashAttention
if args.flashAttention {
    FileHandle.standardError.write(Data("[SPIKE] flash_attn = true\n".utf8))
}

let loadClock = ContinuousClock()
let loadStart = loadClock.now
guard let ctx = new_sd_ctx(&ctxParams) else {
    FileHandle.standardError.write(Data("[SPIKE] new_sd_ctx failed for \(args.model)\n".utf8))
    exit(1)
}
let loadSeconds = Double((loadClock.now - loadStart).components.seconds)
    + Double((loadClock.now - loadStart).components.attoseconds) / 1e18
FileHandle.standardError.write(
    Data(String(format: "[SPIKE] model loaded in %.1fs\n", loadSeconds).utf8))

// Cancellation paths: SIGINT and the optional timer both funnel into
// sd_cancel_generation(ctx, SD_CANCEL_ALL).
let cancelHandle = CancelHandle(ctx)
signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
sigintSource.setEventHandler { cancelHandle.cancel(reason: "SIGINT") }
sigintSource.resume()
if let cancelAfter = args.cancelAfter {
    DispatchQueue.global().asyncAfter(deadline: .now() + cancelAfter) {
        cancelHandle.cancel(reason: String(format: "timer %.1fs", cancelAfter))
    }
}

var genParams = sd_img_gen_params_t()
sd_img_gen_params_init(&genParams)
let promptC = strdup(args.prompt)
genParams.prompt = UnsafePointer(promptC)
genParams.width = args.width
genParams.height = args.height
genParams.seed = args.seed
genParams.batch_count = 1
genParams.sample_params.sample_steps = args.steps

// sd_sample_params_init leaves sample_method at the "auto" sentinel
// (SAMPLE_METHOD_COUNT); resolve the model default for an honest report.
let resolvedMethod = genParams.sample_params.sample_method == SAMPLE_METHOD_COUNT
    ? sd_get_default_sample_method(ctx)
    : genParams.sample_params.sample_method
let samplerName = String(cString: sd_sample_method_name(resolvedMethod))
FileHandle.standardError.write(
    Data("[SPIKE] generating \(args.width)x\(args.height), \(args.steps) steps, sampler=\(samplerName), seed=\(args.seed)\n".utf8))

let genStart = loadClock.now
var images: UnsafeMutablePointer<sd_image_t>?
var imageCount: Int32 = 0
let ok = generate_image(ctx, &genParams, &images, &imageCount)
let genElapsed = loadClock.now - genStart
let genSeconds = Double(genElapsed.components.seconds)
    + Double(genElapsed.components.attoseconds) / 1e18

var exitCode: Int32 = 0
if ok, let images, imageCount > 0 {
    if writePNG(image: images[0], to: args.output) {
        FileHandle.standardError.write(
            Data(String(format: "[SPIKE] wrote %@ in %.1fs\n", args.output, genSeconds).utf8))
    } else {
        FileHandle.standardError.write(Data("[SPIKE] PNG write failed\n".utf8))
        exitCode = 1
    }
    free_sd_images(images, imageCount)
} else {
    // Cancelled runs surface here: generate_image returns false / no images.
    FileHandle.standardError.write(
        Data(String(format: "[SPIKE] no image produced (ok=%@, count=%d, %.1fs elapsed) — expected when cancelled\n",
                    ok ? "true" : "false", imageCount, genSeconds).utf8))
    exitCode = args.cancelAfter != nil ? 0 : 1
}

FileHandle.standardError.write(
    Data("[SPIKE] progress callbacks received: \(progress.calls) (last step \(progress.lastStep))\n".utf8))
if logState.metalEvidence.isEmpty {
    FileHandle.standardError.write(
        Data("[SPIKE] WARNING: no Metal backend evidence in logs — CPU fallback?\n".utf8))
    exitCode = max(exitCode, 3)
} else {
    FileHandle.standardError.write(Data("[SPIKE] Metal evidence:\n".utf8))
    for line in logState.metalEvidence.prefix(8) {
        FileHandle.standardError.write(Data("[SPIKE]   \(line)\n".utf8))
    }
}

free_sd_ctx(ctx)
free(modelPathC)
free(promptC)
exit(exitCode)
