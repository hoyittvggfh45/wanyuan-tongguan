import AVFoundation
import MediaPlayer
import Flutter
import Security
import UIKit
import WebKit
import JavaScriptCore

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    SecureKeyBridge.register(messenger: messenger)
    FanqieLoginBridge.register(messenger: messenger)
    IosFilesBridge.register(messenger: messenger)
    SystemTtsBridge.register(messenger: messenger)
    AudioSessionBridge.register(messenger: messenger)
    JsEngineBridge.register(messenger: messenger)
    ReaderDeviceBridge.register(messenger: messenger)
  }
}

/// 本机密钥库（iOS）：Keychain 通用密码项。
///
/// 取代 `flutter_secure_storage`（它在 Windows 端把 `win32` 钉在 5.x，挡住了
/// `wakelock_plus` / `package_info_plus` 的 Built-in Kotlin 版本，见 #205）。
///
/// - 每个条目 = 一个 account，service 固定为 `<bundle id>.secure_keys`；
/// - `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`：后台朗读/播放需要
///   设备首次解锁后即可读取，且绝不随备份恢复到另一台设备；
/// - 查询失败必须区分 `errSecItemNotFound`（真的没有）与其他错误：后者抛给
///   Dart，让 `SecureKeyProvider` 失败关闭，而不是当成“没有密钥”另建一把。
final class SecureKeyBridge {
  private static let service = "\(Bundle.main.bundleIdentifier ?? "com.fanrenxiuxianguanyingchuan").secure_keys"

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "fqapp/secure_keys", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard let arguments = call.arguments as? [String: Any],
        let key = arguments["key"] as? String,
        !key.isEmpty
      else {
        result(FlutterError(code: "BAD_ARGUMENT", message: "缺少 key", details: nil))
        return
      }
      do {
        switch call.method {
        case "read":
          result(try read(key))
        case "write":
          guard let value = arguments["value"] as? String else {
            result(FlutterError(code: "BAD_ARGUMENT", message: "缺少 value", details: nil))
            return
          }
          try write(key, value)
          result(nil)
        case "delete":
          try delete(key)
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      } catch {
        result(FlutterError(code: "KEYCHAIN", message: error.localizedDescription, details: nil))
      }
    }
  }

  private static func query(_ key: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
    ]
  }

  private static func read(_ key: String) throws -> String? {
    var lookup = query(key)
    lookup[kSecReturnData as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(lookup as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw KeychainError(status) }
    guard let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private static func write(_ key: String, _ value: String) throws {
    let data = Data(value.utf8)
    let update = [kSecValueData as String: data]
    let updated = SecItemUpdate(query(key) as CFDictionary, update as CFDictionary)
    if updated == errSecSuccess { return }
    if updated != errSecItemNotFound { throw KeychainError(updated) }
    var insert = query(key)
    insert[kSecValueData as String] = data
    insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let added = SecItemAdd(insert as CFDictionary, nil)
    guard added == errSecSuccess else { throw KeychainError(added) }
  }

  private static func delete(_ key: String) throws {
    let status = SecItemDelete(query(key) as CFDictionary)
    if status == errSecSuccess || status == errSecItemNotFound { return }
    throw KeychainError(status)
  }
}

struct KeychainError: LocalizedError {
  init(_ status: OSStatus) {
    self.status = status
  }

  let status: OSStatus

  var errorDescription: String? {
    SecCopyErrorMessageString(status, nil) as String? ?? "Keychain 错误 \(status)"
  }
}

// MARK: - 番茄登录窗口(iOS)

/// 番茄书架采集的登录入口。
///
/// Android 有原生登录页,Windows/Linux 用 `webview_windows`;iOS 上两者都没有,
/// 这里用 `WKWebView` 打开官方登录页,用户完成登录后点「读取书架」,把
/// `fanqienovel.com` 的 cookie 交回 Dart(`FanqieLibraryCaptureService.collect`
/// 拿到 cookie 后由 Rust/Dart 侧直接请求采集接口)。
///
/// 与桌面版同一套约束:只允许官方域名(离开就拦下并提示),读取时要求存在
/// `sessionid` / `sessionid_ss` / `sid_tt` 之一且非空,整串不超过 12 KB。
///
/// 回调恰好一次:`login` 的 result 由实例持有,按钮取消、下滑关闭、`cancelLogin`
/// 与读取成功都走同一个 [finish]。`cancelLogin` 不丢弃持有的 result(否则 Dart
/// 的 `await login()` 会永远挂起),而是用 nil 把它正常收口。
final class FanqieLoginBridge: NSObject {
  private static let allowedHosts = [
    "fanqienovel.com", "snssdk.com", "bytedance.com", "zijieapi.com",
  ]
  private static let loginURL = URL(string: "https://fanqienovel.com/main/writer/login")!
  private static var active: FanqieLoginBridge?

  private let result: FlutterResult
  private let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
  private let controller = UIViewController()
  private var finished = false

  private init(result: @escaping FlutterResult) {
    self.result = result
    super.init()
  }

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "fqapp/fanqie_account", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      // active 状态与所有 UIKit 操作都在主线程上串行处理,避免并发双开。
      DispatchQueue.main.async {
        switch call.method {
        case "login":
          let arguments = call.arguments as? [String: Any] ?? [:]
          login(dark: arguments["dark"] as? Bool ?? false, result: result)
        case "cancelLogin":
          active?.finish(nil)
          result(nil)
        case "clearSession":
          clearSession { result(nil) }
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }

  private static func login(dark: Bool, result: @escaping FlutterResult) {
    guard active == nil else {
      result(FlutterError(code: "BUSY", message: "登录窗口已打开", details: nil))
      return
    }
    guard let host = topViewController() else {
      result(FlutterError(code: "NO_WINDOW", message: "窗口尚未就绪", details: nil))
      return
    }
    let bridge = FanqieLoginBridge(result: result)
    active = bridge
    bridge.present(from: host, dark: dark)
  }

  private func present(from host: UIViewController, dark: Bool) {
    controller.view.backgroundColor = .systemBackground
    controller.title = "番茄登录"
    controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "取消", style: .plain, target: self, action: #selector(cancelTapped))
    controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "读取书架", style: .done, target: self, action: #selector(readTapped))

    webView.translatesAutoresizingMaskIntoConstraints = false
    webView.navigationDelegate = self
    webView.allowsBackForwardNavigationGestures = false
    controller.view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.topAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.topAnchor),
      webView.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
      webView.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
    ])
    if dark {
      controller.overrideUserInterfaceStyle = .dark
      webView.overrideUserInterfaceStyle = .dark
    }
    let navigation = UINavigationController(rootViewController: controller)
    navigation.modalPresentationStyle = .pageSheet
    host.present(navigation, animated: true)
    // 下滑关闭(交互式)也必须把待决的 result 收口,否则 Dart 会一直等。
    // presentationController 在 present 返回后才存在,不能在 present 之前取。
    navigation.presentationController?.delegate = self
    webView.load(URLRequest(url: Self.loginURL))
  }

  @objc private func cancelTapped() {
    finish(nil)
  }

  @objc private func readTapped() {
    // 先等一次 JS 执行,确保 cookie 已写进 WKWebsiteDataStore 再读取。
    webView.evaluateJavaScript("document.title") { [weak self] _, _ in
      self?.readCookies()
    }
  }

  private func readCookies() {
    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
      guard let self else { return }
      // 用户在读取途中点了取消:不再弹提示,也不再交回结果。
      guard !self.finished else { return }
      let scoped = cookies.filter { cookie in
        let domain = cookie.domain.hasPrefix(".")
          ? String(cookie.domain.dropFirst()) : cookie.domain
        return domain == "fanqienovel.com" || domain.hasSuffix(".fanqienovel.com")
      }
      let names = ["sessionid", "sessionid_ss", "sid_tt"]
      let hasLogin = scoped.contains { cookie in
        names.contains(cookie.name) && !cookie.value.isEmpty
      }
      guard hasLogin else {
        DispatchQueue.main.async { self.alert("尚未取得登录态", "请先在官方页面完成登录与验证,再点「读取书架」。") }
        return
      }
      let value = scoped.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
      guard value.utf8.count <= 12 * 1024 else {
        DispatchQueue.main.async { self.alert("登录态过大", "读取失败,请重试。") }
        return
      }
      DispatchQueue.main.async { self.finish(value) }
    }
  }

  private func alert(_ title: String, _ message: String) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "好", style: .default))
    controller.present(alert, animated: true)
  }

  /// 关闭窗口并把 result 恰好交回一次;[value] 为 nil 表示取消。
  ///
  /// [active] 要等关闭动画结束再清:若在 dismiss 还在跑时就放行下一次 login,
  /// 新的 present 会落在还没消失的旧窗口上,UIKit 可能拒绝,Dart 的 await 悬空。
  private func finish(_ value: String?) {
    guard !finished else { return }
    finished = true
    let complete = {
      if Self.active === self { Self.active = nil }
      self.result(value)
    }
    if let navigation = controller.navigationController,
      navigation.presentingViewController != nil
    {
      navigation.dismiss(animated: true, completion: complete)
    } else {
      // 交互式下滑已经关掉了窗口:直接交回结果,不再重复 dismiss。
      complete()
    }
  }

  private static func clearSession(completion: @escaping () -> Void) {
    let store = WKWebsiteDataStore.default()
    store.httpCookieStore.getAllCookies { cookies in
      let targets = cookies.filter { cookie in
        let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
        return domain == "fanqienovel.com" || domain.hasSuffix(".fanqienovel.com")
      }
      let group = DispatchGroup()
      for cookie in targets {
        group.enter()
        store.httpCookieStore.delete(cookie) { group.leave() }
      }
      group.notify(queue: .main) { completion() }
    }
  }

  static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
      ?? scene?.windows.first?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

