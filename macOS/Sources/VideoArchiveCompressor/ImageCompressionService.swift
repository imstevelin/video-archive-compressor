import Foundation
import ImageIO
import UniformTypeIdentifiers

// All image inputs are archived. Re-encoding is restricted to single-frame
// raster formats that ImageIO can write; animation, RAW and layered files copy intact.
enum ImageFileSupport {
  static let extensions: Set<String> = [
    "jpg", "jpeg", "jpe", "png", "apng", "heic", "heif", "hif", "tif", "tiff",
    "gif", "bmp", "dib", "webp", "avif", "ico", "icns", "jp2", "j2k", "jxl",
    "psd", "svg", "tga", "exr", "hdr", "ppm", "pgm", "raw", "dng", "cr2", "cr3", "nef", "arw",
    "orf", "rw2", "raf",
  ]
  static func isSupported(_ url: URL) -> Bool {
    extensions.contains(url.pathExtension.lowercased()) || RawImageSupport.contains(url)
  }
}

enum ImageCompressionService {
  static let reencodingExtensions: Set<String> = [
    "jpg", "jpeg", "jpe", "png", "heic", "heif", "tif", "tiff", "bmp", "gif", "webp", "avif",
    "jp2",
  ]

  static let lossyQualityExtensions: Set<String> = ["jpg", "jpeg", "jpe", "heic", "heif", "webp", "avif", "jp2"]

  static func compress(input: URL, output: URL, recipe: EncodingRecipe, quality: Int? = nil) throws {
    let quality = quality ?? (recipe == .highQuality ? 95 : (recipe == .spaceSaver ? 70 : 85))
    if input.pathExtension.lowercased() == "webp",
      let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      CGImageSourceGetCount(source) == 1,
      let executable = ([Bundle.main.resourceURL?.appendingPathComponent("Tools/cwebp").path].compactMap { $0 }
        + ["/opt/homebrew/bin/cwebp", "/usr/local/bin/cwebp"]).first(where: {
        FileManager.default.isExecutableFile(atPath: $0)
      })
    {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = [
        "-quiet", "-q", String(quality), "-metadata", "all", input.path, "-o", output.path,
      ]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      if process.terminationStatus == 0, (try? validate(input: input, output: output)) != nil {
        return
      }
      try? FileManager.default.removeItem(at: output)
      try FileManager.default.copyItem(at: input, to: output)
      return
    }
    guard reencodingExtensions.contains(input.pathExtension.lowercased()),
      let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      CGImageSourceGetCount(source) == 1,
      let type = CGImageSourceGetType(source),
      (CGImageDestinationCopyTypeIdentifiers() as! [String]).contains(type as String),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
      try FileManager.default.copyItem(at: input, to: output)
      return
    }
    guard let destination = CGImageDestinationCreateWithURL(output as CFURL, type, 1, nil) else {
      try FileManager.default.copyItem(at: input, to: output)
      return
    }
    var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
    properties[kCGImageDestinationLossyCompressionQuality as String] = Double(quality) / 100
    // TIFF LZW reduces uncompressed TIFF without changing its pixels.
    if UTType(type as String)?.conforms(to: .tiff) == true {
      var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
      tiff[kCGImagePropertyTIFFCompression as String] = 5
      properties[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      try? FileManager.default.removeItem(at: output)
      try FileManager.default.copyItem(at: input, to: output)
      return
    }
    do {
      try validate(input: input, output: output)
    } catch {
      try FileManager.default.removeItem(at: output)
      try FileManager.default.copyItem(at: input, to: output)
    }
  }

  static func validate(input: URL, output: URL) throws {
    // Copy-only image types (including SVG and RAW) need no raster decoder.
    if try Data(contentsOf: input, options: .mappedIfSafe)
      == Data(contentsOf: output, options: .mappedIfSafe)
    {
      return
    }
    guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let result = CGImageSourceCreateWithURL(output as CFURL, nil),
      CGImageSourceGetType(source) == CGImageSourceGetType(result),
      CGImageSourceGetCount(source) == CGImageSourceGetCount(result),
      let original = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let encoded = CGImageSourceCreateImageAtIndex(result, 0, nil),
      original.width == encoded.width, original.height == encoded.height,
      original.bitsPerComponent == encoded.bitsPerComponent,
      original.colorSpace?.name == encoded.colorSpace?.name,
      hasAlpha(original) == hasAlpha(encoded)
    else {
      throw FFmpegServiceError.validationFailed("圖片格式、尺寸、位深、色彩或透明度驗證失敗")
    }
    let before = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
    let after = CGImageSourceCopyPropertiesAtIndex(result, 0, nil) as? [String: Any] ?? [:]
    for key in [
      kCGImagePropertyOrientation, kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary,
    ] {
      if let value = before[key as String] as? NSObject,
        !value.isEqual(after[key as String])
      {
        throw FFmpegServiceError.validationFailed("圖片中繼資料驗證失敗")
      }
    }
  }

  private static func hasAlpha(_ image: CGImage) -> Bool {
    [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(image.alphaInfo)
  }
}
