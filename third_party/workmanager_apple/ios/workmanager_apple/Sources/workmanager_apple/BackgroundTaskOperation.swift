//
//  BackgroundTaskOperation.swift
//  workmanager
//
//  Created by Sebastian Roth on 10/06/2021.
//

import Foundation

#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#else
#error("Unsupported platform.")
#endif

final class BackgroundTaskOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var succeeded = false
    private var cancelled = false

    func record(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        succeeded = success
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
    }

    var isSuccessful: Bool {
        lock.lock()
        defer { lock.unlock() }
        return succeeded && !cancelled
    }
}

class BackgroundTaskOperation: Operation, @unchecked Sendable {

    private let identifier: String
    private let flutterPluginRegistrantCallback: WMPFlutterPluginRegistrantCallback?
    private let inputData: [String: Any]?
    private let backgroundMode: BackgroundMode
    let outcome = BackgroundTaskOutcome()

    init(_ identifier: String,
         inputData: [String: Any]?,
         flutterPluginRegistrantCallback: WMPFlutterPluginRegistrantCallback?,
         backgroundMode: BackgroundMode) {
        self.identifier = identifier
        self.inputData = inputData
        self.flutterPluginRegistrantCallback = flutterPluginRegistrantCallback
        self.backgroundMode = backgroundMode
    }

    override func main() {
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = self.outcome
        let worker = BackgroundWorker(mode: self.backgroundMode,
                                      inputData: self.inputData,
                                      flutterPluginRegistrantCallback: self.flutterPluginRegistrantCallback)
        DispatchQueue.main.async {
            worker.performBackgroundRequest { result in
                outcome.record(success: result == .newData)
                semaphore.signal()
            }
        }

        semaphore.wait()
    }

    override func cancel() {
        outcome.cancel()
        super.cancel()
    }
}