extension FanqieLoginBridge: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.cancel)
      return
    }
    if url.scheme != "https" || url.user != nil || url.password != nil {
      decisionHandler(.cancel)
      return
    }
    let host = url.host ?? ""
    let allowed = FanqieLoginBridge.allowedHosts.contains { entry in
      host == entry || host.hasSuffix(".\(entry)")
    }
    if allowed {
      decisionHandler(.allow)
    } else {
      decisionHandler(.cancel)
      alert("已拦截跳转", "请留在番茄官方登录页面完成登录。")
    }
  }
}

extension FanqieLoginBridge: UIAdaptivePresentationControllerDelegate {
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    // 下滑关闭:login 必须收到 nil,而不是无限等待。
    finish(nil)
  }
}

// MARK: - 文件导出(iOS 分享面板)

/// `saveBackup` / `exportFanqieCapture` / `saveText` 在桌面上弹「另存为」,
/// iOS 没有等价的选择器,改为写临时文件再弹系统分享面板(存储到「文件」、
/// 发出去、AirDrop 都行)。Dart 侧拿到的是应用私有临时目录里的路径。
final class IosFilesBridge {
  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "fqapp/ios_files", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "saveFile" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let arguments = call.arguments as? [String: Any],
        let name = arguments["name"] as? String,
        let data = arguments["bytes"] as? FlutterStandardTypedData
      else {
        result(FlutterError(code: "BAD_ARGUMENT", message: "缺少文件内容", details: nil))
        return
      }
      presentShare(name: name, data: data.data, result: result)
    }
  }

  private static func presentShare(
    name: String, data: Data, result: @escaping FlutterResult
  ) {
    // 每次导出用独立子目录:同名的两次导出不会互相覆盖尚未分享完的文件。
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("fqapp-share", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(sanitize(name))
    do {
      try data.write(to: url, options: .atomic)
    } catch {
      result(FlutterError(code: "WRITE", message: error.localizedDescription, details: nil))
      return
    }
    DispatchQueue.main.async {
      guard let host = FanqieLoginBridge.topViewController() else {
        result(FlutterError(code: "NO_WINDOW", message: "窗口尚未就绪", details: nil))
        return
      }
      let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      if let popover = activity.popoverPresentationController,
        UIDevice.current.userInterfaceIdiom == .pad
      {
        popover.sourceView = host.view
        popover.sourceRect = CGRect(
          x: host.view.bounds.midX, y: host.view.bounds.midY, width: 0, height: 0)
        popover.permittedArrowDirections = []
      }
      // 分享面板的完成回调:Dart 侧约定「返回 nil = 取消」(见
      // desktop_platform.dart 的 _save)。取消要回 nil、失败要回错误,只有真正
      // 完成才把临时文件路径交回去——原实现无视完成标志,取消也报成功。
      var reported = false
      activity.completionWithItemsHandler = { _, completed, _, error in
        guard !reported else { return }
        reported = true
        if let error {
          result(FlutterError(code: "SHARE", message: error.localizedDescription, details: nil))
        } else if completed {
          result(url.path)
        } else {
          result(nil)
        }
      }
      host.present(activity, animated: true)
    }
  }

  private static func sanitize(_ name: String) -> String {
    let cleaned = name.replacingOccurrences(
      of: "[\\\\/:*?\"<>|]", with: "_", options: .regularExpression)
    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "fqapp-export" : trimmed
  }
}

// MARK: - 系统朗读

final class SystemTtsBridge: NSObject, FlutterStreamHandler, AVSpeechSynthesizerDelegate {
  private static var instance: SystemTtsBridge?
  private lazy var synthesizer: AVSpeechSynthesizer = {
    let synthesizer = AVSpeechSynthesizer()
    synthesizer.delegate = self
    synthesizer.usesApplicationAudioSession = true
    return synthesizer
  }()
  private var sink: FlutterEventSink?
  private var utterances: [ObjectIdentifier: String] = [:]
  private var voice: AVSpeechSynthesisVoice?
  private var rate = AVSpeechUtteranceDefaultSpeechRate
  private var volume: Float = 1

  static func register(messenger: FlutterBinaryMessenger) {
    let bridge = SystemTtsBridge()
    instance = bridge
    let events = FlutterEventChannel(name: "fqapp/system_tts_events", binaryMessenger: messenger)
    events.setStreamHandler(bridge)
    let methods = FlutterMethodChannel(name: "fqapp/system_tts", binaryMessenger: messenger)
    methods.setMethodCallHandler { call, result in bridge.handle(call, result: result) }
  }

  private func stop() {
    // Clear identities before cancellation: late delegate callbacks belong to old speech.
    utterances.removeAll()
    synthesizer.stopSpeaking(at: .immediate)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "engines":
      let voices: [[String: String]] = AVSpeechSynthesisVoice.speechVoices().compactMap { voice in
        guard let data = try? JSONSerialization.data(withJSONObject: ["name": voice.name, "locale": voice.language]),
              let package = String(data: data, encoding: .utf8) else { return nil }
        return ["package": package, "label": "\(voice.name) (\(voice.language))"]
      }
      result(["defaultEngine": "ios", "engines": [["package": "ios", "label": "系统默认语音"]] + voices])
    case "initialize":
      stop()
      if let engine = args["engine"] as? String, engine.hasPrefix("{"),
         let data = engine.data(using: .utf8),
         let selection = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
        voice = AVSpeechSynthesisVoice.speechVoices().first {
          $0.name == selection["name"] && $0.language == selection["locale"]
        }
      } else {
        voice = AVSpeechSynthesisVoice(language: "zh-CN")
      }
      guard voice != nil else {
        result(FlutterError(code: "tts_failed", message: "系统语音不可用，请在设置中安装中文语音", details: nil))
        return
      }
      let requestedRate = (args["rate"] as? NSNumber)?.floatValue ?? 1
      rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, requestedRate * 0.5))
      result(300)
    case "speak":
      guard let text = args["text"] as? String, let id = args["id"] as? String,
            !text.isEmpty, !id.isEmpty, let voice else {
        result(FlutterError(code: "tts_failed", message: "缺少朗读内容或系统语音", details: nil))
        return
      }
      if args["queue"] as? Bool != true { stop() }
      let utterance = AVSpeechUtterance(string: text)
      utterance.voice = voice
      utterance.rate = rate
      utterance.volume = volume
      utterances[ObjectIdentifier(utterance)] = id
      synthesizer.speak(utterance)
      result(nil)
    case "setVolume":
      volume = min(1, max(0, (args["volume"] as? NSNumber)?.floatValue ?? 1))
      result(nil)
    case "pause", "stop", "shutdown":
      stop()
      result(nil)
    case "settings":
      result(FlutterError(code: "unsupported_platform", message: "请在「设置 › 辅助功能 › 朗读内容」里调整系统语音", details: nil))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    guard let id = utterances[ObjectIdentifier(utterance)] else { return }
    sink?(["type": "start", "id": id])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
    guard let id = utterances[ObjectIdentifier(utterance)] else { return }
    sink?(["type": "range", "id": id, "start": range.location, "end": NSMaxRange(range)])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    guard let id = utterances.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
    sink?(["type": "done", "id": id])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    guard let id = utterances.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
    sink?(["type": "error", "id": id])
  }
}

