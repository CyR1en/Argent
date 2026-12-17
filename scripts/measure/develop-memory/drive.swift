import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: argent-drive BUNDLE-ID COMMAND...\n".utf8))
    exit(2)
}
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name(arguments[0] + ".drive"), object: arguments.dropFirst().joined(separator: " "),
    userInfo: nil, deliverImmediately: true)
