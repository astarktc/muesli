import ArgumentParser
import Foundation
import MuesliCore

/// The receiving end of "Send to…": another Mac's muesli runs these over ssh. They write
/// through muesli's own store and work whether or not the app is running.
struct TransferCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transfer",
        abstract: "Receive meetings sent from muesli on another Mac.",
        subcommands: [TransferHelloCommand.self, TransferInventoryCommand.self, TransferReceiveCommand.self]
    )
}

enum TransferCLI {
    static func appVersion() throws -> String {
        guard let bundle = appBundlePath(),
              let version = MeetingTransfer.appVersion(ofBundleAt: URL(fileURLWithPath: bundle)) else {
            throw CLIError.invalidInput(
                "Could not find the muesli app this command belongs to.",
                fix: "Run the muesli-cli inside Muesli.app in Applications."
            )
        }
        return version
    }

    /// This Mac's Send to name, as the sender is told when a meeting is busy here.
    static func receiverName(supportDirectory: URL) -> String {
        let computerName = MeetingTransfer.computerName()
        return (try? MeetingTransferSettingsStore(supportDirectory: supportDirectory).load().identity(computerName: computerName).name)
            ?? computerName
    }

    /// A transfer error keeps its own code in the envelope, so the sender can tell a format
    /// mismatch from a damaged bundle or a busy meeting.
    static func exitIfTransferError(_ error: Error, command: String, dbPath: URL) {
        guard let error = error as? MeetingTransferError else { return }
        emitFailure(command: command, error: ErrorBody(code: error.code, message: error.localizedDescription, fix: nil), dbPath: dbPath)
        Foundation.exit(7)
    }
}

struct TransferHelloCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hello", abstract: "Show this install's id, name and version.")
    @OptionGroup var global: GlobalOptions

    func run() throws {
        let context = CLIContext(options: global)
        let settings = try MeetingTransferSettingsStore(supportDirectory: context.supportDirectory).load()
        let identity = settings.identity(computerName: MeetingTransfer.computerName())
        emitSuccess(
            command: "muesli-cli transfer hello",
            data: MeetingTransferHello(
                instanceID: identity.instanceID,
                name: identity.name,
                appVersion: try TransferCLI.appVersion(),
                formatVersion: MeetingTransfer.formatVersion
            ),
            dbPath: context.databaseURL
        )
    }
}

struct TransferInventoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "inventory",
        abstract: "List the meetings received from one install that are still here."
    )
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "The sending install's id.") var origin: String

    func run() throws {
        let context = CLIContext(options: global)
        var ids: [Int64] = []
        var warnings: [String] = []
        if context.store.databaseExists {
            (ids, warnings) = try withMigration(context) {
                try MeetingTransferReceiver(store: context.store, supportDirectory: context.supportDirectory, name: "")
                    .inventory(originInstanceID: origin)
            }
        }
        emitSuccess(
            command: "muesli-cli transfer inventory",
            data: MeetingTransferInventory(originMeetingIDs: ids),
            dbPath: context.databaseURL,
            warnings: warnings
        )
    }
}

struct TransferReceiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "receive",
        abstract: "Import a meeting bundle sent from another Mac."
    )
    @OptionGroup var global: GlobalOptions
    @Argument(help: "The bundle directory (holding meeting.json).") var bundle: String
    @Flag(name: .long, help: "Replace this meeting if it was received before.") var replace = false

    func run() throws {
        let context = CLIContext(options: global)
        let command = "muesli-cli transfer receive"
        let receiver = MeetingTransferReceiver(
            store: context.store,
            supportDirectory: context.supportDirectory,
            name: TransferCLI.receiverName(supportDirectory: context.supportDirectory)
        )
        do {
            let (receipt, warnings) = try withMigration(context) {
                try receiver.receive(bundleAt: URL(fileURLWithPath: bundle), replaceExisting: replace)
            }
            if receipt.status != .alreadyReceived {
                MeetingTransferNotifications.postMeetingReceived()
            }
            emitSuccess(command: command, data: receipt, dbPath: context.databaseURL, warnings: warnings)
        } catch {
            TransferCLI.exitIfTransferError(error, command: command, dbPath: context.databaseURL)
            throw error
        }
    }
}