// MARK: - 锁屏 / 控制中心 / 耳机键（iOS 的媒体会话）
//
// 安卓侧由 `ListenKeepAliveService` 提供前台服务 + MediaSessionCompat；iOS 没有
// 等价物，必须自己组合 AVAudioSession（让音频在后台继续）+ MPNowPlayingInfoCenter
// （锁屏与任务切换器里的卡片）+ MPRemoteCommandCenter（锁屏按钮、耳机线控、
// 车机与蓝牙按键）。Dart 侧只在播放状态变化时推一次元数据，收到的远端命令
// 复用安卓那套 `_handleRemoteAction`，两端行为因此一致。
//
//   MethodChannel `fqapp/audio_session`        "update" / "stop"
//   EventChannel  `fqapp/audio_session/events` play / pause / playPause / next / prev / seek / stop
final class AudioSessionBridge: NSObject {
  private static let methodName = "fqapp/audio_session"
  private static let eventName = "fqapp/audio_session/events"

  private static var sink: FlutterEventSink?
  private static var owner: String?
  private static var sessionID = 0
  private static var intent = 0
  private static var interruptedSession: Int?
  private static var interrupted = false
  private static var configured = false
  private static var sessionActive = false
  private static var playing = false
  private static var backgroundWindows: [Int: UIBackgroundTaskIdentifier] = [:]
  private static var nextBackgroundWindow = 0
  private static var artwork: MPMediaItemArtwork?
  private static var artworkKey: String?
  private static var artworkTask: URLSessionDataTask?

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: methodName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
#if DEBUG
      case "debugSnapshot":
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        result([
          "owner": owner as Any? ?? NSNull(),
          "session": sessionID,
          "playing": playing,
          "title": info[MPMediaItemPropertyTitle] ?? NSNull(),
          "category": AVAudioSession.sharedInstance().category.rawValue,
          "mode": AVAudioSession.sharedInstance().mode.rawValue,
        ])
#endif
      case "claim":
        guard let args = call.arguments as? [String: Any],
              let newOwner = args["owner"] as? String,
              let newSession = args["session"] as? Int,
              newSession > sessionID else { result(nil); return }
        clearMedia()
        owner = newOwner
        sessionID = newSession
        intent = args["intent"] as? Int ?? 0
        result(nil)
      case "cancelInterruption":
        if let args = call.arguments as? [String: Any], matches(args),
           (args["intent"] as? Int ?? -1) >= intent {
          intent = args["intent"] as? Int ?? intent
          interruptedSession = nil
        }
        result(nil)
      case "prepare":
        if let args = call.arguments as? [String: Any], matches(args) {
          configureSession(args["mode"] as? String ?? "audio")
          activateSession()
        }
        result(nil)
      case "setPlaying":
        if let args = call.arguments as? [String: Any], matches(args),
           (args["intent"] as? Int ?? -1) >= intent {
          playing = args["playing"] as? Bool ?? false
          let center = MPNowPlayingInfoCenter.default()
          if center.nowPlayingInfo != nil {
            center.playbackState = playing ? .playing : .paused
            if !playing { center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = 0.0 }
          }
        }
        result(nil)
      case "releaseIfIdle":
        if let args = call.arguments as? [String: Any], owner == nil,
           args["session"] as? Int == sessionID {
          deactivateSession()
        }
        result(nil)
      case "update":
        guard let arguments = call.arguments as? [String: Any] else {
          result(FlutterError(code: "BAD_ARGUMENT", message: "缺少媒体元数据", details: nil))
          return
        }
        if matches(arguments), (arguments["intent"] as? Int ?? -1) >= intent {
          intent = arguments["intent"] as? Int ?? intent
          apply(arguments)
        }
        result(nil)
      case "beginBackgroundWindow":
        guard let args = call.arguments as? [String: Any], matches(args) else {
          result(nil)
          return
        }
        nextBackgroundWindow += 1
        let token = nextBackgroundWindow
        let task = UIApplication.shared.beginBackgroundTask(withName: "fqapp-chapter-switch") {
          endBackgroundWindow(token)
        }
        if task == .invalid { result(nil); return }
        backgroundWindows[token] = task
        result(token)
      case "endBackgroundWindow":
        if let args = call.arguments as? [String: Any], let token = args["token"] as? Int {
          endBackgroundWindow(token)
        }
        result(nil)
      case "stop":
        if let args = call.arguments as? [String: Any], matches(args) {
          teardown()
          owner = nil
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    FlutterEventChannel(name: eventName, binaryMessenger: messenger)
      .setStreamHandler(Events())
    // 冷启动不主动激活音频会话：没有音频在播时抢会话既没必要，在 CI 的
    // 无声模拟器上还可能拖慢启动。第一次 update 会按 mode 配置并激活。
    registerCommands()
    observeInterruptions()
  }

  private static func endBackgroundWindow(_ token: Int) {
    guard let task = backgroundWindows.removeValue(forKey: token) else { return }
    UIApplication.shared.endBackgroundTask(task)
  }

  private static func matches(_ arguments: [String: Any]) -> Bool {
    owner != nil && arguments["owner"] as? String == owner &&
      arguments["session"] as? Int == sessionID
  }

  // MARK: - 会话

  /// 当前音频会话的用途：`audio` 是听书（长语音），`video` 是影视。
  private static var sessionMode = ""

  private static func configureSession(_ mode: String = "audio") {
    let session = AVAudioSession.sharedInstance()
    // 听书是长语音，走 spokenAudio：静音键不打断，也不会启用系统为音乐准备的
    // 空间音频；影视要走 moviePlayback，否则 AirPods 的语音优化会压到音轨上。
    let wanted = mode == "video" ? AVAudioSession.Mode.moviePlayback
                                 : AVAudioSession.Mode.spokenAudio
    let changed = !configured || sessionMode != mode
    guard changed else { return }
    do {
      try session.setCategory(.playback, mode: wanted, options: [])
      configured = true
      sessionMode = mode
    } catch {
      configured = false
      NSLog("audio session category failed: \(error.localizedDescription)")
    }
  }

  private static func activateSession() {
    guard configured, !interrupted else { return }
    do {
      try AVAudioSession.sharedInstance().setActive(true, options: [])
      sessionActive = true
    } catch {
      sessionActive = false
      NSLog("audio session activate failed: \(error.localizedDescription)")
    }
  }

  private static func apply(_ arguments: [String: Any]) {
    configureSession(arguments["mode"] as? String ?? "audio")
    // 只有 playing 为真才强行激活：暂停时保持会话，让锁屏卡片留在原地。
    let nowPlaying = arguments["playing"] as? Bool ?? false
    if nowPlaying { activateSession() }
    playing = nowPlaying

    let title = arguments["title"] as? String ?? ""
    let episode = arguments["episode"] as? String ?? ""
    let positionMs = arguments["positionMs"] as? Int ?? 0
    let durationMs = arguments["durationMs"] as? Int ?? 0
    let rate = arguments["rate"] as? Double ?? 1
    let hasPrev = arguments["hasPrev"] as? Bool ?? false
    let hasNext = arguments["hasNext"] as? Bool ?? false
    let cover = arguments["cover"] as? String ?? ""

    var info: [String: Any] = [
      MPMediaItemPropertyTitle: title.isEmpty ? "什锦铺" : title,
      MPMediaItemPropertyAlbumTitle: episode,
      MPMediaItemPropertyPlaybackDuration: Double(durationMs) / 1000.0,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(positionMs) / 1000.0,
      MPNowPlayingInfoPropertyPlaybackRate: nowPlaying ? rate : 0.0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
      MPNowPlayingInfoPropertyIsLiveStream: false,
      MPMediaItemPropertyAlbumTrackNumber: 1,
    ]
    if cover != artworkKey {
      artwork = nil
      artworkKey = nil
      artworkTask?.cancel()
    }
    if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    MPNowPlayingInfoCenter.default().playbackState = nowPlaying ? .playing : .paused

    MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] = episode

