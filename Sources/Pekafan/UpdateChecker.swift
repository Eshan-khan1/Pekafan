import AppKit
import Foundation
import Sparkle
import os.log

private let log = Logger(subsystem: "com.local.pekafan", category: "Update")

/// Sparkle 2 updater with a custom user driver. Background checks stay silent;
/// Settings owns the install UI (no launch popup).
final class UpdateManager: NSObject, SPUUserDriver, SPUUpdaterDelegate {
  static let shared = UpdateManager()

  enum State {
    case idle
    case checking
    case updateAvailable(version: String)
    case downloading(progress: Double?)
    case extracting(progress: Double?)
    case installing
    case upToDate
    case checkFailed(String)
    case error(String)
  }

  private(set) var state: State = .idle {
    didSet { onStateChange?(state) }
  }

  var onStateChange: ((State) -> Void)?
  var onWillRelaunch: (() -> Void)?
  var onManualUpdateFound: (() -> Void)?

  private var updater: SPUUpdater?
  private var pendingUpdateReply: ((SPUUserUpdateChoice) -> Void)?
  /// Display version for `pendingUpdateReply`, so Check can restore "Update to v…".
  private var pendingUpdateVersion: String?
  private var userApprovedInstall = false
  private var expectedDownloadLength: UInt64 = 0
  private var receivedDownloadLength: UInt64 = 0
  /// Bumped when a new check starts so a stale feed 404 probe cannot apply.
  private var checkGeneration = 0
  /// True after Sparkle has reported an update, or download/extract/install began.
  private var updateFoundOrTransferStarted = false
  /// True while a follow-up feed request is deciding whether a check 404 is up to date.
  private var feed404ProbePending = false
  /// Cancels an older Checking… watchdog when a newer one is scheduled.
  private var checkingWatchID = 0

  private override init() {
    super.init()
  }

  func start(windowProvider _: @escaping () -> NSWindow?) {
    let updater = SPUUpdater(
      hostBundle: .main,
      applicationBundle: .main,
      userDriver: self,
      delegate: self
    )
    updater.automaticallyChecksForUpdates = true
    updater.automaticallyDownloadsUpdates = false
    updater.updateCheckInterval = 6 * 3600
    do {
      try updater.start()
      self.updater = updater
      log.info("Sparkle updater started")
    } catch {
      log.error("Sparkle failed to start: \(error.localizedDescription)")
      state = .error(error.localizedDescription)
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      self?.updater?.checkForUpdatesInBackground()
    }
  }

  func checkManually(window _: NSWindow?) {
    guard let updater else {
      state = .checkFailed("The updater is not available.")
      return
    }
    if pendingUpdateReply != nil {
      restorePendingUpdateAvailable()
      return
    }
    switch state {
    case .downloading, .extracting, .installing:
      return
    default:
      break
    }
    // Sparkle ignores a new check while a session is already running. Keep that
    // session and its transfer flags; wait for it to finish instead.
    if updater.sessionInProgress || !updater.canCheckForUpdates || feed404ProbePending {
      if !feed404ProbePending {
        state = .checking
      }
      watchCheckingUntilSettled(allowStartingCheck: true)
      return
    }
    beginCheck()
    state = .checking
    updater.checkForUpdates()
    watchCheckingUntilSettled(allowStartingCheck: false)
  }

  /// Resume a pending Sparkle update (download / install) after the user taps Update.
  func installPendingUpdate() {
    guard let reply = pendingUpdateReply else { return }
    pendingUpdateReply = nil
    pendingUpdateVersion = nil
    updateFoundOrTransferStarted = true
    state = .downloading(progress: nil)
    userApprovedInstall = true
    reply(.install)
  }

  // MARK: - SPUUpdaterDelegate

  func feedURLString(for updater: SPUUpdater) -> String? {
    let env = ProcessInfo.processInfo.environment["PEKAFAN_FEED_URL"] ?? ""
    return env.isEmpty ? nil : env
  }

