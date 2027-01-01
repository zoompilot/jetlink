// swift-tools-version: 6.2
//
// The Swift half of jetlink: the server, and what the apps share. One manifest
// for every platform: what differs is conditioned on the platform being built
// for, and a file for one platform compiles to nothing on the others, so every
// target builds everywhere and every test suite runs wherever it builds.
//
// onnxruntime is linked in on Apple platforms and opened at run time elsewhere
// (JL_ORT_DLOPEN): the app's copy from the AAR on Android, the official
// tarball's on Linux. Building for either needs onnxruntime's C headers, with
// -Xcc -I<a directory holding onnxruntime/onnxruntime_c_api.h>;
// android/scripts/swift-build.sh passes the AAR's.
//
// LiteRT is opened at run time everywhere (CLiteRt), and its headers are
// vendored, so building needs nothing of LiteRT's. Running needs its libraries
// in $JETLINK_LITERT_DIR on a Mac or Linux (the ai-edge-litert wheel's), and
// in the app's nativeLibraryDir on Android (the LiteRT AAR's).
//
// CTrt is the real shim over TensorRT only on Linux and Windows with JETLINK_TENSORRT set to
// a directory holding TensorRT's and CUDA's headers (scripts/build-linux.sh
// fetches them). Everywhere else it is the fake over host memory, which the
// tests run on and which never opens TensorRT, so a build without the headers
// cannot serve with it.
import PackageDescription

let apple: [Platform] = [.macOS, .iOS]
/// No CryptoKit and no onnxruntime framework: swift-crypto, and dlopen.
let linux: [Platform] = [.linux, .android]
let windows: [Platform] = [.windows]

#if os(Linux) || os(Windows)
  let tensorRT = Context.environment["JETLINK_TENSORRT"]
#else
  let tensorRT: String? = nil
#endif

let crypto: Target.Dependency = .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: linux + windows))
/// POSIX's names over Windows', for the Swift and for the C.
let win32: Target.Dependency = .target(name: "JetlinkWindows", condition: .when(platforms: windows))
let cwin32: Target.Dependency = .target(name: "CWindows", condition: .when(platforms: windows))
/// The web page and what reads sysfs have no Windows build: its app reads the
/// server's pipe.
#if os(Windows)
  let pages: [Target.Dependency] = []
#else
  let pages: [Target.Dependency] = ["JetlinkStatusPage", .target(name: "JetlinkLinux", condition: .when(platforms: [.linux]))]
#endif