    commands(enabled: true, hasPrev: hasPrev, hasNext: hasNext)
    if !cover.isEmpty { loadArtwork(coverURL: cover) }
  }

  private static func loadArtwork(coverURL: String) {
    guard coverURL != artworkKey else { return }
    artworkKey = coverURL
    artworkTask?.cancel()
    guard let url = URL(string: coverURL) else { return }
    // 封面来自 CDN，下载失败只是没有大图，不影响播放。
    let artworkSession = sessionID
    artworkTask = URLSession.shared.dataTask(with: url) { data, _, _ in
      guard let data, let image = UIImage(data: data) else { return }
      let cover = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
      DispatchQueue.main.async {
        guard coverURL == artworkKey, artworkSession == sessionID, owner != nil else { return }
        artwork = cover
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyArtwork] = cover
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
      }
    }
    artworkTask?.resume()
  }

  private static func clearMedia() {
    for token in Array(backgroundWindows.keys) { endBackgroundWindow(token) }
    playing = false
    interruptedSession = nil
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    MPNowPlayingInfoCenter.default().playbackState = .stopped
    commands(enabled: false, hasPrev: false, hasNext: false)
    artwork = nil
    artworkKey = nil
    artworkTask?.cancel()
    artworkTask = nil
  }

  private static func teardown() {
    clearMedia()
    deactivateSession()
  }

  private static func deactivateSession() {
    guard sessionActive else { return }
    do {
      // notifyOthersOnDeactivation：让别的 App（音乐、播客）能接着播。
      try AVAudioSession.sharedInstance().setActive(
        false, options: [.notifyOthersOnDeactivation])
      sessionActive = false
    } catch {
      NSLog("audio session deactivate failed: \(error.localizedDescription)")
    }
  }

  // MARK: - 远端命令

  private static func commands(enabled: Bool, hasPrev: Bool, hasNext: Bool) {
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.isEnabled = enabled
    center.pauseCommand.isEnabled = enabled
    center.togglePlayPauseCommand.isEnabled = enabled
    center.stopCommand.isEnabled = enabled
    center.changePlaybackPositionCommand.isEnabled = enabled
    center.previousTrackCommand.isEnabled = enabled && hasPrev
    center.nextTrackCommand.isEnabled = enabled && hasNext
    center.skipForwardCommand.isEnabled = false
    center.skipBackwardCommand.isEnabled = false
  }

  private static func registerCommands() {
    let center = MPRemoteCommandCenter.shared()

    func handler(_ action: String) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
      return { _ in
        if action == "pause" || action == "stop" || action == "playPause" ||
           action == "next" || action == "prev" {
          interruptedSession = nil
        }
        emit(["action": action])
        return .success
      }
    }

    center.playCommand.addTarget { handler("play")($0) }
    center.pauseCommand.addTarget { handler("pause")($0) }
    center.togglePlayPauseCommand.addTarget { handler("playPause")($0) }
    center.stopCommand.addTarget { handler("stop")($0) }
    center.nextTrackCommand.addTarget { handler("next")($0) }
    center.previousTrackCommand.addTarget { handler("prev")($0) }
    center.changePlaybackPositionCommand.addTarget { event in
      guard let seek = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      emit(["action": "seek", "positionMs": Int(seek.positionTime * 1000)])
      return .success
    }
    commands(enabled: false, hasPrev: false, hasNext: false)
  }

  // MARK: - 中断与路由变化

  private static func observeInterruptions() {
    let center = NotificationCenter.default
    center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { note in
      guard
        let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
        let type = AVAudioSession.InterruptionType(rawValue: raw)
      else { return }
      switch type {
      case .began:
        guard !interrupted else { return }
        interrupted = true
        sessionActive = false
        interruptedSession = playing && owner != nil ? sessionID : nil
        if interruptedSession != nil { emit(["action": "interruptionPause"]) }
      case .ended:
        let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
          .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
        interrupted = false
        let resume = interruptedSession == sessionID && owner != nil &&
          options.contains(.shouldResume)
        interruptedSession = nil
        if resume {
          activateSession()
          if sessionActive { emit(["action": "interruptionResume"]) }
        }
      @unknown default:
        break
      }
    }
    center.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { note in
      guard
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
      else { return }
      // 拔耳机时 iOS 会把音频切到外放，听书场景里这是打扰，直接暂停。
      if reason == .oldDeviceUnavailable {
        interruptedSession = nil
        if playing { emit(["action": "pause"]) }
      }
    }
  }

  private static func emit(_ payload: [String: Any]) {
    guard let sink, let eventOwner = owner else { return }
    // 先固定事件身份再交给主线程，不能把旧命令重新标为新会话。
    var event = payload
    event["owner"] = eventOwner
    event["session"] = sessionID
    event["intent"] = intent
    let captured = event
    if Thread.isMainThread {
      sink(captured)
    } else {
      DispatchQueue.main.async { sink(captured) }
    }
  }

  private final class Events: NSObject, FlutterStreamHandler {
    func onListen(
      withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink
    ) -> FlutterError? {
      AudioSessionBridge.sink = events
      return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
      AudioSessionBridge.sink = nil
      return nil
    }
  }
}