  func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
    onWillRelaunch?()
  }

  func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
    // New cycle: clear the previous transfer flag without touching an in-flight update.
    if pendingUpdateReply == nil {
      updateFoundOrTransferStarted = false
    }
  }

  /// Background checks stay silent in the user driver, so a manual Check that
  /// joined that session needs this callback to leave "Checking…".
  func updater(
    _ updater: SPUUpdater,
    didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
    error: (any Error)?
  ) {
    if pendingUpdateReply != nil {
      if case .checking = state {
        restorePendingUpdateAvailable()
      }
      return
    }
    // Probe before clearing the transfer flag so zip/download errors stay distinct
    // from feed errors.
    if case .checking = state, !feed404ProbePending {
      if let error {
        if Self.errorMeansNoNewerVersion(error) {
          state = .upToDate
        } else {
          let nsError = error as NSError
          if nsError.domain == SUSparkleErrorDomain,
             nsError.code == Int(SUError.noUpdateError.rawValue) {
            state = .checkFailed(error.localizedDescription)
          } else if shouldProbeFeed404(error) {
            startFeed404Probe(message: error.localizedDescription, wasChecking: true)
          } else {
            state = .checkFailed(error.localizedDescription)
          }
        }
      } else {
        state = .upToDate
      }
    }
    if pendingUpdateReply == nil, !feed404ProbePending {
      updateFoundOrTransferStarted = false
    }
  }

  // MARK: - SPUUserDriver

  func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
    reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
  }

  func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
    beginCheck()
    state = .checking
  }

  func showUpdateFound(
    with appcastItem: SUAppcastItem,
    state: SPUUserUpdateState,
    reply: @escaping (SPUUserUpdateChoice) -> Void
  ) {
    pendingUpdateReply = reply
    pendingUpdateVersion = appcastItem.displayVersionString
    updateFoundOrTransferStarted = true
    self.state = .updateAvailable(version: appcastItem.displayVersionString)
    if state.userInitiated {
      onManualUpdateFound?()
    }
  }

  func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

  func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {
    log.debug("release notes failed: \(error.localizedDescription)")
  }

  func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
    // Sparkle routes "no installable update" here, including cases that are not
    // "already current". Only SUNoUpdateError with a latest/newer reason is up to date.
    if Self.errorMeansNoNewerVersion(error) {
      state = .upToDate
    } else {
      pendingUpdateReply = nil
      pendingUpdateVersion = nil
      state = .checkFailed(error.localizedDescription)
    }
    acknowledgement()
  }

  func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
    pendingUpdateReply = nil
    pendingUpdateVersion = nil
    let message = error.localizedDescription
    let wasChecking: Bool = {
      if case .checking = state { return true }
      return false
    }()
    if shouldProbeFeed404(error) {
      startFeed404Probe(message: message, wasChecking: wasChecking)
      acknowledgement()
      return
    }
    if wasChecking {
      state = .checkFailed(message)
    } else {
      state = .error(message)
    }
    acknowledgement()
  }

  /// `SUNoUpdateError` (1001) means Sparkle found no installable update. Treat as
  /// up to date only when the no-update reason is latest or newer than latest.
  private static func errorMeansNoNewerVersion(_ error: Error) -> Bool {
    let nsError = error as NSError
    guard nsError.domain == SUSparkleErrorDomain,
          nsError.code == Int(SUError.noUpdateError.rawValue)
    else { return false }
    guard let reasonValue = nsError.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber else {
      // Sparkle always attaches a reason; if it is missing, 1001 still means no newer version.
      return true
    }
    switch SPUNoUpdateFoundReason(rawValue: reasonValue.int32Value) {
    case .onLatestVersion, .onNewerThanLatestVersion:
      return true
    default:
      return false
    }
  }

  func showDownloadInitiated(cancellation: @escaping () -> Void) {
    updateFoundOrTransferStarted = true
    expectedDownloadLength = 0
    receivedDownloadLength = 0
    state = .downloading(progress: nil)
  }

  func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
    expectedDownloadLength = expectedContentLength
    receivedDownloadLength = 0
    state = .downloading(progress: expectedContentLength > 0 ? 0 : nil)
  }

  func showDownloadDidReceiveData(ofLength length: UInt64) {
    receivedDownloadLength += length
    if expectedDownloadLength > 0 {
      let fraction = min(1, Double(receivedDownloadLength) / Double(expectedDownloadLength))
      state = .downloading(progress: fraction)
    } else {
      state = .downloading(progress: nil)
    }
  }

  func showDownloadDidStartExtractingUpdate() {
    updateFoundOrTransferStarted = true
    state = .extracting(progress: nil)
  }

  func showExtractionReceivedProgress(_ progress: Double) {
    state = .extracting(progress: progress)
  }

  func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    guard userApprovedInstall else {
      reply(.skip)
      state = .idle
      return
    }
    onWillRelaunch?()
    updateFoundOrTransferStarted = true
    state = .installing
    reply(.install)
    userApprovedInstall = false
  }

  func showInstallingUpdate(
    withApplicationTerminated applicationTerminated: Bool,
    retryTerminatingApplication: @escaping () -> Void
  ) {
    updateFoundOrTransferStarted = true
    state = .installing
  }

  func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
    acknowledgement()
  }

  func dismissUpdateInstallation() {
    pendingUpdateReply = nil
    pendingUpdateVersion = nil
    // Sparkle dismisses after acknowledging the error. Keep Checking… until the
    // follow-up feed request finishes so the 404 result is not discarded.
    if feed404ProbePending {
      return
    }
    switch state {
    case .installing, .upToDate, .checkFailed, .error:
      break
    default:
      state = .idle
    }
    updateFoundOrTransferStarted = false
  }

  func showUpdateInFocus() {
    onManualUpdateFound?()
  }

  private func beginCheck() {
    checkGeneration += 1
    updateFoundOrTransferStarted = false
    feed404ProbePending = false
  }

  private func restorePendingUpdateAvailable() {
    if let version = pendingUpdateVersion, !version.isEmpty {
      state = .updateAvailable(version: version)
      return
    }
    if case .updateAvailable(let version) = state {
      pendingUpdateVersion = version
      state = .updateAvailable(version: version)
    }
  }

  /// If Check left the UI on Checking… and Sparkle never started or finished
  /// a session, recover so the button is not stuck disabled.
  private func watchCheckingUntilSettled(allowStartingCheck: Bool) {
    checkingWatchID += 1
    let id = checkingWatchID
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
      self?.evaluateCheckingFallback(id: id, allowStartingCheck: allowStartingCheck)
    }
  }

  private func evaluateCheckingFallback(id: Int, allowStartingCheck: Bool) {
    guard id == checkingWatchID else { return }
    guard case .checking = state else { return }
    if pendingUpdateReply != nil {
      restorePendingUpdateAvailable()
      return
    }
    if feed404ProbePending {
      watchCheckingUntilSettled(allowStartingCheck: false)
      return
    }
    guard let updater else {
      state = .checkFailed("The updater is not available.")
      return
    }
    if updater.sessionInProgress {
      watchCheckingUntilSettled(allowStartingCheck: true)
      return
    }
    if allowStartingCheck, updater.canCheckForUpdates {
      beginCheck()
      state = .checking
      updater.checkForUpdates()
      watchCheckingUntilSettled(allowStartingCheck: false)
      return
    }
    state = .checkFailed("The update check did not start.")
  }

  private func startFeed404Probe(message: String, wasChecking: Bool) {
    feed404ProbePending = true
    if wasChecking {
      state = .checking
    }
    let generation = checkGeneration
    probeFeedHTTPStatus { [weak self] status in
      guard let self else { return }
      guard generation == self.checkGeneration else { return }
      self.feed404ProbePending = false
      if status == 404 {
        self.state = .upToDate
      } else if wasChecking {
        self.state = .checkFailed(message)
      } else {
        self.state = .error(message)
      }
    }
  }

  /// Feed URL Sparkle is checking: `PEKAFAN_FEED_URL`, else updater / Info.plist.
  private func resolvedFeedURL() -> URL? {
    let env = ProcessInfo.processInfo.environment["PEKAFAN_FEED_URL"] ?? ""
    if !env.isEmpty { return URL(string: env) }
    if let url = updater?.feedURL { return url }
    if let raw = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String {
      return URL(string: raw)
    }
    return nil
  }

  /// Probe only a feed-check download/HTTP failure, never zip/extract/install errors.
  private func shouldProbeFeed404(_ error: Error) -> Bool {
    if updateFoundOrTransferStarted { return false }
    switch state {
    case .updateAvailable, .downloading, .extracting, .installing:
      return false
    default:
      break
    }
    guard Self.errorIndicatesFeedDownloadFailure(error) else { return false }
    if Self.errorIndicatesOfflineOrTimeout(error) { return false }
    if let status = Self.httpStatus(in: error), status != 404 { return false }
    return resolvedFeedURL() != nil
  }

  private func probeFeedHTTPStatus(completion: @escaping (Int?) -> Void) {
    guard let url = resolvedFeedURL() else {
      completion(nil)
      return
    }
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 10
    let session = URLSession(configuration: config)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    request.timeoutInterval = 10
    session.dataTask(with: request) { _, response, _ in
      let status = (response as? HTTPURLResponse)?.statusCode
      session.finishTasksAndInvalidate()
      DispatchQueue.main.async {
        completion(status)
      }
    }.resume()
  }

  /// Sparkle `SUDownloadError`, or a URL error nested under it.
  private static func errorIndicatesFeedDownloadFailure(_ error: Error) -> Bool {
    var foundDownload = false
    walkErrors(error) { nsError in
      if nsError.domain == SUSparkleErrorDomain,
         nsError.code == Int(SUError.downloadError.rawValue) {
        foundDownload = true
      }
    }
    return foundDownload
  }

  private static func errorIndicatesOfflineOrTimeout(_ error: Error) -> Bool {
    var offline = false
    walkErrors(error) { nsError in
      guard nsError.domain == NSURLErrorDomain else { return }
      switch nsError.code {
      case NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut,
           NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
        offline = true
      default:
        break
      }
    }
    return offline
  }

  /// HTTP status already present on the Sparkle/URL error chain, if any.
  private static func httpStatus(in error: Error) -> Int? {
    var status: Int?
    walkErrors(error) { nsError in
      if status != nil { return }
      if let n = nsError.userInfo["statusCode"] as? Int {
        status = n
        return
      }
      if let n = nsError.userInfo["NSHTTPPropertyStatusCodeKey"] as? Int {
        status = n
        return
      }
      // Sparkle formats feed HTTP failures as "… not found (404)".
      let desc = nsError.localizedDescription
      if let match = desc.range(of: #"\((\d{3})\)\s*$"#, options: .regularExpression) {
        let digits = desc[match].filter(\.isNumber)
        status = Int(digits)
      }
    }
    return status
  }

  private static func walkErrors(_ error: Error, _ body: (NSError) -> Void) {
    var current: NSError? = error as NSError
    var depth = 0
    while let err = current, depth < 8 {
      body(err)
      current = err.userInfo[NSUnderlyingErrorKey] as? NSError
      depth += 1
    }
  }
}