let package = Package(
  name: "JetlinkKit",
  platforms: [.macOS(.v15), .iOS(.v26)],
  products: [
    .library(name: "JetlinkKit", targets: ["JetlinkKit"]),
    .library(name: "JetlinkUI", targets: ["JetlinkUI"]),
    .library(name: "JetlinkONNX", targets: ["JetlinkONNX"]),
    .library(name: "JetlinkRegistry", targets: ["JetlinkRegistry"]),
    .library(name: "JetlinkServer", targets: ["JetlinkServer"]),
    .library(name: "JetlinkORT", targets: ["JetlinkORT"]),
    .library(name: "JetlinkLiteRT", targets: ["JetlinkLiteRT"]),
    .library(name: "jetlink", type: .dynamic, targets: ["JetlinkAndroid"]),
    .executable(name: "jetlink-server", targets: ["jetlink-server"]),
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
    .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
  ],
  targets: [
    // Both compile to nothing but on Windows.
    .target(name: "CWindows"),
    .target(name: "JetlinkWindows"),
    // os.Logger's shape, where there is no os module.
    .target(name: "JetlinkLog"),
    .target(name: "JetlinkKit", dependencies: ["JetlinkLog"]),
    .target(name: "JetlinkUI", dependencies: ["JetlinkKit"]),
    .target(name: "JetlinkONNX", dependencies: ["JetlinkLog"]),
    .target(name: "JetlinkRegistry", dependencies: ["JetlinkKit", "JetlinkLog", win32, crypto]),
    // onnxruntime's own iOS/macOS build, the archive its CocoaPods pod and Swift
    // package ship: a static xcframework with device, simulator and macOS
    // slices, of the release Pinned names (1.29.0). Served from jetlink's own
    // copy, the same bytes: download.onnxruntime.ai stopped serving it on
    // 2026-11-21.
    .binaryTarget(
      name: "onnxruntime",
      url: "https://github.com/zoompilot/jetlink/releases/download/onnxruntime-1.29.0/pod-archive-onnxruntime-c-1.29.0.zip",
      checksum: "ab89ea27b074201b83c12526d7f7206b916ecd5315174d372d6c27b659e49860"),
    .target(
      name: "COrt",
      dependencies: [.target(name: "onnxruntime", condition: .when(platforms: apple)), cwin32],
      cSettings: [.define("JL_ORT_DLOPEN", .when(platforms: linux + windows))],
      linkerSettings: [
        .linkedFramework("CoreML", .when(platforms: apple)),
        .linkedFramework("Foundation", .when(platforms: apple)),
        // the runtime watches the network path for its telemetry uploader
        .linkedFramework("Network", .when(platforms: apple)),
        .linkedLibrary("c++", .when(platforms: apple)),
        .linkedLibrary("dl", .when(platforms: linux)),
      ]),
    // LiteRT's C API, its 2.2.0 headers in vendor/, which later ones only add to.
    // Its GL types stay opaque:
    // nothing here touches OpenGL, and Android's EGL headers are not needed.
    .target(
      name: "CLiteRt",
      dependencies: [cwin32],
      exclude: ["vendor/LICENSE", "vendor/SOURCE.txt"],
      cSettings: [.headerSearchPath("vendor"), .define("LITERT_DISABLE_OPENGL_SUPPORT")],
      linkerSettings: [.linkedLibrary("dl", .when(platforms: linux)), .linkedLibrary("dxgi", .when(platforms: windows))]),
    // usbdevfs's ioctls, which are macros Swift cannot import.
    .target(name: "CUsbfs"),
    // Windows' USB; it compiles to nothing elsewhere.
    .target(
      name: "CWinusb",
      linkerSettings: ["winusb", "cfgmgr32"].map { .linkedLibrary($0, .when(platforms: windows)) }),
    .target(
      name: "JetlinkServer",
      dependencies: [
        "JetlinkKit", "JetlinkONNX", "JetlinkRegistry", "JetlinkLog", win32, .target(name: "CUsbfs", condition: .when(platforms: linux)),
        .target(name: "CWinusb", condition: .when(platforms: windows)),
      ]),
    .target(
      name: "JetlinkORT", dependencies: ["JetlinkKit", "JetlinkONNX", "JetlinkServer", "COrt"],
      linkerSettings: [.linkedFramework("Metal", .when(platforms: apple))]),
    .target(name: "JetlinkLiteRT", dependencies: ["CLiteRt", "JetlinkKit", "JetlinkONNX", "JetlinkRegistry", "JetlinkServer", cwin32, crypto]),
    .target(
      name: "CTrt",
      dependencies: [cwin32],
      exclude: [tensorRT == nil ? "jl_trt.cpp" : "jl_trt_fake.c"],
      cxxSettings: tensorRT.map { [.unsafeFlags(["-isystem", $0])] } ?? [],
      linkerSettings: [.linkedLibrary("dl", .when(platforms: [.linux])), .linkedLibrary("m", .when(platforms: [.linux]))]),
    .target(name: "JetlinkTRT", dependencies: ["CTrt", "JetlinkKit", "JetlinkServer", "JetlinkONNX", win32]),
    .target(
      name: "JetlinkLinux",
      dependencies: [
        "JetlinkKit", "JetlinkLog", "JetlinkServer", "JetlinkStatusPage", .target(name: "CUsbfs", condition: .when(platforms: linux)),
      ]),
    // CryptoExtras for PBKDF2, on every platform: CommonCrypto's on Apple's,
    // BoringSSL's elsewhere.
    .target(
      name: "JetlinkStatusPage",
      dependencies: [
        "JetlinkKit", "JetlinkLog", "JetlinkRegistry", "JetlinkServer", crypto, .product(name: "CryptoExtras", package: "swift-crypto"),
      ], resources: [.copy("Resources")]),
    .target(
      name: "JetlinkAndroid", dependencies: ["JetlinkKit", "JetlinkServer", "JetlinkORT", "JetlinkLiteRT"],
      linkerSettings: [.linkedLibrary("log", .when(platforms: [.android]))]),
    // Built for Linux, macOS and Windows; elsewhere its sources compile to an empty program.
    .executableTarget(
      name: "jetlink-server",
      dependencies: [
        "JetlinkKit", "JetlinkLog", "JetlinkRegistry", "JetlinkServer", "JetlinkORT", "JetlinkLiteRT",
        win32, .target(name: "JetlinkUI", condition: .when(platforms: [.macOS, .windows])),
        .target(name: "JetlinkTRT", condition: .when(platforms: [.linux, .windows])),
        .product(name: "ArgumentParser", package: "swift-argument-parser", condition: .when(platforms: [.macOS, .linux, .windows])),
      ] + pages),
    // Helpers more than one test target uses: fixtures, scratch directories, waits, a fake network.
    .target(name: "JetlinkTestSupport", dependencies: ["JetlinkRegistry", "JetlinkServer", win32], path: "Tests/JetlinkTestSupport"),
    .testTarget(name: "JetlinkKitTests", dependencies: ["JetlinkKit", "JetlinkUI", "JetlinkTestSupport"], resources: [.copy("Fixtures")]),
    // The fixtures are read in place through #filePath, so they are not resources.
    .testTarget(
      name: "JetlinkONNXTests",
      dependencies: [
        "JetlinkONNX", "JetlinkTestSupport", crypto,
        // SharedStateTests runs what it prepares
        .target(name: "JetlinkORT", condition: .when(platforms: apple)), .target(name: "JetlinkServer", condition: .when(platforms: apple)),
      ], exclude: ["Fixtures"]),
    .testTarget(name: "JetlinkRegistryTests", dependencies: ["JetlinkRegistry", "JetlinkTestSupport", crypto]),
    // The server's tests run it on onnxruntime's CPU provider, and on LiteRT
    // where $JETLINK_LITERT_DIR has its libraries.
    .testTarget(
      name: "JetlinkServerTests", dependencies: ["JetlinkServer", "JetlinkORT", "JetlinkLiteRT", "JetlinkTestSupport"], exclude: ["Fixtures"]),
    // On the fake shim (JL_TRT_FAKE), which jl_trt_fake.h drives.
    .testTarget(
      name: "JetlinkTRTTests", dependencies: ["JetlinkTRT", "CTrt", "JetlinkServer", "JetlinkONNX", "JetlinkTestSupport"],
      swiftSettings: tensorRT == nil ? [.define("JL_TRT_FAKE")] : []),
    // Captured sysfs trees, read in place.
    .testTarget(
      name: "JetlinkLinuxTests",
      dependencies: [
        "JetlinkLinux", "JetlinkServer", "JetlinkStatusPage", "JetlinkTestSupport", .target(name: "CUsbfs", condition: .when(platforms: linux)),
      ],
      exclude: ["Fixtures"]),
    .testTarget(name: "JetlinkStatusPageTests", dependencies: ["JetlinkStatusPage", "JetlinkKit", "JetlinkServer", "JetlinkTestSupport"]),
    // jetlink-server's commands in process, and the built binary for what
    // only a process shows (--version beside a VERSION file, SIGTERM).
    .testTarget(
      name: "JetlinkServerCommandTests",
      dependencies: [
        .target(name: "jetlink-server", condition: .when(platforms: [.macOS, .linux, .windows])),
        "JetlinkKit", "JetlinkRegistry", "JetlinkServer", "JetlinkTestSupport",
        .product(name: "ArgumentParser", package: "swift-argument-parser", condition: .when(platforms: [.macOS, .linux, .windows])),
      ]),
  ],
  cxxLanguageStandard: .cxx17
)

#if os(Windows)
  package.targets.removeAll { $0.name.hasPrefix("JetlinkStatusPage") || $0.name.hasPrefix("JetlinkLinux") }
#endif
