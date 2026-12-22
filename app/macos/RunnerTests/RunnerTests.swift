import Cocoa
import FlutterMacOS
import Testing

#if DEBUG
@testable import Unum

struct RunnerTests {
  @MainActor
  @Test(.timeLimit(.minutes(1)))
  func disposableCapture() async throws {
    let html = """
      <!doctype html><style>body{margin:0;background:red}</style><script>
      const send = data => window.webkit.messageHandlers.UnumCapsule.postMessage(data);
      window.unumCapsuleReply = data => send(atob(data));
      send([innerWidth,innerHeight,matchMedia('(prefers-color-scheme: dark)').matches].join(','));
      </script>
      """
    var messages = [String]()
    let view = PodView(html: html, size: CGSize(width: 390, height: 844), dark: true) {
      messages.append($0)
    }
    defer { view.detach() }
    view.start()
    for _ in 0..<500 where messages.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
    try #require(messages == ["390,844,true"])
    #expect(view.window == nil)
    view.reply("b2s=")
    for _ in 0..<500 where messages.count == 1 { try await Task.sleep(nanoseconds: 20_000_000) }
    try #require(messages == ["390,844,true", "ok"])
    var results = [Any?]()
    view.snapshot { results.append($0) }
    for _ in 0..<500 where results.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
    try #require(results.count == 1)
    let bytes = try #require(results[0] as? FlutterStandardTypedData)
    #expect(bytes.data.starts(with: [0xff, 0xd8]))
    let image = try #require(NSBitmapImageRep(data: bytes.data))
    #expect(image.pixelsWide == 390)
    #expect(image.pixelsHigh == 844)
    let pixel = try #require(image.colorAt(x: 195, y: 422))
    #expect(pixel.redComponent > 0.9 && pixel.greenComponent < 0.1)

    view.snapshot { results.append($0) }
    view.detach()
    view.detach()
    view.receive("late")
    #expect(results.count == 2)
    #expect(messages.count == 2)
    #expect(view.subviews.isEmpty)
  }
}
#endif