// MARK: - JS 规则引擎（iOS）：JavaScriptCore 实现安卓 QuickJS 同名通道
//
// 狸猫苹果版的路子是 Flutter 壳内嵌解释型引擎（它用 Rust QuickJS +
// JavaScriptCore + Node + 内嵌 Python），iOS 不许跑 dex/jar，规则只能
// 解释执行。我方海阔/js/dr 规则本来就全走 Dart prelude + 原生宿主函数
// （setResult/request/fetch/pdfa/pdfh/pd/print），安卓侧由 QuickJS
// nativeEval 提供，iOS 侧用系统 JavaScriptCore 提供同一契约：
// 通道 juhe/quickjs，status/eval，回包信封 {ok,result|error} JSON 串。
// py/jar/vpm 在 iOS 不能执行，Dart 侧如实报不支持，不假装能装。
final class JsEngineBridge {
  private static let queue = DispatchQueue(
    label: "hongmeng.js-engine", attributes: .concurrent)
  private static let slots = DispatchSemaphore(value: 3)

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "juhe/quickjs", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "status":
        result("{\"available\":true,\"engine\":\"JavaScriptCore\"}")
      case "eval":
        let args = call.arguments as? [String: Any] ?? [:]
        guard let script = args["script"] as? String else {
          result(FlutterError(
            code: "invalid_argument", message: "缺少 JS 脚本", details: nil))
          return
        }
        let timeout = (args["timeoutMs"] as? NSNumber)?.intValue ?? 10000
        queue.async {
          slots.wait()
          let envelope = eval(script: script, timeoutMs: timeout)
          slots.signal()
          DispatchQueue.main.async { result(envelope) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func envelope(ok: Bool, value: Any?, error: String?) -> String {
    var dict: [String: Any] = ["ok": ok]
    if ok { dict["result"] = value ?? NSNull() }
    if let error { dict["error"] = error }
    if let data = try? JSONSerialization.data(withJSONObject: dict),
      let text = String(data: data, encoding: .utf8)
    {
      return text
    }
    return "{\"ok\":false,\"error\":\"JS 结果无法序列化\"}"
  }

  private static func jsonSafe(_ value: Any?) -> Any? {
    guard let value else { return nil }
    if value is NSNull || value is String || value is NSNumber { return value }
    if let array = value as? [Any] { return array.map { jsonSafe($0) ?? NSNull() } }
    if let dict = value as? [String: Any] {
      var out: [String: Any] = [:]
      for (k, v) in dict { out[k] = jsonSafe(v) ?? NSNull() }
      return out
    }
    return String(describing: value)
  }

  private static func eval(script: String, timeoutMs: Int) -> String {
    guard let context = JSContext() else {
      return envelope(ok: false, value: nil, error: "JS 引擎不可用")
    }
    var exceptionText: String?
    context.exceptionHandler = { _, exception in
      exceptionText = exception?.toString() ?? "JS 执行失败"
    }
    var resultValue: Any?
    var resultSet = false
    var timers: [Int: Timer] = [:]
    var nextTimer = 1

    let setResult: @convention(block) (JSValue?) -> Void = { value in
      resultValue = jsonSafe(value?.toObject())
      resultSet = true
    }
    context.setObject(setResult, forKeyedSubscript: "setResult" as NSString)

    let printFn: @convention(block) (JSValue?) -> Void = { value in
      NSLog("[js] %@", value?.toString() ?? "")
    }
    context.setObject(printFn, forKeyedSubscript: "print" as NSString)

    let fetchFn: @convention(block) (String) -> String? = { url in
      httpSync(url: url, method: "GET", headers: [:], body: nil, timeoutMs: 15000)
    }
    context.setObject(fetchFn, forKeyedSubscript: "fetch" as NSString)

    let requestFn: @convention(block) (JSValue?) -> String = { arg in
      guard let arg else { return "" }
      if arg.isString {
        return httpSync(
          url: arg.toString() ?? "", method: "GET", headers: [:],
          body: nil, timeoutMs: 15000) ?? ""
      }
      let dict = arg.toDictionary() as? [String: Any] ?? [:]
      // Hope 信封口径与安卓 hopeEnvelope 一致：回 {ok,status,headers,body,url}
      if (dict["__hopeEnvelope"] as? NSNumber)?.intValue == 1 {
        return hopeEnvelope(dict)
      }
      let url = dict["url"] as? String ?? ""
      if url.isEmpty { return "" }
      let method = (dict["method"] as? String ?? "GET").uppercased()
      var headers: [String: String] = [:]
      if let raw = dict["headers"] as? [String: Any] {
        for (k, v) in raw { headers[k] = String(describing: v) }
      }
      let body = dict["body"] as? String
      let timeout = (dict["timeoutMs"] as? NSNumber)?.intValue ?? 0
      return httpSync(
        url: url, method: method, headers: headers, body: body,
        timeoutMs: timeout > 0 ? timeout : 15000) ?? ""
    }
    context.setObject(requestFn, forKeyedSubscript: "request" as NSString)

    let pdfaFn: @convention(block) (String, String) -> String = { html, sel in
      HtmlQuery.pdfa(html: html, selector: sel)
    }
    context.setObject(pdfaFn, forKeyedSubscript: "pdfa" as NSString)
    let pdfhFn: @convention(block) (String, String) -> String = { html, sel in
      HtmlQuery.pdfh(html: html, selector: sel)
    }
    context.setObject(pdfhFn, forKeyedSubscript: "pdfh" as NSString)
    let pdFn: @convention(block) (String, String, String?) -> String = {
      html, sel, attr in
      HtmlQuery.pd(html: html, selector: sel, attr: attr ?? "")
    }
    context.setObject(pdFn, forKeyedSubscript: "pd" as NSString)

    let setTimeoutFn: @convention(block) (JSValue?, Double) -> Int = { fn, ms in
      let id = nextTimer
      nextTimer += 1
      let timer = Timer(timeInterval: max(0, ms) / 1000.0, repeats: false) { _ in
        timers.removeValue(forKey: id)
        _ = fn?.call(withArguments: [])
      }
      timers[id] = timer
      RunLoop.current.add(timer, forMode: .default)
      return id
    }
    context.setObject(setTimeoutFn, forKeyedSubscript: "setTimeout" as NSString)
    let clearTimeoutFn: @convention(block) (Int) -> Void = { id in
      timers.removeValue(forKey: id)?.invalidate()
    }
    context.setObject(
      clearTimeoutFn, forKeyedSubscript: "clearTimeout" as NSString)

    context.evaluateScript(prelude)
    let value = context.evaluateScript(script)
    if let exceptionText {
      return envelope(ok: false, value: nil, error: exceptionText)
    }
    // Promise 结果：挂 then/catch 后转 runloop 等落定（微任务与定时器）。
    var promiseSettled = true
    var promiseValue: Any?
    var promiseError: String?
    if let value, value.isObject,
      let then = value.objectForKeyedSubscript("then"), then.isObject
    {
      promiseSettled = false
      let onOk: @convention(block) (JSValue?) -> Void = { v in
        promiseValue = jsonSafe(v?.toObject())
        promiseSettled = true
      }
      let onErr: @convention(block) (JSValue?) -> Void = { v in
        promiseError = v?.toString() ?? "JS Promise 失败"
        promiseSettled = true
      }
      _ = then.call(withArguments: [
        unsafeBitCast(onOk, to: AnyObject.self),
        unsafeBitCast(onErr, to: AnyObject.self),
      ])
    }
    let deadline = Date().addingTimeInterval(
      Double(max(1000, timeoutMs)) / 1000.0)
    while Date() < deadline {
      if promiseSettled && (resultSet || timers.isEmpty) { break }
      if !promiseSettled || !timers.isEmpty {
        RunLoop.current.run(
          mode: .default, before: Date().addingTimeInterval(0.05))
      } else {
        break
      }
      if let exceptionText {
        return envelope(ok: false, value: nil, error: exceptionText)
      }
    }
    for timer in timers.values { timer.invalidate() }
    if let promiseError {
      return envelope(ok: false, value: nil, error: promiseError)
    }
    if !promiseSettled {
      return envelope(ok: false, value: nil, error: "JS 执行超时")
    }
    if resultSet {
      return envelope(ok: true, value: resultValue, error: nil)
    }
    if let promiseValue {
      return envelope(ok: true, value: promiseValue, error: nil)
    }
    if let value, !value.isUndefined, !value.isNull {
      return envelope(ok: true, value: jsonSafe(value.toObject()), error: nil)
    }
    return envelope(ok: true, value: nil, error: nil)
  }

  private static let prelude = """
    var console = { log: function(){ print(Array.prototype.join.call(arguments, ' ')); },
      info: function(){ print(Array.prototype.join.call(arguments, ' ')); },
      warn: function(){ print(Array.prototype.join.call(arguments, ' ')); },
      error: function(){ print(Array.prototype.join.call(arguments, ' ')); } };
    var globalThis = this;
    function atob(s){ var chars='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      s=String(s).replace(/[^A-Za-z0-9+/=]/g,''); var out='';
      for(var i=0;i<s.length;i+=4){ var a=chars.indexOf(s[i]),b=chars.indexOf(s[i+1]),
        c=s[i+2]==='='?-1:chars.indexOf(s[i+2]),d=s[i+3]==='='?-1:chars.indexOf(s[i+3]);
        out+=String.fromCharCode((a<<2)|(b>>4));
        if(c>=0) out+=String.fromCharCode(((b&15)<<4)|(c>>2));
        if(d>=0) out+=String.fromCharCode(((c&3)<<6)|d); } return out; }
    function btoa(s){ var chars='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      s=String(s); var out='';
      for(var i=0;i<s.length;i+=3){ var a=s.charCodeAt(i),
        b=i+1<s.length?s.charCodeAt(i+1):-1,c=i+2<s.length?s.charCodeAt(i+2):-1;
        out+=chars[a>>2]+chars[((a&3)<<4)|(b<0?0:b>>4)];
        out+=b<0?'=':chars[((b&15)<<2)|(c<0?0:c>>6)];
        out+=c<0?'=':chars[c&63]; } return out; }
    """

  // MARK: 同步取页（与安卓 QuickJSBridge.fetch/requestJson 同口径）

  private static func httpSync(
    url: String, method: String, headers: [String: String],
    body: String?, timeoutMs: Int
  ) -> String? {
    guard let target = URL(string: url) else { return nil }
    var request = URLRequest(url: target)
    request.httpMethod = method
    request.timeoutInterval = Double(max(1000, timeoutMs)) / 1000.0
    request.setValue(
      "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
        + "Mobile/15E148 Safari/604.1",
      forHTTPHeaderField: "User-Agent")
    request.setValue("*/*", forHTTPHeaderField: "Accept")
    for (k, v) in headers {
      let lk = k.lowercased()
      if ["accept-encoding", "connection", "host", "content-length"]
        .contains(lk) { continue }
      request.setValue(v, forHTTPHeaderField: k)
    }
    if method != "GET" && method != "HEAD" {
      request.httpBody = Data((body ?? "").utf8)
      if request.value(forHTTPHeaderField: "Content-Type") == nil {
        request.setValue(
          "application/octet-stream", forHTTPHeaderField: "Content-Type")
      }
    }
    let semaphore = DispatchSemaphore(value: 0)
    var output: String?
    let task = URLSession.shared.dataTask(with: request) { data, response, _ in
      defer { semaphore.signal() }
      guard let data, data.count <= 8 * 1024 * 1024 else { return }
      let http = response as? HTTPURLResponse
      let text = decodeBody(
        data, contentType: http?.value(forHTTPHeaderField: "Content-Type"))
      if looksLikeCfChallenge(text, status: http?.statusCode ?? 0) {
        output = "\u{1}CF" + text
      } else {
        output = text
      }
    }
    task.resume()
    _ = semaphore.wait(
      timeout: .now() + Double(max(1000, timeoutMs)) / 1000.0 + 5)
    return output
  }

  private static func hopeEnvelope(_ dict: [String: Any]) -> String {
    let url = dict["url"] as? String ?? ""
    let method = (dict["method"] as? String ?? "GET").uppercased()
    var headers: [String: String] = [:]
    if let raw = dict["headers"] as? [String: Any] {
      for (k, v) in raw { headers[k] = String(describing: v) }
    }
    let body = dict["body"] as? String
    let binary = (dict["binary"] as? NSNumber)?.boolValue ?? false
    guard let target = URL(string: url) else {
      return "{\"ok\":false,\"status\":0,\"headers\":{},\"body\":\"\",\"url\":\"\",\"blocked\":false}"
    }
    var request = URLRequest(url: target)
    request.httpMethod = method
    request.timeoutInterval = 20
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    if method != "GET" && method != "HEAD" {
      request.httpBody = Data((body ?? "").utf8)
    }
    let semaphore = DispatchSemaphore(value: 0)
    var out: [String: Any] = [
      "ok": false, "status": 0, "headers": [String: String](),
      "body": "", "url": url, "blocked": false,
    ]
    let task = URLSession.shared.dataTask(with: request) { data, response, _ in
      defer { semaphore.signal() }
      guard let data else { return }
      let http = response as? HTTPURLResponse
      var responseHeaders: [String: String] = [:]
      if let http {
        for (k, v) in http.allHeaderFields {
          responseHeaders[String(describing: k).lowercased()] =
            String(describing: v)
        }
      }
      out["ok"] = true
      out["status"] = http?.statusCode ?? 0
      out["headers"] = responseHeaders
      out["url"] = http?.url?.absoluteString ?? url
      if binary {
        out["bodyBase64"] = data.base64EncodedString()
      } else {
        out["body"] = decodeBody(
          data, contentType: http?.value(forHTTPHeaderField: "Content-Type"))
      }
    }
    task.resume()
    _ = semaphore.wait(timeout: .now() + 25)
    if let data = try? JSONSerialization.data(withJSONObject: out),
      let text = String(data: data, encoding: .utf8)
    {
      return text
    }
    return "{\"ok\":false,\"status\":0,\"headers\":{},\"body\":\"\",\"url\":\"\",\"blocked\":false}"
  }

  private static func decodeBody(_ data: Data, contentType: String?) -> String {
    var name: String?
    if let contentType {
      name = charsetOf(contentType)
    }
    if name == nil {
      let head = String(
        data: data.prefix(2048), encoding: .isoLatin1) ?? ""
      if let range = head.range(
        of: "charset\\s*=\\s*[\"']?([a-z0-9_\\-]+)",
        options: [.regularExpression, .caseInsensitive])
      {
        let matched = String(head[range])
        name = matched.split(separator: "=").last.map {
          $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }
      }
    }
    if let name {
      let lower = name.lowercased()
      if lower == "gbk" || lower == "gb2312" || lower == "gb18030"
        || lower == "gb_2312-80"
      {
        // NSGB18030StringEncoding
        let encoding = String.Encoding(rawValue: 0x8000_0632)
        if let text = String(data: data, encoding: encoding) { return text }
      }
    }
    return String(data: data, encoding: .utf8)
      ?? String(data: data, encoding: .isoLatin1) ?? ""
  }

  private static func charsetOf(_ contentType: String) -> String? {
    guard
      let range = contentType.range(
        of: "charset\\s*=\\s*[\"']?([a-z0-9_\\-]+)",
        options: [.regularExpression, .caseInsensitive])
    else { return nil }
    let matched = String(contentType[range])
    return matched.split(separator: "=").last.map {
      $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }
  }

  private static func looksLikeCfChallenge(_ body: String, status: Int) -> Bool {
    if body.isEmpty { return false }
    let head = String(body.prefix(4000)).lowercased()
    if head.contains("just a moment") || head.contains("cf-chl")
      || head.contains("__cf_chl") || head.contains("challenge-platform")
      || head.contains("attention required")
    {
      return true
    }
    return (status == 403 || status == 429 || status == 503)
      && head.contains("cloudflare")
  }
}

// MARK: - pdfa/pdfh/pd：海阔 && 链选择器（jsoup 等价子集，自写）

enum HtmlQuery {
  private static let attrTails: Set<String> = [
    "text", "html", "outerhtml", "outer", "innerhtml", "inner",
    "href", "src", "data-src", "data-original", "data-original-src",
    "data-echo", "data-lazy", "data-lazysrc", "data-url", "data-href",
    "data-id", "data-vid", "data-name", "data-title", "data-pic",
    "title", "alt", "onclick", "style", "id", "class",
    "key", "value", "poster", "content", "datetime", "url", "pic",
    "name", "actor", "area", "year", "lang", "type", "dir", "num",
    "sort", "remarks", "score", "vod_id", "author", "date", "width",
    "height", "srcset", "data-srcset",
  ]
  private static let knownTags: Set<String> = [
    "html", "head", "body", "div", "span", "a", "img", "ul", "ol",
    "li", "dl", "dt", "dd", "p", "h1", "h2", "h3", "h4", "h5", "h6",
    "table", "tr", "td", "th", "tbody", "thead", "tfoot", "em",
    "strong", "b", "i", "u", "s", "small", "big", "section",
    "article", "header", "footer", "nav", "main", "aside", "video",
    "audio", "source", "iframe", "script", "style", "form", "input",
    "button", "select", "option", "textarea", "label", "br", "hr",
    "figure", "figcaption", "picture", "time", "font", "center",
    "pre", "code", "svg", "canvas",
  ]

  private static func isAttrTail(_ part: String) -> Bool {
    let p = part.trimmingCharacters(in: .whitespaces)
    if p.isEmpty { return false }
    for ch in p {
      if !(ch.isLetter || ch.isNumber || ch == "-" || ch == "_"
        || ch == ":") { return false }
    }
    if p.hasSuffix(":") { return false }
    let lower = p.lowercased()
    if attrTails.contains(lower) { return true }
    if lower.contains(":") { return false }
    return !knownTags.contains(lower)
  }

  private static func splitChain(_ rule: String) -> ([String], String) {
    let parts = rule.split(separator: "&", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
    // && 分隔：split("&") 会产生空段，过滤后等价。
    let cleaned = parts.filter { !$0.isEmpty }
    if cleaned.isEmpty { return ([], "Text") }
    if cleaned.count == 1 { return (cleaned, "Text") }
    if let last = cleaned.last, isAttrTail(last) {
      return (Array(cleaned.dropLast()), last)
    }
    return (cleaned, "Text")
  }

  static func pdfa(html: String, selector: String) -> String {
    let (selectors, _) = splitChain(selector)
    let doc = HtmlParser.parse(html)
    let elements = selectChain(doc, selectors)
    let array = elements.map { $0.outerHtml() }
    if let data = try? JSONSerialization.data(withJSONObject: array),
      let text = String(data: data, encoding: .utf8)
    {
      return text
    }
    return "[]"
  }

  static func pdfh(html: String, selector: String) -> String {
    let (selectors, attr) = splitChain(selector)
    let doc = HtmlParser.parse(html)
    guard let first = selectChain(doc, selectors).first else { return "" }
    return extract(first, attr)
  }

  static func pd(html: String, selector: String, attr: String) -> String {
    if !attr.isEmpty {
      let (selectors, _) = splitChain(selector)
      let doc = HtmlParser.parse(html)
      guard let first = selectChain(doc, selectors).first else { return "" }
      return extract(first, attr)
    }
    return pdfh(html: html, selector: selector)
  }

  private static func extract(_ element: HtmlNode, _ attr: String) -> String {
    switch attr.lowercased() {
    case "", "text": return element.textContent()
    case "html", "outerhtml", "outer": return element.outerHtml()
    case "innerhtml", "inner": return element.innerHtml()
    default: return element.attrs[attr.lowercased()] ?? ""
    }
  }

  private static func selectChain(
    _ doc: HtmlNode, _ selectors: [String]
  ) -> [HtmlNode] {
    var current = [doc]
    for selector in selectors {
      var base = selector
      var index = -1
      if let eq = base.lastIndex(of: "="),
        let n = Int(base[base.index(after: eq)...]),
        !base.contains("[")
      {
        index = n
        base = String(base[..<eq])
      }
      var next: [HtmlNode] = []
      for element in current {
        let hits = base.isEmpty ? [element] : Css.select(element, base)
        if index >= 0 {
          if index < hits.count { next.append(hits[index]) }
        } else {
          next.append(contentsOf: hits)
        }
      }
      if next.isEmpty { return [] }
      current = next
    }
    return current
  }
}

final class HtmlNode {
  var tag: String
  var attrs: [String: String] = [:]
  var children: [HtmlNode] = []
  var text: String = ""
  weak var parent: HtmlNode?
  init(tag: String) { self.tag = tag }

  func outerHtml() -> String {
    if tag == "#text" { return escapeHtml(text) }
    var out = "<\(tag)"
    for (k, v) in attrs.sorted(by: { $0.key < $1.key }) {
      out += " \(k)=\"\(escapeAttr(v))\""
    }
    out += ">"
    if HtmlParser.voidTags.contains(tag) { return out }
    out += innerHtml()
    out += "</\(tag)>"
    return out
  }

  func innerHtml() -> String {
    children.map { $0.outerHtml() }.joined()
  }

  func textContent() -> String {
    if tag == "#text" { return text }
    if tag == "script" || tag == "style" { return "" }
    let joined = children.map { $0.textContent() }.joined(separator: " ")
    return joined.split(whereSeparator: { $0.isWhitespace })
      .joined(separator: " ")
  }

  func descendants() -> [HtmlNode] {
    var out: [HtmlNode] = []
    for child in children where child.tag != "#text" {
      out.append(child)
      out.append(contentsOf: child.descendants())
    }
    return out
  }
}

private func escapeHtml(_ s: String) -> String {
  s.replacingOccurrences(of: "&", with: "&amp;")
    .replacingOccurrences(of: "<", with: "&lt;")
    .replacingOccurrences(of: ">", with: "&gt;")
}
private func escapeAttr(_ s: String) -> String {
  escapeHtml(s).replacingOccurrences(of: "\"", with: "&quot;")
}

enum HtmlParser {
  static let voidTags: Set<String> = [
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
  ]

  static func parse(_ html: String) -> HtmlNode {
    let root = HtmlNode(tag: "#root")
    var stack: [HtmlNode] = [root]
    let chars = Array(html)
    var i = 0
    func appendText(_ raw: String) {
      let decoded = decodeEntities(raw)
      if decoded.isEmpty { return }
      let node = HtmlNode(tag: "#text")
      node.text = decoded
      node.parent = stack.last
      stack.last?.children.append(node)
    }
    while i < chars.count {
      if chars[i] == "<" {
        // 注释 / doctype
        if i + 3 < chars.count, chars[i + 1] == "!", chars[i + 2] == "-",
          chars[i + 3] == "-"
        {
          var j = i + 4
          while j + 2 < chars.count
            && !(chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">")
          { j += 1 }
          i = min(chars.count, j + 3)
          continue
        }
        if i + 1 < chars.count, chars[i + 1] == "!" || chars[i + 1] == "?" {
          var j = i + 1
          while j < chars.count && chars[j] != ">" { j += 1 }
          i = min(chars.count, j + 1)
          continue
        }
        // 找标签结束（引号内 > 不算）
        var j = i + 1
        var quote: Character?
        while j < chars.count {
          let c = chars[j]
          if let q = quote {
            if c == q { quote = nil }
          } else if c == "\"" || c == "'" {
            quote = c
          } else if c == ">" {
            break
          }
          j += 1
        }
        if j >= chars.count {
          appendText(String(chars[i...]))
          break
        }
        let inside = String(chars[(i + 1)..<j])
        i = j + 1
        handleTag(inside, stack: &stack, chars: chars, index: &i)
      } else {
        var j = i
        while j < chars.count && chars[j] != "<" { j += 1 }
        appendText(String(chars[i..<j]))
        i = j
      }
    }
    return root
  }

  private static func handleTag(
    _ insideRaw: String, stack: inout [HtmlNode],
    chars: [Character], index: inout Int
  ) {
    var inside = insideRaw.trimmingCharacters(in: .whitespaces)
    if inside.isEmpty { return }
    if inside.hasPrefix("/") {
      let name = inside.dropFirst()
        .split(whereSeparator: { $0.isWhitespace }).first
        .map { String($0).lowercased() } ?? ""
      // 弹到同名开标签为止
      if let pos = stack.lastIndex(where: { $0.tag == name }), pos > 0 {
        stack.removeSubrange(pos...)
      }
      return
    }
    let selfClosing = inside.hasSuffix("/")
    if selfClosing { inside = String(inside.dropLast()) }
    // 标签名
    var pos = inside.startIndex
    while pos < inside.endIndex,
      inside[pos].isLetter || inside[pos].isNumber || inside[pos] == "-"
        || inside[pos] == ":" || inside[pos] == "_"
    {
      pos = inside.index(after: pos)
    }
    let name = String(inside[..<pos]).lowercased()
    if name.isEmpty { return }
    let node = HtmlNode(tag: name)
    node.attrs = parseAttrs(String(inside[pos...]))
    node.parent = stack.last
    stack.last?.children.append(node)
    if voidTags.contains(name) || selfClosing { return }
    if name == "script" || name == "style" {
      // 原始文本直到闭标签
      let close = "</\(name)"
      var j = index
      var found = -1
      while j + close.count <= chars.count {
        if String(chars[j..<(j + close.count)]).lowercased() == close {
          found = j
          break
        }
        j += 1
      }
      if found >= 0 {
        let raw = String(chars[index..<found])
        if !raw.isEmpty {
          let textNode = HtmlNode(tag: "#text")
          textNode.text = raw
          textNode.parent = node
          node.children.append(textNode)
        }
        var k = found
        while k < chars.count && chars[k] != ">" { k += 1 }
        index = min(chars.count, k + 1)
      } else {
        index = chars.count
      }
      return
    }
    stack.append(node)
  }

  private static func parseAttrs(_ s: String) -> [String: String] {
    var attrs: [String: String] = [:]
    let chars = Array(s)
    var i = 0
    while i < chars.count {
      while i < chars.count && chars[i].isWhitespace { i += 1 }
      if i >= chars.count { break }
      var j = i
      while j < chars.count && !chars[j].isWhitespace && chars[j] != "=" {
        j += 1
      }
      let name = String(chars[i..<j]).lowercased()
      i = j
      while i < chars.count && chars[i].isWhitespace { i += 1 }
      var value = ""
      if i < chars.count && chars[i] == "=" {
        i += 1
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        if i < chars.count && (chars[i] == "\"" || chars[i] == "'") {
          let q = chars[i]
          i += 1
          var k = i
          while k < chars.count && chars[k] != q { k += 1 }
          value = String(chars[i..<k])
          i = min(chars.count, k + 1)
        } else {
          var k = i
          while k < chars.count && !chars[k].isWhitespace { k += 1 }
          value = String(chars[i..<k])
          i = k
        }
      }
      if !name.isEmpty { attrs[name] = decodeEntities(value) }
    }
    return attrs
  }

  static func decodeEntities(_ s: String) -> String {
    if !s.contains("&") { return s }
    var out = s
    let named: [(String, String)] = [
      ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
      ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", " "),
      ("&#39;", "'"), ("&#x27;", "'"),
    ]
    for (from, to) in named {
      out = out.replacingOccurrences(of: from, with: to)
    }
    // 数字实体 &#123; / &#x1F600;
    var result = ""
    var rest = Substring(out)
    while let amp = rest.firstIndex(of: "&") {
      result += rest[..<amp]
      let tail = rest[amp...]
      if let semi = tail.firstIndex(of: ";"),
        tail.distance(from: tail.startIndex, to: semi) <= 10
      {
        let entity = String(tail[tail.index(after: tail.startIndex)..<semi])
        var scalar: UInt32?
        if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
          scalar = UInt32(entity.dropFirst(2), radix: 16)
        } else if entity.hasPrefix("#") {
          scalar = UInt32(entity.dropFirst())
        }
        if let scalar, let unicode = UnicodeScalar(scalar) {
          result.append(Character(unicode))
          rest = tail[tail.index(after: semi)...]
          continue
        }
      }
      result += "&"
      rest = tail.dropFirst()
    }
    result += rest
    return result
  }
}

enum Css {
  static func select(_ root: HtmlNode, _ selector: String) -> [HtmlNode] {
    var results: [HtmlNode] = []
    for group in splitTopLevel(selector, separator: ",") {
      results.append(contentsOf: selectGroup(root, group))
    }
    // 去重保序
    var seen = Set<ObjectIdentifier>()
    return results.filter { seen.insert(ObjectIdentifier($0)).inserted }
  }

  private static func splitTopLevel(
    _ s: String, separator: Character
  ) -> [String] {
    var parts: [String] = []
    var depth = 0
    var current = ""
    var quote: Character?
    for c in s {
      if let q = quote {
        current.append(c)
        if c == q { quote = nil }
        continue
      }
      if c == "\"" || c == "'" { quote = c; current.append(c); continue }
      if c == "[" || c == "(" { depth += 1 }
      if c == "]" || c == ")" { depth -= 1 }
      if c == separator && depth == 0 {
        parts.append(current)
        current = ""
      } else {
        current.append(c)
      }
    }
    if !current.trimmingCharacters(in: .whitespaces).isEmpty {
      parts.append(current)
    }
    return parts
  }

  private static func selectGroup(
    _ root: HtmlNode, _ group: String
  ) -> [HtmlNode] {
    // 切分组合子：空格（后代）与 >（子代）
    var steps: [(child: Bool, compound: String)] = []
    var current = ""
    var depth = 0
    var quote: Character?
    var pendingChild = false
    func flush() {
      let trimmed = current.trimmingCharacters(in: .whitespaces)
      if !trimmed.isEmpty {
        steps.append((pendingChild, trimmed))
        pendingChild = false
      }
      current = ""
    }
    for c in group {
      if let q = quote {
        current.append(c)
        if c == q { quote = nil }
        continue
      }
      if c == "\"" || c == "'" { quote = c; current.append(c); continue }
      if c == "[" || c == "(" { depth += 1 }
      if c == "]" || c == ")" { depth -= 1 }
      if depth == 0 && c == ">" {
        flush()
        pendingChild = true
      } else if depth == 0 && c.isWhitespace {
        flush()
      } else {
        current.append(c)
      }
    }
    flush()
    var currentNodes = [root]
    for step in steps {
      var next: [HtmlNode] = []
      for node in currentNodes {
        let pool = step.child
          ? node.children.filter { $0.tag != "#text" }
          : node.descendants()
        next.append(contentsOf: pool.filter { matches($0, step.compound) })
      }
      // :eq/:first/:last 在整步结果上取
      next = applyPositional(next, step.compound)
      var seen = Set<ObjectIdentifier>()
      currentNodes = next.filter { seen.insert(ObjectIdentifier($0)).inserted }
      if currentNodes.isEmpty { break }
    }
    return currentNodes
  }

  private static func applyPositional(
    _ nodes: [HtmlNode], _ compound: String
  ) -> [HtmlNode] {
    if compound.contains(":first") {
      return nodes.first.map { [$0] } ?? []
    }
    if compound.contains(":last") {
      return nodes.last.map { [$0] } ?? []
    }
    if let range = compound.range(
      of: ":eq\\((\\d+)\\)", options: .regularExpression)
    {
      let inner = compound[range]
        .dropFirst(4).dropLast(1)
      if let n = Int(inner), n < nodes.count { return [nodes[n]] }
      return []
    }
    return nodes
  }

  private static func matches(_ node: HtmlNode, _ compound: String) -> Bool {
    var rest = Substring(compound)
    // 标签名
    if let first = rest.first, first.isLetter || first == "*" {
      var end = rest.startIndex
      while end < rest.endIndex,
        rest[end].isLetter || rest[end].isNumber || rest[end] == "-"
          || rest[end] == "_" || rest[end] == "*"
      {
        end = rest.index(after: end)
      }
      let tag = String(rest[..<end]).lowercased()
      if tag != "*" && node.tag != tag { return false }
      rest = rest[end...]
    }
    while let first = rest.first {
      switch first {
      case ".":
        let (name, tail) = readName(rest.dropFirst())
        let classes = (node.attrs["class"] ?? "")
          .split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if !classes.contains(name) { return false }
        rest = tail
      case "#":
        let (name, tail) = readName(rest.dropFirst())
        if node.attrs["id"] != name { return false }
        rest = tail
      case "[":
        guard let close = rest.firstIndex(of: "]") else { return false }
        let inner = String(rest[rest.index(after: rest.startIndex)..<close])
        if !matchesAttr(node, inner) { return false }
        rest = rest[rest.index(after: close)...]
      case ":":
        // :eq/:first/:last 已在整步处理；:contains(text) 在此判
        if rest.hasPrefix(":contains("),
          let close = rest.firstIndex(of: ")")
        {
          let inner = String(
            rest[rest.index(rest.startIndex, offsetBy: 10)..<close])
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
          if !node.textContent().contains(inner) { return false }
          rest = rest[rest.index(after: close)...]
        } else {
          let (_, tail) = readName(rest.dropFirst())
          rest = tail
          if rest.first == "(",
            let close = rest.firstIndex(of: ")")
          {
            rest = rest[rest.index(after: close)...]
          }
        }
      default:
        return false
      }
    }
    return true
  }

  private static func readName(
    _ s: Substring
  ) -> (String, Substring) {
    var end = s.startIndex
    while end < s.endIndex,
      s[end].isLetter || s[end].isNumber || s[end] == "-" || s[end] == "_"
    {
      end = s.index(after: end)
    }
    return (String(s[..<end]), s[end...])
  }

  private static func matchesAttr(_ node: HtmlNode, _ inner: String) -> Bool {
    for op in ["*=", "^=", "$=", "~=", "|=", "="] {
      if let range = inner.range(of: op) {
        let name = String(inner[..<range.lowerBound])
          .trimmingCharacters(in: .whitespaces).lowercased()
        let expected = String(inner[range.upperBound...])
          .trimmingCharacters(in: .whitespaces)
          .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard let actual = node.attrs[name] else { return false }
        switch op {
        case "=": return actual == expected
        case "*=": return actual.contains(expected)
        case "^=": return actual.hasPrefix(expected)
        case "$=": return actual.hasSuffix(expected)
        case "~=":
          return actual.split(whereSeparator: { $0.isWhitespace })
            .map(String.init).contains(expected)
        case "|=": return actual == expected || actual.hasPrefix(expected + "-")
        default: return false
        }
      }
    }
    let name = inner.trimmingCharacters(in: .whitespaces).lowercased()
    return node.attrs[name] != nil
  }
}

// MARK: - 阅读器设备通道（iOS）：常亮 / 亮度 / 设备信息

final class ReaderDeviceBridge: NSObject, FlutterStreamHandler {
  private static var instance: ReaderDeviceBridge?
  private var sink: FlutterEventSink?
  private var savedBrightness: CGFloat?

  static func register(messenger: FlutterBinaryMessenger) {
    let bridge = ReaderDeviceBridge()
    instance = bridge
    UIDevice.current.isBatteryMonitoringEnabled = true
    let methods = FlutterMethodChannel(
      name: "fqapp/reader", binaryMessenger: messenger)
    methods.setMethodCallHandler { call, result in
      bridge.handle(call, result: result)
    }
    let events = FlutterEventChannel(
      name: "fqapp/reader/events", binaryMessenger: messenger)
    events.setStreamHandler(bridge)
  }

  private func status(session: String?) -> [String: Any] {
    let level = UIDevice.current.batteryLevel
    var dict: [String: Any] = [
      "timestamp": Int(Date().timeIntervalSince1970 * 1000),
      "charging": UIDevice.current.batteryState == .charging
        || UIDevice.current.batteryState == .full,
      "systemBrightness": Double(UIScreen.main.brightness),
    ]
    if level >= 0 { dict["battery"] = Int(level * 100) }
    if let session { dict["session"] = session }
    return dict
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    DispatchQueue.main.async { [self] in
      switch call.method {
      case "deviceInfo":
        result([
          "model": UIDevice.current.model,
          "brand": "Apple",
          "manufacturer": "Apple",
        ])
      case "keepScreenOn":
        UIApplication.shared.isIdleTimerDisabled =
          (args["on"] as? Bool) ?? false
        result(true)
      case "start", "setBrightness":
        let raw = (args["brightness"] as? NSNumber)?.doubleValue ?? -1
        if raw >= 0.02 && raw <= 1 {
          if savedBrightness == nil {
            savedBrightness = UIScreen.main.brightness
          }
          UIScreen.main.brightness = CGFloat(raw)
        } else if let saved = savedBrightness {
          UIScreen.main.brightness = saved
          savedBrightness = nil
        }
        if call.method == "start" {
          result(status(session: args["session"] as? String))
        } else {
          result(true)
        }
      case "setImmersive", "suspend", "stop":
        if call.method != "setImmersive", let saved = savedBrightness {
          UIScreen.main.brightness = saved
          savedBrightness = nil
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func onListen(
    withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    sink = events
    events(status(session: nil))
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }
}
